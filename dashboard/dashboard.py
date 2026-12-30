#!/usr/bin/env python3
"""Dashboard for the laptop transfer. Runs on macOS, Windows and Linux with Python 3.8+ and nothing else.

Two listeners, on purpose:
  127.0.0.1:8787  the dashboard and its controls (this computer only)
  <LAN IP>:8788   what the laptops use: download the kit, report progress
"""
import argparse, base64, csv, hashlib, hmac, io, json, os, re, secrets, shutil, socket, subprocess, sys, tempfile, threading, time, webbrowser, zipfile
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
KIT = HERE.parent / 'LaptopTransfer'
KIT_NAME = 'LaptopTransfer-v4.zip'
WINDOW_KIT = HERE.parent / 'LaptopTransferWindow'       # the version with a window, at <address>/window
WINDOW_KIT_NAME = 'LaptopTransferWindow-v6.zip'
CODE = ('.cmd', '.ps1', '.txt', '.html')
BUSY = {'copying', 'paused', 'verifying', 'sending'}     # the new laptop must not restart while the old one does this
MAX_BODY = 256 * 1024
STATES = {'setup', 'measuring', 'ready', 'copying', 'paused', 'verifying', 'sending', 'waiting',
          'arrived', 'moving', 'done', 'stopped', 'failed', 'closed'}
FINAL = {'done', 'stopped', 'failed', 'closed'}
OVER = {'done', 'closed'}                  # nothing left to update: the window is finishing or gone
ALLOWED = {'start': {'ready'}, 'pause': {'copying'}, 'resume': {'paused'}, 'stop': {'ready', 'copying', 'paused'}}
SAMPLE_FIELDS = ['time', 'state', 'pass', 'folder', 'done_bytes', 'total_bytes', 'done_gb', 'done_files',
                 'total_files', 'rate_bytes_per_s', 'rate_mb_per_s']
EVENT_FIELDS = ['time', 'laptop', 'state', 'text']
NUMBERS = ('DoneBytes', 'TotalBytes', 'DoneFiles', 'TotalFiles', 'Rate', 'Pass', 'FreeBytes')


def stamp(t=None):
    return datetime.fromtimestamp(t or time.time()).astimezone().isoformat(timespec='seconds')


def text(value, limit=500):
    value = re.sub(r'[\x00-\x1f\x7f]', ' ', str(value if value is not None else ''))[:limit]
    return value


def cell(value):
    # Stops a spreadsheet treating a folder name as a formula.
    return "'" + value if isinstance(value, str) and value.startswith(('=', '+', '-', '@')) else value


def number(value):
    try:
        n = float(value)
    except (TypeError, ValueError):
        return 0
    return n if 0 <= n < 1e18 else 0


