"""Simulated laptops for `dashboard.py --demo`. Uses the same reports a real transfer sends."""
import math
import random
import time
import uuid

GB = 1024 ** 3
MB = 1024 ** 2
FOLDERS = [('Documents', 3.1 * GB, 4210), ('Pictures', 9.4 * GB, 6875), ('Videos', 5.2 * GB, 38), ('Downloads', 1.3 * GB, 412)]
SPECS = {
    'old': {'Name': 'OLD-LAPTOP', 'Model': 'Example Notebook 14', 'Windows': 'Microsoft Windows 10 Home (build 19045)', 'Processor': 'Example CPU 1.8 GHz',
            'Cores': 4, 'MemoryBytes': 8 * GB, 'Disk': 'Example Drive (SSD)', 'DiskBytes': 237 * GB, 'DiskFreeBytes': 61 * GB,
            'Network': 'Example Wi-Fi 5, 433 Mbps', 'Battery': '94%'},
    'new': {'Name': 'NEW-LAPTOP', 'Model': 'Example Notebook 16', 'Windows': 'Microsoft Windows 11 Home (build 26100)', 'Processor': 'Example CPU 3.2 GHz',
            'Cores': 12, 'MemoryBytes': 32 * GB, 'Disk': 'Example Drive (NVMe SSD)', 'DiskBytes': 952 * GB, 'DiskFreeBytes': 880 * GB,
            'Network': 'Example Wi-Fi 6, 1.2 Gbps', 'Battery': '100%'},
}


class Laptop:
    def __init__(self, store, role, ip):
        self.store, self.role, self.ip = store, role, ip
        self.session = uuid.uuid4().hex if role == 'old' else ''
        self.progress = {}
        self.last = None

    def report(self, state, *notes):
        reply = self.store.report({'Token': self.store.config['token'], 'Role': self.role, 'Mode': 'Files', 'Session': self.session, 'State': state,
                                   'Progress': self.progress, 'Specs': SPECS[self.role], 'Events': [{'Text': n} for n in notes]}, self.ip)
        command = reply['Command'] if self.last is not None and reply['Id'] > self.last else ''
        self.last = reply['Id']
        return command


def run(store, step=1.0):
    """Repeats a transfer of about 19 GB. Start, Pause, Resume and Stop all work."""
    while True:
        transfer(store, step)
        time.sleep(20 * step)


def transfer(store, step):
    new, old = Laptop(store, 'new', '192.0.2.20'), Laptop(store, 'old', '192.0.2.10')
    new.progress = {'FreeBytes': SPECS['new']['DiskFreeBytes']}
    new.report('waiting')
    total, files = sum(f[1] for f in FOLDERS), sum(f[2] for f in FOLDERS)
    old.progress = {'DoneBytes': 0, 'TotalBytes': total, 'DoneFiles': 0, 'TotalFiles': files, 'Rate': 0, 'Folder': '', 'Pass': 1}
    old.report('measuring', *[f'Checked C:\\Users\\Example\\{name}: {n} found, 0 already copied, {n} left to copy' for name, _, n in FOLDERS])
    command = old.report('ready')
    while command != 'start':
        if command == 'stop':
            old.report('stopped', 'Cancelled before copying')
            return
        time.sleep(step)
        new.report('waiting')
        command = old.report('ready')
    done, copied, tick = 0.0, 0, 0
    for name, size, count in FOLDERS:
        old.progress['Folder'] = f'C:\\Users\\Example\\{name}'
        old.report('copying', 'Copying ' + old.progress['Folder'])
        moved = 0.0
        while moved < size:
            time.sleep(step)
            tick += 1
            rate = max(8, 92 + 14 * math.sin(tick / 9) + random.uniform(-9, 9)) * MB
            moved = min(size, moved + rate)
            old.progress.update(Rate=rate, DoneBytes=done + moved, DoneFiles=int(copied + count * moved / size))
            new.progress['FreeBytes'] = SPECS['new']['DiskFreeBytes'] - done - moved
            new.report('waiting')
            command = old.report('copying')
            if command == 'pause':
                old.progress['Rate'] = 0
                command = old.report('paused')
                while command not in ('resume', 'stop'):
                    time.sleep(step)
                    new.report('waiting')
                    command = old.report('paused')
            if command == 'stop':
                old.progress['Rate'] = 0
                old.report('stopped', 'Stopped by you')
                return
        done, copied = done + size, copied + count
    old.progress.update(Rate=0, Folder='')
    old.report('verifying')
    time.sleep(3 * step)
    old.report('done', 'All folders sent')
    new.report('moving', 'Moving files into place')
    time.sleep(3 * step)
    new.report('done', 'Files are in place')
