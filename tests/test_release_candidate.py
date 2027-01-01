"""Candidate contracts; installation is mocked, signing proof uses temp ad-hoc code."""
import contextlib
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import stat
import subprocess
import sys
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
import check_installer as acceptance
import build_release as build
import watch_signed_candidate as candidate_watch


@pytest.fixture(autouse=True)
def block_live_candidate_commands(monkeypatch):
    # These tests replace the disposable-host gates, including on real Macs.
    # A new stage or missed mock must never fork the installed CLI or run sudo.
    def forbidden(*args, **kwargs):
        pytest.fail('Unexpected real candidate command')
    monkeypatch.setattr(acceptance, 'pty', SimpleNamespace(fork=forbidden))
    monkeypatch.setattr(acceptance, 'run', forbidden)
    monkeypatch.setattr(acceptance.installer, 'run', forbidden)


@pytest.mark.skipif(sys.platform != 'darwin', reason='requires AppKit and iconutil')
def test_standalone_release_icon_renderer(tmp_path):
    build.render_app_icon(tmp_path)
    assert (tmp_path / 'Nightr.icns').read_bytes().startswith(b'icns')
    assert not (tmp_path / 'render-nightr-icon').exists()


@pytest.mark.parametrize("head,conclusion", [("approved", "success"), ("approved", "failure"), ("other", "success")])
def test_signing_watcher_requires_success_on_exact_merge(monkeypatch, head, conclusion):
    run = dict(id=42, head_sha=head, head_branch="main", path=".github/workflows/release.yml",
               event="workflow_dispatch", html_url="https://example.test/run/42")
    replies = iter([dict(run, status="in_progress"), dict(run, status="completed", conclusion=conclusion)])
    monkeypatch.setattr(candidate_watch, "urlopen", lambda *args, **kwargs: io.BytesIO(json.dumps(next(replies)).encode()))
    monkeypatch.setattr(candidate_watch.time, "sleep", lambda seconds: None)
    if head != "approved":
        with pytest.raises(SystemExit, match="does not match"):
            candidate_watch.watch(42, "approved")
    else:
        assert candidate_watch.watch(42, "approved") == (0 if conclusion == "success" else 1)


def test_cli_alias_survives_payload_copy_inside_the_bundle(tmp_path):
    app = tmp_path / 'Nightr.app'
    macos = app / 'Contents/MacOS'
    macos.mkdir(parents=True)
    (macos / 'nightr-native').write_bytes(b'fixture native executable')
    build.create_cli_alias(macos)
    copied = tmp_path / 'payload/Nightr.app'
    shutil.copytree(app, copied, symlinks=True)
    for bundle in (app, copied):
        alias = bundle / 'Contents/MacOS/nightr'
        assert alias.is_symlink()
        assert os.readlink(alias) == 'nightr-native'
        assert alias.resolve() == bundle / 'Contents/MacOS/nightr-native'


@pytest.mark.parametrize("defect", ["none", "development", "daemon", "agent", "app", "controller", "helper"])
def test_signed_service_generation_binds_jobs_and_binary_slices(tmp_path, monkeypatch, defect):
    swift = Path("Sources/NightrPowerProtocol/PowerServiceBuild.swift")
    (tmp_path / swift).parent.mkdir(parents=True)
    shutil.copyfile(ROOT / swift, tmp_path / swift)
    jobs = {"daemon": ("LaunchDaemons", "ai.nightr.powerhelper.plist"),
            "agent": ("LaunchAgents", "ai.nightr.agent.plist")}
    (tmp_path / "packaging").mkdir()
    for _, name in jobs.values():
        shutil.copyfile(ROOT / "packaging" / name, tmp_path / "packaging" / name)
    build_id = build.stamp_service_build(tmp_path)
    assert '"' + build_id + '"' in (tmp_path / swift).read_text()
    app = tmp_path / "Nightr.app"
    contents = app / "Contents"
    for kind, (folder, name) in jobs.items():
        directory = contents / "Library" / folder
        directory.mkdir(parents=True)
        source = ROOT if defect == kind else tmp_path
        shutil.copyfile(source / "packaging" / name, directory / name)
    build.write_app_info(app, "0.1.6", "TESTTEAM00", "fixture",
                         "nightr-v2-development" if defect == "development" else build_id)
    wrong = {"app": "NightrApp", "controller": "nightr-native", "helper": "nightr-powerhelper"}.get(defect)
    def thin(command):
        assert command[0] == "/usr/bin/lipo" and command[2] == "-thin" and command[4] == "-output"
        expected = command[1].name != wrong or command[3] != "x86_64"
        command[5].write_bytes(build_id.encode() if expected else b"obsolete")
    monkeypatch.setattr(build.verify_release.nightr_install, "run", thin)
    if defect == "none":
        assert build.verify_release.verify_service_build(app) == build_id
    else:
        with pytest.raises(ValueError, match="build"):
            build.verify_release.verify_service_build(app)


