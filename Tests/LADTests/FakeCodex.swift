import Foundation
import XCTest
@testable import LAD

/// A real JSON-RPC stdio app-server fixture. Legacy shell scenarios are kept
/// behind this adapter so reference/error/stream/cancellation coverage stays
/// independent of the public transport framing used by LAD.
struct FakeCodex {
    let directory: URL
    let executable: URL
    let inputURL: URL
    let argumentsURL: URL
    let captureURL: URL
    let workingDirectoryURL: URL
    let threadRequestURL: URL
    let turnRequestURL: URL
    let rpcRequestsURL: URL
    let steeringURL: URL
    /// In "finish-before-released-ack" mode, the steering acknowledgement
    /// waits for `releaseSteeringAcknowledgement()`.
    let steeringReleaseURL: URL
    /// While this file exists, the next thread/resume exits the app-server
    /// before it answers.
    let failNextResumeURL: URL
    /// While this file exists, the app-server refuses the request it names.
    let refusalURL: URL
    /// What the thread's model sees, as Codex 0.179 keeps it: a thread gives
    /// the developer instructions of its first turn, and ignores those of a
    /// later resume until it compacts its context. Items that a client injects
    /// stay until then.
    let modelContextURL: URL
    /// While this file exists, the next turn compacts the thread first.
    let compactNextTurnURL: URL
    /// The model and reasoning effort of the thread's turns, as Codex 0.179
    /// chooses them: a turn's own ones stay with the thread, and a resume that
    /// names a model starts with the default effort again.
    let turnSettingsURL: URL

    /// `resumable` lets later app-server processes resume the saved thread.
    init(body: String, steeringMode: String = "ack", resumable: Bool = false) throws {
        try self.init(body: body, responseJSON: nil, delay: 0, steeringMode: steeringMode, resumable: resumable, injectsItems: true)
    }

    /// `resumable` lets later app-server processes resume the saved thread.
    /// Older Codex releases have no `thread/inject_items`.
    init(responseJSON: String, delay: Double = 0.25, steeringMode: String = "ack", resumable: Bool = false,
         injectsItems: Bool = true) throws {
        try self.init(body: nil, responseJSON: responseJSON, delay: delay, steeringMode: steeringMode, resumable: resumable,
                      injectsItems: injectsItems)
    }

