import Foundation
import XCTest
@testable import LAD

/// Writing a number that is not finite as JSON raises an exception that ends
/// LAD, so each of these must be told before.
final class CheckedJSONTests: XCTestCase {
    func testANumberFoundationCannotHoldIsNamedWithItsPlace() {
        for (json, message) in [
            (#"{"a":-1e999}"#, "The number at a in the edit is out of range."),
            (#"{"tool":{"sizes":[1,[2,-1e309]]}}"#, "The number at tool.sizes[1][1] in the edit is out of range."),
            (#"[{"b":[]},{"b":[{"c":-1.8e308}]}]"#, "The number at [1].b[0].c in the edit is out of range."),
            (#"{"a":[1,1e999]}"#, "The edit cannot be read: A number is out of range or has too many digits around line 1, column 8.")
        ] {
            XCTAssertThrowsError(try read(json), json) { XCTAssertEqual($0.localizedDescription, message) }
        }
        let key = String(repeating: "k", count: 100_000)
        XCTAssertThrowsError(try read(#"{"\#(key)":-1e999}"#)) { XCTAssertLessThan($0.localizedDescription.count, 400) }
    }

    func testOtherMistakesAreNamedWithTheirLine() {
        for json in ["{\"a\":1,\n\"b\" 2}", "{\n\"a\":NaN}", "{\n\"a\":-Infinity}", "[\n" + String(repeating: "[", count: 100_000)] {
            XCTAssertThrowsError(try read(json)) {
                XCTAssertTrue($0.localizedDescription.hasPrefix("The edit cannot be read: "), $0.localizedDescription)
                XCTAssertTrue($0.localizedDescription.contains("line 2"), $0.localizedDescription)
            }
        }
    }

    func testEverythingElseIsReadAndCanBeWrittenAgain() throws {
        for json in ["{}", "[]", #"{"a":[1e308,-1e308,-1.7e308,1e-999,-0.0,12345678901234567890123,true,null,"\u0000"]}"#,
                     String(repeating: "[", count: 512) + String(repeating: "]", count: 512)] {
            let value = try read(json)
            XCTAssertEqual(try read(String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self)) as? NSObject, value as? NSObject)
        }
    }

    func testAToolResultWithANumberThatIsNotFiniteIsAnError() throws {
        for number in [-Double.infinity, .infinity, .nan] {
            XCTAssertThrowsError(try CADAgentToolResult(metadata: ["items": [["distance": number]]])) {
                XCTAssertEqual($0.localizedDescription, "The number at items[0].distance in the result is out of range.")
            }
        }
        XCTAssertEqual(try CADAgentToolResult(metadata: ["items": [["distance": 1.5]]]).text, #"{"items":[{"distance":1.5}]}"#)
    }

    private func read(_ json: String) throws -> Any { try CheckedJSON.read(Data(json.utf8), named: "edit") }
}
