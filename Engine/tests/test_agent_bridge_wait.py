"""A native tool call waits as long as LAD and the agent do, and no longer."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
from unittest.mock import patch

ENGINE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ENGINE))
from agent_server import NativeBridge
from agent_bridge_host import hold_bridge, is_awaited


def bridge_folder(root):
    control = root / '.lad-tools'
    (control / 'requests').mkdir(parents=True)
    (control / 'responses').mkdir()
    return control


def wait_until(condition, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.01)
    return False


def wait_for_request(control):
    return wait_until(lambda: any((control / 'requests').glob('*.json')))


class BridgeWaitTests(unittest.TestCase):
    def test_closed_marker_ends_a_pending_call(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            control = bridge_folder(root)
            self.addCleanup(hold_bridge(control))
            bridge = NativeBridge(root)

            def close():
                if wait_for_request(control):
                    (control / 'closed').write_text('host ended')

            closer = threading.Thread(target=close)
            closer.start()
            try:
                with self.assertRaisesRegex(ValueError, 'task has stopped'):
                    bridge.call('lad_runtime', {})
            finally:
                closer.join()

    def test_a_number_json_cannot_hold_is_refused_before_a_request_is_made(self):
        with tempfile.TemporaryDirectory() as directory:
            control = bridge_folder(Path(directory))
            (control / 'closed').write_text('host ended')  # Nothing answers.
            for number in ('-1e999', '1e999'):
                with self.assertRaisesRegex(ValueError, 'Out of range float'):
                    NativeBridge(Path(directory)).call('lad_render', {'jointPositions': {'hinge': json.loads(number)}})
            self.assertEqual(list((control / 'requests').iterdir()), [])

    def test_agent_exit_ends_a_pending_call(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            control = bridge_folder(root)
            self.addCleanup(hold_bridge(control))
            outcome = root / 'outcome.json'
            adapter = textwrap.dedent(f'''
                import json, os, sys
                sys.path.insert(0, {str(ENGINE)!r})
                from agent_server import NativeBridge
                try:
                    NativeBridge({str(root)!r}).call('lad_runtime', {{}})
                    message = 'returned'
                except ValueError as error:
                    message = str(error)
                with open({str(outcome) + '.tmp'!r}, 'w') as stream:
                    stream.write(json.dumps(message))
                os.replace({str(outcome) + '.tmp'!r}, {str(outcome)!r})
            ''')
            # The agent launches the adapter and exits while its call is pending.
            agent = textwrap.dedent(f'''
                import pathlib, subprocess, sys, time
                subprocess.Popen([sys.executable, '-c', {adapter!r}])
                requests = pathlib.Path({str(control / 'requests')!r})
                deadline = time.monotonic() + 20
                while not any(requests.glob('*.json')) and time.monotonic() < deadline:
                    time.sleep(0.01)
            ''')
            subprocess.run([sys.executable, '-c', agent], check=True, timeout=60)
            deadline = time.monotonic() + 30
            while not outcome.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertTrue(outcome.exists(), 'The adapter kept waiting after the agent exited.')
            self.assertIn('agent task has stopped', json.loads(outcome.read_text()))

    def test_a_call_waits_for_days_and_ends_when_lad_is_gone(self):
        """LAD limits its own work, and the user may answer whenever they like."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            control = bridge_folder(root)
            release = hold_bridge(control)
            bridge = NativeBridge(root)
            clock, start = time.monotonic, time.monotonic()
            answered = []

            def host():
                wait_for_request(control)
                for days in range(1, 4):  # Each event makes the adapter look at the time again.
                    with patch('time.monotonic', lambda: clock() + days * 86_400):
                        (control / 'responses' / f'{days}.tmp').write_text('{}')
                        time.sleep(0.1)
                request, = (control / 'requests').glob('*.json')
                answered.append(is_awaited(request))
                (control / 'responses' / request.name).write_text('{"content":[{"type":"text","text":"late"}]}')

            worker = threading.Thread(target=host)
            worker.start()
            try:
                self.assertEqual(bridge.call('lad_runtime', {}), {'content': [{'type': 'text', 'text': 'late'}]})
            finally:
                worker.join()
            self.assertEqual(answered, [True])
            self.assertLess(clock() - start, 60)

            worker = threading.Thread(target=lambda: (time.sleep(0.2), release()))
            worker.start()
            with self.assertRaisesRegex(ValueError, 'LAD is no longer running'):
                bridge.call('lad_runtime', {})
            worker.join()


