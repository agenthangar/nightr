#!/usr/bin/env python3
"""Disposable GitHub-hosted macOS acceptance of a real signed managed upgrade.

Never run on a developer Mac.
Candidate acquisition uses authenticated workflow artifacts and sudo uses its
no-prompt option. The controller and menu check requires separate opt-in.
"""
from __future__ import annotations

import argparse
import errno
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import pty
import pwd
import re
import select
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import uuid

import check_installer as checks
from install_lab_candidate import cdhash

UNTESTED = ['public HTTPS acquisition', 'Homebrew execution', 'controller finish-update/resume', 'desktop UI relaunch',
            'helper/login authorization', 'rollback/reboot recovery']
HANDOFF_SETTINGS = {'launch_at_login': False, 'battery_protection': False, 'forever': True, 'lock': False}
INSTALL_LOG = Path('/var/log/install.log')


def require_runner(opt_in):
    checks.require_disposable(opt_in)
    uid = os.getuid()
    home = Path(pwd.getpwuid(uid).pw_dir)
    if uid == 0 or os.geteuid() != uid or os.environ.get('HOME') != str(home) or Path.home() != home:
        raise RuntimeError('Acceptance requires the real nonroot runner UID and passwd HOME')
    return home


def load_candidate(manifest_path, image, version):
    if manifest_path.is_symlink() or not manifest_path.is_file() or manifest_path.stat().st_size > 1024 * 1024:
        raise RuntimeError('Candidate manifest must be a bounded regular file')
    data = checks.installer.validate_manifest(json.loads(manifest_path.read_text()))
    if data['version'] != version:
        raise RuntimeError('Candidate version differs from the required acceptance version')
    if image.is_symlink() or not image.is_file() or image.stat().st_size != data['asset']['size']:
        raise RuntimeError('Retained candidate size/type differs from its manifest')
    if checks.installer._sha256(image) != data['asset']['sha256']:
        raise RuntimeError('Retained candidate checksum differs from its manifest')
    return data


def candidate_download(candidates):
    """The sole acquisition substitute: exact URLs, bounded retained bytes."""
    def download(url, target, maximum):
        if url not in candidates:
            raise RuntimeError('Unexpected acquisition URL; no network fallback is permitted')
        image = candidates[url]
        total = 0
        with image.open('rb') as source, Path(target).open('wb') as output:
            while block := source.read(1024 * 1024):
                total += len(block)
                if total > maximum:
                    raise RuntimeError('Retained candidate exceeds the production download limit')
                output.write(block)
        return total
    return download


def owned_private(path, directory=False):
    metadata = path.lstat()
    kind = stat.S_ISDIR(metadata.st_mode) if directory else stat.S_ISREG(metadata.st_mode)
    if not kind or metadata.st_uid != os.getuid() or stat.S_IMODE(metadata.st_mode) != (0o700 if directory else 0o600):
        raise RuntimeError(f'Incorrect nonroot private state ownership/type/mode: {path.name}')
    if not directory and metadata.st_nlink != 1:
        raise RuntimeError('Private state must have one link')


