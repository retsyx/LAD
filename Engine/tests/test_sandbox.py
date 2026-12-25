"""Opt-in macOS sandbox integration: run outside another sandbox.

LAD_RUN_SANDBOX_TESTS=1 .build/cad-runtime/arm64/expanded/python/bin/python3 -m unittest discover -s Engine/tests -v
"""
import fcntl
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(platform.system() == "Darwin" and os.environ.get("LAD_RUN_SANDBOX_TESTS") == "1",
                     "Requires macOS and LAD_RUN_SANDBOX_TESTS=1 outside an enclosing sandbox")
class SandboxTests(unittest.TestCase):
    def build(self, source, private_contents="private test data"):
        with tempfile.TemporaryDirectory(prefix="LAD-sandbox-test-") as directory:
            folder = Path(directory).resolve()
            output = folder / "output"
            output.mkdir()
            private = folder / "private.txt"
            private.write_text(private_contents)
            source = source.replace("PRIVATE_FIXTURE", repr(str(private))).replace("OUTSIDE_DESTINATION", repr(str(folder / "forbidden.txt")))
            request = output / "request.json"
            request.write_text(json.dumps({"title": "Sandbox test", "summary": "Native sandbox integration", "units": "mm",
                                           "script": source}))
            runtime = Path(sys.executable).absolute()
            resolved = runtime.resolve()
            framework = resolved.parent.parent / "Resources/Python.app/Contents/MacOS/Python"
            interpreter = framework if framework.is_file() else resolved
            parameters = {"RUNTIME": str(runtime.parent.parent.resolve()), "PYTHON_BASE": str(resolved.parent.parent),
                          "WORKER": str(ROOT / "Engine"), "OUTPUT": str(output),
                          "PYTHON": str(interpreter), "ENTRY_PYTHON": str(runtime)}
            command = ["/usr/bin/sandbox-exec"]
            for key, value in parameters.items():
                command += ["-D", f"{key}={value}"]
            command += ["-f", str(ROOT / "Engine/script.sb"), str(interpreter), str(ROOT / "Engine/worker.py"),
                        "--request", str(request), "--output", str(output), "--threads", "2"]
            environment = {"PATH": "/usr/bin:/bin", "HOME": str(Path.home()), "LANG": "en_US.UTF-8", "LC_ALL": "C",
                           "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1", "LAD_MODEL_OUTPUT": str(output),
                           "MPLCONFIGDIR": str(output / ".matplotlib"), "XDG_CACHE_HOME": str(output / ".cache"), "TMPDIR": str(output)}
            if interpreter != resolved:
                environment["__PYVENV_LAUNCHER__"] = str(runtime)
            process = subprocess.run(command, cwd=output, env=environment, capture_output=True, text=True, timeout=180)
            self.assertEqual(process.returncode, 0, process.stderr)
            self.assertEqual(private.read_text(), private_contents)
            self.assertFalse((folder / "forbidden.txt").exists())
            return json.loads((output / "result.json").read_text())

    def test_native_text_font_initialization_and_step(self):
        preview = self.build("result = cq.Workplane('XY').text('LAD', 10, 1, combine=False)")
        self.assertGreater(preview["volume"], 1)
        self.assertGreaterEqual(preview["solids"], 3)

    def test_private_reads_writes_network_and_subprocesses_are_denied(self):
        source = """
from pathlib import Path
import socket
import subprocess
import errno
import os
assert 'OPENAI_API_KEY' not in os.environ and 'CODEX_API_KEY' not in os.environ
for action in [lambda: Path(PRIVATE_FIXTURE).read_text(),
               lambda: Path(OUTSIDE_DESTINATION).write_text('forbidden')]:
    try:
        action()
    except PermissionError:
        pass
    else:
        raise AssertionError('Sandbox allowed access outside the model folder')
try:
    with socket.socket() as connection:
        connection.connect(('127.0.0.1',9))
except OSError as error:
    assert error.errno in (errno.EPERM, errno.EACCES), error
else:
    raise AssertionError('Sandbox allowed networking')
try:
    subprocess.run(['/bin/echo','forbidden'], check=True)
except PermissionError:
    pass
else:
    raise AssertionError('Sandbox allowed subprocess execution')
result = cq.Workplane('XY').box(4,5,6)
"""
        preview = self.build(source)
        self.assertAlmostEqual(preview["volume"], 120)

    def test_metadata_outside_readable_paths_and_links_are_denied(self):
        source = """
from pathlib import Path
import os
output = Path(os.environ['LAD_MODEL_OUTPUT'])
os.stat(output.parent)
for action in [lambda: os.stat(PRIVATE_FIXTURE),
               lambda: os.symlink(PRIVATE_FIXTURE, output / 'link')]:
    try:
        action()
    except PermissionError:
        pass
    else:
        raise AssertionError('Sandbox exposed a path outside the model folder')
result = cq.Workplane('XY').box(1,2,3)
"""
        preview = self.build(source)
        self.assertAlmostEqual(preview["volume"], 6)

    def test_links_of_readable_folders_cannot_be_brought_in(self):
        # Of the readable folders on the build folder's volume, the runtime's
        # programs always include links.
        programs = Path(sys.executable).resolve().parent
        link = next(path for path in programs.iterdir() if path.is_symlink())
        self.assertEqual(programs.stat().st_dev, os.stat(tempfile.gettempdir()).st_dev)
        source = """
import ctypes, os
libc = ctypes.CDLL(None, use_errno=True)
output = os.environ['LAD_MODEL_OUTPUT']
os.chdir(output)
programs, link = PROGRAMS
assert os.listdir(programs) and os.readlink(link)
CLONE_NOFOLLOW, COPYFILE_CLONE = 1, 1 << 24
def checked(result):
    if result:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
def clone():
    checked(libc.clonefile(os.fsencode(programs), b'clone', 0))
def clone_open_folder():
    folder, here = os.open(programs, os.O_RDONLY), os.open('.', os.O_RDONLY)
    checked(libc.fclonefileat(folder, here, b'open clone', 0))
def clone_link():
    checked(libc.clonefile(os.fsencode(link), b'cloned link', CLONE_NOFOLLOW))
def hard_link():
    os.link(link, 'hard link', follow_symlinks=False)
allowed = []
for action in clone, clone_open_folder, clone_link, hard_link:
    try:
        action()
    except PermissionError:
        pass
    else:
        allowed.append(action.__name__)
links = [name for folder, folders, files in os.walk(output) for name in folders + files
         if os.path.islink(os.path.join(folder, name))]
assert not allowed and not links, f'The sandbox let a program {allowed} and bring in {links}'
# A copy that would rather be a clone is still made.
checked(libc.copyfile(b'request.json', b'copy', None, COPYFILE_CLONE))
assert open('copy').read() == open('request.json').read()
result = cq.Workplane('XY').box(1,2,3)
"""
        preview = self.build(source.replace("PROGRAMS", repr((str(programs), str(link)))))
        self.assertAlmostEqual(preview["volume"], 6)

    def test_folders_only_the_data_volume_shows_are_denied(self):
        # Every Mac has some at that volume's root. Making one, or a link to it
        # as synthetic.conf does, takes an administrator.
        volume, found = Path("/System/Volumes/Data"), []
        for path in volume.iterdir():
            try:
                descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
            except OSError:
                continue
            place = fcntl.fcntl(descriptor, fcntl.F_GETPATH, bytes(1024)).rstrip(b"\0")
            os.close(descriptor)
            # macOS names folders it also shows under / by their place there.
            if place == os.fsencode(path):
                found.append(str(path))
        self.assertTrue(found)
        source = """
import os
def read(path):
    os.close(os.open(path, os.O_RDONLY | os.O_NONBLOCK))
os.listdir('/System/Volumes/Preboot/Cryptexes/OS')
found, allowed = FOUND, []
others = ['/System/Volumes', '/System/Volumes/Data', '/System/Volumes/Preboot', '/System/Volumes/VM']
for action, paths in (read, others + found), (os.stat, found):
    for path in paths:
        try:
            action(path)
        except PermissionError:
            pass
        else:
            allowed.append((action.__name__, path))
assert not allowed, f'The sandbox let a program read {allowed}'
result = cq.Workplane('XY').box(1,2,3)
"""
        self.assertAlmostEqual(self.build(source.replace("FOUND", repr(found)))["volume"], 6)

    def test_file_numbers_do_not_lead_to_paths(self):
        source = """
import ctypes, os, struct
libc = ctypes.CDLL(None, use_errno=True)
output = os.environ['LAD_MODEL_OUTPUT']
volume = ctypes.create_string_buffer(4096)
assert libc.statfs(os.fsencode(output), volume) == 0
volume = volume.raw[48:56]  # f_fsid
def path(call, number):
    found = ctypes.create_string_buffer(4096)
    call(found, ctypes.c_size_t(4096), volume, ctypes.c_uint64(number), ctypes.c_uint32(0))
    return found.value
calls = {name: getattr(libc, name) for name in ('fsgetpath', 'fsgetpath_ext') if hasattr(libc, name)}
assert 'fsgetpath' in calls
found = [(name, path(call, number)) for name, call in calls.items() for number in (PRIVATE_NUMBER, os.stat(output).st_ino)]
assert not any(path for name, path in found), f'The sandbox names files by their numbers: {found}'
result = cq.Workplane('XY').box(1,2,3)
"""
        with tempfile.NamedTemporaryFile(prefix="LAD-sandbox-test-") as private:
            preview = self.build(source.replace("PRIVATE_NUMBER", str(os.stat(private.name).st_ino)))
        self.assertAlmostEqual(preview["volume"], 6)

    def test_a_program_cannot_take_back_that_it_started(self):
        # LAD then no longer blames its own installation for a failure.
        source = """
import ctypes, os
libc = ctypes.CDLL(None, use_errno=True)
os.chdir(os.environ['LAD_MODEL_OUTPUT'])
open('other', 'w').close()
def swap(first, second):
    RENAME_SWAP = 2
    if libc.renamex_np(first.encode(), second.encode(), RENAME_SWAP):
        raise OSError(ctypes.get_errno(), 'renamex_np')
def through_a_link():
    os.link('.program', 'link')
    os.unlink('.program')
def in_other_letters():
    # Volumes that ignore case take the new name for the same file.
    os.rename('.program', '.PROGRAM')
    os.unlink('.PROGRAM')
    raise AssertionError('The sandbox let a program remove the file after renaming it')
for action in [lambda: os.unlink('.program'), lambda: os.rename('.program', 'moved'), lambda: os.replace('other', '.program'),
               lambda: swap('other', '.program'), lambda: swap('.program', 'other'), through_a_link, in_other_letters]:
    try:
        action()
    except PermissionError:
        pass
    assert os.path.lexists('.program'), 'The sandbox let a program remove the file'
result = cq.Workplane('XY').box(1,2,3)
"""
        preview = self.build(source)
        self.assertAlmostEqual(preview["volume"], 6)

    def test_space_cannot_be_taken_without_writing_and_files_stay_deletable(self):
        # LAD limits what a program writes and deletes what it leaves.
        source = """
import ctypes, fcntl, os, struct
libc = ctypes.CDLL(None, use_errno=True)
os.chdir(os.environ['LAD_MODEL_OUTPUT'])
file = os.open('reserved', os.O_RDWR | os.O_CREAT)
def reserve():
    F_PREALLOCATE, F_ALLOCATEALL, F_PEOFPOSMODE = 42, 4, 3
    fcntl.fcntl(file, F_PREALLOCATE, struct.pack('IiqqQ', F_ALLOCATEALL, F_PEOFPOSMODE, 0, 1_000_000, 0))
def protect():
    ACL_TYPE_EXTENDED = 0x100
    libc.acl_from_text.restype, libc.acl_from_text.argtypes = ctypes.c_void_p, [ctypes.c_char_p]
    libc.acl_set_file.argtypes = [ctypes.c_char_p, ctypes.c_int, ctypes.c_void_p]
    everyone = 'ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C'
    entry = libc.acl_from_text(f'!#acl 1\\ngroup:{everyone}:everyone:12:deny:delete\\n'.encode())
    assert entry
    if libc.acl_set_file(b'reserved', ACL_TYPE_EXTENDED, entry):
        raise OSError(ctypes.get_errno(), 'acl_set_file')
for action in reserve, protect:
    try:
        action()
    except PermissionError:
        pass
    else:
        raise AssertionError(f'The sandbox let a program {action.__name__}')
assert os.fstat(file).st_blocks == 0
result = cq.Workplane('XY').box(1,2,3)
"""
        self.assertAlmostEqual(self.build(source)["volume"], 6)

    def test_other_processes_are_hidden(self):
        # A program with a secret among its arguments and in its environment,
        # which macOS shows to the same user's processes. Not a platform
        # binary: macOS withholds those environments.
        secret = "lad-sandbox-secret-" + os.urandom(8).hex()
        other = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()", secret + "-argument"],
                                 env={"LAD_TEST_KEY": secret + "-environment"}, stdin=subprocess.PIPE)
        self.addCleanup(other.wait)
        self.addCleanup(other.stdin.close)
        source = """
import ctypes, os, struct
libc = ctypes.CDLL(None, use_errno=True)
def sysctl(*name):
    mib = (ctypes.c_int * len(name))(*name)
    data, size = ctypes.create_string_buffer(1 << 20), ctypes.c_size_t(1 << 20)
    return data.raw[:size.value] if libc.sysctl(mib, len(name), data, ctypes.byref(size), None, 0) == 0 else b''
def info(pid, flavor):
    data = ctypes.create_string_buffer(4096)
    return data.raw[:max(libc.proc_pidinfo(pid, flavor, ctypes.c_uint64(0), data, 4096), 0)]
def path(pid):
    data = ctypes.create_string_buffer(4096)
    return data.raw[:max(libc.proc_pidpath(pid, data, 4096), 0)]
CTL_KERN, KERN_PROC, KERN_PROCARGS2 = 1, 14, 49
KERN_PROC_ALL, KERN_PROC_PID, KERN_PROC_UID = 0, 1, 5
PROC_PIDTBSDINFO, PROC_PIDVNODEPATHINFO = 3, 9
pids = (ctypes.c_int * 65536)()
found = {'arguments': sysctl(CTL_KERN, KERN_PROCARGS2, OTHER), 'process': sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID, OTHER),
         'all processes': sysctl(CTL_KERN, KERN_PROC, KERN_PROC_ALL),
         'user processes': sysctl(CTL_KERN, KERN_PROC, KERN_PROC_UID, os.getuid()),
         'description': info(OTHER, PROC_PIDTBSDINFO), 'folder': info(OTHER, PROC_PIDVNODEPATHINFO), 'path': path(OTHER)}
count = libc.proc_listallpids(pids, ctypes.sizeof(pids))
found['list'] = [pid for pid in pids[:max(count, 0)] if pid not in (0, os.getpid())]
leaks = [name for name, value in found.items() if value]
assert not leaks, f'The sandbox shows other processes: {leaks}, secret {SECRET in found["arguments"]}'
result = cq.Workplane('XY').box(2,3,4)
"""
        preview = self.build(source.replace("OTHER", str(other.pid)).replace("SECRET", repr(secret.encode())))
        self.assertIsNone(other.poll())
        self.assertAlmostEqual(preview["volume"], 24)


if __name__ == "__main__":
    unittest.main()
