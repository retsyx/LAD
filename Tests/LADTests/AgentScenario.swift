/// Python for fake agents that use LAD's tools the way a real agent does,
/// through the task workspace they run in.
enum AgentScenario {
    /// A design built with `fails` passes lad_build but not LAD's final checks:
    /// its 3D printing version has an extra part.
    static let tools = """
    import fcntl, json, os, pathlib, time, uuid
    RED={'red':0.9,'green':0.1,'blue':0.1}
    GREEN={'red':0.1,'green':0.9,'blue':0.1}
    def call(name, arguments):
        identity=str(uuid.uuid4())
        control=pathlib.Path('.lad-tools')
        pending=control/'requests'/(identity+'.tmp')
        pending.write_text(json.dumps({'id':identity,'name':name,'arguments':arguments}))
        waiting=open(pending); fcntl.flock(waiting,fcntl.LOCK_EX)
        pending.replace(pending.with_suffix('.json'))
        response=control/'responses'/(identity+'.json')
        deadline=time.monotonic()+120
        while not response.exists() and time.monotonic()<deadline: time.sleep(0.01)
        value=json.loads(response.read_text())
        assert not value.get('isError'), value
        return json.loads(next(block['text'] for block in value['content'] if block['type']=='text'))
    def color(part, value): return {'partID':part,'color':value}
    def material(part, name): return {'partID':part,'material':name}
    def build(parts, fails=False):
        lines=['result=cq.Assembly()']
        for index, part in enumerate(parts):
            lines.append(f"result.add(cq.Workplane('XY').box(4,4,4).translate(({index*10},0,0)), name='{part}', metadata={{'lad_id':'{part}'}})")
        if fails: lines+=['if lad.print:', "    result.add(cq.Workplane('XY').box(1,1,1).translate((0,20,0)), name='extra', metadata={'lad_id':'extra'})"]
        path='design-'+uuid.uuid4().hex+'.py'
        pathlib.Path(path).write_text('\\n'.join(lines)+'\\n')
        return call('lad_build', {'programPath':path})['artifactID']

    """
}
