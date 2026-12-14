"""Warm and inspect the mathematical selection update on the qualified host."""
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import subprocess
import urllib.request

P = Path(__file__).resolve().parent
R = P.parent.parent
E = P / 'evidence/graph-selection-model'


def read(path):
    return json.loads(path.read_text())


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write(path, value):
    path.write_text(json.dumps(value, indent=2) + '\n')


pin = read(P / 'sdk-pin.json')
baseline = read(P / 'evidence/graph-consumers/dossier-qualification.json')
assert baseline['sdk_pin'] == pin
for name, digest in baseline['host_sources']['source_sha256'].items():
    assert sha(R / name) == digest, 'host changed: ' + name
commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=R, text=True).strip()
names = ['ATLAS.ec.org', 'GRAPH-SELECTION-MODEL.ec.org', 'graph-selection-browser.mjs',
         'run-graph-selection-browser.py', 'qualify-graph-selection-dossier.py', 'browser-driver.mjs']
sources = {}
for name in names:
    path = P / name
    relative = str(path.relative_to(R))
    assert subprocess.check_output(['git', 'show', commit + ':' + relative], cwd=R) == path.read_bytes()
    sources[relative] = sha(path)
write(E / 'dossier-source-pin.json', {'code_commit': commit, 'source_sha256': sources,
                                    'document_sha256': sha(P / 'ATLAS.ec.org'), 'sdk_pin': pin})
raw = subprocess.check_output(['systemctl', '--user', 'show', 'work-enchant-formal-review.service',
                               '--property=ActiveState,SubState,ExecMainPID,MemoryMax'], text=True)
state = dict(line.split('=', 1) for line in raw.splitlines() if '=' in line)
assert state['ActiveState'] == 'active' and state['SubState'] == 'running'
assert state['MemoryMax'] == '2147483648' and state['ExecMainPID'] == baseline['host']['state']['ExecMainPID']
boots = [value.decode() for value in Path('/proc/' + state['ExecMainPID'] + '/cmdline').read_bytes().split(b'\0') if value.endswith(b'/boot.exs')]
assert boots == [pin['sdk'] + '/boot.exs']
with urllib.request.urlopen('http://127.0.0.1:24089/', timeout=60) as response:
    body = response.read()
    status = response.status
assert status == 200 and b'seven general lemmas, five fixture theorems and four rejection controls' in body
assert sha(P / 'ATLAS.ec.org') == read(E / 'dossier-source-pin.json')['document_sha256']
write(E / 'dossier-host.json', {'recorded_utc': datetime.now(timezone.utc).isoformat(),
      'state': state, 'live_process_sdk_boot': boots[0], 'same_service_as_full_audit': True,
      'document_sha256': sha(P / 'ATLAS.ec.org'), 'http': {'status': status, 'bytes': len(body),
      'sha256': hashlib.sha256(body).hexdigest(), 'selection_counts_present': True}})
command = ['systemd-run', '--user', '--quiet', '--collect', '--wait', '--pipe',
           '--working-directory=' + str(R), '--property=MemoryMax=2G', '--property=MemorySwapMax=0',
           '--property=RuntimeMaxSec=300', '--property=KillMode=control-group',
           '/home/othman/.nix-profile/bin/node', str(P / 'graph-selection-browser.mjs'),
           'http://127.0.0.1:24089', str(E / 'browser-audit')]
write(E / 'browser-command.json', command)
(E / 'browser-memory-before.txt').write_text(subprocess.check_output([R / 'scripts/bl-mem'], text=True))
with (E / 'browser-checks.txt').open('w') as stream:
    code = subprocess.run(command, cwd=R, stdout=stream, stderr=subprocess.STDOUT).returncode
write(E / 'browser-exit.json', {'exit_code': code})
print(json.dumps({'browser_exit_code': code}))
raise SystemExit(code)
