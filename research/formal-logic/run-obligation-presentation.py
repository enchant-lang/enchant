"""Obligation and premise dossier execution and actual browser checks on its selected SDK."""
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

P = Path(__file__).resolve().parent
R = P.parent.parent
E = P / 'evidence/obligation-presentation'
C = P / 'evidence/obligation-integration'
I = P / 'evidence/managed-integration'
E.mkdir(exist_ok=True)
O = P / 'evidence/observation-semantics'
K = E / 'kit-state.json'
def read(path):
    return json.loads(path.read_text())
def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()
def write(path, value):
    path.write_text(json.dumps(value, indent=2) + '\n')

stage = sys.argv[1]
assert stage in ('inputs', 'cells', 'check', 'browser', 'focused')
pin = read(P / 'sdk-pin.json')
code = read(C / 'qualification.json')
assert code['status'] == 'passed' and code['sdk_pin'] == pin
parent = read(P / 'evidence/scalar-integration/qualification.json')
assert parent['status'] == 'passed' and parent['sdk_pin'] == code['baseline_sdk_pin']
assert read(C / 'promotion.json')['selected'] == pin
assert read(E / 'research/qualification.json')['sdk_pin'] == pin
assert read(E / 'research/capture-exit.json')['exit_code'] == 0
compatibility = read(C / 'previous-scalar-readers-qualification.json')
assert compatibility['status'] == 'passed' and compatibility['sdk_pin'] == pin
assert sha(Path(pin['sdk']) / 'artifact.json') == pin['descriptor_sha256']
kit = read(K)
for name, digest in kit['rendering_source_sha256'].items():
    assert sha(Path(kit['root']) / name) == digest
commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=R, text=True).strip()
sources = [*(P / 'src').rglob('*.bl'), P / 'ATLAS.ec.org', P / 'sdk-pin.json', Path(__file__),
           P / 'obligation-dossier-inputs-check.bl', P / 'obligation-browser.mjs', P / 'story-audit.mjs',
           P / 'browser-driver.mjs', P / 'dossier-local.css', P / 'presentation.css', P / 'review-serve.bl', *(P / 'dossier').rglob('*.bl'), *(P / 'dossier').glob('*.js'), K, P / 'NUMERIC-IMPLEMENTATION.ec.org', P / 'SEMANTICS.ec.org', P / 'FLOOR-MODULUS-MODEL.ec.org',
           P / 'evidence/floor-modulus-model/qualification.json', C / 'qualification.json',
           C / 'previous-scalar-readers-qualification.json', C / 'promotion.json', I / 'qualification.json',
           P / 'evidence/numeric-semantics/qualification.json', P / 'RETAINED-REQUEST-IMPLEMENTATION.ec.org',
           P / 'RETAINED-REQUEST-PLAN.ec.org', P / 'TERM-FLOOR-MODULUS-MODEL.ec.org', P / 'WORD-INTEGRATION.ec.org', P / 'WORD-PROFILE-PLAN.ec.org', P / 'SCALAR-INTEGRATION.ec.org', P / 'SCALAR-TEXT-DOMAIN.ec.org', P / 'POST-SCALAR-ROADMAP.ec.org', P / 'STRING-REPRESENTATION-REVIEW.ec.org', P / 'VACUITY-SEMANTICS-REVIEW.ec.org',
           P / 'FINITE-FEASIBILITY-PROTOTYPE.ec.org', P / 'FINITE-OBLIGATION-PROTOTYPE.ec.org', P / 'GRAPH-INTEGER-PROTOTYPE.ec.org', P / 'evidence/string-representation-review/source-review.json',
           P / 'evidence/word-envelope-model/qualification.json', P / 'WORD-ENVELOPE-MODEL.ec.org',
           P / 'elements/word-answer-evidence.ec.org', E / 'research/qualification.json', E / 'research/capture-exit.json',
           *(P / 'evidence/obligation-dossier-cases').glob('*.json'),
           P / 'evidence/graph-search-prototype/qualification.json', P / 'evidence/graph-choice-prototype/qualification.json',
           P / 'evidence/choice-extension-model/qualification.json', P / 'proposals/wide-theory-request-interface.ec.org']
digests = {}
for source in sorted(sources):
    name = str(source.relative_to(R))
    body = source.read_bytes()
    assert subprocess.check_output(['git', 'show', commit + ':' + name], cwd=R) == body
    digests[name] = hashlib.sha256(body).hexdigest()
snapshot = {'code_commit': commit, 'source_sha256': digests, 'sdk_pin': pin,
            'kit_state_sha256': sha(K), 'document_sha256': sha(P / 'ATLAS.ec.org')}

def run(name, command, runtime=None):
    (E / (name + '-exit.json')).unlink(missing_ok=True)
    write(E / (name + '-source-pin.json'), snapshot)
    write(E / (name + '-command.json'), command)
    (E / (name + '-memory-before.txt')).write_text(subprocess.check_output([R / 'scripts/bl-mem'], text=True))
    started = time.monotonic()
    try:
        with (E / (name + '-checks.txt')).open('w') as stream:
            result = subprocess.run(command, cwd=R, stdout=stream, stderr=subprocess.STDOUT).returncode
    finally:
        if runtime:
            shutil.rmtree(runtime)
    write(E / (name + '-exit.json'), {'exit_code': result, 'runtime_retired': not runtime or not runtime.exists(),
          'elapsed_seconds': time.monotonic() - started, 'document_sha256': sha(P / 'ATLAS.ec.org')})
    print(json.dumps({'stage': name, 'exit_code': result}), flush=True)
    if result:
        raise SystemExit(result)

