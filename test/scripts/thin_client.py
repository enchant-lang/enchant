#!/usr/bin/env python3
"""A bl command is a thin client: its context is its own, a VM's lifetime is not.

Exercises the real launcher and VMs in a private runtime directory:

  checkout (./bin/bl, an own VM per project)
    - one argv (`--root DOC run probe.bl` from KIT) resolves the same files cold
      and warm;
    - the VM started for a command is not in the client's session or process tree,
      and idles out after the implicit default (`--idle 900`);
    - BL_DAEMON is retired: any value warns and changes nothing; `--cold`
      starts no VM;
    - a `serve` client stopped with SIGTERM (systemd stop) stops its server and
      frees its port, and the VM keeps running.

  shared (the checkout's SDK selection, `SDK/bin/bl --share-vm`)
    - with no shared VM a client waits --attach-timeout and exits 75, starting
      nothing;
    - an explicit owner (`realm start --foreground`, what a service runs) serves
      every client; the same argv resolves as it does cold;
    - a `serve` client stopped with SIGTERM frees its port;
    - `--warm` starts the shared VM fully detached (own session, its own
      bl-shared-<build> scope), never inside the client.

Run under a process-tree cap; every VM it starts is stopped.
"""
import argparse
import json
import os
import re
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time

parser = argparse.ArgumentParser()
parser.add_argument('--root', default=Path(__file__).resolve().parents[2], type=Path)
parser.add_argument('--port', default=24971, type=int, help='first of three free TCP ports')
parser.add_argument('--skip-shared', action='store_true')
args = parser.parse_args()
launcher = str(args.root.resolve() / 'bin/bl')
results = {}

PROBE = '''(File/write! (first (BeamLisp/argv))
  (pr-str {:cwd (BeamLisp/cwd)
           :project (:name (bl.cli/project-value))
           :project-root (bl.util/project-root)
           :relative (bl.util/resolve "data.txt")}))
'''
SERVE = '''(ns kit.serve (:require [web]))
(web/serve {:port (bl.serve/port 4000) :log :off
            :plug (fn [conn] (web/text conn "served"))})
'''


def check(label, condition, detail=''):
    results[label] = bool(condition)
    print(f"{'ok  ' if condition else 'FAIL'} {label} {detail}", file=sys.stderr, flush=True)
    if not condition:
        raise AssertionError(f'{label}: {detail}')