class Store:
    def __init__(self, root):
        self.lock = threading.RLock()
        self.demo = False
        self.root = root
        self.history = root / 'history'
        self.history.mkdir(parents=True, exist_ok=True)
        self.agents = {}
        self.current = None
        self.points = []
        self.events = []
        self.command = {'id': int(time.time()), 'name': '', 'at': 0}
        cfg = root / 'config.json'
        if cfg.exists():
            self.config = json.loads(cfg.read_text(encoding='utf-8'))
        else:
            alphabet = 'abcdefghjkmnpqrstuvwxyz23456789'
            self.config = {'token': secrets.token_hex(24), 'code': ''.join(secrets.choice(alphabet) for _ in range(8))}
            fd = os.open(cfg, os.O_WRONLY | os.O_CREAT, 0o600)
            with os.fdopen(fd, 'w') as f:
                json.dump(self.config, f)
        if 'update_key' not in self.config:
            # Signs updates. It goes to the laptops inside the download and is never sent again.
            self.config['update_key'] = secrets.token_hex(32)
            tmp = root / 'config.tmp'
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, 'w') as f:
                json.dump(self.config, f)
            os.replace(tmp, cfg)
        self.update = None

    # ---- files ----
    def folder(self, name):
        return self.history / name

    def append(self, name, fields, row):
        path = self.folder(self.current['folder_name']) / name
        new = not path.exists()
        with open(path, 'a', newline='', encoding='utf-8') as f:
            w = csv.writer(f)
            if new:
                w.writerow(fields)
            w.writerow([cell(row.get(k, '')) for k in fields])

    def save(self):
        path = self.folder(self.current['folder_name']) / 'summary.json'
        tmp = path.with_suffix('.tmp')
        tmp.write_text(json.dumps(self.current, indent=2), encoding='utf-8')
        for attempt in range(5):
            try:
                tmp.replace(path)
                break
            except PermissionError:            # Windows: antivirus or a spreadsheet has it open
                time.sleep(0.05)
        self.saved = time.time()

    def load(self, name):
        if not re.fullmatch(r'\d{8}-\d{6}-[0-9a-f]{8}', name) or not (self.folder(name) / 'summary.json').exists():
            return None
        d = self.folder(name)
        points, events = [], []
        if (d / 'samples.csv').exists():
            with open(d / 'samples.csv', newline='', encoding='utf-8') as f:
                for r in csv.DictReader(f):
                    points.append([datetime.fromisoformat(r['time']).timestamp(), float(r['rate_bytes_per_s']), float(r['done_bytes']), r['state']])
        if (d / 'events.csv').exists():
            with open(d / 'events.csv', newline='', encoding='utf-8') as f:
                events = list(csv.DictReader(f))
        return json.loads((d / 'summary.json').read_text(encoding='utf-8')), points, events

    def sessions(self):
        out = []
        for p in sorted(self.history.glob('*/summary.json'), reverse=True)[:200]:
            try:
                out.append(json.loads(p.read_text(encoding='utf-8')))
            except (OSError, ValueError):
                pass
        return out

    # ---- laptops ----
    def open_session(self, sid, mode):
        for p in self.history.glob('*-' + sid[:8]):
            found = self.load(p.name)          # the dashboard was restarted mid-transfer
            if found and found[0]['id'] == sid:
                self.current, self.points, self.events = found
                return
        now = time.time()
        self.current = {'id': sid, 'folder_name': datetime.now().strftime('%Y%m%d-%H%M%S') + '-' + sid[:8], 'mode': mode,
                        'opened': stamp(now), 'started': None, 'stopped': None, 'state': 'setup', 'done_bytes': 0, 'total_bytes': 0,
                        'done_files': 0, 'total_files': 0, 'active_seconds': 0, 'paused_seconds': 0, 'average_rate': 0, 'peak_rate': 0,
                        'laptops': {}}
        self.points, self.events = [], []
        self.command = {'id': self.command['id'] + 1, 'name': '', 'at': 0}
        self.folder(self.current['folder_name']).mkdir(parents=True)
        new = self.agents.get('new')
        if new and new.get('specs'):
            self.current['laptops']['new'] = new['specs']

    def event(self, role, state, message, at=None):
        row = {'time': at or stamp(), 'laptop': role, 'state': state, 'text': message}
        self.events.append(row)
        if self.current:
            self.append('events.csv', EVENT_FIELDS, row)

    def report(self, body, ip):
        if not hmac.compare_digest(str(body.get('Token', '')).encode(), self.config['token'].encode()):
            return None
        role, state, sid = body.get('Role'), body.get('State'), str(body.get('Session') or '')
        if role not in ('old', 'new') or state not in STATES:
            return None
        if role == 'old' and not re.fullmatch(r'[0-9a-f]{32}', sid):
            return None
        mode = body.get('Mode') if body.get('Mode') in ('Files', 'Apps', 'Settings') else 'Files'
        raw = body.get('Progress') if isinstance(body.get('Progress'), dict) else {}
        prog = {k: number(raw.get(k)) for k in NUMBERS}
        prog['Folder'] = text(raw.get('Folder'), 300)
        specs = body.get('Specs') if isinstance(body.get('Specs'), dict) else {}
        specs = {text(k, 40): (v if isinstance(v, (int, float)) else text(v, 200)) for k, v in list(specs.items())[:20]}
        now = time.time()
        with self.lock:
            if role == 'old' and (not self.current or self.current['id'] != sid):
                self.open_session(sid, mode)
            before = self.agents.get(role, {})
            # Judge "changed" per run, so a rerun logs its first state again.
            changed = before.get('state') != state or before.get('session') != sid
            self.agents[role] = {'kit': int(number(body.get('Kit'))), 'update_error': text(body.get('UpdateError'), 300), 'state': state, 'seen': now, 'ip': ip, 'specs': specs, 'mode': mode, 'progress': prog, 'session': sid}
            s = self.current
            if s and specs:
                s['laptops'][role] = specs
            notes = body.get('Events') if isinstance(body.get('Events'), list) else []
            if changed:
                self.event(role, state, 'Status: ' + state)
            for n in notes[:200]:
                if isinstance(n, dict):
                    self.event(role, state, text(n.get('Text')))
            if role == 'old':
                self.track(s, state, prog, before if before.get('session') == sid else {}, now)
            if s and (changed or notes or now - getattr(self, 'saved', 0) > 10):
                self.save()
            return {'Id': self.command['id'], 'Command': self.command['name'] if role == 'old' else '', 'Update': self.offer(role)}

    def track(self, s, state, prog, before, now):
        # The saved summary fills in for "before" when the dashboard was restarted mid-transfer.
        was, seen = before.get('state') or s['state'], before.get('seen') or s.get('last_seen') or now
        gap = max(0, now - seen)
        if prog['DoneBytes'] <= s['done_bytes']:
            gap = min(gap, 30)                 # silent and no progress: probably asleep, not copying
        if was == 'copying':
            s['active_seconds'] += gap
        elif was == 'paused':
            s['paused_seconds'] += gap
        s['last_seen'] = now
        if state in ('copying', 'sending') and not s['started']:
            s['started'] = stamp(now)
        if state in FINAL and not s['stopped'] and s['started']:
            s['stopped'] = stamp(now)
        if state not in FINAL:
            s['stopped'] = None
        s['state'] = state
        s['done_bytes'], s['total_bytes'] = prog['DoneBytes'], prog['TotalBytes']
        s['done_files'], s['total_files'] = prog['DoneFiles'], prog['TotalFiles']
        rate = prog['Rate'] if state == 'copying' else 0
        s['peak_rate'] = max(s['peak_rate'], rate)
        s['average_rate'] = s['done_bytes'] / s['active_seconds'] if s['active_seconds'] >= 1 else 0
        if self.command['name'] and state not in ALLOWED[self.command['name']]:
            self.command['name'] = ''          # the laptop has acted on it
        if state in ('copying', 'paused', 'verifying') or before.get('state') == 'copying':
            self.points.append([now, rate, prog['DoneBytes'], state])
            self.append('samples.csv', SAMPLE_FIELDS, {
                'time': stamp(now), 'state': state, 'pass': int(prog['Pass']), 'folder': prog['Folder'],
                'done_bytes': int(prog['DoneBytes']), 'total_bytes': int(prog['TotalBytes']), 'done_gb': round(prog['DoneBytes'] / 1024**3, 3),
                'done_files': int(prog['DoneFiles']), 'total_files': int(prog['TotalFiles']),
                'rate_bytes_per_s': int(rate), 'rate_mb_per_s': round(rate / 1024**2, 2)})

    # ---- updates ----
    def offer(self, role):
        u, a, old = self.update, self.agents[role], self.agents.get('old')
        if not u or not a['kit'] or a['kit'] >= u['version']:
            return None
        if role == 'new' and old and old['state'] in BUSY and time.time() - old['seen'] < 60:
            return None                        # restarting the receiver would cut off the copy
        return {'Id': u['id'], 'Version': u['version']}

    def push(self):
        with self.lock:
            data = build_update(self.config['update_key'])
            version = kit_version()
            ready = [r for r, a in self.agents.items() if 0 < a['kit'] < version and time.time() - a['seen'] < 60 and a['state'] not in OVER]
            if not ready:
                return False
            self.update = {'id': max(int(time.time() * 1000), (self.update or {'id': 0})['id'] + 1), 'version': version, 'data': data}
            for r in ready:
                self.agents[r]['update_error'] = ''
            self.event('dashboard', '', 'Dashboard: update sent to ' + ' and '.join(f'the {r} laptop' for r in sorted(ready, reverse=True)))
            return True

    def download_update(self, body):
        if not hmac.compare_digest(str(body.get('Token', '')).encode(), self.config['token'].encode()):
            return None
        with self.lock:
            return self.update['data'] if self.update and body.get('Id') == self.update['id'] else None

    def update_status(self, a, version):
        if not a['kit']:
            return 'manual'
        if self.update and a['kit'] < self.update['version'] and a['state'] not in OVER:
            return 'failed' if a['update_error'] else 'waiting'
        return 'current' if a['kit'] >= version else 'available'

    # ---- dashboard ----
    def control(self, name):
        with self.lock:
            old = self.agents.get('old')
            if name not in ALLOWED or not old or old['state'] not in ALLOWED[name]:
                return False
            if time.time() - old['seen'] > 60:
                return False
            self.command = {'id': self.command['id'] + 1, 'name': name, 'at': time.time()}
            self.event('dashboard', old['state'], 'Dashboard: ' + name)
            return True

    def state(self, download):
        with self.lock:
            now = time.time()
            version = kit_version()
            agents = {r: {'kit': a['kit'], 'update': self.update_status(a, version), 'update_error': a['update_error'], 'state': a['state'], 'age': now - a['seen'], 'ip': a['ip'], 'specs': a['specs'], 'mode': a['mode'],
                          'folder': a['progress']['Folder'], 'rate': a['progress']['Rate'], 'free': a['progress']['FreeBytes']}
                      for r, a in self.agents.items()}
            return {'now': now, 'version': version, 'demo': self.demo, 'agents': agents, 'session': self.current, 'pending': self.command['name'], 'download': download,
                    'points': thin(self.points), 'events': self.events[-300:]}