@pytest.mark.skipif(sys.platform != 'darwin', reason='macOS codesign structure check')
def test_cli_alias_allows_strict_bundle_sealing_without_script_signatures(tmp_path):
    # Ad-hoc, temporary copies only: no private identity, Keychain change, launch,
    # Gatekeeper override, or notarization claim.
    app = tmp_path / 'Fixture.app'
    macos = app / 'Contents/MacOS'
    macos.mkdir(parents=True)
    for name in ('Fixture', 'nightr-native'):
        # Copy bytes, not the system binary's protected filesystem flags.
        shutil.copyfile('/usr/bin/true', macos / name)
        (macos / name).chmod(0o755)
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'ai.nightr.test.fixture', 'CFBundleExecutable': 'Fixture',
        'CFBundlePackageType': 'APPL', 'CFBundleVersion': '1',
    }))
    build.create_cli_alias(macos)
    for path in (macos / 'nightr-native', app):
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none', str(path)],
                       check=True, capture_output=True, text=True, timeout=30)
    copied = tmp_path / 'payload/Fixture.app'
    shutil.copytree(app, copied, symlinks=True)
    for path in (app, copied):
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', '--all-architectures', str(path)],
                       check=True, capture_output=True, text=True, timeout=30)


@pytest.mark.parametrize('opt_in,platform,markers', [
    (False, 'darwin', {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted', 'RUNNER_OS': 'macOS'}),
    (True, 'linux', {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted', 'RUNNER_OS': 'macOS'}),
    (True, 'darwin', {}),
    (True, 'darwin', {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'self-hosted', 'RUNNER_OS': 'macOS'}),
])
def test_install_refuses_unsafe_hosts(monkeypatch, opt_in, platform, markers):
    monkeypatch.setattr(acceptance.sys, 'platform', platform)
    for key in ['GITHUB_ACTIONS', 'RUNNER_ENVIRONMENT', 'RUNNER_OS']:
        monkeypatch.delenv(key, raising=False)
    for key, value in markers.items(): monkeypatch.setenv(key, value)
    with pytest.raises(RuntimeError, match='Refusing installation'):
        acceptance.require_disposable(opt_in)


@pytest.mark.parametrize('uid,euid,home,fixed', [
    (0, 0, '/runner', '/runner'), (501, 0, '/runner', '/runner'),
    (501, 501, '/sandbox', '/runner'), (501, 501, '/runner', '/sandbox'),
])
def test_candidate_requires_real_nonroot_runner_home(monkeypatch, uid, euid, home, fixed):
    monkeypatch.setattr(acceptance.sys, 'platform', 'darwin')
    monkeypatch.setattr(acceptance.pwd, 'getpwuid', lambda _: SimpleNamespace(pw_dir='/runner'))
    monkeypatch.setattr(acceptance.os, 'getuid', lambda: uid)
    monkeypatch.setattr(acceptance.os, 'geteuid', lambda: euid)
    for key, value in dict(GITHUB_ACTIONS='true', RUNNER_ENVIRONMENT='github-hosted', RUNNER_OS='macOS',
                           HOME=home, CFFIXED_USER_HOME=fixed).items():
        monkeypatch.setenv(key, value)
    with pytest.raises(RuntimeError, match='real passwd HOME'):
        acceptance.require_disposable(True)


@pytest.mark.parametrize('existing', [
    'Library/Application Support/Nightr', 'Applications/Nightr.app', 'Library/LaunchAgents/ai.nightr.agent.plist',
    'Library/Preferences/ai.nightr.app.plist', '.config/nosleep', 'xdg/nosleep', 'standard/nightr', 'custom/nightr',
])
def test_candidate_refuses_existing_user_or_cask_state(monkeypatch, tmp_path, existing):
    monkeypatch.setenv('HOME', str(tmp_path))
    monkeypatch.setenv('XDG_CONFIG_HOME', str(tmp_path / 'xdg'))
    monkeypatch.setattr(acceptance.installer, 'STANDARD_CASKS', (tmp_path / 'standard/nightr',))
    monkeypatch.setattr(acceptance.shutil, 'which', lambda name: '/synthetic/brew')
    monkeypatch.setattr(acceptance.installer, 'homebrew_cask_directory', lambda brew: tmp_path / 'custom/nightr')
    entry = tmp_path / existing
    entry.parent.mkdir(parents=True)
    entry.symlink_to(tmp_path / 'missing')
    with pytest.raises(RuntimeError, match='Refusing existing'):
        acceptance.require_fresh_user()
    assert entry.is_symlink()


def test_existing_state_is_never_removed(tmp_path):
    path = tmp_path / 'state'
    path.symlink_to(tmp_path / 'missing')
    with pytest.raises(RuntimeError, match='Refusing existing'):
        acceptance.assert_absent(path)
    assert path.is_symlink()


def test_receipt_query_failure_cannot_mean_fresh(monkeypatch):
    monkeypatch.setattr(acceptance, 'assert_absent', lambda path: None)
    monkeypatch.setattr(acceptance, 'run', lambda *a, **kw: (_ for _ in ()).throw(RuntimeError('receipt database failed')))
    with pytest.raises(RuntimeError, match='receipt database failed'): acceptance.require_fresh()


def test_existing_receipt_is_refused(monkeypatch):
    monkeypatch.setattr(acceptance, 'assert_absent', lambda path: None)
    monkeypatch.setattr(acceptance, 'run', lambda *a, **kw: SimpleNamespace(stdout='com.apple.example\nai.nightr.package\n'))
    with pytest.raises(RuntimeError, match='existing Nightr package receipt'): acceptance.require_fresh()


def test_candidate_refuses_orphaned_receipts(monkeypatch, tmp_path):
    monkeypatch.setattr(acceptance, 'RECEIPTS', tmp_path)
    monkeypatch.setattr(acceptance, 'run', lambda *a: SimpleNamespace(stdout='com.apple.example\n'))
    (tmp_path / 'ai.nightr.package.bom').touch()
    with pytest.raises(RuntimeError, match='receipt files'):
        acceptance.require_no_receipts()


@pytest.mark.parametrize('failure', [None, 'ai.nightr.powerhelper', 'ai.nightr.agent', 'desktop'])
def test_candidate_checks_inactive_services_and_closed_desktop(monkeypatch, failure):
    monkeypatch.setattr(acceptance, 'assert_absent', lambda path: None)
    calls = []
    def run(command, *, allowed):
        calls.append(command[-1])
        if command[0] == '/bin/launchctl':
            assert command[1] == 'print' and allowed == (113,)
            label = command[-1].split('/')[-1]
            if label == failure:
                return SimpleNamespace(stderr='Could not find service "unrelated" in domain for system')
            return SimpleNamespace(stderr=f'Could not find service "{label}" in domain for system')
        assert command == ['/usr/bin/pgrep', '-x', 'NightrApp'] and allowed == (0, 1)
        return SimpleNamespace(returncode=0 if failure == 'desktop' else 1)
    monkeypatch.setattr(acceptance, 'run', run)
    if failure:
        with pytest.raises(RuntimeError, match='remains unloaded|running Nightr desktop'):
            acceptance.require_quiet()
    else:
        acceptance.require_quiet()
        assert calls == ['system/ai.nightr.powerhelper', f'gui/{os.getuid()}/ai.nightr.agent', 'NightrApp']


def test_uninstall_pty_executes_only_the_installed_cli(monkeypatch):
    commands = []
    def exit_child(code): raise SystemExit(code)
    monkeypatch.setattr(acceptance.pty, 'fork', lambda: (0, -1))
    monkeypatch.setattr(acceptance, 'os', SimpleNamespace(execve=lambda *args: commands.append(args), _exit=exit_child))
    env = {'HOME': '/runner'}
    with pytest.raises(SystemExit):
        acceptance.run_signed_uninstall('0.1.0', env)
    assert commands == [(Path('/usr/local/bin/nightr'), ['/usr/local/bin/nightr', 'uninstall'], env)]


UNINSTALL_PROMPTS = [
    ('direct', 1, None), ('claim', 2, None), ('foreign', 0, 'package owner'), ('wrongVersion', 0, 'package owner'),
    ('password', 1, 'password prompt'), ('repeated', 1, 'confirmation'), ('cancelled', 1, 'Unconfirmed'),
    ('failed', 1, 'exit 1'), ('timeout', 0, 'Timed out'), ('overflow', 0, 'large'),
]


@pytest.mark.parametrize('scenario,answers,error', UNINSTALL_PROMPTS, ids=[row[0] for row in UNINSTALL_PROMPTS])
def test_uninstall_pty_only_answers_expected_prompts(monkeypatch, scenario, answers, error):
    prompt = ('Nightr 0.1.0 · signed package\r\nVerified the installation and its owner.\r\n'
              'Remove Nightr and its background services?\r\n'
              'Your settings and saved hotspot credentials will be kept. [y/N]\r\n').encode()
    if scenario == 'foreign': prompt = prompt.replace(b'signed package', b'Homebrew')
    if scenario == 'wrongVersion': prompt = prompt.replace(b'0.1.0', b'0.1.1')
    chunks = [prompt[:-4], prompt[-4:]]
    if scenario == 'claim':
        chunks.insert(0, b'Did you install Nightr directly with Nightr.pkg? Type yes to confirm, or press Return to cancel.\r\n')
    if scenario == 'password': chunks.extend([b'Pass', b'word: '])
    if scenario == 'repeated': chunks.append(prompt)
    if scenario == 'overflow': chunks = [b'x' * 4096] * 17
    chunks.extend([b'Cancelled. Nothing changed.\r\n' if scenario == 'cancelled' else b'Nightr removed. Preferences kept.\r\n', b''])
    writes, signals, closed = [], [], []
    def ready(readers, writers, errors, timeout):
        assert readers == [42] and 0 < timeout <= 600
        return ([], [], []) if scenario == 'timeout' else (readers, [], [])
    def write(fd, data):
        writes.append((fd, data))
        return len(data)
    monkeypatch.setattr(acceptance.pty, 'fork', lambda: (123, 42))
    monkeypatch.setattr(acceptance, 'select', SimpleNamespace(select=ready))
    monkeypatch.setattr(acceptance, 'os', SimpleNamespace(
        read=lambda fd, count: chunks.pop(0), write=write, close=closed.append,
        kill=lambda pid, sig: signals.append((pid, sig)), WNOHANG=os.WNOHANG,
        waitpid=lambda pid, options: (pid, 256 if scenario == 'failed' else 0),
        waitstatus_to_exitcode=os.waitstatus_to_exitcode))
    if error:
        with pytest.raises((RuntimeError, TimeoutError), match=error):
            acceptance.run_signed_uninstall('0.1.0', {})
    else:
        acceptance.run_signed_uninstall('0.1.0', {})
    assert writes == [(42, b'yes\n')] * answers
    assert signals == ([(123, signal.SIGTERM)] if error and scenario not in ('cancelled', 'failed') else [])
    assert closed == [42]


@pytest.mark.parametrize('residue', ['install-transaction.json', 'uninstall-transaction.json', 'uninstall-completed.json',
                                     'uninstall-services.json', 'removed.app', 'unsafeLock'])
def test_candidate_requires_only_unchanged_safe_machine_locks(monkeypatch, tmp_path, residue):
    state = tmp_path / 'machine-state'
    state.mkdir()
    state.chmod(0o755)
    monkeypatch.setattr(acceptance, 'STATE', state)
    monkeypatch.setattr(acceptance.installer, 'ROOT_MARKER', state / 'install-transaction.json')
    for name, mode in [('controller.lock', 0o666), ('update.lock', 0o666), ('installer-guard.lock', 0o600)]:
        (state / name).touch()
        (state / name).chmod(mode)
    # Supply only the synthetic root UID; use real file types, modes and inodes.
    lstat = Path.lstat
    def metadata(path):
        info = lstat(path)
        if path == state or path.parent == state:
            return os.stat_result((*info[:4], 0, *info[5:]))
        return info
    monkeypatch.setattr(Path, 'lstat', metadata)
    assert acceptance.machine_locks() == {p.name: (p.stat().st_dev, p.stat().st_ino) for p in state.iterdir()}
    if residue == 'unsafeLock':
        (state / 'controller.lock').chmod(0o644)
    else:
        (state / residue).symlink_to(tmp_path / 'missing')
    with pytest.raises(RuntimeError, match='pending|incomplete|retained machine locks|root lock'):
        acceptance.machine_locks()


@pytest.mark.parametrize('scenario', ['writable', 'protected', 'replaced', 'foreign'])
def test_removal_only_allows_original_link_in_writable_prefix(monkeypatch, scenario):
    original = SimpleNamespace(st_dev=1, st_ino=2, st_uid=0, st_mode=stat.S_IFLNK | 0o755)
    current = original if scenario != 'replaced' else SimpleNamespace(st_dev=1, st_ino=3)
    parent = SimpleNamespace(st_uid=0, st_mode=stat.S_IFDIR | (0o755 if scenario == 'protected' else 0o775))
    link = SimpleNamespace(lstat=lambda: current, parents=[SimpleNamespace(lstat=lambda: parent)])
    monkeypatch.setattr(acceptance, 'LINK', link)
    target = '/other' if scenario == 'foreign' else str(acceptance.installer.APP / 'Contents/MacOS/nightr')
    monkeypatch.setattr(acceptance, 'os', SimpleNamespace(path=os.path, readlink=lambda _: target))
    if scenario == 'writable':
        assert 'retained' in acceptance.removed_link_status(original)
    else:
        with pytest.raises(RuntimeError, match='Unexpected command link'):
            acceptance.removed_link_status(original)


@pytest.mark.parametrize('failure', [None, 'userState', 'wrongCLI', 'app', 'guard', 'receipt', 'locks', 'owner', 'controller'])
def test_candidate_removal_requires_complete_cleanup_and_durable_stop(monkeypatch, tmp_path, failure):
    tmp_path = tmp_path.resolve()
    app, guard, user = tmp_path / 'Nightr.app', tmp_path / 'guard', tmp_path / 'user'
    monkeypatch.setattr(acceptance.installer, 'APP', app)
    monkeypatch.setattr(acceptance.installer, 'INSTALL_GUARD', guard)
    monkeypatch.setattr(acceptance.installer, 'state_directory', lambda: user)
    monkeypatch.setattr(acceptance, 'RECEIPTS', tmp_path)
    monkeypatch.setattr(acceptance, 'require_quiet', lambda: None)
    monkeypatch.setattr(acceptance, 'require_fresh_user', lambda: acceptance.assert_absent(user))
    monkeypatch.setattr(acceptance, 'machine_locks', lambda: {'update.lock': (1, 5 if failure == 'locks' else 2)})
    receipts = 'ai.nightr.package\n' if failure == 'receipt' else 'com.apple.example\n'
    monkeypatch.setattr(acceptance, 'run', lambda *a: SimpleNamespace(stdout=receipts))
    link = tmp_path / 'nightr'
    native = app / 'Contents/MacOS/nightr-native'
    native.parent.mkdir(parents=True)
    native.touch()
    guard.touch()
    link.symlink_to(guard if failure == 'wrongCLI' else native)
    monkeypatch.setattr(acceptance, 'LINK', link)
    if failure == 'userState': user.mkdir()
    calls = []
    def simulate(version, env):
        calls.append(version)
        if failure != 'app': shutil.rmtree(app)
        if failure != 'guard': guard.unlink()
        link.unlink()
        (user / 'runtime').mkdir(parents=True)
        marker = user / 'runtime/stop.json'
        marker.write_text('"00112233-4455-6677-8899-aabbccddeeff"')
        marker.chmod(0o600)
        if failure == 'owner': (user / 'installation.json').touch()
        if failure == 'controller': (user / 'runtime/state.json').touch()
    monkeypatch.setattr(acceptance, 'run_signed_uninstall', simulate)
    report = {}
    if failure:
        with pytest.raises(RuntimeError, match='Refusing existing|verified native|lock identity'):
            acceptance.remove_candidate('0.1.0', {}, {'update.lock': (1, 2)}, report)
    else:
        result = acceptance.remove_candidate('0.1.0', {}, {'update.lock': (1, 2)}, report)
        assert str(result) == '00112233-4455-6677-8899-aabbccddeeff'
        assert report['commandLinkAfterRemoval'] == 'removed'
        assert report['uninstallCommand'] == 'nightr uninstall'
    assert calls == ([] if failure in ('userState', 'wrongCLI') else ['0.1.0'])


ACCEPTANCE_STAGES = [
    (None, None, 3), ('sudo', None, 0), ('freshInstall', 'freshInstall', 1),
    ('falseReady', 'setupCheckWithoutHelper', 1), ('unrelatedError', 'setupCheckWithoutHelper', 1),
    ('setupLaunch', 'setupCheckWithoutHelper', 1),
    ('samePackageReinstall', 'samePackageReinstall', 2), ('lockReplacement', 'samePackageReinstall', 2),
    ('uninstall', 'guardedUninstall', 2), ('lostPreferences', 'guardedUninstall', 2),
    ('installAfterRemoval', 'installAfterRemoval', 3), ('changedStop', 'installAfterRemoval', 3),
    ('changedLocks', 'installAfterRemoval', 3), ('unexpectedLaunch', 'installAfterRemoval', 3),
]


@pytest.mark.parametrize('failure,failed_stage,install_count', ACCEPTANCE_STAGES,
                         ids=[row[0] or 'success' for row in ACCEPTANCE_STAGES])
def test_acceptance_checks_install_uninstall_and_reinstall_order(tmp_path, monkeypatch, failure, failed_stage, install_count):
    events = []
    monkeypatch.setenv('HOME', str(tmp_path))
    monkeypatch.setenv('COV_CORE_SOURCE', 'untrusted')
    monkeypatch.setenv('SUDO_ASKPASS', '/synthetic/askpass')
    monkeypatch.setattr(acceptance, 'require_disposable', lambda opt: events.append('gate'))
    monkeypatch.setattr(acceptance, 'require_fresh', lambda: events.append('fresh check'))
    @contextlib.contextmanager
    def mount(*args):
        events.append('mount')
        try: yield tmp_path
        finally: events.append('detach')
    monkeypatch.setattr(acceptance.installer, 'mounted_dmg', mount)
    monkeypatch.setattr(acceptance.installer, 'verify_package', lambda *a: events.append('verify package'))
    def run(command, **kwargs):
        if command[0] == sys.executable:
            assert '--current-candidate' in command
            events.append('verify release')
        elif command == ['/usr/bin/sudo', '-n', '-k', '-v']:
            assert kwargs == {'timeout': 15}
            events.append('passwordless')
            if failure == 'sudo': raise RuntimeError('sudo refused')
        elif command == [acceptance.LINK, 'setup', '--check']:
            assert events[-1] == 'verify installed' and events.count('install') == 1
            assert 'COV_CORE_SOURCE' not in kwargs['env']
            assert kwargs['env']['HOME'] != str(tmp_path)
            events.append('check setup')
            code = 0 if failure == 'falseReady' else 1
            if code not in kwargs['allowed']: raise RuntimeError('setup status')
            message = 'Nightr setup needs attention. Run `nightr setup` to authorize the power helper.'
            if failure == 'unrelatedError': message = 'unrelated failure'
            return SimpleNamespace(stdout=message + '\n', returncode=code)
        elif command == [acceptance.LINK, 'config', '--show']:
            events.append('read preferences')
            return SimpleNamespace(stdout=(Path(kwargs['env']['XDG_CONFIG_HOME']) / 'nosleep/config.json').read_text())
        else:
            assert command == ['/usr/bin/sudo', '-n', '/usr/sbin/installer', '-verboseR', '-dumplog', '-pkg', tmp_path / 'Nightr.pkg', '-target', '/']
            events.append('install')
    monkeypatch.setattr(acceptance, 'run', run)
    def verify(team, version):
        assert (team, version) == ('TEAM123456', '0.1.0')
        stage = ['freshInstall', 'samePackageReinstall', 'installAfterRemoval'][events.count('verify installed')]
        events.append('verify installed')
        if failure == stage: raise RuntimeError('guard kept pending marker')
        if (stage, failure) in [('samePackageReinstall', 'lockReplacement'), ('installAfterRemoval', 'changedLocks')]:
            return {'update.lock': (1, 99)}
        return {'update.lock': (1, 2)}
    monkeypatch.setattr(acceptance, 'verify_installation', verify)
    def quiet():
        if events[-1] == 'check setup':
            if failure == 'setupLaunch': raise RuntimeError('Unexpected desktop launch')
            events.append('setup stayed quiet')
        if failure == 'unexpectedLaunch' and events.count('install') == 3:
            raise RuntimeError('Unexpected desktop launch')
    monkeypatch.setattr(acceptance, 'require_quiet', quiet)
    def remove(version, env, locks, report):
        assert version == '0.1.0' and locks == {'update.lock': (1, 2)}
        assert env['HOME'] == str(tmp_path) and 'COV_CORE_SOURCE' not in env
        assert 'SUDO_ASKPASS' not in env and env['SUDO_PROMPT'] == 'Password: '
        assert report['freshInstall'] == report['samePackageReinstall'] == 'passed'
        assert report['guardedUninstall'] == 'started'
        events.append('remove')
        if failure == 'uninstall': raise RuntimeError('uninstall failed')
        if failure == 'lostPreferences':
            (Path(env['XDG_CONFIG_HOME']) / 'nosleep/config.json').write_text('{}')
        return 'original stop'
    monkeypatch.setattr(acceptance, 'remove_candidate', remove)
    monkeypatch.setattr(acceptance, 'stop_receipt', lambda: 'different' if failure == 'changedStop' else 'original stop')
    args = SimpleNamespace(disposable_github_runner=True, dmg=tmp_path / 'signed.dmg', team_id='TEAM123456', version='0.1.0')
    report = {'status': 'failed'}
    if failure:
        with pytest.raises(RuntimeError, match='sudo refused|pending marker|setup status|lock identity|uninstall failed|preferences changed|Stop changed|desktop launch'):
            acceptance.accept(args, report)
        if failed_stage: assert report[failed_stage] == 'started'
        assert report['status'] == 'failed'
    else:
        acceptance.accept(args, report)
        assert report['freshInstall'] == report['samePackageReinstall'] == 'passed'
        assert report['setupCheckWithoutHelper'] == 'passed'
        assert report['guardedUninstall'] == report['installAfterRemoval'] == 'passed'
        assert report['retainedPreferences'] == report['retainedMachineLocks'] == report['retainedStop'] == 'passed'
        assert report['status'] == 'passed_limited_acceptance'
        assert report['locationSigning'] == 'passed'
        assert report['desktopAppStatus'] == 'closed after command-line installation'
        assert events[7:] == ['install', 'verify installed', 'check setup', 'setup stayed quiet',
                              'install', 'verify installed', 'read preferences',
                              'remove', 'install', 'verify installed', 'read preferences', 'detach']
    assert events[:7] == ['gate', 'fresh check', 'verify release', 'mount', 'verify package', 'fresh check', 'passwordless']
    assert events[-1] == 'detach'
    assert events.count('install') == install_count
    assert events.count('remove') == (1 if failed_stage in ('guardedUninstall', 'installAfterRemoval') or not failure else 0)


def test_failed_acceptance_writes_honest_report(tmp_path, monkeypatch):
    monkeypatch.setattr(acceptance, 'accept', lambda *a: (_ for _ in ()).throw(RuntimeError('refused')))
    report = tmp_path / 'report.json'
    assert acceptance.main(['--dmg', 'candidate.dmg', '--team-id', 'TEAM123456', '--version', '0.1.0', '--report', str(report)]) == 1
    result = json.loads(report.read_text())
    assert result['status'] == 'failed' and result['freshInstall'] == 'untested'
    assert result['setupCheckWithoutHelper'] == 'untested'
    assert result['guardedUninstall'] == result['installAfterRemoval'] == 'untested'
    assert any(item.startswith('nightr reinstall') and 'published' in item for item in result['untested'])
    assert 'version-changing update' in result['untested']



def test_build_failure_keeps_stdout_diagnostics(monkeypatch, capsys):
    def run(*a, **kw): raise subprocess.CalledProcessError(1, 'swift', output='compiler diagnostic', stderr='linker diagnostic')
    monkeypatch.setattr(build.subprocess, 'run', run)
    with pytest.raises(subprocess.CalledProcessError): build.run('swift', 'build')
    diagnostic = capsys.readouterr().err
    assert 'compiler diagnostic' in diagnostic and 'linker diagnostic' in diagnostic


def test_installed_version_and_pending_marker_fail_before_smoke_commands(monkeypatch):
    commands = []
    monkeypatch.setattr(acceptance, 'run', lambda *a, **kw: commands.append(a))
    monkeypatch.setattr(acceptance.installer, 'verify_installed_receipt', lambda team: '0.1.1')
    with pytest.raises(RuntimeError, match='Installed version'):
        acceptance.verify_installation('TEAM123456', '0.1.0')
    monkeypatch.setattr(acceptance.installer, 'verify_installed_receipt', lambda team: '0.1.0')
    monkeypatch.setattr(acceptance.installer, 'assert_no_marker', lambda: (_ for _ in ()).throw(RuntimeError('pending marker')))
    with pytest.raises(RuntimeError, match='pending marker'):
        acceptance.verify_installation('TEAM123456', '0.1.0')
    assert commands == []


def test_candidate_workflow_has_no_publish_authority_and_pins_dispatch():
    import yaml
    workflow = yaml.safe_load((ROOT / '.github/workflows/release.yml').read_text())
    assert workflow['permissions'] == {'contents': 'read', 'actions': 'read'}
    job = workflow['jobs']['candidate']
    assert job['if'] == "github.ref == 'refs/heads/main'"
    assert job.get('permissions', workflow['permissions']) == {'contents': 'read', 'actions': 'read'}
    steps = job['steps']
    assert steps[0]['with']['ref'] == '${{ github.sha }}'
    # Enforce the actual set of allowed action capabilities; no publication
    # action or token-bearing shell step can be appended unnoticed.
    assert {step['uses'].split('@')[0] for step in steps if 'uses' in step} == {
        'actions/checkout', 'actions/setup-python', 'actions/upload-artifact'}
    shell_steps = [step for step in steps if 'run' in step]
    assert all('gh release' not in step['run'] for step in shell_steps)
    token_steps = [step for step in shell_steps if 'GH_TOKEN' in step.get('env', {})]
    assert len(token_steps) == 1 and 'scripts/notary_checkpoint.py --fetch-run' in token_steps[0]['run']
    setup = next(step for step in steps if step.get('uses', '').startswith('actions/setup-python@'))
    credentials = next(step for step in shell_steps if 'security import' in step['run'])
    assert setup['with']['python-version'] == '3.13'
    assert steps.index(setup) < steps.index(token_steps[0]) < steps.index(credentials)
    acceptance_step = next(step for step in shell_steps if 'scripts/check_installer.py' in step['run'])
    cleanup_step = next(step for step in shell_steps if 'security delete-keychain' in step['run'])
    assert cleanup_step['if'] == 'always()' and steps.index(cleanup_step) < steps.index(acceptance_step)
    assert '--disposable-github-runner' in acceptance_step['run']
    upload = next(step for step in steps if step.get('uses', '').startswith('actions/upload-artifact@'))
    assert upload['if'] == 'always()'
    assert all(value in upload['with']['name'] for value in ['inputs.version', 'github.sha', 'github.run_id'])


def test_newer_installer_acceptance_uses_the_same_artifact_without_signing_secrets():
    import yaml
    workflow = yaml.safe_load((ROOT / '.github/workflows/release.yml').read_text())
    acceptance = workflow['jobs']['installer-acceptance']
    assert acceptance['needs'] == 'candidate'
    assert acceptance['if'] == "github.ref == 'refs/heads/main'"
    assert 'environment' not in acceptance and 'secrets.' not in str(acceptance)
    assert acceptance['strategy']['matrix']['os'] == ['macos-26', 'xcode-27']
    assert acceptance['runs-on'] == '${{ matrix.os }}'
    checkout, _, download, verify, install, retain = acceptance['steps']
    assert checkout['with'] == {'ref': '${{ github.sha }}', 'persist-credentials': False}
    assert download['with']['artifact-ids'] == '${{ needs.candidate.outputs.candidate-artifact }}'
    assert 'load_candidate(' in verify['run'] and 'candidate_report(' in verify['run']
    assert acceptance['env']['INSTALLER_RUNNER'] == '${{ matrix.os }}'
    assert 'if os_version.split(".", 1)[0] != expected_major:' in verify['run']
    assert 'scripts/check_installer.py --disposable-github-runner' in install['run']
    assert retain['if'] == 'always()'
    assert retain['with']['path'] == 'acceptance/*.json'


@pytest.mark.parametrize('install_timeout', [False, True])
@pytest.mark.parametrize('diagnostic', ['captured', 'failed', 'timeout'])
def test_installer_failure_captures_bounded_log_without_replacing_original(tmp_path, monkeypatch, install_timeout, diagnostic):
    events = []
    original = subprocess.TimeoutExpired('installer', 600) if install_timeout else RuntimeError('original installer failure')
    monkeypatch.setattr(acceptance, 'require_disposable', lambda opt: events.append('gate'))
    monkeypatch.setattr(acceptance, 'require_fresh', lambda: events.append('fresh'))
    @contextlib.contextmanager
    def mount(*args):
        events.append('mount')
        try: yield tmp_path
        finally: events.append('detach')
    monkeypatch.setattr(acceptance.installer, 'mounted_dmg', mount)
    monkeypatch.setattr(acceptance.installer, 'verify_package', lambda *a: events.append('package verified'))
    def run(command, **kwargs):
        if command[0] != '/usr/bin/sudo':
            events.append('artifact verified')
            return SimpleNamespace(stdout='')
        if command == ['/usr/bin/sudo', '-n', '-k', '-v']:
            events.append('passwordless')
            return SimpleNamespace(stdout='')
        if command[2] == '/usr/sbin/installer':
            events.append('installer failed')
            raise original
        events.append('diagnostic')
        assert command == ['/usr/bin/sudo', '-n', '/usr/bin/tail', '-n', '400', '/var/log/install.log']
        assert kwargs == {'timeout': 15}
        if diagnostic == 'failed': raise RuntimeError('diagnostic unavailable')
        if diagnostic == 'timeout': raise subprocess.TimeoutExpired('tail', 15, output=b'x' * 20000)
        return SimpleNamespace(stdout='older records' * 2000 + '\nuseful guard diagnostic')
    monkeypatch.setattr(acceptance, 'run', run)
    monkeypatch.setattr(acceptance, 'verify_installation', lambda *a: pytest.fail('failed installer must not continue verification'))
    args = SimpleNamespace(disposable_github_runner=True, dmg=tmp_path / 'signed.dmg', team_id='TEAM123456', version='0.1.0')
    report = {'status': 'failed'}
    with pytest.raises(type(original)) as caught:
        acceptance.accept(args, report)
    assert caught.value is original
    assert events == ['gate', 'fresh', 'artifact verified', 'mount', 'package verified', 'fresh', 'passwordless',
                      'installer failed', 'diagnostic', 'detach']
    assert report['freshInstall'] == 'started' and 'samePackageReinstall' not in report
    assert len(report['installerLogTail']) <= 16384
    if diagnostic == 'captured':
        assert report['installerLogTail'].endswith('useful guard diagnostic')
        assert 'installerLogDiagnosticError' not in report
    else:
        assert 'installerLogDiagnosticError' in report
        assert report['installerLogTail'] == ('x' * 16384 if diagnostic == 'timeout' else '')


@pytest.mark.parametrize('failure', ['gate', 'fresh', 'artifact'])
def test_diagnostic_sudo_cannot_run_before_acceptance_gates(tmp_path, monkeypatch, failure):
    def fail(): raise RuntimeError('pre-install refusal')
    monkeypatch.setattr(acceptance, 'require_disposable', lambda opt: fail() if failure == 'gate' else None)
    monkeypatch.setattr(acceptance, 'require_fresh', lambda: fail() if failure == 'fresh' else None)
    def run(command, **kwargs):
        assert command[0] != '/usr/bin/sudo'
        fail()
    monkeypatch.setattr(acceptance, 'run', run)
    args = SimpleNamespace(disposable_github_runner=True, dmg=tmp_path / 'candidate.dmg', team_id='TEAM123456', version='0.1.0')
    with pytest.raises(RuntimeError, match='pre-install refusal'): acceptance.accept(args, {})


def test_installer_error_survives_failed_mount_cleanup(tmp_path, monkeypatch):
    original = RuntimeError('primary installer failure')
    monkeypatch.setattr(acceptance, 'require_disposable', lambda opt: None)
    monkeypatch.setattr(acceptance, 'require_fresh', lambda: None)
    @contextlib.contextmanager
    def mount(*args):
        try: yield tmp_path
        finally: raise RuntimeError('mount detach failed')
    monkeypatch.setattr(acceptance.installer, 'mounted_dmg', mount)
    monkeypatch.setattr(acceptance.installer, 'verify_package', lambda *a: None)
    def run(command, **kwargs):
        if command[:3] == ['/usr/bin/sudo', '-n', '/usr/sbin/installer']:
            raise original
        return SimpleNamespace(stdout='synthetic diagnostic')
    monkeypatch.setattr(acceptance, 'run', run)
    report_path = tmp_path / 'report.json'
    result = acceptance.main(['--disposable-github-runner', '--dmg', str(tmp_path / 'candidate.dmg'),
                              '--team-id', 'TEAM123456', '--version', '0.1.0', '--report', str(report_path)])
    assert result == 1
    report = json.loads(report_path.read_text())
    assert report['error'] == 'RuntimeError: primary installer failure'
    assert report['cleanupError'] == 'RuntimeError: mount detach failed'
    assert report['status'] == 'failed' and report['freshInstall'] == 'started'
    assert report['samePackageReinstall'] == 'untested'
