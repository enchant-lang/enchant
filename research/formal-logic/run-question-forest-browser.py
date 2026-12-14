"""Warm the current prototype dossier, then run full and focused browser checks."""
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import urllib.request

P = Path(__file__).resolve().parent
R = P.parent.parent
E = P / 'evidence/question-forest'


def read(path):
    return json.loads(path.read_text())


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write(path, value):
    path.write_text(json.dumps(value, indent=2) + '\n')


pin = read(P / 'sdk-pin.json')
focused_only = sys.argv[1:] == ['--focused-only']
assert not sys.argv[1:] or focused_only
if focused_only:
    previous = read(E / 'full-browser-source-pin.json')
    assert previous['document_sha256'] == sha(P / 'ATLAS.ec.org')
    mutable = {'research/formal-logic/question-forest-browser.mjs',
               'research/formal-logic/run-question-forest-browser.py',
               'research/formal-logic/qualify-question-forest-dossier.py'}
    for name, digest in previous['source_sha256'].items():
        if name not in mutable:
            assert sha(R / name) == digest, 'full-audit input changed: ' + name
    assert read(E / 'full-browser-exit.json')['exit_code'] == 0
baseline = read(P / 'evidence/graph-consumers/dossier-qualification.json')
assert baseline['sdk_pin'] == pin
for name, digest in baseline['host_sources']['source_sha256'].items():
    # This is a local test helper, not code loaded by the live host. Its
    # positioned-click extension is covered by this new full browser run.
    if name == 'research/formal-logic/browser-driver.mjs':
        continue
    assert sha(R / name) == digest, 'host/full-audit source changed: ' + name
previous = read(P / 'evidence/term-forest-evaluation/dossier-qualification.json')
assert previous['status'] == 'passed' and previous['sdk_pin'] == pin
for name, digest in previous['source_pin']['source_sha256'].items():
    if name != 'research/formal-logic/ATLAS.ec.org':
        assert sha(R / name) == digest, 'retained 83-cell dependency changed: ' + name
kit = read(P / 'evidence/graph-consumers/kit-state.json')
for name, digest in kit['rendering_source_sha256'].items():
    assert sha(Path(kit['root']) / name) == digest, 'kit source changed: ' + name
commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=R, text=True).strip()
names = ['ATLAS.ec.org', 'QUESTION-FOREST.ec.org', 'QUESTION-FOREST-PLAN.ec.org', 'TERM-FOREST-RESOURCE-PLAN.ec.org',
         'src/formal/question-forest.bl', 'src/formal/term-forest.bl', 'question-forest-browser.mjs',
         'run-question-forest-browser.py', 'qualify-question-forest-dossier.py', 'story-audit.mjs', 'browser-driver.mjs']
sources = {}
for name in names:
    path = P / name
    relative = str(path.relative_to(R))
    assert subprocess.check_output(['git', 'show', commit + ':' + relative], cwd=R) == path.read_bytes()
    sources[relative] = sha(path)
write(E / 'dossier-source-pin.json', {'code_commit': commit, 'source_sha256': sources,
                                    'document_sha256': sha(P / 'ATLAS.ec.org'), 'sdk_pin': pin,
                                    'kit_state_sha256': sha(P / 'evidence/graph-consumers/kit-state.json')})
if not focused_only:
    write(E / 'full-browser-source-pin.json', read(E / 'dossier-source-pin.json'))
    (E / 'full-browser-exit.json').unlink(missing_ok=True)
raw = subprocess.check_output(['systemctl', '--user', 'show', 'work-enchant-formal-review.service',
                               '--property=ActiveState,SubState,ExecMainPID,MemoryMax'], text=True)
state = dict(line.split('=', 1) for line in raw.splitlines() if '=' in line)
assert state['ActiveState'] == 'active' and state['SubState'] == 'running' and state['MemoryMax'] == '2147483648'
assert state['ExecMainPID'] == baseline['host']['state']['ExecMainPID']
boots = [value.decode() for value in Path('/proc/' + state['ExecMainPID'] + '/cmdline').read_bytes().split(b'\0') if value.endswith(b'/boot.exs')]
assert boots == [pin['sdk'] + '/boot.exs']
with urllib.request.urlopen('http://127.0.0.1:24089/', timeout=60) as response:
    body = response.read()
    status = response.status
assert status == 200 and b'keep-the-question-attached-to-its-shared-terms' in body and b'FL-QUESTION-FOREST' in body
assert sha(P / 'ATLAS.ec.org') == read(E / 'dossier-source-pin.json')['document_sha256']
write(E / 'dossier-host.json', {'recorded_utc': datetime.now(timezone.utc).isoformat(), 'state': state,
      'live_process_sdk_boot': boots[0], 'same_service_as_preceding_full_audit': True,
      'document_sha256': sha(P / 'ATLAS.ec.org'), 'http': {'status': status, 'bytes': len(body),
      'sha256': hashlib.sha256(body).hexdigest(), 'new_preview_present': True}})
stages = [('focused', 'question-forest-browser.mjs', 'focused-browser', 300)]
if not focused_only:
    stages.append(('full', 'story-audit.mjs', 'full-browser', 900))
for stage, script, folder, ceiling in stages:
    command = ['systemd-run', '--user', '--quiet', '--collect', '--wait', '--pipe',
               '--working-directory=' + str(R), '--property=MemoryMax=2G', '--property=MemorySwapMax=0',
               '--property=RuntimeMaxSec=' + str(ceiling), '--property=KillMode=control-group',
               '/home/othman/.nix-profile/bin/node', str(P / script),
               'http://127.0.0.1:24089', str(E / folder)]
    write(E / (stage + '-browser-command.json'), command)
    (E / (stage + '-browser-memory-before.txt')).write_text(subprocess.check_output([R / 'scripts/bl-mem'], text=True))
    with (E / (stage + '-browser-checks.txt')).open('w') as stream:
        code = subprocess.run(command, cwd=R, stdout=stream, stderr=subprocess.STDOUT).returncode
    write(E / (stage + '-browser-exit.json'), {'exit_code': code})
    print(json.dumps({'stage': stage, 'browser_exit_code': code}), flush=True)
    if code:
        raise SystemExit(code)