if stage in ('inputs', 'cells', 'check'):
    runtime = Path(tempfile.mkdtemp(prefix='formal-managed-dossier-'))
    imports = [str(P / 'src'), str(P / 'dossier'), str(Path(kit['root']) / 'bl-org-dossier/kit'),
               str(Path(kit['root']) / 'codebase-review/kit'),
               str(Path(kit['root']) / 'research-elements/kit')]
    request = [pin['sdk'] + '/bin/bl', '--cold']
    for path in imports:
        request += ['-p', path]
    request += (['run', str(P / 'obligation-dossier-inputs-check.bl')] if stage == 'inputs'
                else ['doc', 'run', str(P / 'ATLAS.ec.org')])
    if stage == 'check':
        request.append('--check')
    command = ['systemd-run', '--user', '--quiet', '--collect', '--wait', '--pipe', '--expand-environment=no',
               '--unit=work-formal-obligation-dossier-' + stage + '-' + pin['engine_fingerprint'][:12],
               '--working-directory=' + str(R), '--property=MemoryMax=4G', '--property=MemorySwapMax=0',
               '--property=RuntimeMaxSec=1200', '--property=KillMode=control-group',
               '--setenv=XDG_RUNTIME_DIR=' + str(runtime), 'env', '-u', 'BEAM_LISP_PATH',
               '-u', 'ENCHANT_FORMAL_WORKER', '-u', 'ENCHANT_Z3_LIBRARY',
               'BEAM_LISP_PATH=' + ':'.join(imports), *request]
    run('dossier-' + stage, command, runtime)
else:
    assert read(E / 'dossier-check-exit.json')['exit_code'] == 0
    assert read(E / 'dossier-check-exit.json')['document_sha256'] == snapshot['document_sha256']
    for name, digest in read(E / 'dossier-check-source-pin.json')['source_sha256'].items():
        # Browser assertions and this orchestrator are not executable cell
        # dependencies. Their actual versions are bound by each browser pin.
        if name not in ('research/formal-logic/obligation-browser.mjs',
                        'research/formal-logic/story-audit.mjs',
                        'research/formal-logic/run-obligation-presentation.py',
                        'research/formal-logic/src/formal/review-host.bl'):
            assert sha(R / name) == digest
    browser_tools = read(O / 'browser-tools.json')
    for name, tool in browser_tools.items():
        assert Path(tool['executable']).is_file()
        assert subprocess.check_output(['nix-store', '--query', '--hash', tool['package']], text=True).strip() == tool['nar_hash']
    write(E / 'browser-tools.json', browser_tools)
    raw = subprocess.check_output(['systemctl', '--user', 'show', 'work-enchant-formal-review.service',
                                   '--property=ActiveState,SubState,ExecMainPID,MemoryMax'], text=True)
    state = dict(line.split('=', 1) for line in raw.splitlines() if '=' in line)
    assert state['ActiveState'] == 'active' and state['SubState'] == 'running' and state['MemoryMax'] == '2147483648'
    boots = [x.decode() for x in Path('/proc/' + state['ExecMainPID'] + '/cmdline').read_bytes().split(b'\0') if x.endswith(b'/boot.exs')]
    process_kit = [x.decode().split('=', 1)[1] for x in Path('/proc/' + state['ExecMainPID'] + '/environ').read_bytes().split(b'\0')
                   if x.startswith(b'FORMAL_REVIEW_KIT_ROOT=')]
    assert boots == [pin['sdk'] + '/boot.exs'] and process_kit == [kit['root']]
    responses = {}
    for name, url in (('local', 'http://127.0.0.1:24089/'), ('tailnet', 'https://work.tailcb5318.ts.net:18100/')):
        with urllib.request.urlopen(url, timeout=60) as response:
            body, status = response.read(), response.status
        assert status == 200 and b'a-byte-can-carry-its-meaning-across-both-solvers' in body
        assert b'cell-story-word-request' in body and b'graph-source-cursors' in body
        responses[name] = {'url': url, 'status': status, 'bytes': len(body), 'sha256': hashlib.sha256(body).hexdigest()}
    write(E / 'dossier-host.json', {'recorded_utc': datetime.now(timezone.utc).isoformat(), 'state': state,
          'sdk_boot': boots[0], 'kit_root': process_kit[0], 'document_sha256': snapshot['document_sha256'], 'responses': responses})
    stages = [('focused-browser', 'obligation-browser.mjs', 300)]
    if stage == 'browser':
        stages.append(('full-browser', 'story-audit.mjs', 900))
    for name, script, ceiling in stages:
        command = ['systemd-run', '--user', '--quiet', '--collect', '--wait', '--pipe',
                   '--unit=work-formal-obligation-dossier-' + name + '-' + pin['engine_fingerprint'][:12],
                   '--working-directory=' + str(R), '--property=MemoryMax=2G', '--property=MemorySwapMax=0',
                   '--property=RuntimeMaxSec=' + str(ceiling), '--property=KillMode=control-group',
                   '--setenv=FORMAL_BROWSER_EXECUTABLE=' + browser_tools['chromium']['executable'],
                   browser_tools['node']['executable'], str(P / script), 'http://127.0.0.1:24089', str(E / name)]
        run(name, command)