class NoPromptSubprocess:
    """Module-local proxy; signature checks and every subprocess still execute."""
    def __init__(self, module, report):
        self.module = module
        self.report = report

    def __getattr__(self, name):
        return getattr(subprocess, name)

    def run(self, arguments, **kwargs):
        arguments = [str(value) for value in arguments]
        if arguments and arguments[0] == '/usr/bin/sudo':
            if arguments == ['/usr/bin/sudo', '-v'] and self.report.get('managedUpgrade') == 'started':
                return subprocess.run(['/usr/bin/sudo', '-n', '-v'], **kwargs)
            if arguments[:2] != ['/usr/bin/sudo', '--']:
                raise RuntimeError('Unexpected production sudo prefix')
            command = arguments[2:]
            if (len(command) == 5 and command[0] == '/usr/sbin/installer' and
                    command[1] == '-pkg' and command[3:] == ['-target', '/']):
                request = self.module.state_directory() / 'install-request.json'
                owned_private(request)
                if request.stat().st_size > 16384:
                    raise RuntimeError('Managed request exceeds the production size limit')
                data = json.loads(request.read_text())
                identity = self.module.current_process_identity()
                if (data.get('schemaVersion') != 1 or data.get('owner') != identity or data.get('packagePath') != command[2] or
                        data.get('version') != self.report['finalVersion'] or data.get('originalVersion') != self.report['baselineVersion'] or
                        data.get('operation') != 'install' or data.get('teamID') != self.report['teamID']):
                    raise RuntimeError('Managed request does not bind this nonroot process and upgrade')
                uuid.UUID(data['transaction'])
                self.report['requestProvenance'] = {'uid': identity['uid'], 'pid': identity['pid'],
                                                     'transaction': data['transaction'], 'verified': True}
            elif (len(command) == 3 and command[0] == str(self.module.INSTALL_GUARD) and
                  command[1] == 'finish' and command[2] == self.report.get('requestProvenance', {}).get('transaction')):
                pass
            else:
                raise RuntimeError('Unexpected privileged target or transaction; acceptance stops')
            arguments.insert(1, '-n')
        try:
            return subprocess.run(arguments, **kwargs)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            for output in (error.stdout, error.stderr):
                if output:
                    print((output.decode(errors='replace') if isinstance(output, bytes) else output)[-16384:], file=sys.stderr)
            raise


def verify_user_state(module, baseline, final, result, report):
    directory = module.state_directory()
    owned_private(directory, directory=True)
    for name in ['installation.json', 'package.lock']:
        owned_private(directory / name)
    owned_private(directory / 'packages', directory=True)
    if (result != module.read_record() or result['owner'] != 'direct' or result['version'] != final['version'] or
            result['teamID'] != final['teamID'] or result['artifactSHA256'] != final['asset']['sha256']):
        raise RuntimeError('The actual ownership record does not describe the managed upgrade')
    for manifest in [baseline, final]:
        cached = directory / 'packages' / manifest['asset']['name']
        owned_private(cached)
        if cached.stat().st_size != manifest['asset']['size'] or module._sha256(cached) != manifest['asset']['sha256']:
            raise RuntimeError('Actual rollback or upgraded cache does not match its manifest')
    checks.assert_absent(directory / 'install-request.json')
    if not report.get('requestProvenance', {}).get('verified'):
        raise RuntimeError('No actual managed request was observed')
    # Reacquire all three production locks after the update releases them.
    with module.installation_lock() as held:
        if not isinstance(held, module.PackageLockHandle) or not held.held:
            raise RuntimeError('Machine update lock was not reacquired')
        with module.global_installation_lock(required=True, path=module.CONTROLLER_LOCK):
            pass
    report['userState'] = 'verified nonroot record, old/new cache digests, removed request, reacquirable locks'


