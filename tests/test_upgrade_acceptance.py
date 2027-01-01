"""Synthetic contracts only: never install, elevate, sign or contact services."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import sys
from types import SimpleNamespace
from unittest.mock import MagicMock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import check_upgrade as upgrade


@pytest.mark.parametrize('uid,euid,home', [(0, 0, '/runner'), (501, 0, '/runner'), (501, 501, '/sandbox')])
def test_runner_rejects_root_or_sandbox_home(monkeypatch, uid, euid, home):
    monkeypatch.setattr(upgrade.checks, 'require_disposable', lambda opt: None)
    monkeypatch.setattr(upgrade.os, 'getuid', lambda: uid)
    monkeypatch.setattr(upgrade.os, 'geteuid', lambda: euid)
    monkeypatch.setattr(upgrade.pwd, 'getpwuid', lambda uid: SimpleNamespace(pw_dir='/runner'))
    monkeypatch.setenv('HOME', home)
    with pytest.raises(RuntimeError, match='real nonroot'): upgrade.require_runner(True)


def test_exact_candidate_download_keeps_production_checksum_verification(tmp_path, monkeypatch):
    source = tmp_path / 'retained.dmg'
    source.write_bytes(b'signed candidate bytes')
    url = 'https://github.com/agenthangar/nightr/releases/download/v0.1.0/Nightr-0.1.0-universal.dmg'
    download = upgrade.candidate_download({url: source})
    module = upgrade.checks.installer
    monkeypatch.setattr(module, 'download', download)
    manifest = {'asset': {'name': 'copy.dmg', 'url': url, 'size': source.stat().st_size, 'sha256': module._sha256(source)}}
    assert module.download_verified_package(manifest, tmp_path).read_bytes() == source.read_bytes()
    source.write_bytes(b'tampered image bytes!!')
    with pytest.raises(module.InstallError, match='checksum mismatch'):
        module.download_verified_package(manifest, tmp_path)
    with pytest.raises(RuntimeError, match='Unexpected acquisition'):
        download('https://evil.example/image', tmp_path / 'other.dmg', 100)
    with pytest.raises(RuntimeError, match='production download limit'):
        download(url, tmp_path / 'small.dmg', 1)


@pytest.mark.parametrize('command', [
    ['/usr/bin/sudo', '--', '/bin/sh', '-c', 'anything'],
    ['/usr/bin/sudo', '-n', '--', '/usr/sbin/installer'],
    ['/usr/bin/sudo', '--', '/Library/PrivilegedHelperTools/ai.nightr.installguard', 'finish', 'wrong-transaction'],
])
def test_proxy_refuses_unexpected_privileged_targets(monkeypatch, command):
    module = SimpleNamespace(INSTALL_GUARD=Path('/Library/PrivilegedHelperTools/ai.nightr.installguard'))
    calls = []
    monkeypatch.setattr(upgrade.subprocess, 'run', lambda *a, **kw: calls.append(a))
    with pytest.raises(RuntimeError, match='Unexpected'):
        upgrade.NoPromptSubprocess(module, {}).run(command, check=True)
    assert calls == []


def test_proxy_validates_real_request_and_only_adds_no_prompt(tmp_path, monkeypatch):
    transaction = '01234567-0123-0123-0123-0123456789ab'
    identity = {'pid': 123, 'uid': os.getuid(), 'bootID': 'synthetic'}
    request = tmp_path / 'install-request.json'
    request.write_text(json.dumps({'schemaVersion': 1, 'owner': identity, 'packagePath': '/Volumes/signed/Nightr.pkg',
                                   'version': '0.1.0', 'originalVersion': '0.0.0', 'operation': 'install',
                                   'teamID': 'TEAM123456', 'transaction': transaction}))
    request.chmod(0o600)
    module = SimpleNamespace(state_directory=lambda: tmp_path, current_process_identity=lambda: identity,
                             INSTALL_GUARD=Path('/Library/PrivilegedHelperTools/ai.nightr.installguard'))
    calls = []
    monkeypatch.setattr(upgrade.subprocess, 'run', lambda command, **kw: calls.append((command, kw)))
    report = {'teamID': 'TEAM123456', 'baselineVersion': '0.0.0', 'finalVersion': '0.1.0'}
    proxy = upgrade.NoPromptSubprocess(module, report)
    command = ['/usr/bin/sudo', '--', '/usr/sbin/installer', '-pkg', '/Volumes/signed/Nightr.pkg', '-target', '/']
    proxy.run(command, check=True, timeout=180)
    assert calls[0] == (['/usr/bin/sudo', '-n', *command[1:]], {'check': True, 'timeout': 180})
    assert report['requestProvenance']['uid'] == os.getuid()
    proxy.run(['/usr/bin/sudo', '--', str(module.INSTALL_GUARD), 'finish', transaction], check=True, timeout=30)
    assert calls[1][0][1] == '-n'
    request.write_text(request.read_text().replace('"pid": 123', '"pid": 456'))
    with pytest.raises(RuntimeError, match='bind this nonroot process'):
        proxy.run(command, check=True)
    assert len(calls) == 2


def test_nonprivileged_signature_commands_pass_through_unchanged(monkeypatch):
    calls = []
    monkeypatch.setattr(upgrade.subprocess, 'run', lambda command, **kw: calls.append(command))
    command = ['/usr/bin/codesign', '--verify', '--strict', '/Applications/Nightr.app']
    upgrade.NoPromptSubprocess(SimpleNamespace(), {}).run(command, check=True)
    assert calls == [command]


def test_managed_upgrade_preflight_is_noninteractive_for_either_entry_point(monkeypatch):
    calls = []
    monkeypatch.setattr(upgrade.subprocess, 'run', lambda command, **kw: calls.append(command))
    report = {}
    proxy = upgrade.NoPromptSubprocess(SimpleNamespace(), report)
    with pytest.raises(RuntimeError, match='Unexpected'):
        proxy.run(['/usr/bin/sudo', '-v'])
    report['managedUpgrade'] = 'started'
    proxy.run(['/usr/bin/sudo', '-v'])
    assert calls == [['/usr/bin/sudo', '-n', '-v']]


@pytest.mark.parametrize('outcome', ['blocked', 'stale', 'other error', 'bypassed', 'changed payload'])
def test_unmanaged_upgrade_requires_fresh_preinstall_refusal_and_intact_baseline(tmp_path, monkeypatch, outcome):
    lock = tmp_path / 'controller.lock'
    lock.touch()
    log = tmp_path / 'install.log'
    refusal = './preinstall: Nightr installer guard refused the operation: liveController\n'
    log.write_text(refusal)
    package = tmp_path / 'Nightr.pkg'
    monkeypatch.setattr(upgrade, 'INSTALL_LOG', log)
    monkeypatch.setattr(upgrade.checks.installer, 'CONTROLLER_LOCK', lock)
    verified = []
    monkeypatch.setattr(upgrade.checks.installer, 'verify_package', lambda path, team: verified.append((path, team)))
    def run(command, **kw):
        assert verified == [(package, 'TEAM123456')]
        assert command == ['/usr/bin/sudo', '-n', '/usr/sbin/installer', '-verboseR', '-dumplog',
                           '-pkg', package, '-target', '/']
        with lock.open('rb') as other, pytest.raises(BlockingIOError):
            fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if outcome != 'stale':
            with log.open('a') as output:
                output.write(refusal.replace('liveController', 'invalidPhase') if outcome == 'other error' else refusal)
        return SimpleNamespace(returncode=0 if outcome == 'bypassed' else 1, stdout='', stderr='generic failure')
    def verify(team, version):
        assert (team, version) == ('TEAM123456', '0.1.5')
        if outcome == 'changed payload': raise RuntimeError('changed payload')
        verified.append(version)
    monkeypatch.setattr(upgrade.checks, 'run', run)
    monkeypatch.setattr(upgrade.checks, 'verify_installation', verify)
    report = {}
    baseline = {'teamID': 'TEAM123456', 'version': '0.1.5'}
    if outcome == 'blocked':
        upgrade.check_controller_exclusion(package, baseline, report)
        assert verified[-1] == '0.1.5'
        assert 'preinstall refused liveController' in report['unmanagedUpgrade']
    else:
        with pytest.raises(RuntimeError, match='without a confirmed|bypassed|changed payload'):
            upgrade.check_controller_exclusion(package, baseline, report)
        assert 'verified unchanged' not in report['unmanagedUpgrade']
    with lock.open('rb') as other:
        fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)


def test_outer_failure_replaces_stale_success_report(tmp_path, monkeypatch):
    report = tmp_path / 'report.json'
    report.write_text(json.dumps({'status': 'passed_limited_acceptance', 'managedUpgrade': 'passed'}))
    monkeypatch.setattr(upgrade, 'require_runner', lambda opt: tmp_path)
    monkeypatch.setattr(upgrade, 'run_pty', lambda *a, **kw: (_ for _ in ()).throw(TimeoutError('bounded timeout')))
    arguments = ['--disposable-github-runner', '--team-id', 'TEAM123456', '--baseline-manifest', 'old.json', '--baseline-dmg', 'old.dmg',
                 '--final-manifest', 'new.json', '--final-dmg', 'new.dmg', '--report', str(report)]
    assert upgrade.main(arguments) == 1
    data = json.loads(report.read_text())
    assert data['status'] == 'failed' and data['managedUpgrade'] == 'untested'
    assert 'controller finish-update/resume' in data['untested']


def test_signed_handoff_needs_desktop_staging_and_its_own_evidence(tmp_path, monkeypatch):
    report = tmp_path / 'report.json'
    arguments = ['--verify-handoff', '--disposable-github-runner', '--team-id', 'TEAM123456',
                 '--baseline-manifest', 'old.json', '--baseline-dmg', 'old.dmg',
                 '--final-manifest', 'new.json', '--final-dmg', 'new.dmg', '--report', str(report)]
    launched = []

    def deferred_only(command):
        launched.append(command)
        report.write_text(json.dumps({'status': 'passed_limited_acceptance', 'deferredActions': ['finish-update']}))
        return 0, ''

    monkeypatch.setattr(upgrade, 'require_runner', lambda opt: tmp_path)
    monkeypatch.setattr(upgrade, 'run_pty', deferred_only)
    assert upgrade.main(arguments) == 1 and not launched
    assert 'requires --desktop' in json.loads(report.read_text())['error']
    assert upgrade.main(arguments + ['--desktop']) == 1
    assert '--verify-handoff' in launched[0]
    assert 'Missing signed handoff evidence' in json.loads(report.read_text())['error']


@pytest.mark.parametrize('fault', ['none', 'not paused', 'stop lost', 'menu hidden', 'owner changed', 'service loaded',
                                   'lock lost', 'unexpected config', 'ready helper', 'dirty power',
                                    'first identity', 'lost restart reply', 'gate briefly busy', 'gate stuck',
                                    'menu and cleanup fail'])
def test_signed_handoff_requires_live_stop_same_owner_and_visible_desktop(tmp_path, monkeypatch, fault):
    runtime = tmp_path / 'runtime'
    runtime.mkdir()
    gate = tmp_path / 'update.lock'
    gate.touch()
    machine = tmp_path / 'machine.lock'
    machine.touch()
    (runtime / 'controller.lock').touch()
    observer = tmp_path / 'observe'
    stop_id = '00112233-4455-6677-8899-aabbccddeeff'
    pids = iter([15, 25])
    running = set()
    observed = []
    stopped = False
    enabled = False
    ready = False
    exclusion = None
    update_mode = None
    controller_claimed = False
    promotion_attempts = 0
    elapsed = 0.
    report = {'untested': upgrade.UNTESTED}

    def coordinate(command):
        nonlocal ready
        assert exclusion is not None and not exclusion.closed
        if command == 'finish-update':
            assert not running and update_mode == fcntl.LOCK_SH
            running.add(next(pids))
            if ready and fault == 'lost restart reply':
                raise RuntimeError('lost restart reply')
        elif command == 'prepare-update':
            assert stopped or fault == 'first identity'
            # After the visible open, an app with delayed startup can acquire
            # ownership as soon as prepare releases the old controller.
            if ready:
                assert update_mode == fcntl.LOCK_EX and not controller_claimed
            running.remove(min(running))
        elif command == 'close-for-removal':
            assert update_mode == fcntl.LOCK_EX and controller_claimed
            running.discard(33)
        else:
            assert command == 'check-update-recovery' and not running
            ready = True

    def socket_owner(*_):
        return 33 if fault == 'owner changed' and 33 in running else min(running)

    def flock(file, operation):
        assert operation == fcntl.LOCK_EX | fcntl.LOCK_NB
        if not (enabled and fault == 'lock lost' and Path(file.name) == machine):
            raise BlockingIOError

    def lockf(file, operation):
        nonlocal exclusion, update_mode, promotion_attempts, elapsed
        assert Path(file.name) == gate
        if operation == fcntl.LOCK_SH | fcntl.LOCK_NB:
            assert exclusion is None
            exclusion = file
            update_mode = fcntl.LOCK_SH
        else:
            assert operation == fcntl.LOCK_EX | fcntl.LOCK_NB
            assert file is exclusion and not exclusion.closed and update_mode == fcntl.LOCK_SH
            promotion_attempts += 1
            if fault == 'gate briefly busy' and promotion_attempts == 1:
                raise BlockingIOError
            if fault == 'gate stuck':
                elapsed += 5
                raise BlockingIOError
            update_mode = fcntl.LOCK_EX

    @contextmanager
    def claim_controller(*, required, path, identify):
        nonlocal controller_claimed
        assert required and path == machine and identify
        assert update_mode == fcntl.LOCK_EX and not controller_claimed
        assert running <= {33}
        controller_claimed = True
        try:
            yield
        finally:
            controller_claimed = False

    def sleep(duration):
        nonlocal elapsed
        elapsed += duration

    def run(command, **options):
        nonlocal stopped, enabled
        assert exclusion is not None and not exclusion.closed
        if command[0] == '/bin/ps':
            assert int(command[3]) in running
            return f'{upgrade.checks.installer.APP}/Contents/MacOS/NightrApp --controller-only --after-update'
        elif command == [upgrade.checks.LINK, 'status', '--json']:
            state = {'desiredEnabled': enabled, 'pause': 'setup' if enabled else 'stopped',
                     'powerRestorationPending': enabled and fault == 'dirty power'}
            if stopped and not (ready and fault == 'stop lost'):
                state['lastStopID'] = stop_id
            settings = {'launch_at_login': False, 'battery_protection': False, 'forever': True,
                        'lock': enabled and fault == 'unexpected config'}
            return json.dumps({'version': 1, 'status': {'holding': enabled and fault == 'not paused', 'state': state,
                               'settings': settings, 'sample': {'setupReady': enabled and fault == 'ready helper'}}})
        elif command[0] == observer:
            observed.append(command[2:])
            if fault == 'first identity':
                raise RuntimeError('unexpected first owner')
            if len(command) == 4 and fault in ('menu hidden', 'menu and cleanup fail'):
                raise RuntimeError('menu hidden')
        elif command[0] == '/usr/bin/open':
            assert ready and running == {25}
            assert command[1:] == ['-n', '-g', upgrade.checks.installer.APP]
            running.add(33)
        elif command == [upgrade.checks.LINK, 'stop']:
            enabled = False
            stopped = True
            (runtime / 'stop.json').write_text(json.dumps(stop_id))
            (runtime / 'state.json').write_text(json.dumps({'lastStopID': stop_id, 'desiredEnabled': False, 'pause': 'stopped'}))
        else:
            assert command == [upgrade.checks.LINK, 'start', '--forever'] and running == {15}
            enabled = True

    def quiet():
        assert not running
        assert exclusion is not None and not exclusion.closed
        if ready:
            assert update_mode == fcntl.LOCK_EX and controller_claimed
            if fault in ('service loaded', 'menu and cleanup fail'):
                raise RuntimeError('service loaded')

    peer = MagicMock()
    peer.__enter__.return_value.getsockopt.side_effect = socket_owner
    monkeypatch.setattr(upgrade.socket, 'socket', lambda *_: peer)
    monkeypatch.setattr(upgrade.fcntl, 'flock', flock)
    monkeypatch.setattr(upgrade.fcntl, 'lockf', lockf)
    monkeypatch.setattr(upgrade, 'time', SimpleNamespace(monotonic=lambda: elapsed, sleep=sleep))
    monkeypatch.setattr(upgrade, 'cdhash', lambda _: 'a' * 40)
    monkeypatch.setattr(upgrade, 'running_apps', lambda: running.copy())
    monkeypatch.setattr(upgrade.checks, 'require_quiet', quiet)
    monkeypatch.setattr(upgrade.checks.installer, 'GLOBAL_LOCK', gate)
    monkeypatch.setattr(upgrade.checks.installer, 'CONTROLLER_LOCK', machine)
    monkeypatch.setattr(upgrade.checks.installer, 'global_installation_lock', claim_controller)
    monkeypatch.setattr(upgrade.checks.installer, 'run', run)
    module = SimpleNamespace(state_directory=lambda: tmp_path, coordinate=coordinate)
    if fault in ('none', 'gate briefly busy'):
        upgrade.check_installed_handoff(module, observer, report)
        assert observed == [[15], [25], [25, 33]]
        assert promotion_attempts == (2 if fault == 'gate briefly busy' else 1)
        assert not running and report['signedHandoff']['durableStop'] == 'passed'
        assert 'desktop UI relaunch' not in report['untested']
        assert 'Settings updater initiating desktop relaunch' in report['untested']
    else:
        with pytest.raises(RuntimeError) as caught:
            upgrade.check_installed_handoff(module, observer, report)
        assert 'signedHandoff' not in report and 'desktop UI relaunch' in report['untested']
        if fault == 'menu and cleanup fail':
            assert str(caught.value) == 'service loaded'
            assert report['handoffVerificationError'] == 'RuntimeError: menu hidden'
        if fault == 'gate stuck':
            assert 'exclusive update gate' in str(caught.value)
    assert stopped == (fault != 'first identity')
    assert running == ({25, 33} if fault == 'gate stuck' else set())
    assert exclusion.closed and not controller_claimed


@pytest.mark.parametrize('baseline_team,final_team', [('OTHER12345', 'OTHER12345'), ('TEAM123456', 'OTHER12345')])
def test_manifest_teams_must_match_independent_configuration_before_privileged_commands(tmp_path, monkeypatch, baseline_team, final_team):
    monkeypatch.setattr(upgrade, 'require_runner', lambda opt: tmp_path)
    monkeypatch.setattr(upgrade.sys, 'stdin', SimpleNamespace(isatty=lambda: True))
    monkeypatch.setattr(upgrade.checks, 'require_fresh', lambda: None)
    monkeypatch.setattr(upgrade.checks, 'assert_absent', lambda path: None)
    monkeypatch.setattr(upgrade, 'load_candidate', lambda manifest, image, version: {
        'version': version, 'teamID': baseline_team if version == '0.0.0' else final_team})
    commands = []
    monkeypatch.setattr(upgrade.checks, 'run', lambda *a, **kw: commands.append(a))
    args = SimpleNamespace(disposable_github_runner=True, team_id='TEAM123456', baseline_manifest=tmp_path / 'old.json',
                           baseline_dmg=tmp_path / 'old.dmg', final_manifest=tmp_path / 'new.json', final_dmg=tmp_path / 'new.dmg',
                           baseline_version='0.0.0', final_version='0.1.0')
    with pytest.raises(RuntimeError, match='independently configured team'):
        upgrade.accept(args, {})
    assert commands == []