with tempfile.TemporaryDirectory(prefix='bl-thin-client-') as scratch:
    base = Path(scratch)
    runtime = base / 'runtime'
    runtime.mkdir(mode=0o700)
    kit, doc = base / 'kit', base / 'doc'
    kit.mkdir()
    doc.mkdir()
    (kit / 'probe.bl').write_text(PROBE)
    (kit / 'serve.bl').write_text(SERVE)
    (kit / 'env.bl').write_text('{:name "kit"}')
    (doc / 'env.bl').write_text('{:name "doc-project"}')
    env = {**os.environ, 'XDG_RUNTIME_DIR': str(runtime), 'XDG_STATE_HOME': str(base / 'state'),
           'XDG_CACHE_HOME': os.environ.get('XDG_CACHE_HOME', str(base / 'cache'))}
    for knob in ('BL_CHECKOUT_COLD', 'BL_DAEMON', 'BL_WARM', 'BL_ATTACH_TIMEOUT', 'BL_DAEMON_IDLE_SECONDS'):
        env.pop(knob, None)
    marker = f'XDG_RUNTIME_DIR={runtime}'.encode() + b'\0'

    def run(program, *argv, cwd=kit, extra=None, timeout=600):
        return subprocess.run([program, *argv], cwd=cwd, env={**env, **(extra or {})},
                              text=True, capture_output=True, timeout=timeout)

    def owned_vms():
        found = []
        for proc in Path('/proc').iterdir():
            if not proc.name.isdigit():
                continue
            try:
                if marker in (proc / 'environ').read_bytes():
                    argv0 = (proc / 'cmdline').read_bytes().split(b'\0')[0]
                    if Path(os.fsdecode(argv0)).name in {'beam.smp', 'beam'}:
                        found.append(int(proc.name))
            except (FileNotFoundError, ProcessLookupError, PermissionError):
                pass
        return found

    def stat(pid):
        fields = Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()
        return {'ppid': int(fields[1]), 'pgrp': int(fields[2]), 'sid': int(fields[3])}

    def cmdline(pid):
        return Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\0')

    def cgroup(pid):
        text = Path(f'/proc/{pid}/cgroup').read_text()
        return next((l[3:] for l in text.splitlines() if l.startswith('0::')), '')

    def stop_all():
        for pid in owned_vms():
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        deadline = time.monotonic() + 10
        while owned_vms() and time.monotonic() < deadline:
            time.sleep(0.1)
        for pid in owned_vms():
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def answers(port):
        try:
            with socket.create_connection(('127.0.0.1', port), timeout=0.5):
                return True
        except OSError:
            return False

    def wait_for(predicate, seconds):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if predicate():
                return True
            time.sleep(0.2)
        return predicate()

    def serve_and_terminate(program, port, label, *flags):
        client = subprocess.Popen([program, *flags, 'serve', 'serve.bl', '--port', str(port)], cwd=kit,
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            check(f'{label}: the server answers', wait_for(lambda: answers(port), 300), f'port {port}')
            vms = owned_vms()
            client.send_signal(signal.SIGTERM)  # what `systemctl stop` sends a service
            client.wait(timeout=30)
            check(f'{label}: SIGTERM on the client frees the port', wait_for(lambda: not answers(port), 15))
            check(f'{label}: the VM outlives the cancelled command', all(Path(f'/proc/{p}').exists() for p in vms))
        finally:
            if client.poll() is None:
                client.kill()

    def probe(program, out, *flags, cwd=kit, extra=None):
        r = run(program, *flags, '--root', str(doc), 'run', 'probe.bl', '--', str(out), cwd=cwd, extra=extra)
        check(f'probe {flags} exits 0', r.returncode == 0, r.stderr[-2000:])
        return out.read_text()

    def fields(text):
        return dict(re.findall(r':([a-z-]+) "([^"]*)"', text))

    expected = {'cwd': str(kit.resolve()), 'project': 'doc-project', 'project-root': str(doc.resolve()),
                'relative': f'{kit.resolve()}/data.txt'}
    try:
        # ── checkout: cold and own VM ────────────────────────────────────────
        cold = probe(launcher, base / 'cold.edn', '--cold')
        check('cold resolves against the client cwd, --root picks the project',
              fields(cold) == expected, cold)
        own = probe(launcher, base / 'own.edn')
        check('own VM resolves exactly as cold', own == cold, own)
        vms = owned_vms()
        check('a VM was started for the command', len(vms) >= 1, vms)
        vm = vms[0]
        me = stat(os.getpid())
        check('the VM is not in the client session', stat(vm)['sid'] not in (me['sid'], os.getpid()), stat(vm))
        check('the VM is not a child of the client', stat(vm)['ppid'] != os.getpid())
        argv = cmdline(vm)
        idle = argv[argv.index(b'--idle') + 1] if b'--idle' in argv else None
        check('the implicit VM idles out after 900 s', idle == b'900', argv[-12:])
        group = cgroup(vm)
        if Path(f'/run/user/{os.getuid()}/systemd/private').exists():
            check('the VM runs in its own scope', Path(group).name.endswith('.scope'), group)
        results['checkout_vm_cgroup'] = group

        serve_and_terminate(launcher, args.port, 'own VM serve')
        stop_all()

        r = run(launcher, '--cold', 'eval', '(println (System/pid))', extra={'BL_DAEMON': 'off'})
        check('BL_DAEMON=off is retired: it warns', 'BL_DAEMON is no longer read' in r.stderr, r.stderr[-500:])
        check('--cold runs', r.returncode == 0, r.stderr[-2000:])
        check('--cold starts no VM', owned_vms() == [], owned_vms())
        r = run(launcher, '--cold', 'eval', '1', extra={'BL_DAEMON_ROOT': '/x'})
        check('a retired knob is warned about', 'BL_DAEMON_ROOT is no longer read' in r.stderr, r.stderr[-500:])
        stop_all()

        # ── shared: the checkout's SDK selection ─────────────────────────────
        sdk = run(launcher, 'eval', '(println (System/get_env "BL_SDK_PRODUCT"))').stdout.strip().splitlines()
        stop_all()
        sdk = next((Path(l) for l in sdk if l.startswith('/nix/store/')), None)
        current = sdk and (sdk / 'image/priv/std/bl/cli.bl').is_file() \
            and 'in-context' in (sdk / 'image/priv/std/bl/cli.bl').read_text()
        if args.skip_shared or not current:
            results['shared'] = f'skipped (SDK {sdk} {"is current" if current else "predates this change"})'
        else:
            bl = str(sdk / 'bin/bl')
            # No owner: wait, then a distinct exit; nothing is started.
            started = time.monotonic()
            r = run(bl, '--share-vm', '--attach-timeout', '2', 'eval', '(println 1)')
            check('no shared VM: exit 75', r.returncode == 75, (r.returncode, r.stderr[-1500:]))
            check('no shared VM: it waited the timeout', time.monotonic() - started >= 2)
            check('no shared VM: the message names the owner', 'realm start' in r.stderr, r.stderr[-800:])
            check('no shared VM: nothing was started', owned_vms() == [], owned_vms())

            # An explicit owner, as a service runs it.
            owner = subprocess.Popen([bl, '--share-vm', 'realm', 'start', '--foreground', '--idle', '0'],
                                     cwd=base, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                r = run(bl, '--share-vm', '--attach-timeout', '300', 'eval', '(println (System/pid))')
                check('an owner serves the client', r.returncode == 0, r.stderr[-1500:])
                served = next(int(l) for l in r.stdout.split() if l.isdigit())
                check('the client ran in the owner\'s VM', served in owned_vms() and len(owned_vms()) == 1,
                      (served, owned_vms(), owner.pid))
                shared = probe(bl, base / 'shared.edn', '--share-vm')
                check('shared VM resolves exactly as cold', shared == cold, shared)
                serve_and_terminate(bl, args.port + 1, 'shared VM serve', '--share-vm')
            finally:
                owner.send_signal(signal.SIGTERM)
                try:
                    owner.wait(timeout=60)
                except subprocess.TimeoutExpired:
                    owner.kill()
                stop_all()

            # A policy that allows a start: detached, never the client's.
            r = run(bl, '--share-vm', '--warm', 'eval', '(println (System/pid))')
            check('--warm starts a shared VM and runs there', r.returncode == 0, r.stderr[-1500:])
            vm = next(int(l) for l in r.stdout.split() if l.isdigit())
            check('the started VM outlives its client', Path(f'/proc/{vm}').exists())
            check('the started VM is in its own session', stat(vm)['sid'] not in (me['sid'], os.getpid()))
            group = cgroup(vm)
            if Path(f'/run/user/{os.getuid()}/systemd/private').exists():
                check('the started VM is a bl-shared scope', Path(group).name.startswith('bl-shared-'), group)
            argv = cmdline(vm)
            check('the started shared VM idles out after 900 s',
                  b'--idle' in argv and argv[argv.index(b'--idle') + 1] == b'900', argv[-12:])
            stop_all()
        print(json.dumps(results), flush=True)
    finally:
        stop_all()