def check_controller_exclusion(package, baseline, report):
    """Exercise the uncoordinated PKG path with only a synthetic controller lock."""
    report['unmanagedUpgrade'] = 'checking live-controller exclusion'
    checks.installer.verify_package(package, baseline['teamID'])
    # Only this invocation's output and new log entries can establish the cause.
    # Keep unrelated system log contents out of the acceptance report.
    fd = os.open(checks.installer.CONTROLLER_LOCK, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as controller, INSTALL_LOG.open('rb') as log:
        fcntl.flock(controller, fcntl.LOCK_SH | fcntl.LOCK_NB)
        log.seek(0, os.SEEK_END)
        result = checks.run(['/usr/bin/sudo', '-n', '/usr/sbin/installer', '-verboseR', '-dumplog',
                             '-pkg', package, '-target', '/'], timeout=600, allowed=(0, 1))
        if result.returncode != 1:
            raise RuntimeError('An uncoordinated upgrade unexpectedly bypassed the live controller lock')
        evidence = '\n'.join((result.stdout, result.stderr, log.read(1024 * 1024).decode(errors='replace')))
        if not re.search(r'(?m)\bpreinstall: Nightr installer guard refused the operation: liveController\s*$', evidence):
            raise RuntimeError('Installer failed without a confirmed liveController refusal in preinstall')
    # A refusal must leave the original payload and receipt intact and no marker.
    checks.verify_installation(baseline['teamID'], baseline['version'])
    report['unmanagedUpgrade'] = 'preinstall refused liveController; verified unchanged baseline and absent marker'


def running_apps():
    result = subprocess.run(['/usr/bin/pgrep', '-x', 'NightrApp'], capture_output=True, text=True, timeout=5)
    if result.returncode not in (0, 1):
        raise RuntimeError('Cannot enumerate the installed desktop processes')
    return {int(pid) for pid in result.stdout.split()}


def wait_for_apps(count):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        apps = running_apps()
        if len(apps) == count:
            return apps
        time.sleep(0.1)
    raise RuntimeError(f'Expected {count} installed Nightr process(es)')


def check_owner(runtime, *, enabled=False, stop_id=None):
    # Darwin SOL_LOCAL / LOCAL_PEERPID identifies the actual socket owner.
    with socket.socket(socket.AF_UNIX) as peer:
        peer.settimeout(3)
        peer.connect(str(runtime / 'controller.sock'))
        pid = peer.getsockopt(0, 2)
    run = checks.installer.run
    args = run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'args='], stdout_only=True).strip()
    if args != f'{checks.installer.APP}/Contents/MacOS/NightrApp --controller-only --after-update':
        raise RuntimeError('Unexpected managed controller process')
    # Never emit the status payload: it can include activity observations.
    reply = json.loads(run([checks.LINK, 'status', '--json'], stdout_only=True))
    status = reply.get('status') or {}
    state = status.get('state', {})
    if (reply.get('version') != 1 or reply.get('error') or status.get('holding') is not False
            or status.get('sample', {}).get('setupReady') is not False
            or state.get('desiredEnabled') is not enabled or state.get('pause') != ('setup' if enabled else 'stopped')
            or state.get('lastStopID') != stop_id or state.get('powerRestorationPending') is not False
            or any(status.get('settings', {}).get(k) is not v for k, v in HANDOFF_SETTINGS.items())):
        raise RuntimeError('Unexpected protection, setup, Stop or login state after handoff')
    for lock in (checks.installer.CONTROLLER_LOCK, runtime / 'controller.lock'):
        with lock.open('rb') as gate:
            try:
                fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            raise RuntimeError('Controller ownership lock is not held')
    return pid


def check_installed_handoff(module, observer, report):
    # Keep service registration excluded until *both* processes have retired.
    # The shared record lock permits controller startup, unlike the installer's
    # exclusive package gate. Open for writing so cleanup can promote this
    # same record lock without closing or reopening the inode.
    with checks.installer.GLOBAL_LOCK.open('r+b') as gate:
        fcntl.lockf(gate, fcntl.LOCK_SH | fcntl.LOCK_NB)
        observe_handoff(module, observer, report, gate)


