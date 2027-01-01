#!/usr/bin/env python3
"""Opt-in signed package acceptance, ONLY on a disposable GitHub-hosted Mac.

Install, replace, remove and install this run's fresh candidate only. Never
repair failed transactions, launch UI, or authorize services.
"""
from __future__ import annotations

import argparse
import errno
import json
import os
from pathlib import Path
import pty
import pwd
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid

import nightr_install as installer

ROOT = Path(__file__).resolve().parent.parent
LINK = Path('/usr/local/bin/nightr')
STATE = installer.GLOBAL_LOCK.parent
RECEIPTS = Path('/var/db/receipts')
LOCK_MODES = {'update.lock': 0o666, 'controller.lock': 0o666, 'installer-guard.lock': 0o600}
PREFERENCES = b'{"launch_at_login":false,"grace":731}\n'
UNTESTED = ['graphical Installer launch', 'guided setup Location prompt and Continue', 'helper/login authorization', 'version-changing update', 'reboot recovery',
            'nightr reinstall (requires a published release manifest)', 'Homebrew removal',
            'removal of registered services', 'Keychain credential retention',
            'setup --check with an authorized helper']


def run(arguments, *, timeout=60, env=None, allowed=(0,)):
    """Bound commands and preserve their last diagnostics, including failures."""
    try:
        result = subprocess.run([str(value) for value in arguments], capture_output=True,
                                text=True, timeout=timeout, env=env)
    except subprocess.TimeoutExpired as error:
        for output in (error.stdout, error.stderr):
            if output:
                print((output.decode(errors='replace') if isinstance(output, bytes) else output)[-16384:], file=sys.stderr)
        raise
    for output in (result.stdout, result.stderr):
        if output: print(output[-16384:], file=sys.stderr, flush=True)
    if result.returncode not in allowed:
        raise RuntimeError(f'{arguments[0]} exited {result.returncode}')
    return result


