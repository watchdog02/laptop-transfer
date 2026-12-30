"""Run with: python3 -m unittest discover tests   (Windows: py -3 -m unittest discover tests)"""
import csv
import ctypes
import hmac
import io
import json
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import zipfile
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'dashboard'))
import dashboard
import demo

SID = 'a' * 32


class DashboardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.store = dashboard.Store(Path(self.tmp.name))
        self.laptops = self.serve(dashboard.LaptopHandler)
        self.dash = self.serve(dashboard.DashboardHandler)
        self.laptops.urls = [self.url(self.laptops)]
        self.dash.download = 'http://example'

    def serve(self, handler):
        server = dashboard.Server(('127.0.0.1', 0), handler)
        server.store = self.store
        threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def url(self, server):
        return 'http://127.0.0.1:%d' % server.server_address[1]

    def request(self, server, path, body=None, headers=None):
        data = None if body is None else json.dumps(body).encode()
        try:
            with urllib.request.urlopen(urllib.request.Request(self.url(server) + path, data, headers or {}), timeout=5) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            with e:
                return e.code, e.read()

    def report(self, state, done=0, rate=0, session=SID, **extra):
        body = {'Token': self.store.config['token'], 'Role': 'old', 'State': state, 'Session': session, 'Mode': 'Files', 'Specs': {'Name': 'OLD-LAPTOP'},
                'Progress': {'DoneBytes': done, 'TotalBytes': 1000, 'DoneFiles': 1, 'TotalFiles': 2, 'Rate': rate, 'Folder': 'C:\\Example', 'Pass': 1}}
        body.update(extra)
        code, reply = self.request(self.laptops, '/api/report', body)
        return code, json.loads(reply)

    def control(self, command, headers=None):
        return self.request(self.dash, '/api/control', {'command': command}, {'X-Dashboard': '1'} if headers is None else headers)[0]

    def test_kit_download(self):
        code, data = self.request(self.laptops, '/' + self.store.config['code'])
        self.assertEqual(code, 200)
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            names = z.namelist()
            linked = json.loads(z.read('LaptopTransfer/dashboard.json'))
        for name in ('START.cmd', 'APPS.cmd', 'SETTINGS.cmd', 'Transfer.ps1', 'README.txt'):
            self.assertIn('LaptopTransfer/' + name, names)
        self.assertEqual(linked['Token'], self.store.config['token'])

    def test_window_kit_download(self):
        code = self.store.config['code']
        status, body = self.request(self.laptops, f'/{code}/window')
        self.assertEqual(status, 200)
        names = set(zipfile.ZipFile(io.BytesIO(body)).namelist())
        wanted = {'START.cmd', 'Window.ps1', 'Engine.ps1', 'Screens.ps1', 'Checks.ps1', 'Update.ps1', 'version.json', 'window.html', 'README.txt', 'dashboard.json'}
        self.assertLessEqual({'LaptopTransferWindow/' + n for n in wanted}, names)
        self.assertEqual(self.request(self.laptops, f'/{code}/other')[0], 404)

    def test_pushed_update(self):
        now = dashboard.kit_version()
        _, reply = self.report('setup', Kit=now - 5)
        self.assertIsNone(reply['Update'])
        self.report('waiting', Role='new', Kit=now - 5)
        head = {'X-Dashboard': '1'}
        self.assertEqual(self.request(self.dash, '/api/push', {'go': 1})[0], 403)
        self.assertEqual(self.request(self.dash, '/api/push', {'go': 1}, head)[0], 200)
        _, reply = self.report('setup', Kit=now - 5)
        self.assertEqual(reply['Update']['Version'], now)
        ask = {'Token': self.store.config['token'], 'Id': reply['Update']['Id']}
        status, data = self.request(self.laptops, '/api/update', ask)
        self.assertEqual(status, 200)
        self.assertEqual(data[:64].decode(), hmac.new(self.store.config['update_key'].encode(), data[65:], 'sha256').hexdigest())
        self.assertNotIn('dashboard.json', [f['Name'] for f in json.loads(data[65:])['Files']])
        self.assertEqual(self.request(self.laptops, '/api/update', dict(ask, Token='wrong'))[0], 403)
        # The receiver is left alone while the old laptop copies, and an updated laptop is not asked again.
        self.report('copying', Kit=now - 5)
        self.assertIsNone(self.report('waiting', Role='new', Kit=now - 5)[1]['Update'])
        self.assertIsNone(self.report('setup', Kit=now)[1]['Update'])
        agents = self.store.state('')['agents']
        self.assertEqual((agents['old']['update'], agents['new']['update']), ('current', 'waiting'))

    def test_refuses_strangers(self):
        self.assertEqual(self.request(self.laptops, '/wrong')[0], 404)
        self.assertEqual(self.report('copying', Token='wrong')[0], 403)
        self.assertEqual(self.report('copying', session='../../x')[0], 403)
        self.assertEqual(self.report('nonsense')[0], 403)
        self.assertEqual(self.request(self.laptops, '/api/control', {'command': 'stop'}, {'X-Dashboard': '1'})[0], 403)
        self.assertEqual(self.control('stop', {}), 403)
        self.assertEqual(self.request(self.dash, '/api/state', headers={'Host': 'evil.example'})[0], 403)
        self.assertEqual(self.request(self.dash, '/logs/../config.json')[0], 404)

    def test_controls_reach_the_laptop_once(self):
        self.report('ready')
        self.assertEqual(self.control('pause'), 409)
        self.assertEqual(self.control('start'), 200)
        self.assertEqual(self.report('ready')[1]['Command'], 'start')
        self.assertEqual(self.report('copying')[1]['Command'], '')
        self.assertEqual(self.control('pause'), 200)
        self.assertEqual(self.report('copying')[1]['Command'], 'pause')
        self.assertEqual(self.report('paused')[1]['Command'], '')

    def test_logs_and_restart(self):
        self.report('copying', 0)
        self.report('copying', 400, 50)
        self.report('copying', 500, 40, Events=[{'Text': '=1+1'}])
        self.store.save()
        again = dashboard.Store(Path(self.tmp.name))            # as after closing and reopening the dashboard
        self.laptops.store = self.dash.store = self.store = again
        self.report('copying', 900, 60)
        self.report('done', 1000)
        sessions = json.loads(self.request(self.dash, '/api/sessions')[1])
        self.assertEqual(len(sessions), 1)
        s = sessions[0]
        self.assertTrue(s['started'] and s['stopped'])
        self.assertEqual((s['done_bytes'], s['peak_rate'], s['state']), (1000, 60, 'done'))
        rows = list(csv.DictReader(io.StringIO(self.request(self.dash, '/logs/%s/samples.csv' % s['folder_name'])[1].decode())))
        self.assertEqual([int(r['done_bytes']) for r in rows], [0, 400, 500, 900, 1000])
        events = self.request(self.dash, '/logs/%s/events.csv' % s['folder_name'])[1].decode()
        self.assertIn("'=1+1", events)                          # cannot run as a spreadsheet formula

    def test_page_loads_on_this_system(self):
        code, page = self.request(self.dash, '/')
        self.assertEqual(code, 200)
        self.assertIn(b'Laptop transfer', page)
        self.assertNotIn(self.store.config['token'].encode(), self.request(self.dash, '/api/state')[1])

    def test_demo_runs_to_the_end(self):
        t = threading.Thread(target=demo.transfer, args=(self.store, 0.002), daemon=True)
        t.start()
        end = time.time() + 40
        pressed = set()
        while t.is_alive() and time.time() < end:
            state = self.store.agents.get('old', {}).get('state')
            for command, when in (('start', 'ready'), ('pause', 'copying'), ('resume', 'paused')):
                if state == when and command not in pressed and self.store.control(command):
                    pressed.add(command)
            time.sleep(0.002)
        t.join(5)
        self.assertEqual(self.store.current['state'], 'done')
        self.assertEqual(self.store.agents['new']['state'], 'done')
        self.assertEqual(pressed, {'start', 'pause', 'resume'})

    def test_keep_awake_on_each_system(self):
        with mock.patch.object(dashboard.subprocess, 'Popen') as popen:
            with mock.patch.object(dashboard.sys, 'platform', 'darwin'):
                self.assertTrue(dashboard.keep_awake())
                self.assertEqual(popen.call_args[0][0][0], 'caffeinate')
            with mock.patch.object(dashboard.sys, 'platform', 'linux'), mock.patch.object(dashboard.os, 'name', 'posix'):
                with mock.patch.object(dashboard.shutil, 'which', return_value='/usr/bin/x'):
                    self.assertTrue(dashboard.keep_awake())
                    self.assertEqual(popen.call_args[0][0][0], 'systemd-inhibit')
                with mock.patch.object(dashboard.shutil, 'which', return_value=None):
                    self.assertFalse(dashboard.keep_awake())
            with mock.patch.object(dashboard.sys, 'platform', 'win32'), mock.patch.object(dashboard.os, 'name', 'nt'), \
                    mock.patch.object(ctypes, 'windll', create=True) as windll:
                windll.kernel32.SetThreadExecutionState.return_value = 1
                self.assertTrue(dashboard.keep_awake())
                windll.kernel32.SetThreadExecutionState.assert_called_once_with(0x80000001)


if __name__ == '__main__':
    unittest.main()