def thin(points, limit=600):
    if len(points) <= limit:
        return points
    step = len(points) / limit
    return [points[int(i * step)] for i in range(limit - 1)] + [points[-1]]


def kit_files(kit):
    return [p for p in sorted(kit.iterdir()) if p.is_file() and p.suffix in CODE]


def kit_version(kit=WINDOW_KIT):
    """The time of the newest change, so any edit makes a newer version."""
    return int(max(p.stat().st_mtime for p in kit_files(kit)))


def build_update(key):
    """The program files only, never the settings. Signed, because the laptops run them as administrator."""
    data = json.dumps({'Version': kit_version(), 'Files': [{'Name': p.name, 'Data': base64.b64encode(p.read_bytes()).decode()} for p in kit_files(WINDOW_KIT)]}).encode()
    return hmac.new(key.encode(), data, hashlib.sha256).hexdigest().encode() + b'\n' + data


def build_kit(config, urls, kit=KIT):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED) as z:
        for p in kit_files(kit):
            z.write(p, f'{kit.name}/{p.name}')
        if (KIT / 'laptops.json').exists():
            z.write(KIT / 'laptops.json', f'{kit.name}/laptops.json')
        link = {'Urls': urls, 'Token': config['token']}
        if kit == WINDOW_KIT:
            link['UpdateKey'] = config['update_key']
            z.writestr(f'{kit.name}/version.json', json.dumps({'Version': kit_version()}))
        z.writestr(f'{kit.name}/dashboard.json', json.dumps(link))
    return buf.getvalue()


