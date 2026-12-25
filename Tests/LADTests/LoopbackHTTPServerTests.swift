import Foundation
import Network
import XCTest
@testable import LAD

final class LoopbackHTTPServerTests: XCTestCase {
    func testParserPreservesBinaryBodiesAcrossArbitraryPacketBoundaries() throws {
        let body = Data([0, 13, 10, 255, 1, 2])
        var parser = LoopbackHTTPParser(maximumBodyBytes: 100)
        let header = Data("POST /tasks/a/files?name=part.py HTTP/1.1\r\nHost: 127.0.0.1:1234\r\nContent-Length: 6\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        for byte in header { try parser.append(Data([byte])) }
        XCTAssertEqual(parser.head?.method, "POST")
        XCTAssertEqual(parser.head?.headers["content-type"], "application/octet-stream")
        XCTAssertEqual(parser.head?.body.count, 0, "Admission sees metadata before receiving the body.")
        XCTAssertNil(parser.request)
        for byte in body { try parser.append(Data([byte])) }
        XCTAssertEqual(parser.request?.target, "/tasks/a/files?name=part.py")
        XCTAssertEqual(parser.request?.body, body)
    }

    func testCompletedRequestSharesTheReceivedBodyInsteadOfCopyingIt() throws {
        let body = Data((0..<(256 * 1024 + 7)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var parser = LoopbackHTTPParser(maximumBodyBytes: 1 << 20)
        // The first packet carries the head and the start of the upload.
        var first = Data("POST /tasks/a/files?name=part.step HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        first.append(body.prefix(100))
        try parser.append(first)
        var offset = 100
        while offset < body.count {
            let end = min(offset + 65_536, body.count)
            try parser.append(body[offset..<end])
            offset = end
        }
        let request = try XCTUnwrap(parser.request)
        let again = try XCTUnwrap(parser.request)
        XCTAssertEqual(request.body, body)
        let address = request.body.withUnsafeBytes { UInt(bitPattern: $0.baseAddress) }
        XCTAssertEqual(address, again.body.withUnsafeBytes { UInt(bitPattern: $0.baseAddress) },
                       "Requests must share the parser's body buffer rather than holding another copy.")
        XCTAssertThrowsError(try parser.append(Data([0]))) {
            XCTAssertEqual(($0 as? LoopbackHTTPParser.Failure)?.status, 400)
        }
    }

    func testParserRejectsAmbiguousFramingAndHeaderInjection() {
        let invalid = [
            "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\ncontent-length: 1\r\n\r\nx",
            "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: -1\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: +1\r\n\r\nx",
            "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1, 1\r\n\r\nx",
            "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\nextra",
            "POST / HTTP/1.1\r\nHost: localhost\r\nAuthorization: one\r\nAuthorization: two\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\n Folded: value\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\nX-Test: injected\nvalue\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\nX-Test: injected\rvalue\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\nX-Test: nul\0value\r\n\r\n",
            "POST http://localhost/mcp HTTP/1.1\r\nHost: localhost\r\n\r\n",
            "POST / HTTP/1.1\r\n\r\n",
            "POST / HTTP/1.0\r\nHost: localhost\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: localhost\r\nExpect: 200-ok\r\nContent-Length: 1\r\n\r\n"
        ]
        for request in invalid {
            var parser = LoopbackHTTPParser(maximumBodyBytes: 100)
            XCTAssertThrowsError(try parser.append(Data(request.utf8)), request)
        }
    }

    func testParserBoundsDeclaredAndActualBodiesAndHeaders() throws {
        var declared = LoopbackHTTPParser(maximumBodyBytes: 4)
        XCTAssertThrowsError(try declared.append(Data("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\n".utf8))) {
            XCTAssertEqual(($0 as? LoopbackHTTPParser.Failure)?.status, 413)
        }
        var overflowing = LoopbackHTTPParser(maximumBodyBytes: 4)
        XCTAssertThrowsError(try overflowing.append(Data("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 999999999999999999999999999\r\n\r\n".utf8))) {
            XCTAssertEqual(($0 as? LoopbackHTTPParser.Failure)?.status, 413)
        }
        var headers = LoopbackHTTPParser(maximumBodyBytes: 100)
        XCTAssertThrowsError(try headers.append(Data(repeating: 65, count: LoopbackHTTPParser.maximumHeaderBytes + 1))) {
            XCTAssertEqual(($0 as? LoopbackHTTPParser.Failure)?.status, 431)
        }
        var pipeline = LoopbackHTTPParser(maximumBodyBytes: 100)
        XCTAssertThrowsError(try pipeline.append(Data("GET / HTTP/1.1\r\nHost: localhost\r\n\r\nGET /other HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))) {
            XCTAssertEqual(($0 as? LoopbackHTTPParser.Failure)?.status, 400)
        }
    }

    @MainActor
    func testLiveRequestReturnsExactBodyAndStopsListening() async throws {
        let binary = Data([0, 255, 13, 10, 42])
        let server = LoopbackHTTPServer { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.target, "/mcp")
            XCTAssertEqual(request.body, binary)
            return LoopbackHTTPResponse(status: 200, headers: ["Content-Type": "application/octet-stream"], body: request.body)
        }
        let port = try await server.start()
        defer { server.stop() }
        XCTAssertEqual(server.port, port)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.httpBody = binary
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, binary)
        server.stop()
        XCTAssertNil(server.port)
        do {
            _ = try await session.data(for: request)
            XCTFail("Stopping the server must close its listener.")
        } catch {}
    }

    @MainActor
    func testExplicitPortRejectsAnotherListenerAndCanRestartAfterARequest() async throws {
        let probe = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 200) }
        let chosenPort = try await probe.start()
        probe.stop()
        try await Task.sleep(for: .milliseconds(20))
        let server = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 200, body: Data("bound".utf8)) }
        let boundPort = try await server.start(port: chosenPort)
        defer { server.stop() }
        XCTAssertEqual(boundPort, chosenPort)
        let conflict = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 200) }
        defer { conflict.stop() }
        do {
            _ = try await conflict.start(port: chosenPort)
            XCTFail("Another listener must not share LAD's configured port.")
        } catch { XCTAssertNil(conflict.port) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "http://127.0.0.1:\(chosenPort)/")!
        let (first, _) = try await session.data(from: url)
        XCTAssertEqual(first, Data("bound".utf8))
        server.stop()
        try await Task.sleep(for: .milliseconds(20))
        let restarted = try await server.start(port: chosenPort)
        XCTAssertEqual(restarted, chosenPort)
        let (second, _) = try await session.data(from: url)
        XCTAssertEqual(second, first)
    }

    /// A stopped listener holds its port for some milliseconds more.
    @MainActor
    func testAPortCanBeUsedAgainAtOnce() async throws {
        let probe = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 200) }
        let port = try await probe.start()
        probe.stop()
        let head = Data("GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nExpect: 100-continue\r\nContent-Length: 1\r\n\r\n".utf8)
        let began = ContinuousClock.now
        for round in 0..<20 {
            let server = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 200) }
            do { _ = try await server.start(port: port) } catch { XCTFail("Round \(round): \(error)"); return }
            let conflict = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 200) }
            do { _ = try await conflict.start(port: port); XCTFail("The port is in use.") } catch { XCTAssertEqual(error as? NWError, .posix(.EADDRINUSE)) }
            // Stops with a client in the middle of its request, and before it even listens.
            try await RawClient(port: port).send(head, awaiting: "HTTP/1.1 100 Continue\r\n\r\n")
            server.stop()
            let brief = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 200) }
            let starting = Task { try await brief.start(port: port) }
            await Task.yield()
            starting.cancel()
            brief.stop()
            do { _ = try await starting.value; XCTFail("A cancelled start must not go on.") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        }
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(10), "Each start and each refusal takes some milliseconds.")
    }

    @MainActor
    func testAdmissionRejectsBeforeTheUploadArrives() async throws {
        var admittedBodyBytes: Int?
        var handled = false
        let server = LoopbackHTTPServer(admit: { head in
            admittedBodyBytes = head.body.count
            return LoopbackHTTPResponse(status: 401)
        }, handler: { _ in
            handled = true
            return LoopbackHTTPResponse(status: 200)
        })
        let port = try await server.start()
        defer { server.stop() }
        let client = RawClient(port: port)
        let response = try await client.exchange(Data("POST /upload HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 10000\r\n\r\n".utf8))
        XCTAssertTrue(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 401 "))
        XCTAssertEqual(admittedBodyBytes, 0)
        XCTAssertFalse(handled)
    }

    /// Python's http.client, for one, reads nothing until it has sent everything.
    @MainActor
    func testARejectionReachesAClientThatFirstSendsItsWholeUpload() async throws {
        let limit = 6 * 1024 * 1024, large = 5 * 1024 * 1024
        let server = LoopbackHTTPServer(maximumBodyBytes: limit, admit: { head in
            head.target == "/upload" ? nil : .error(401, "A credential is required.")
        }, handler: { request in LoopbackHTTPResponse(status: 200, body: Data("\(request.body.count)".utf8)) })
        let port = try await server.start()
        defer { server.stop() }
        func answer(_ target: String, _ size: Int, header: String = "") async -> String {
            let head = "POST \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: \(size)\r\n\(header)\r\n"
            return await Task.detached {
                do {
                    let client = try BlockingClient(port: port)
                    try client.send(Data(head.utf8) + Data(count: size))
                    return try client.rest()
                } catch { return "\(error)" }
            }.value
        }
        for size in [100, 1024 * 1024, large] {
            let refused = await answer("/refused", size)
            XCTAssertTrue(refused.hasPrefix("HTTP/1.1 401 ") && refused.hasSuffix("{\"error\":\"A credential is required.\"}"), "\(size): \(refused)")
        }
        let oversized = await answer("/upload", 10 * limit)
        XCTAssertTrue(oversized.hasPrefix("HTTP/1.1 413 ") && oversized.hasSuffix("{\"error\":\"A request can hold at most 6 MB.\"}"), oversized)
        let malformed = await answer("/upload", large, header: "Transfer-Encoding: chunked\r\n")
        XCTAssertTrue(malformed.hasPrefix("HTTP/1.1 400 "), malformed)
        let accepted = await answer("/upload", large)
        XCTAssertTrue(accepted.hasPrefix("HTTP/1.1 200 ") && accepted.hasSuffix("\r\n\r\n\(large)"), accepted)

        let others = try (0..<16).map { _ in try BlockingClient(port: port) }
        for other in others { try other.send(Data("POST".utf8)) }
        try await Task.sleep(for: .milliseconds(100))
        let busy = await answer("/upload", large)
        XCTAssertTrue(busy.hasPrefix("HTTP/1.1 429 "), busy)
    }

    @MainActor
    func testRejectedClientsDoNotKeepTheirConnections() async throws {
        for (transferTime, sent, keepsSending) in [(Duration.seconds(30), 1000, false), (.milliseconds(500), 0, false), (.milliseconds(500), 0, true)] {
            let server = LoopbackHTTPServer(transferTime: transferTime, admit: { head in
                head.target == "/refused" ? LoopbackHTTPResponse(status: 401) : nil
            }, handler: { _ in LoopbackHTTPResponse(status: 200) })
            let port = try await server.start()
            defer { server.stop() }
            // They take the answer, but neither send the rest nor close.
            let clients = try (0..<16).map { _ in try BlockingClient(port: port) }
            let size = keepsSending ? 1 << 50 : 1000
            for client in clients {
                try client.send(Data("POST /refused HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: \(size)\r\n\r\n".utf8) + Data(count: sent))
            }
            let endless = keepsSending ? Task.detached { () -> Bool in
                // Ends once the server closes the connection.
                while true { do { try clients[0].send(Data(count: 65_536)) } catch { return true } }
            } : nil
            let began = ContinuousClock.now
            var status = ""
            while !status.hasPrefix("HTTP/1.1 200 "), ContinuousClock.now - began < .seconds(10) {
                try await Task.sleep(for: .milliseconds(20))
                status = String(decoding: try await RawClient(port: port).exchange(Data("GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8)), as: UTF8.self)
            }
            XCTAssertTrue(status.hasPrefix("HTTP/1.1 200 "), "\(transferTime), \(sent) bytes: \(status)")
            if let endless { let ended = await endless.value; XCTAssertTrue(ended) }
        }
    }

    /// A client that announces its upload sends it only after "100 Continue".
    @MainActor
    func testAnnouncedUploadIsAskedForOnlyOnceItIsAdmitted() async throws {
        let server = LoopbackHTTPServer(maximumBodyBytes: 100, transferTime: .milliseconds(300), admit: { head in
            XCTAssertEqual(head.body.count, 0)
            return head.target == "/refused" ? .error(401, "A credential is required.") : nil
        }, handler: { request in LoopbackHTTPResponse(status: 200, body: request.body) })
        let port = try await server.start()
        defer { server.stop() }
        func exchange(_ target: String, _ length: Int, _ body: String = "") async throws -> String {
            let head = "POST \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nExpect: 100-Continue\r\nContent-Length: \(length)\r\n\r\n"
            return String(decoding: try await RawClient(port: port).exchange(Data((head + body).utf8)), as: UTF8.self)
        }
        let asked = "HTTP/1.1 100 Continue\r\n\r\n"
        // The body never comes, so the time to send it runs out.
        let silent = try await exchange("/upload", 100)
        XCTAssertTrue(silent.hasPrefix(asked + "HTTP/1.1 408 "), silent)
        let refused = try await exchange("/refused", 100)
        XCTAssertTrue(refused.hasPrefix("HTTP/1.1 401 ") && refused.hasSuffix("{\"error\":\"A credential is required.\"}"), refused)
        let oversized = try await exchange("/upload", 101)
        XCTAssertTrue(oversized.hasPrefix("HTTP/1.1 413 ") && oversized.hasSuffix("{\"error\":\"A request can hold at most 100 bytes.\"}"), oversized)
        // A client may also stop waiting to be asked.
        let sent = try await exchange("/upload", 4, "body")
        XCTAssertTrue(sent.hasPrefix("HTTP/1.1 200 ") && sent.hasSuffix("\r\n\r\nbody"), sent)
    }

    @MainActor
    func testClientsThatWereAskedForAnUploadCountTowardTheConnectionLimit() async throws {
        let server = LoopbackHTTPServer(admit: { _ in nil }, handler: { _ in LoopbackHTTPResponse(status: 200) })
        let port = try await server.start()
        defer { server.stop() }
        let head = Data("POST /upload HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nExpect: 100-continue\r\nContent-Length: 1\r\n\r\n".utf8)
        let clients = (0..<16).map { _ in RawClient(port: port) }
        for client in clients { try await client.send(head, awaiting: "HTTP/1.1 100 Continue\r\n\r\n") }
        let refused = String(decoding: try await RawClient(port: port).exchange(Data()), as: UTF8.self)
        XCTAssertTrue(refused.hasPrefix("HTTP/1.1 429 "), refused)
        clients[0].close()
        try await Task.sleep(for: .milliseconds(100))
        let freed = String(decoding: try await RawClient(port: port).exchange(head + Data("x".utf8)), as: UTF8.self)
        XCTAssertTrue(freed.hasPrefix("HTTP/1.1 200 "), freed)
        clients.forEach { $0.close() }
    }

    @MainActor
    func testDisconnectCancelsOnlyItsRunningHandler() async throws {
        let started = expectation(description: "Handler started")
        let cancelled = expectation(description: "Handler cancelled")
        let server = LoopbackHTTPServer { request in
            if request.target == "/slow" {
                started.fulfill()
                do { try await Task.sleep(for: .seconds(60)) }
                catch { cancelled.fulfill() }
            }
            return LoopbackHTTPResponse(status: 200, body: Data("ready".utf8))
        }
        let port = try await server.start()
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let slow = session.dataTask(with: URL(string: "http://127.0.0.1:\(port)/slow")!)
        slow.resume()
        await fulfillment(of: [started], timeout: 5)
        slow.cancel()
        await fulfillment(of: [cancelled], timeout: 5)
        let (data, _) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/ready")!)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ready")
    }

    @MainActor
    func testAResponseInPartsSendsEachPartAsSoonAsItIsMade() async throws {
        let large = Data(repeating: 97, count: 24 * 1024 * 1024)
        var received: CheckedContinuation<Void, Never>?
        var parts = [Data("first\n".utf8), Data("second\n".utf8), large]
        let server = LoopbackHTTPServer { _ in
            var response = LoopbackHTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"])
            response.parts = {
                // The client has the first part before the second is made.
                if parts.count == 2 { await withCheckedContinuation { received = $0 } }
                return parts.isEmpty ? nil : parts.removeFirst()
            }
            return response
        }
        let port = try await server.start()
        defer { server.stop() }
        let raw = RawClient(port: port)
        let head = "HTTP/1.1 200 OK\r\nConnection: close\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\n" +
            "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n"
        try await raw.send(Data("GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8), awaiting: head + "6\r\nfirst\n\r\n")
        received?.resume()
        let rest = try await raw.rest()
        XCTAssertEqual(rest, Data("7\r\nsecond\n\r\n1800000\r\n".utf8) + large + Data("\r\n0\r\n\r\n".utf8))
        parts = [large]
        let (data, response) = try await URLSession(configuration: .ephemeral).data(from: URL(string: "http://127.0.0.1:\(port)/")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, large)
    }

    @MainActor
    func testClientsThatLeaveOrStopReadingEndAResponseInParts() async throws {
        let ended = [expectation(description: "Left"), expectation(description: "Stopped reading")]
        let server = LoopbackHTTPServer(transferTime: .milliseconds(300)) { request in
            var response = LoopbackHTTPResponse(status: 200), sent = false
            let stalled = request.target == "/stalled"
            response.parts = {
                guard sent else { sent = true; return Data(repeating: 97, count: stalled ? 24 * 1024 * 1024 : 1) }
                do { try await Task.sleep(for: .seconds(60)) } catch { ended[stalled ? 1 : 0].fulfill() }
                return nil
            }
            return response
        }
        let port = try await server.start()
        defer { server.stop() }
        let leaving = URLSession(configuration: .ephemeral).dataTask(with: URL(string: "http://127.0.0.1:\(port)/left")!)
        leaving.resume()
        try await Task.sleep(for: .milliseconds(200))
        leaving.cancel()
        let stalled = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        stalled.start(queue: .main)
        stalled.send(content: Data("GET /stalled HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        await fulfillment(of: ended, timeout: 5)
        stalled.cancel()
    }

    @MainActor
    func testInvalidResponseHeadersCannotInjectAnotherResponse() async throws {
        let server = LoopbackHTTPServer { _ in
            LoopbackHTTPResponse(status: 200, headers: ["X-Test": "value\r\nInjected: yes"])
        }
        let port = try await server.start()
        defer { server.stop() }
        let client = RawClient(port: port)
        let response = try await client.exchange(Data("GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 500 "))
        XCTAssertFalse(text.contains("Injected:"))
    }

    /// Waits in each call, as many clients do.
    private final class BlockingClient: Sendable {
        private let descriptor: Int32

        init(port: UInt16) throws {
            descriptor = socket(AF_INET, SOCK_STREAM, 0)
            var on: Int32 = 1, timeout = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            for option in [SO_RCVTIMEO, SO_SNDTIMEO] { setsockopt(descriptor, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size)) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard result == 0 else { throw POSIXError(.init(rawValue: errno)!) }
        }
        deinit { close(descriptor) }

        func send(_ data: Data) throws {
            try data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                    guard count > 0 else { throw POSIXError(.init(rawValue: errno)!) }
                    sent += count
                }
            }
        }

        func rest() throws -> String {
            var received = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = recv(descriptor, &buffer, buffer.count, 0)
                guard count >= 0 else { throw POSIXError(.init(rawValue: errno)!) }
                if count == 0 { return String(decoding: received, as: UTF8.self) }
                received.append(contentsOf: buffer[..<count])
            }
        }
    }

    @MainActor
    private final class RawClient {
        private let connection: NWConnection
        private var completion: CheckedContinuation<Data, Error>?
        private var timeout: Task<Void, Never>?
        private var response = Data()
        /// The response that ends an exchange before the server closes it.
        private var awaited: Data?

        init(port: UInt16) {
            connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        }

        func exchange(_ request: Data) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    self?.finish(.failure(URLError(.timedOut)))
                }
                connection.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            self.connection.send(content: request, completion: .contentProcessed { [weak self] error in
                                if let error { Task { @MainActor in self?.finish(.failure(error)) } }
                            })
                            self.receive()
                        case .failed(let error): self.finish(.failure(error))
                        default: break
                        }
                    }
                }
                connection.start(queue: .main)
            }
        }

        /// Sends `request` and keeps the connection open once `response` arrived.
        func send(_ request: Data, awaiting response: String) async throws {
            awaited = Data(response.utf8)
            _ = try await exchange(request)
        }

        /// What arrives after `send` until the server closes the connection.
        func rest() async throws -> Data {
            awaited = nil; response = Data()
            return try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                receive()
            }
        }

        func close() { connection.cancel() }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let data { self.response.append(data) }
                    if let awaited = self.awaited, self.response == awaited { self.finish(.success(self.response), closing: false); return }
                    if let error { self.finish(.failure(error)) }
                    else if complete { self.finish(.success(self.response)) }
                    else { self.receive() }
                }
            }
        }

        private func finish(_ result: Result<Data, Error>, closing: Bool = true) {
            guard let continuation = completion else { return }
            completion = nil
            timeout?.cancel(); timeout = nil
            if closing { connection.cancel() }
            continuation.resume(with: result)
        }
    }
}
