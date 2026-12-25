import Foundation
import XCTest

/// A Claude Code that runs a Python scenario for each request it is started
/// with. Its web tools and its sandbox ask and answer as release 2.1.357 does
/// with LAD's options.
struct FakeClaude {
    let directory: URL
    let executable: URL

    /// The scenario sees `LAUNCH`, counted from 1, and `REQUEST`, the text it was given.
    /// `startup` runs before Claude Code reads that.
    init(startup: String = "", scenario: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-FakeClaude-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        executable = directory.appendingPathComponent("claude")
        let body = scenario.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n")
        try Data((Self.program + "\n" + startup + "\ndef scenario():\n" + body + "\n" + Self.main).utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    /// What each launch was asked, oldest first.
    func requests() throws -> [String] { try log("requests") }
    /// What the scenario noted with `note`, over all launches.
    func notes() throws -> [String] { try log("notes") }

    private func log(_ name: String) throws -> [String] {
        let url = directory.appendingPathComponent(name + ".jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) as? String)
        }
    }

    private static let program = #"""
    #!/usr/bin/python3
    import fcntl, json, os, pathlib, queue, sys, threading, time, urllib.parse, uuid
    ROOT = pathlib.Path(__file__).parent
    if sys.argv[1:] == ['--version']:
        print('2.1.357 (Claude Code)'); sys.exit(0)

    def option(name): return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else None
    def write(name, value):
        with open(ROOT / (name + '.jsonl'), 'a') as file: file.write(json.dumps(value) + '\n')
    def note(value): write('notes', value)
    lock = threading.Lock()
    def send(frame):
        with lock: print(json.dumps(frame), flush=True)

    answers, added = {}, queue.Queue()
    def listen():
        for line in sys.stdin:
            frame = json.loads(line)
            if frame['type'] == 'control_response':
                response = frame['response']
                answers[response['request_id']].put(response.get('response') or {'behavior': 'error', 'message': response.get('error')})
            elif frame['type'] == 'control_request':
                note('interrupted')
                send({'type': 'control_response', 'response': {'subtype': 'success', 'request_id': frame['request_id']}})
            elif frame['type'] == 'user':
                send({'type': 'command_lifecycle', 'command_uuid': frame['uuid'], 'state': 'queued'})
                added.put(frame)
        os._exit(0)

    def take_added():
        """Takes in what the user added to the running task."""
        frame = added.get()
        for state in ('started', 'completed'): send({'type': 'command_lifecycle', 'command_uuid': frame['uuid'], 'state': state})
        return frame['message']['content'][0]['text']

    def ask(tool, values, use):
        """Asks LAD, which must have offered to answer."""
        assert option('--permission-prompt-tool') == 'stdio'
        identity = str(uuid.uuid4()); answers[identity] = queue.Queue()
        send({'type': 'control_request', 'request_id': identity, 'request': {'subtype': 'can_use_tool', 'tool_name': tool,
              'display_name': tool, 'input': values, 'tool_use_id': use}})
        return answers[identity].get()

    def use(name, values, parent=None):
        identity = 'toolu_' + uuid.uuid4().hex[:20]
        send({'type': 'assistant', 'uuid': str(uuid.uuid4()), 'parent_tool_use_id': parent,
              'message': {'content': [{'type': 'tool_use', 'id': identity, 'name': name, 'input': values}]}})
        return identity
    def used(identity, text, result=None, error=False, parent=None):
        frame = {'type': 'user', 'parent_tool_use_id': parent, 'message': {'content': [
                 {'type': 'tool_result', 'tool_use_id': identity, 'content': text, 'is_error': error}]}}
        # Only the main agent's results also come as data.
        if parent is None: frame['tool_use_result'] = 'Error: ' + text if error else result
        send(frame)

    def search(query, links, summary='', parent=None):
        identity = use('WebSearch', {'query': query}, parent)
        found = [{'title': 'Result', 'url': link} for link in links]
        text = f'Web search results for query: "{query}"\n\nLinks: {json.dumps(found, ensure_ascii=False, separators=(",", ":"))}\n\n{summary}'
        used(identity, text, {'query': query, 'results': [{'tool_use_id': 'srvtoolu', 'content': found}, summary],
                              'durationSeconds': 1, 'searchCount': 1}, parent=parent)

    # address: (status, location or text)
    PAGES = {}
    def fetch(url, parent=None):
        """Reads a page if LAD allows it. Returns the address read, or LAD's refusal."""
        identity = use('WebFetch', {'url': url, 'prompt': 'Summarize'}, parent)
        answer = ask('WebFetch', {'url': url, 'prompt': 'Summarize'}, identity)
        if answer['behavior'] != 'allow':
            used(identity, answer['message'], error=True, parent=parent); return answer['message']
        read = answer['updatedInput']['url']
        code, content = PAGES.get(read, (200, 'A page'))
        if 300 <= code < 400:
            content = ('REDIRECT DETECTED: The URL redirects to a location that was not fetched automatically.\n\n'
                       f'    Original URL: {read}\n    Redirect URL (from the server\'s Location header — server-supplied, not verified): {content}\n'
                       f'    Status: {code} Found\n\n    To complete your request, I need to fetch content from the redirected URL.')
        used(identity, content, {'bytes': 1, 'code': code, 'codeText': '', 'result': content, 'durationMs': 1, 'url': url}, parent=parent)
        return read

    allowed_hosts = set()
    def connect(host):
        """A command's connection: the sandbox asks once about each host, and keeps the ones it was allowed."""
        if host in allowed_hosts: return True
        if ask('SandboxNetworkAccess', {'host': host}, str(uuid.uuid4()))['behavior'] != 'allow': return False
        allowed_hosts.add(host); return True

    def call_tool(name, arguments):
        """Calls one of LAD's tools the way LAD's MCP server does."""
        identity = str(uuid.uuid4())
        pending = pathlib.Path('.lad-tools/requests') / (identity + '.pending')
        pending.write_text(json.dumps({'id': identity, 'name': name, 'arguments': arguments}))
        waiting = open(pending); fcntl.flock(waiting, fcntl.LOCK_EX)
        pending.rename(pending.with_suffix('.json'))
        response = pathlib.Path('.lad-tools/responses') / (identity + '.json')
        while not response.exists(): time.sleep(0.01)
        envelope = json.loads(response.read_text())
        return json.loads(next(block['text'] for block in envelope['content'] if block['type'] == 'text')) if not envelope.get('isError') else envelope
    def request_permission(operation):
        return call_tool('lad_request_permission', {'operation': operation, 'reason': 'The task needs it.'})

    def finish(message='Done.'):
        output = {'status': 'message', 'message': message, 'model': None}
        send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': json.dumps(output), 'structured_output': output, 'num_turns': 2})
    """#

    private static let main = #"""
    FIRST = json.loads(sys.stdin.readline())
    REQUEST = FIRST['message']['content'][0]['text']
    write('requests', REQUEST)
    LAUNCH = len((ROOT / 'requests.jsonl').read_text().splitlines())
    threading.Thread(target=listen, daemon=True).start()
    send({'type': 'command_lifecycle', 'command_uuid': FIRST['uuid'], 'state': 'queued'})
    send({'type': 'system', 'subtype': 'init', 'session_id': option('--resume') or 'session', 'model': 'claude-test',
          'mcp_servers': [{'name': 'lad', 'status': 'connected'}]})
    send({'type': 'command_lifecycle', 'command_uuid': FIRST['uuid'], 'state': 'started'})
    scenario()
    while True: time.sleep(60)
    """#
}