class Server(ThreadingHTTPServer):
    daemon_threads = True
    # On Windows this option would let two dashboards share one port instead of reporting the clash.
    allow_reuse_address = os.name != 'nt'


class Base(BaseHTTPRequestHandler):
    timeout = 15
    server_version = 'LaptopTransfer'
    sys_version = ''

    def log_message(self, *args):
        pass

    def send(self, code, body=b'', kind='application/json', extra=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        try:
            n = int(self.headers.get('Content-Length', 0))
            if not 0 < n <= MAX_BODY:
                return None
            data = json.loads(self.rfile.read(n))
            return data if isinstance(data, dict) else None
        except ValueError:
            return None


class LaptopHandler(Base):
    def do_GET(self):
        code, _, version = self.path.strip('/').lower().partition('/')
        code = code.encode()
        if not hmac.compare_digest(code, self.server.store.config['code'].encode()):
            time.sleep(0.5)
            return self.send(404, b'Not found. Check the address shown on the dashboard.', 'text/plain')
        if version not in ('', 'window'):
            return self.send(404, b'Not found. Check the address shown on the dashboard.', 'text/plain')
        kit, name = (WINDOW_KIT, WINDOW_KIT_NAME) if version else (KIT, KIT_NAME)
        self.send(200, build_kit(self.server.store.config, self.server.urls, kit), 'application/zip',
                  {'Content-Disposition': f'attachment; filename="{name}"'})

    def do_POST(self):
        body = self.body() if self.path in ('/api/report', '/api/update') else None
        if body and self.path == '/api/update':
            data = self.server.store.download_update(body)
            if data:
                return self.send(200, data, 'application/octet-stream')
            body = None
        reply = self.server.store.report(body, self.client_address[0]) if body else None
        if reply is None:
            time.sleep(0.5)
            return self.send(403, {'error': 'refused'})
        self.send(200, reply)


class DashboardHandler(Base):
    def local(self):
        # Refuses other websites that try to reach the controls through the browser.
        port = self.server.server_address[1]
        return self.headers.get('Host') in (f'127.0.0.1:{port}', f'localhost:{port}')

    def do_GET(self):
        store = self.server.store
        if not self.local():
            return self.send(403)
        if self.path == '/':
            return self.send(200, (HERE / 'index.html').read_bytes(), 'text/html; charset=utf-8', {
                'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"})
        if self.path == '/api/state':
            return self.send(200, store.state(self.server.download))
        if self.path == '/api/sessions':
            with store.lock:
                found = store.sessions()
            return self.send(200, found)
        m = re.fullmatch(r'/api/session/([\w-]+)', self.path)
        if m:
            with store.lock:
                found = store.load(m[1])
            if found:
                return self.send(200, {'session': found[0], 'points': thin(found[1]), 'events': found[2]})
        m = re.fullmatch(r'/logs/(\d{8}-\d{6}-[0-9a-f]{8})/(samples\.csv|events\.csv|summary\.json)', self.path)
        if m and (store.folder(m[1]) / m[2]).exists():
            with store.lock:
                data = (store.folder(m[1]) / m[2]).read_bytes()
            return self.send(200, data, 'application/octet-stream',
                             {'Content-Disposition': f'attachment; filename="{m[1]}-{m[2]}"'})
        self.send(404, {'error': 'not found'})

    def do_POST(self):
        if not self.local() or self.headers.get('X-Dashboard') != '1':
            return self.send(403, {'error': 'refused'})
        body = self.body()
        if self.path == '/api/push':
            ok = self.server.store.push()
            return self.send(200 if ok else 409, {'ok': ok})
        if self.path != '/api/control' or not body:
            return self.send(404, {'error': 'not found'})
        ok = self.server.store.control(str(body.get('command')))
        self.send(200 if ok else 409, {'ok': ok})


def lan_ip():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(('192.0.2.1', 9))        # picks a route; sends nothing
            return s.getsockname()[0]
        except OSError:
            return None


def keep_awake():
    """Stops this computer idling to sleep while the dashboard runs. Best effort: returns whether it worked."""
    pid = str(os.getpid())
    quiet = {'stdin': subprocess.DEVNULL, 'stdout': subprocess.DEVNULL, 'stderr': subprocess.DEVNULL}
    try:
        if sys.platform == 'darwin':
            subprocess.Popen(['caffeinate', '-i', '-w', pid], **quiet)
        elif os.name == 'nt':
            import ctypes
            # ES_CONTINUOUS | ES_SYSTEM_REQUIRED. Lasts as long as the calling (main) thread.
            return bool(ctypes.windll.kernel32.SetThreadExecutionState(0x80000001))
        elif shutil.which('systemd-inhibit') and shutil.which('tail'):
            subprocess.Popen(['systemd-inhibit', '--what=idle:sleep', '--who=Laptop transfer', '--why=Dashboard is open',
                              'tail', '--pid=' + pid, '-f', '/dev/null'], **quiet)
        else:
            return False
        return True
    except OSError:
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--data', type=Path, default=HERE / 'data')
    ap.add_argument('--port', type=int, default=8787)
    ap.add_argument('--laptop-port', type=int, default=8788)
    ap.add_argument('--bind', help='address the laptops use (default: this computer on the current network)')
    ap.add_argument('--no-open', action='store_true')
    ap.add_argument('--demo', action='store_true', help='show a simulated transfer; no laptops needed')
    a = ap.parse_args()
    if a.demo:
        a.bind = '127.0.0.1'
        a.data = Path(tempfile.mkdtemp(prefix='laptop-transfer-demo-'))
    ip = a.bind or lan_ip()
    if not ip:
        raise SystemExit('This computer is not on a network. Join the same Wi-Fi as the laptops and try again.')
    a.data.mkdir(parents=True, exist_ok=True)
    store = Store(a.data)
    store.demo = a.demo
    try:
        laptops = Server((ip, a.laptop_port), LaptopHandler)
        dash = Server(('127.0.0.1', a.port), DashboardHandler)
    except OSError as e:
        raise SystemExit(f'Could not start ({e}). Is the dashboard already open?')
    urls = [f'http://{ip}:{a.laptop_port}']
    name = socket.gethostname().split('.')[0]
    if re.fullmatch(r'[A-Za-z0-9-]+', name) and not a.bind:
        urls.append(f'http://{name}.local:{a.laptop_port}')     # still works if the address changes
    laptops.store = dash.store = store
    laptops.urls = urls
    dash.download = f'{urls[0]}/{store.config["code"]}'
    threading.Thread(target=laptops.serve_forever, daemon=True).start()
    if a.demo:
        import demo
        threading.Thread(target=demo.run, args=(store,), daemon=True).start()
    elif not keep_awake():
        print('Note: turn off sleep on this computer while a transfer runs, or the dashboard will lose contact.\n')
    local = f'http://127.0.0.1:{a.port}/'
    print(f'Dashboard:             {local}\n' + ('Demo: simulated laptops and data.' if a.demo else f'Open on both laptops:  {dash.download}') + '\n\nLeave this window open. Press Ctrl+C to stop the dashboard.\nStopping it does not stop a transfer.', flush=True)
    if not a.no_open:
        webbrowser.open(local)
    try:
        dash.serve_forever()
    except KeyboardInterrupt:
        print('\nDashboard stopped.')
    finally:
        if a.demo:
            shutil.rmtree(a.data, ignore_errors=True)


if __name__ == '__main__':
    main()