class AdapterFixture:
    """The adapter as an agent starts it, with the folder LAD answers it through."""
    def __init__(self, test):
        folder = tempfile.TemporaryDirectory()
        test.addCleanup(folder.cleanup)
        self.control = bridge_folder(Path(folder.name))
        test.addCleanup(hold_bridge(self.control))
        self.process = subprocess.Popen([sys.executable, str(ENGINE / 'agent_server.py'), '--workspace', folder.name],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        test.addCleanup(self.close)

    def close(self):
        self.process.kill()
        self.process.wait()
        self.process.stdin.close()
        self.process.stdout.close()

    def send(self, method, params=None, **identity):
        self.process.stdin.write(json.dumps({'jsonrpc': '2.0', 'method': method, 'params': params or {}, **identity}) + '\n')
        self.process.stdin.flush()

    def call(self, identity, tool='lad_runtime'):
        self.send('tools/call', {'name': tool, 'arguments': {}}, id=identity)

    def reply(self):
        return json.loads(self.process.stdout.readline())

    def requests(self):
        """The tools LAD was asked for, and whether the adapter still waits for each."""
        files = (self.control / 'requests').glob('*.json')
        return {json.loads(file.read_text())['name']: is_awaited(file) for file in files}

    def answer(self, tool):
        for file in (self.control / 'requests').glob('*.json'):
            if json.loads(file.read_text())['name'] == tool:
                temporary = self.control / 'responses' / (file.stem + '.tmp')
                temporary.write_text(json.dumps({'content': [{'type': 'text', 'text': tool}]}))
                temporary.replace(temporary.with_suffix('.json'))


class AbandonedCallTests(unittest.TestCase):
    def test_a_canceled_call_is_withdrawn_and_the_next_one_goes_on(self):
        adapter = AdapterFixture(self)
        adapter.call(1, 'lad_request_permission')
        adapter.call('two', 'lad_versions')
        adapter.call(3, 'lad_inspect')
        self.assertTrue(wait_until(lambda: adapter.requests() == {'lad_request_permission': True}))
        # An agent hears about everything else while a call waits.
        adapter.send('ping', id=4)
        self.assertEqual(adapter.reply(), {'jsonrpc': '2.0', 'id': 4, 'result': {}})
        adapter.send('notifications/cancelled', {'requestId': 'two', 'reason': 'Request timed out'})
        adapter.send('notifications/cancelled', {'requestId': 99})
        adapter.send('ping', id=5)
        self.assertEqual(adapter.reply()['id'], 5)
        self.assertEqual(adapter.requests(), {'lad_request_permission': True})
        adapter.send('notifications/cancelled', {'requestId': 1})
        self.assertTrue(wait_until(lambda: len(adapter.requests()) == 2))
        self.assertEqual(adapter.requests(), {'lad_request_permission': False, 'lad_inspect': True},
                         'A canceled call is not waited for any more, and one canceled in the queue never reaches LAD.')
        # LAD may have answered the canceled call just before.
        adapter.answer('lad_request_permission')
        adapter.answer('lad_inspect')
        self.assertEqual(adapter.reply(), {'jsonrpc': '2.0', 'id': 3, 'result': {'content': [{'type': 'text', 'text': 'lad_inspect'}]}})
        self.assertTrue(wait_until(lambda: not any(adapter.requests().values())))

    def test_a_call_is_withdrawn_when_the_agent_leaves(self):
        adapter = AdapterFixture(self)
        adapter.call(1, 'lad_request_permission')
        adapter.call(2, 'lad_versions')
        self.assertTrue(wait_until(lambda: adapter.requests() == {'lad_request_permission': True}))
        adapter.process.stdin.close()
        self.assertEqual(adapter.process.wait(timeout=20), 0)
        self.assertEqual(adapter.requests(), {'lad_request_permission': False})
        self.assertEqual(adapter.process.stdout.read(), '')

    def test_a_call_is_withdrawn_when_the_adapter_dies(self):
        adapter = AdapterFixture(self)
        adapter.call(1)
        self.assertTrue(wait_until(lambda: adapter.requests() == {'lad_runtime': True}))
        adapter.process.kill()
        self.assertTrue(wait_until(lambda: adapter.requests() == {'lad_runtime': False}))

    def test_a_message_over_the_limit_is_refused_while_a_call_waits(self):
        adapter = AdapterFixture(self)
        adapter.call(1)
        self.assertTrue(wait_until(lambda: adapter.requests() == {'lad_runtime': True}))
        limit = 4 * 1024 * 1024
        for size, accepted in ((limit, True), (limit + 1, False), (3 * limit, False)):
            message = '{"jsonrpc":"2.0","id":7,"method":"ping","params":{"x":"'
            adapter.process.stdin.write(message + 'x' * (size - len(message) - len('"}}\n')) + '"}}\n')
            adapter.process.stdin.flush()
            self.assertEqual(adapter.reply(), {'jsonrpc': '2.0', 'id': 7, 'result': {}} if accepted else
                             {'jsonrpc': '2.0', 'id': None, 'error': {'code': -32700, 'message': 'MCP request exceeds the message limit.'}}, size)
        adapter.answer('lad_runtime')
        self.assertEqual(adapter.reply()['id'], 1)


if __name__ == '__main__':
    unittest.main()