def require_disposable(opt_in):
    expected = {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted', 'RUNNER_OS': 'macOS'}
    if not opt_in or sys.platform != 'darwin' or any(os.environ.get(key) != value for key, value in expected.items()):
        raise RuntimeError('Refusing installation: explicit opt-in and a disposable GitHub-hosted macOS runner are required')
    # The Python coordinator uses HOME; Swift's offline Stop uses NSHomeDirectory(),
    # which can ignore HOME. Both must refer to the same fresh runner account.
    uid = os.getuid()
    home = pwd.getpwuid(uid).pw_dir
    if (uid == 0 or os.geteuid() != uid or not Path(home).is_absolute() or os.environ.get('HOME') != home or
            os.environ.get('CFFIXED_USER_HOME', home) != home):
        raise RuntimeError('Refusing installation: expected the nonroot runner and its real passwd HOME')


def assert_absent(path):
    try: path.lstat()
    except FileNotFoundError: return
    raise RuntimeError(f'Refusing existing Nightr state: {path}')


def require_no_receipts():
    # Query all receipts successfully: an unavailable receipt database is not
    # evidence of absence. Also refuse orphaned files under the receipt name.
    receipts = run(['/usr/sbin/pkgutil', '--pkgs']).stdout.splitlines()
    if not receipts:
        raise RuntimeError('Cannot verify an empty package receipt database')
    if any(name == 'ai.nightr' or name.startswith('ai.nightr.') for name in receipts):
        raise RuntimeError('Refusing existing Nightr package receipt')
    if any(entry.name.startswith('ai.nightr.') for entry in RECEIPTS.iterdir()):
        raise RuntimeError('Refusing existing Nightr receipt files')


def require_fresh_user():
    home = Path.home()
    config = Path(os.environ.get('XDG_CONFIG_HOME') or home / '.config')
    for path in (installer.state_directory(), home / 'Applications/Nightr.app',
                 home / 'Library/Preferences/ai.nightr.app.plist', home / 'Library/LaunchAgents/ai.nightr.agent.plist',
                 home / '.config/nosleep', config / 'nosleep',
                 home / '.local/bin/nightr', home / 'bin/nightr', *installer.STANDARD_CASKS):
        assert_absent(path)
    # Keep the real PATH and ownership query, including a custom Homebrew prefix.
    brew = shutil.which('brew')
    if brew:
        assert_absent(installer.homebrew_cask_directory(brew))


def require_quiet():
    for path in (Path('/var/db/ai.nightr.powerhelper'), Path('/Library/PrivilegedHelperTools/ai.nightr.powerhelper'),
                 Path('/Library/LaunchDaemons/ai.nightr.powerhelper.plist'), Path('/Library/LaunchAgents/ai.nightr.agent.plist')):
        assert_absent(path)
    # Check loaded jobs without connecting to or starting either service.
    for domain, label in [('system', 'ai.nightr.powerhelper'), (f'gui/{os.getuid()}', 'ai.nightr.agent')]:
        status = run(['/bin/launchctl', 'print', f'{domain}/{label}'], allowed=(113,))
        if f'Could not find service "{label}" in domain for ' not in status.stderr:
            raise RuntimeError(f'Cannot establish that {label} remains unloaded')
    if run(['/usr/bin/pgrep', '-x', 'NightrApp'], allowed=(0, 1)).returncode == 0:
        raise RuntimeError('Found an unexpected running Nightr desktop app')


def require_fresh():
    for path in (installer.APP, LINK, STATE, installer.INSTALL_GUARD, Path('/opt/homebrew/bin/nightr')):
        assert_absent(path)
    require_no_receipts()
    require_fresh_user()
    require_quiet()


def verify_root(path, mode=None, directory=False):
    metadata = path.lstat()
    correct_type = stat.S_ISDIR(metadata.st_mode) if directory else stat.S_ISREG(metadata.st_mode)
    if (metadata.st_uid != 0 or not correct_type or metadata.st_mode & 0o022 or
            (mode is not None and stat.S_IMODE(metadata.st_mode) != mode) or
            (not directory and metadata.st_nlink != 1)):
        raise RuntimeError(f'Unsafe installed ownership/type/mode: {path}')


def machine_locks():
    installer.assert_no_marker()
    verify_root(STATE, mode=0o755, directory=True)
    # No staged payloads, unfinished service authorizations or temporary
    # records may be silently cleared by the next installation.
    if {entry.name for entry in STATE.iterdir()} != LOCK_MODES.keys():
        raise RuntimeError('Expected only the retained machine locks in Nightr root state')
    identities = {}
    for name, mode in LOCK_MODES.items():
        metadata = (STATE / name).lstat()
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != 0 or metadata.st_nlink != 1 or stat.S_IMODE(metadata.st_mode) != mode:
            raise RuntimeError(f'Incorrect root lock type/owner/mode: {name}')
        identities[name] = (metadata.st_dev, metadata.st_ino)
    return identities


def cli_environment(home, scratch):
    env = {key: value for key, value in os.environ.items() if not key.startswith('COV_CORE_')}
    env.update(HOME=str(home), XDG_CONFIG_HOME=str(scratch / 'config'), XDG_STATE_HOME=str(scratch / 'state'),
               XDG_CACHE_HOME=str(scratch / 'cache'))
    return env


def verify_installation(team, version):
    if installer.verify_installed_receipt(team) != version:
        raise RuntimeError('Installed version differs from the candidate')
    locks = machine_locks()
    # Validate every payload entry's owner, including data and bundled Python.
    for path in [installer.APP, *installer.APP.rglob('*')]:
        metadata = path.lstat()
        if metadata.st_uid != 0 or (not path.is_symlink() and metadata.st_mode & 0o022):
            raise RuntimeError(f'Unsafe installed payload ownership/mode: {path}')
        if path.is_symlink() and not path.resolve().is_relative_to(installer.APP):
            raise RuntimeError(f'Installed payload symlink escapes the app: {path}')
    metadata = LINK.lstat()
    if (not stat.S_ISLNK(metadata.st_mode) or metadata.st_uid != 0 or
            os.readlink(LINK) != str(installer.APP / 'Contents/MacOS/nightr') or
            LINK.resolve(strict=True) != installer.APP / 'Contents/MacOS/nightr-native'):
        raise RuntimeError('The root-owned canonical command link is missing or different')
    verify_root(installer.INSTALL_GUARD, mode=0o755)
    with tempfile.TemporaryDirectory(prefix='nightr-acceptance-home-') as temporary:
        env = cli_environment(temporary, Path(temporary))
        if run([LINK, '--version'], env=env).stdout.strip() != version:
            raise RuntimeError('Installed CLI version differs from the candidate')
        if 'nightr' not in run([LINK, '--help'], env=env).stdout.lower():
            raise RuntimeError('Installed CLI help is missing')
        run([installer.APP / 'Contents/Resources/runtime/bin/python3', '-I', '-c',
             'import ssl; print(ssl.OPENSSL_VERSION)'], env=env)
    require_quiet()
    return locks


def wait_cli(pid, deadline):
    while True:
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            return os.waitstatus_to_exitcode(status)
        if time.monotonic() >= deadline:
            raise TimeoutError('Timed out waiting for nightr uninstall to exit')
        time.sleep(0.05)


def run_signed_uninstall(version, env):
    """Give the native launcher a controlling terminal for its foreground job."""
    owner = b'Did you install Nightr directly with Nightr.pkg? Type yes to confirm, or press Return to cancel.\n'
    removal = (f'Nightr {version} · signed package\nVerified the installation and its owner.\n'
               'Remove Nightr and its background services?\n'
               'Your settings and saved hotspot credentials will be kept. [y/N]\n').encode()
    deadline = time.monotonic() + 600
    pid, terminal = pty.fork()
    if pid == 0:
        try:
            os.execve(LINK, [str(LINK), 'uninstall'], env)
        finally:
            os._exit(127)
    output = b''
    claimed = confirmed = reaped = False
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([terminal], [], [], remaining)[0]:
                raise TimeoutError('Timed out during nightr uninstall')
            try:
                block = os.read(terminal, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not block:
                break
            output += block.replace(b'\r', b'')
            if len(output) > 65536:
                raise RuntimeError('Unexpectedly large nightr uninstall transcript')
            if re.search(rb'password(?: for [^:\n]+)?:', output, re.IGNORECASE):
                raise RuntimeError('Refusing a password prompt during nightr uninstall')
            # A manual installation without brew can ask the direct-owner
            # question first. Never queue answers for a later sudo prompt.
            if output.endswith(owner):
                if claimed or confirmed:
                    raise RuntimeError('Unexpected repeated installation owner prompt')
                claimed = True
            elif output.endswith(b'[y/N]\n'):
                if confirmed or not output.endswith(removal):
                    raise RuntimeError('Unexpected removal confirmation or package owner')
                confirmed = True
            else:
                continue
            if os.write(terminal, b'yes\n') != 4:
                raise RuntimeError('Could not send the uninstall confirmation')
        code = wait_cli(pid, deadline)
        reaped = True
        # Cancellation is also a zero exit from the public command.
        if code != 0 or not confirmed or b'Nightr removed.' not in output:
            raise RuntimeError(f'Unconfirmed nightr uninstall (exit {code})')
    finally:
        try:
            if not reaped:
                # Let the native launcher interrupt and reap its own separate
                # installer group (120s cleanup). Never retry the transaction.
                try: os.kill(pid, signal.SIGTERM)
                except ProcessLookupError: pass
                try: wait_cli(pid, time.monotonic() + 125)
                except TimeoutError:
                    try: os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError: pass
                    wait_cli(pid, time.monotonic() + 5)
        finally:
            os.close(terminal)
            if output:
                print(output[-16384:].decode(errors='replace'), file=sys.stderr, flush=True)


def removed_link_status(original):
    try: current = LINK.lstat()
    except FileNotFoundError: return 'removed'
    # FixedCommandLink deliberately leaves this exact dangling link in an
    # unprotected (e.g. Intel Homebrew) prefix. Never unlink it ourselves.
    parents = [parent.lstat() for parent in LINK.parents]
    if (not os.path.samestat(original, current) or not stat.S_ISLNK(current.st_mode) or current.st_uid != 0 or
            os.readlink(LINK) != str(installer.APP / 'Contents/MacOS/nightr') or
            not all(stat.S_ISDIR(item.st_mode) for item in parents) or
            all(item.st_uid == 0 and not item.st_mode & 0o022 for item in parents)):
        raise RuntimeError('Unexpected command link after removal')
    return 'original canonical link retained in writable prefix'


def verify_preferences(config, env, *, installed):
    if not stat.S_ISREG(config.lstat().st_mode) or config.read_bytes() != PREFERENCES:
        raise RuntimeError('The synthetic Nightr preferences changed')
    if installed:
        settings = json.loads(run([LINK, 'config', '--show'], env=env).stdout)
        if settings.get('launch_at_login') is not False or settings.get('grace') != 731:
            raise RuntimeError('Installed Nightr did not read the retained preferences')
        require_quiet()


def stop_receipt():
    directory = installer.state_directory()
    for name in ('installation.json', 'install-request.json', 'runtime/controller.sock', 'runtime/state.json'):
        assert_absent(directory / name)
    # Offline Stop on a never-started controller invalidates pending Starts
    # without manufacturing a controller journal.
    marker = directory / 'runtime/stop.json'
    info = marker.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or
            stat.S_IMODE(info.st_mode) != 0o600 or not 0 < info.st_size <= 128):
        raise RuntimeError('Expected a private durable Stop receipt')
    return uuid.UUID(json.loads(marker.read_bytes()))


def remove_candidate(version, env, locks, report):
    require_fresh_user()
    if LINK.resolve(strict=True) != installer.APP / 'Contents/MacOS/nightr-native':
        raise RuntimeError('The installed command does not resolve to the verified native executable')
    original = LINK.lstat()
    report['uninstallCommand'] = 'nightr uninstall'
    run_signed_uninstall(version, env)
    for path in (installer.APP, installer.INSTALL_GUARD):
        assert_absent(path)
    require_no_receipts()
    if machine_locks() != locks:
        raise RuntimeError('Machine lock identity changed during removal')
    report['commandLinkAfterRemoval'] = removed_link_status(original)
    require_quiet()
    return stop_receipt()


def capture_install_log(report):
    """Best-effort diagnostics only; never replace an install failure or repair it."""
    report['installerLogTail'] = ''
    try:
        result = run(['/usr/bin/sudo', '-n', '/usr/bin/tail', '-n', '400', '/var/log/install.log'], timeout=15)
        report['installerLogTail'] = result.stdout[-16384:]
    except Exception as error:
        if isinstance(error, subprocess.TimeoutExpired) and error.stdout:
            partial = error.stdout.decode(errors='replace') if isinstance(error.stdout, bytes) else error.stdout
            report['installerLogTail'] = partial[-16384:]
        report['installerLogDiagnosticError'] = f'{type(error).__name__}: {error}'[-4096:]


def accept(args, report):
    require_disposable(args.disposable_github_runner)
    require_fresh()
    report['preflight'] = 'passed; no existing Nightr state'
    run([sys.executable, ROOT / 'scripts/verify_release.py', '--current-candidate', '--dmg', args.dmg,
         '--team-id', args.team_id, '--version', args.version], timeout=600)
    report['artifactVerification'] = 'passed'
    report['locationSigning'] = 'passed'
    with tempfile.TemporaryDirectory(prefix='nightr-acceptance-') as temporary:
        with installer.mounted_dmg(args.dmg, Path(temporary)) as mount:
            package = mount / 'Nightr.pkg'
            installer.verify_package(package, args.team_id)
            # Check again after potentially lengthy artifact verification. Ignore
            # any cached sudo ticket: the CLI will authorize in its own PTY.
            require_fresh()
            run(['/usr/bin/sudo', '-n', '-k', '-v'], timeout=15)
            report['passwordlessSudo'] = 'passed'

            def install(stage, original=None):
                report[stage] = 'started'
                try:
                    run(['/usr/bin/sudo', '-n', '/usr/sbin/installer', '-verboseR', '-dumplog', '-pkg', package, '-target', '/'], timeout=600)
                except Exception:
                    capture_install_log(report)
                    raise
                current = verify_installation(args.team_id, args.version)
                if original is not None and current != original:
                    raise RuntimeError(f'Machine lock identity changed during {stage}')
                return current

            try:
                locks = install('freshInstall')
                report['freshInstall'] = 'passed'

                # Only the current candidate checks registration before querying
                # the helper. Keep this out of the shared baseline verifier.
                report['setupCheckWithoutHelper'] = 'started'
                with tempfile.TemporaryDirectory(prefix='nightr-check-home-') as home:
                    check = run([LINK, 'setup', '--check'], env=cli_environment(home, Path(home)),
                                timeout=15, allowed=(0, 1))
                guidance = 'Nightr setup needs attention. Run `nightr setup` to authorize the power helper.'
                if check.returncode != 1 or check.stdout.strip() != guidance:
                    raise RuntimeError('Unexpected setup status without a registered power helper')
                require_quiet()
                report['setupCheckWithoutHelper'] = 'passed'

                install('samePackageReinstall', locks)
                report['samePackageReinstall'] = 'passed'

                report['guardedUninstall'] = 'started'
                env = cli_environment(Path.home(), Path(temporary))
                env.pop('SUDO_ASKPASS', None)
                env['SUDO_PROMPT'] = 'Password: '
                config = Path(env['XDG_CONFIG_HOME']) / 'nosleep/config.json'
                config.parent.mkdir(parents=True, mode=0o700)
                config.write_bytes(PREFERENCES)
                verify_preferences(config, env, installed=True)
                stop = remove_candidate(args.version, env, locks, report)
                verify_preferences(config, env, installed=False)
                report['guardedUninstall'] = 'passed'

                # This is the same verified PKG on the same read-only mount.
                # The CLI repair command requires a public versioned manifest.
                install('installAfterRemoval', locks)
                verify_preferences(config, env, installed=True)
                if stop_receipt() != stop:
                    raise RuntimeError('The durable Stop changed during reinstallation')
                report['installAfterRemoval'] = 'passed'
                report['retainedPreferences'] = report['retainedMachineLocks'] = report['retainedStop'] = 'passed'
            except Exception as error:
                # Preserve the primary failure before mount cleanup can fail.
                report['error'] = f'{type(error).__name__}: {error}'[-16384:]
                raise
    report['status'] = 'passed_limited_acceptance'
    report['helperStatus'] = 'unloaded; setup --check reported attention required'
    report['loginAgentStatus'] = 'unloaded'
    report['desktopAppStatus'] = 'closed after command-line installation'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-github-runner', action='store_true')
    parser.add_argument('--dmg', type=Path, required=True)
    parser.add_argument('--team-id', required=True)
    parser.add_argument('--version', required=True)
    parser.add_argument('--report', type=Path, required=True)
    args = parser.parse_args(argv)
    if not re.fullmatch(r'0\.[0-9]+\.[0-9]+', args.version) or not re.fullmatch(r'[A-Z0-9]{10}', args.team_id):
        parser.error('A stable version and genuine Developer ID team are required')
    report = {'schemaVersion': 1, 'status': 'failed', 'version': args.version,
              'commit': os.environ.get('GITHUB_SHA'), 'runID': os.environ.get('GITHUB_RUN_ID'),
              'locationSigning': 'untested', 'locationPrompt': 'untested',
              'freshInstall': 'untested', 'samePackageReinstall': 'untested',
              'setupCheckWithoutHelper': 'untested',
              'guardedUninstall': 'untested', 'installAfterRemoval': 'untested',
              'retainedPreferences': 'untested', 'retainedMachineLocks': 'untested', 'retainedStop': 'untested',
              'untested': UNTESTED}
    try:
        accept(args, report)
    except Exception as error:
        failure = f'{type(error).__name__}: {error}'[-16384:]
        if 'error' in report and report['error'] != failure:
            report['cleanupError'] = failure
        else:
            report['error'] = failure
        print(report['error'], file=sys.stderr)
        return 1
    finally:
        # Reports never clear failed root markers or delete installed state.
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    return 0


if __name__ == '__main__': raise SystemExit(main())