    private init(body: String?, responseJSON: String?, delay: Double, steeringMode: String, resumable: Bool, injectsItems: Bool) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-FakeCodex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        executable = directory.appendingPathComponent("codex")
        inputURL = directory.appendingPathComponent("request.txt")
        argumentsURL = directory.appendingPathComponent("arguments.txt")
        captureURL = directory.appendingPathComponent("captured")
        workingDirectoryURL = directory.appendingPathComponent("working-directory.txt")
        threadRequestURL = directory.appendingPathComponent("thread-request.json")
        turnRequestURL = directory.appendingPathComponent("turn-request.json")
        rpcRequestsURL = directory.appendingPathComponent("rpc-requests.jsonl")
        steeringURL = directory.appendingPathComponent("steering.jsonl")
        steeringReleaseURL = directory.appendingPathComponent("steering-release")
        failNextResumeURL = directory.appendingPathComponent("fail-next-resume")
        refusalURL = directory.appendingPathComponent("refusal.json")
        modelContextURL = directory.appendingPathComponent("model-context.json")
        compactNextTurnURL = directory.appendingPathComponent("compact-next-turn")
        turnSettingsURL = directory.appendingPathComponent("turn-settings.jsonl")
        var configuration: [String: Any] = [
            "inputPath": inputURL.path, "argumentsPath": argumentsURL.path, "capturePath": captureURL.path,
            "workingPath": workingDirectoryURL.path, "threadPath": threadRequestURL.path,
            "turnPath": turnRequestURL.path, "rpcPath": rpcRequestsURL.path, "steeringPath": steeringURL.path,
            "steeringReleasePath": steeringReleaseURL.path, "failResumePath": failNextResumeURL.path, "refusalPath": refusalURL.path,
            "contextPath": modelContextURL.path, "compactPath": compactNextTurnURL.path,
            "settingsPath": turnSettingsURL.path,
            "delay": delay, "steeringMode": steeringMode, "resumable": resumable, "injectsItems": injectsItems,
            "ignoreTerm": body?.contains("trap '' TERM") == true,
            "inheritOutput": body?.contains(" &") == true
        ]
        if let responseJSON { configuration["responseJSON"] = responseJSON }
        if let body {
            let bodyURL = directory.appendingPathComponent("scenario.sh")
            try ("#!/bin/sh\n" + body + "\n").write(to: bodyURL, atomically: true, encoding: .utf8)
            configuration["bodyPath"] = bodyURL.path
        }
        let encoded = try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys]).base64EncodedString()
        let preamble = "#!/usr/bin/python3\nimport base64,json\nCONFIG=json.loads(base64.b64decode('\(encoded)'))\n"
        try (preamble + Self.adapter).write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    func arguments() throws -> [String] {
        try String(contentsOf: argumentsURL, encoding: .utf8).components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    func turnRequest() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: turnRequestURL)) as? [String: Any])
    }

    func threadRequest() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: threadRequestURL)) as? [String: Any])
    }

    func releaseSteeringAcknowledgement() throws {
        try Data().write(to: steeringReleaseURL)
    }

    func failNextResume() throws {
        try Data().write(to: failNextResumeURL)
    }

    /// From now on the app-server answers this method with an error.
    func refuse(_ method: String, code: Int, message: String) throws {
        try JSONSerialization.data(withJSONObject: ["method": method, "error": ["code": code, "message": message]]).write(to: refusalURL)
    }

    func refuseNothing() throws { try FileManager.default.removeItem(at: refusalURL) }

    func compactNextTurn() throws {
        try Data().write(to: compactNextTurnURL)
    }

    /// Makes the saved thread one that began with these instructions.
    func saveThread(instructions: String) throws {
        try JSONEncoder().encode([["developer", instructions], ["user", "An earlier request"]]).write(to: modelContextURL)
    }

    /// The developer messages the model saw in the latest turn, oldest first.
    func modelInstructions() throws -> [String] {
        try JSONDecoder().decode([[String]].self, from: Data(contentsOf: modelContextURL)).filter { $0[0] == "developer" }.map { $0[1] }
    }

    /// The model and reasoning effort each turn ran with, oldest first.
    func turnSettings() throws -> [[String]] {
        try String(contentsOf: turnSettingsURL, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }

    /// The conversation file the latest request references, as its task read it.
    func stagedConversation(request: String) throws -> [CodexConversationRecord] {
        let start = try XCTUnwrap(request.range(of: "CONVERSATION FILE:\n")).upperBound
        let line = try XCTUnwrap(request[start...].split(separator: "\n").first)
        let path = try JSONDecoder().decode(String.self, from: Data(line.utf8))
        XCTAssertTrue(path.hasSuffix("/context/conversation.jsonl"))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try String(decoding: capturedData(at: path), as: UTF8.self).split(separator: "\n")
            .map { try decoder.decode(CodexConversationRecord.self, from: Data($0.utf8)) }
    }

    func rpcRequests() throws -> [[String: Any]] {
        try String(contentsOf: rpcRequestsURL, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    func capturedData(at stagedPath: String) throws -> Data {
        let workingPath = try String(contentsOf: workingDirectoryURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let components = URL(fileURLWithPath: stagedPath).pathComponents
        let contextIndex = try XCTUnwrap(components.firstIndex(where: { $0 == "context" || $0 == "sources" }), "Expected a staged context or source path: \(stagedPath)")
        let stagedJob = URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<contextIndex])))
        let workingJob = URL(fileURLWithPath: workingPath)
        let canonicalStagedJob = stagedJob.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(stagedJob.lastPathComponent)
        let canonicalWorkingJob = workingJob.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(workingJob.lastPathComponent)
        XCTAssertEqual(canonicalStagedJob.path, canonicalWorkingJob.path, "The reference must point to the actual Codex task workspace")
        let captured = components[contextIndex...].reduce(captureURL) { $0.appendingPathComponent($1) }
        return try Data(contentsOf: captured)
    }

    /// The task workspace lives as long as the design's agent conversation.
    @MainActor
    func assertJobWasCleanedUp(ending service: CodexService? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        service?.endConversation()
        let path = try String(contentsOf: workingDirectoryURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(path.contains("LAD-Codex-"), file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "Private task files must be removed when the design's agent conversation ends", file: file, line: line)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let adapter = #"""
import fcntl, os, pathlib, shutil, signal, stat, subprocess, sys, threading, time, uuid

pathlib.Path(CONFIG['argumentsPath']).write_text('\n'.join(sys.argv[1:])+'\n')
write_lock=threading.Lock()
finish_lock=threading.Lock()
finish_event=threading.Event()
finished=False
final_seen=False
error_text=''
child=None
thread_id='thread'
turn_id='turn'
split_emoji=True
thread_instructions=''
settings=['configured model','default']

if CONFIG['ignoreTerm']:
    signal.signal(signal.SIGTERM,signal.SIG_IGN)

def write_bytes(data):
    global split_emoji
    with write_lock:
        marker=data.find(b'\xf0') if split_emoji else -1
        if marker>=0:
            split_emoji=False
            sys.stdout.buffer.write(data[:marker+1]);sys.stdout.buffer.flush()
            time.sleep(0.02)
            sys.stdout.buffer.write(data[marker+1:]);sys.stdout.buffer.flush()
        else:
            sys.stdout.buffer.write(data);sys.stdout.buffer.flush()

def frame(value):
    write_bytes(json.dumps(value,ensure_ascii=False,separators=(',',':')).encode()+b'\n')

def reply(identity,value):
    frame({'id':identity,'result':value})

def notify(method,params):
    frame({'method':method,'params':params})

def item(value,completed=True):
    notify('item/completed' if completed else 'item/started',{'threadId':thread_id,'turnId':turn_id,'item':value})

def completion(status='completed',error=None):
    value={'id':turn_id,'status':status,'items':[],'error':error}
    notify('turn/completed',{'threadId':thread_id,'turn':value})

def public_line(raw):
    global final_seen,error_text
    try:value=json.loads(raw)
    except (ValueError,UnicodeError):
        write_bytes(raw if raw.endswith(b'\n') else raw+b'\n')
        return
    if not isinstance(value,dict):return
    if 'method' in value:
        frame(value);return
    kind=value.get('type')
    if kind in ('item.started','item.updated','item.completed'):
        source=dict(value.get('item',{}))
        source['type']={'agent_message':'agentMessage','command_execution':'commandExecution','file_change':'fileChange','mcp_tool_call':'mcpToolCall','web_search':'webSearch'}.get(source.get('type'),source.get('type'))
        for old,new in [('aggregated_output','aggregatedOutput'),('exit_code','exitCode'),('duration_ms','durationMs')]:
            if old in source:source[new]=source.pop(old)
        if source.get('type')=='agentMessage':
            if source.get('phase') is None and source.get('channel') is not None:source['phase']=source['channel']
            text=source.get('text','').strip()
            if kind=='item.completed' and (source.get('phase')=='final_answer' or (source.get('phase') is None and text.startswith('{'))):
                final_seen=True
                source['text']=deliver(source.get('text',''))
        item(source,kind=='item.completed')
    elif kind in ('turn.failed','error'):
        error_text=value.get('error',{}).get('message') or value.get('message') or 'The task failed.'
        notify('error',{'threadId':thread_id,'turnId':turn_id,'error':{'message':error_text}})

def call_tool(root,name,arguments):
    identity=str(uuid.uuid4())
    pending=root/'.lad-tools'/'requests'/(identity+'.pending')
    pending.write_text(json.dumps({'id':identity,'name':name,'arguments':arguments}))
    waiting=open(pending); fcntl.flock(waiting,fcntl.LOCK_EX)
    pending.rename(pending.with_suffix('.json'))
    response=root/'.lad-tools'/'responses'/(identity+'.json')
    deadline=time.monotonic()+120
    while not response.exists():
        if time.monotonic()>deadline:return None
        time.sleep(0.01)
    envelope=json.loads(response.read_text())
    if envelope.get('isError'):return None
    return json.loads(next(block['text'] for block in envelope['content'] if block['type']=='text'))

# Tests name a ready design by its program. Like a real agent, the fake builds
# that program with lad_build and delivers the build; a program that does not
# build is delivered as an artifact LAD never made.
def deliver(text):
    try:value=json.loads(text)
    except (TypeError,ValueError):return text
    if not isinstance(value,dict) or value.get('status')!='ready':return text
    model=value.get('model')
    root=pathlib.Path.cwd()
    if not isinstance(model,dict) or 'script' not in model or not (root/'.lad-tools'/'requests').is_dir():return text
    program=root/('fixture-program-%s.py'%uuid.uuid4().hex)
    program.write_text(model['script'])
    arguments={'programPath':str(program)}
    if isinstance(value.get('assetIDs'),list):arguments['assetIDs']=value['assetIDs']
    built=call_tool(root,'lad_build',arguments)
    delivery={'artifactID':(built or {}).get('artifactID','unbuilt'),'title':model.get('title',''),
              'summary':model.get('summary',''),'reorganizePartIDs':model.get('reorganizePartIDs') or []}
    return json.dumps({'status':'ready','message':value.get('message',''),'model':delivery})

def safe_final():
    output=pathlib.Path.cwd()/'model.json'
    try:
        info=output.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_nlink!=1 or not 0<info.st_size<=4_000_000:return None
        return output.read_text()
    except (OSError,UnicodeError):return None

def finish(status='completed',message=None):
    global finished,final_seen
    with finish_lock:
        if finished:return
        finished=True
        if status!='completed':
            completion(status,{'message':message or error_text or 'The task failed.'});return
        if not final_seen:
            text=CONFIG.get('responseJSON')
            if text is None:text=safe_final()
            if text is None:
                completion('failed',{'message':'Codex completed without a bounded structured CAD response.'});return
            item({'id':'final','type':'agentMessage','phase':'final_answer','text':deliver(text)})
            final_seen=True
        completion()

def run_scenario():
    global child,error_text
    if 'responseJSON' in CONFIG:
        item({'id':'plan','type':'agentMessage','phase':'commentary','text':'The design request is running.'})
        finish_event.wait(CONFIG['delay'])
        finish();return
    env=dict(os.environ);env['output']=str(pathlib.Path.cwd()/'model.json')
    child=subprocess.Popen(['/bin/sh',CONFIG['bodyPath']],stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=env,start_new_session=True)
    # The scenario ends with this process, whatever ends this one: then the
    # pipe closes.
    leash=subprocess.Popen(['/bin/sh','-c','read -r _; kill -KILL -- "-$0"',str(child.pid)],stdin=subprocess.PIPE,
                           stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
    if CONFIG['inheritOutput']:
        subprocess.Popen(['/bin/sleep','10'],stdout=sys.stdout,stderr=sys.stderr)
    errors=[]
    def drain_errors():
        for chunk in iter(lambda:child.stderr.read(16384),b''):
            errors.append(chunk)
            sys.stderr.buffer.write(chunk);sys.stderr.buffer.flush()
    reader=threading.Thread(target=drain_errors,daemon=True);reader.start()
    for raw in iter(child.stdout.readline,b''):
        public_line(raw)
        if CONFIG['ignoreTerm']:
            # The app-server itself owns the unresponsive-process simulation;
            # do not leave an unrelated 30-second sleep behind after SIGKILL.
            try:os.killpg(child.pid,signal.SIGKILL)
            except ProcessLookupError:pass
            child.wait();leash.kill()
            return
    code=child.wait();leash.kill();reader.join(timeout=0.3)
    if code:
        diagnostic=b''.join(errors).decode(errors='replace').strip()
        finish('failed',error_text or diagnostic or f'Codex exited with status {code}.')
    else:finish()

def record(path,value,append=False):
    with open(path,'a' if append else 'w') as file:file.write(json.dumps(value,ensure_ascii=False)+'\n')

def model_context():
    path=pathlib.Path(CONFIG['contextPath'])
    return json.loads(path.read_text()) if path.exists() else []

def use_settings(params):
    path=pathlib.Path(CONFIG['settingsPath'])
    if path.exists():settings[:]=json.loads(path.read_text().splitlines()[-1])
    if params.get('model'):settings[:]=[params['model'],'default']

def save_context(items):pathlib.Path(CONFIG['contextPath']).write_text(json.dumps(items))

def take_turn(prompt):
    items=model_context()
    compact=pathlib.Path(CONFIG['compactPath'])
    if compact.exists():
        compact.unlink()
        items=[entry for entry in items if entry[0]=='user']
    if not any(entry[0]=='developer' for entry in items):items.append(['developer',thread_instructions])
    save_context(items+[['user',prompt]])

def capture_context():
    destination=pathlib.Path(CONFIG['capturePath']);destination.mkdir(exist_ok=True)
    for name in ('context','sources'):
        source=pathlib.Path.cwd()/name
        if source.is_dir():shutil.copytree(source,destination/name,dirs_exist_ok=True)

try:
    for raw in sys.stdin.buffer:
        request=json.loads(raw)
        record(CONFIG['rpcPath'],request,True)
        if 'id' not in request:continue
        identity=request['id'];method=request.get('method');params=request.get('params',{})
        refusal=pathlib.Path(CONFIG['refusalPath'])
        refusal=json.loads(refusal.read_text()) if refusal.exists() else {}
        if method==refusal.get('method'):frame({'id':identity,'error':refusal['error']})
        elif method=='initialize':reply(identity,{})
        elif method=='config/read':reply(identity,{'config':{}})
        elif method=='thread/start':
            record(CONFIG['threadPath'],params)
            thread_instructions=params.get('developerInstructions','')
            save_context([])
            settings[:]=[params.get('model') or 'configured model','default']
            reply(identity,{'thread':{'id':thread_id}})
        elif method=='thread/resume':
            record(CONFIG['threadPath'],params)
            failure=pathlib.Path(CONFIG['failResumePath'])
            if failure.exists():
                failure.unlink()
                sys.stderr.write('The app-server stopped before resuming.\n');sys.stderr.flush()
                os._exit(1)
            thread_instructions=params.get('developerInstructions','')
            use_settings(params)
            if CONFIG['resumable'] and params.get('threadId')==thread_id:reply(identity,{'thread':{'id':thread_id}})
            else:frame({'id':identity,'error':{'code':-32600,'message':'no rollout found for thread id %s'%params.get('threadId')}})
        elif method=='thread/inject_items' and CONFIG['injectsItems']:
            save_context(model_context()+[[entry['role'],entry['content'][0]['text']] for entry in params['items']])
            reply(identity,{})
        elif method=='turn/start':
            record(CONFIG['turnPath'],params)
            settings[:]=[params.get('model') or settings[0],params.get('effort') or settings[1]]
            record(CONFIG['settingsPath'],settings,True)
            prompt='\n'.join(entry.get('text','') for entry in params.get('input',[]) if entry.get('type')=='text')
            pathlib.Path(CONFIG['inputPath']).write_text(prompt)
            take_turn(prompt)
            pathlib.Path(CONFIG['workingPath']).write_text(os.getcwd()+'\n')
            capture_context()
            reply(identity,{'turn':{'id':turn_id,'status':'inProgress','items':[],'error':None}})
            threading.Thread(target=run_scenario,daemon=True).start()
        elif method=='turn/steer':
            record(CONFIG['steeringPath'],params,True)
            capture_context()
            mode=CONFIG['steeringMode']
            if mode=='reject':frame({'id':identity,'error':{'code':-32602,'message':'Steering rejected by fixture.'}})
            else:
                if mode in ('finish-before-ack','finish-before-released-ack'):
                    finish_event.set();finish()
                if mode=='finish-before-ack':time.sleep(0.1)
                elif mode=='finish-before-released-ack':
                    release=pathlib.Path(CONFIG['steeringReleasePath'])
                    deadline=time.monotonic()+120
                    while not release.exists() and time.monotonic()<deadline:time.sleep(0.01)
                reply(identity,{'turnId':'another' if mode=='acknowledge-another-turn' else turn_id})
        elif method=='turn/interrupt':
            if not CONFIG['ignoreTerm']:
                reply(identity,{});finish('interrupted')
        else:frame({'id':identity,'error':{'code':-32601,'message':'Unknown mock method.'}})
    if CONFIG['ignoreTerm']:
        while True:time.sleep(1)
finally:
    if child is not None and child.poll() is None and not CONFIG['ignoreTerm']:
        try:os.killpg(child.pid,signal.SIGTERM)
        except ProcessLookupError:pass
"""#
}