def retire_visible_handoff(module, gate):
    # As in package removal, fence new controller starts before retiring the
    # current owner. A visible window can appear before its startup connects.
    deadline = time.monotonic() + 5
    while True:
        try:
            fcntl.lockf(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError as error:
            if time.monotonic() >= deadline:
                raise RuntimeError('Could not acquire the exclusive update gate for signed handoff cleanup') from error
            time.sleep(0.05)
    module.coordinate('prepare-update')
    installer = checks.installer
    with installer.global_installation_lock(required=True, path=installer.CONTROLLER_LOCK, identify=True):
        # This internal command requires clean Off and only closes the app.
        module.coordinate('close-for-removal')
        wait_for_apps(0)
        checks.require_quiet()
        module.coordinate('check-update-recovery')


def observe_handoff(module, observer, report, gate):
    runtime = module.state_directory() / 'runtime'
    run = checks.installer.run
    expected = cdhash(checks.installer.APP)
    checks.require_quiet()
    checks.assert_absent(runtime / 'state.json')
    # Use the actual baseline's deferred command after installation and
    # verification have released all locks. This fresh account starts Off.
    try:
        # A failed identity check or lost finish reply can still leave a
        # controller running. Retire it before releasing the registration gate.
        module.coordinate('finish-update')
        first = check_owner(runtime)
        if running_apps() != {first}:
            raise RuntimeError('The headless handoff opened an unexpected desktop')
        run([observer, expected, first])
        try:
            run([checks.LINK, 'start', '--forever'])
            if check_owner(runtime, enabled=True) != first:
                raise RuntimeError('The live Start changed controller ownership')
        finally:
            run([checks.LINK, 'stop'])
        stop_id = json.loads((runtime / 'stop.json').read_text())
        uuid.UUID(stop_id)
        if check_owner(runtime, stop_id=stop_id) != first:
            raise RuntimeError('Live Stop was not acknowledged by the same owner')
    finally:
        module.coordinate('prepare-update')
        wait_for_apps(0)
        checks.require_quiet()
    module.coordinate('check-update-recovery')
    try:
        module.coordinate('finish-update')
        second = check_owner(runtime, stop_id=stop_id)
        if first == second or running_apps() != {second}:
            raise RuntimeError('Managed restart did not replace the stopped controller')
        run([observer, expected, second])
        # A separate, argument-free Launch Services open like the published
        # updater's. No Settings offer is issued by this headless coordinator.
        run(['/usr/bin/open', '-n', '-g', checks.installer.APP])
        apps = wait_for_apps(2)
        if second not in apps:
            raise RuntimeError('The visible app displaced the controller')
        menu, = apps - {second}
        run([observer, expected, second, menu])
        if check_owner(runtime, stop_id=stop_id) != second or running_apps() != apps:
            raise RuntimeError('Desktop launch changed controller ownership or Stop')
    except Exception as error:
        # The finally block still has to retire any launched app. Preserve a
        # failed assertion in the report even if retirement also fails.
        report['handoffVerificationError'] = f'{type(error).__name__}: {error}'[-4096:]
        raise
    finally:
        retire_visible_handoff(module, gate)
    state = json.loads((runtime / 'state.json').read_text())
    if (state.get('lastStopID') != stop_id or state.get('desiredEnabled') is not False or state.get('pause') != 'stopped'
            or json.loads((runtime / 'stop.json').read_text()) != stop_id):
        raise RuntimeError('Desktop retirement lost the durable Stop')
    report['signedHandoff'] = dict(cdhash=expected, firstOwner=first, replacementOwner=second, menu=menu,
                                   initialIntent='off', startPause='setup', liveStop='passed', durableStop='passed',
                                   visibleWindow='passed', serviceExclusion='passed', cleanup='passed')
    report['untested'] = [item for item in UNTESTED if item not in ('controller finish-update/resume', 'desktop UI relaunch')]
    report['untested'] += ['enabled resume with a registered helper', 'Settings updater initiating desktop relaunch']


def verify_handoff(args, module, report):
    home = require_runner(args.disposable_github_runner)
    checks.assert_absent(home / 'Library/Preferences/ai.nightr.app.plist')
    checks.require_quiet()
    with tempfile.TemporaryDirectory(prefix='nightr-handoff-') as temp:
        observer = Path(temp) / 'observe'
        checks.run(['/usr/bin/xcrun', 'swiftc', checks.ROOT / 'scripts/observe_handoff.swift', '-o', observer],
                   env=dict(os.environ, MACOSX_DEPLOYMENT_TARGET='13.0'), timeout=120)
        checks.run(['/usr/bin/defaults', 'write', 'ai.nightr.app', 'AutomaticallyDownloadUpdates', '-bool', 'false'])
        config = Path(temp) / 'nosleep/config.json'
        config.parent.mkdir(mode=0o700)
        config.write_text(json.dumps(HANDOFF_SETTINGS))
        previous = os.environ.get('XDG_CONFIG_HOME')
        os.environ['XDG_CONFIG_HOME'] = temp
        try:
            check_installed_handoff(module, observer, report)
        finally:
            if previous is None:
                del os.environ['XDG_CONFIG_HOME']
            else:
                os.environ['XDG_CONFIG_HOME'] = previous


def accept(args, report):
    home = require_runner(args.disposable_github_runner)
    if not sys.stdin.isatty():
        raise RuntimeError('The managed coordinator requires a real PTY')
    checks.require_fresh()
    checks.assert_absent(home / 'Library/Application Support/Nightr')
    baseline = load_candidate(args.baseline_manifest, args.baseline_dmg, args.baseline_version)
    final = load_candidate(args.final_manifest, args.final_dmg, args.final_version)
    if checks.installer.version_key(baseline['version']) >= checks.installer.version_key(final['version']):
        raise RuntimeError('Final candidate must be newer than baseline')
    report.update(baselineVersion=baseline['version'], finalVersion=final['version'])
    if baseline['teamID'] != args.team_id or final['teamID'] != args.team_id:
        raise RuntimeError('Candidate signing team differs from the independently configured team')
    report['teamID'] = args.team_id
    checks.run(['/usr/bin/sudo', '-n', '/usr/bin/true'])
    for manifest, image in [(baseline, args.baseline_dmg), (final, args.final_dmg)]:
        checks.run([sys.executable, checks.ROOT / 'scripts/verify_release.py', '--dmg', image,
                    '--team-id', manifest['teamID'], '--version', manifest['version']], timeout=600)
    report['artifactVerification'] = 'passed both retained signed DMGs and manifests'
    with tempfile.TemporaryDirectory(prefix='nightr-baseline-') as temporary:
        with checks.installer.mounted_dmg(args.baseline_dmg, Path(temporary)) as mount:
            checks.installer.verify_package(mount / 'Nightr.pkg', baseline['teamID'])
            report['baselineInstall'] = 'started'
            checks.run(['/usr/bin/sudo', '-n', '/usr/sbin/installer', '-verboseR', '-pkg', mount / 'Nightr.pkg', '-target', '/'], timeout=600)
    checks.verify_installation(baseline['teamID'], baseline['version'])
    report['baselineInstall'] = 'passed'
    with tempfile.TemporaryDirectory(prefix='nightr-locked-upgrade-') as temporary:
        with checks.installer.mounted_dmg(args.final_dmg, Path(temporary)) as mount:
            check_controller_exclusion(mount / 'Nightr.pkg', baseline, report)
    # Only execute the module from the now verified root-owned signed baseline.
    path = checks.installer.APP / 'Contents/Resources/libexec/nightr_install.py'
    spec = importlib.util.spec_from_file_location('nightr_signed_baseline_installer', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.download = candidate_download({baseline['asset']['url']: args.baseline_dmg,
                                          final['asset']['url']: args.final_dmg})
    module.subprocess = NoPromptSubprocess(module, report)
    baseline = module.validate_manifest(baseline)
    final = module.validate_manifest(final)
    report['baselineAdoption'] = 'started'
    with module.installation_lock(), tempfile.TemporaryDirectory(prefix='nightr-adopt-') as temporary:
        adopted = module.adopt_direct(baseline, Path(temporary), explicit_claim=True)
    if adopted['version'] != baseline['version'] or adopted['owner'] != 'direct':
        raise RuntimeError('Actual baseline adoption failed')
    report['baselineAdoption'] = 'passed explicit production adoption'
    if args.desktop:
        module.latest_manifest = lambda _: final
        with module.user_package_lock(), tempfile.TemporaryDirectory(prefix='nightr-stage-') as temporary:
            temporary = Path(temporary)
            if module.desktop_operation('desktop-check', temporary, None) != {'state': 'available', 'version': final['version']}:
                raise RuntimeError('Desktop check did not discover the verified candidate')
            for stage in ['desktop-stage', 'desktop-cached']:
                if module.desktop_operation(stage, temporary, final['version']) != {'state': 'ready', 'version': final['version']}:
                    raise RuntimeError('Desktop update was not staged and recovered')
        report['desktopStage'] = 'passed'
    deferred = []
    report['managedUpgrade'] = 'started'
    with module.installation_lock() as held, tempfile.TemporaryDirectory(prefix='nightr-upgrade-') as temporary:
        if not isinstance(held, module.PackageLockHandle) or not held.held:
            raise RuntimeError('Managed upgrade requires the actual machine update lock')
        if args.desktop:
            result = module.desktop_update(final, Path(temporary), held, deferred)
        else:
            result = module.perform('update', final, Path(temporary), global_lock_held=held, resume_after_unlock=deferred)
    if deferred != ['finish-update']:
        raise RuntimeError('Expected production controller resume was not deferred')
    report['deferredActions'] = deferred
    checks.verify_installation(final['teamID'], final['version'])
    verify_user_state(module, baseline, final, result, report)
    report['managedUpgrade'] = f"passed {baseline['version']} to {final['version']}; protected finish completed"
    if args.verify_handoff:
        verify_handoff(args, module, report)
    report['status'] = 'passed_limited_acceptance'


def run_pty(command, timeout=1800):
    master, slave = pty.openpty()
    process = None
    tail = b''
    try:
        process = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
                                   env={key: value for key, value in os.environ.items() if not key.startswith('COV_CORE_')})
        os.close(slave)
        slave = -1
        deadline = time.monotonic() + timeout
        while True:
            if time.monotonic() >= deadline:
                raise TimeoutError('Disposable upgrade acceptance exceeded its outer deadline; do not retry or clear pending state. ' + tail[-16384:].decode(errors='replace'))
            if select.select([master], [], [], min(1, max(0, deadline - time.monotonic())))[0]:
                try: block = os.read(master, 8192)
                except OSError as error:
                    if error.errno != errno.EIO: raise
                    break
                if not block: break
                tail = (tail + block)[-65536:]
                sys.stderr.buffer.write(block)
                sys.stderr.buffer.flush()
            elif process.poll() is not None:
                break
        return process.wait(timeout=10), tail.decode(errors='replace')
    finally:
        if process is not None and process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try: process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=5)
        os.close(master)
        if slave >= 0: os.close(slave)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-github-runner', action='store_true')
    parser.add_argument('--team-id', required=True, help='Independent expected Developer ID team (not derived from candidate manifests)')
    parser.add_argument('--baseline-version', default='0.0.0')
    parser.add_argument('--final-version', default='0.1.0')
    parser.add_argument('--desktop', action='store_true', help='Stage and install using the signed desktop updater')
    parser.add_argument('--verify-handoff', action='store_true', help='Observe the signed controller and visible app after desktop staging')
    for name in ['baseline-manifest', 'baseline-dmg', 'final-manifest', 'final-dmg', 'report']:
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--_worker', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    report = {'schemaVersion': 1, 'status': 'failed', 'baselineInstall': 'untested', 'managedUpgrade': 'untested',
              'commit': os.environ.get('GITHUB_SHA'), 'runID': os.environ.get('GITHUB_RUN_ID'), 'untested': UNTESTED}
    try:
        if args.verify_handoff and not args.desktop:
            raise RuntimeError('--verify-handoff requires --desktop')
        if not re.fullmatch(r'[A-Z0-9]{10}', args.team_id):
            raise RuntimeError('A configured 10-character Developer ID team is required')
        require_runner(args.disposable_github_runner)
        if args._worker:
            accept(args, report)
        else:
            # Replace stale evidence before spawning; a timeout cannot inherit a
            # previous run's successful stage claims.
            args.report.parent.mkdir(parents=True, exist_ok=True)
            args.report.write_text(json.dumps(report, indent=2) + '\n')
            code, tail = run_pty([sys.executable, str(Path(__file__).resolve()), *(argv if argv is not None else sys.argv[1:]), '--_worker'])
            if args.report.is_file(): report = json.loads(args.report.read_text())
            if code != 0:
                report['diagnosticTail'] = tail[-16384:]
                raise RuntimeError(f'Disposable PTY worker exited {code}')
            if report.get('status') != 'passed_limited_acceptance':
                raise RuntimeError('Worker did not produce a successful limited-acceptance report')
            if args.verify_handoff and any(report.get('signedHandoff', {}).get(key) != 'passed'
                                           for key in ('liveStop', 'durableStop', 'visibleWindow', 'serviceExclusion', 'cleanup')):
                raise RuntimeError('Missing signed handoff evidence')
    except Exception as error:
        report['status'] = 'failed'
        report['error'] = f'{type(error).__name__}: {error}'[-16384:]
        print(report['error'], file=sys.stderr)
        return 1
    finally:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    return 0


if __name__ == '__main__': raise SystemExit(main())
