"""Package operations are verified with mocks; never install or change services."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
from types import SimpleNamespace
import pytest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("nightr_install", ROOT / "scripts/nightr_install.py")
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)

@pytest.fixture
def sandbox(tmp_path, monkeypatch):
    app = tmp_path / "Applications/Nightr.app"
    state = tmp_path / "state"
    monkeypatch.setattr(installer, "APP", app)
    monkeypatch.setattr(installer, "GLOBAL_LOCK", tmp_path / "update.lock")
    monkeypatch.setattr(installer, "CONTROLLER_LOCK", tmp_path / "controller.lock")
    monkeypatch.setattr(installer, "ROOT_MARKER", tmp_path / "transaction.json")
    monkeypatch.setattr(installer, "STANDARD_CASKS", (tmp_path / "opt/Caskroom/nightr", tmp_path / "local/Caskroom/nightr"))
    monkeypatch.setattr(installer, "state_directory", lambda: state)
    monkeypatch.setattr(installer.sys, "platform", "darwin")
    monkeypatch.setattr(installer.shutil, "which", lambda _: None)
    monkeypatch.setattr(installer, "current_process_identity", lambda: {"pid": os.getpid(), "uid": os.geteuid(), "processStartSeconds": 1, "processStartMicroseconds": 0, "bootID": "11111111-1111-4111-8111-111111111111"})
    return SimpleNamespace(root=tmp_path, app=app, state=state)

def manifest(version="0.1.0"):
    name = f"Nightr-{version}-universal.dmg"
    return {"schemaVersion": 1, "version": version, "platform": "macos", "minVersion": "13.0",
            "architectures": ["arm64", "x86_64"], "teamID": "ABCDE12345", "bundleID": "ai.nightr.app",
            "controllerID": "ai.nightr.controller", "helperID": "ai.nightr.powerhelper", "protocolVersion": 1,
            "asset": {"name": name, "url": f"https://github.com/agenthangar/nightr/releases/download/v{version}/{name}", "sha256": "a" * 64, "size": 42}}

def test_manifest_pins_release_identity_and_checksum():
    assert installer.validate_manifest(manifest())["version"] == "0.1.0"
    for key, value in [("teamID", ""), ("bundleID", "evil.app"), ("protocolVersion", 2), ("architectures", ["arm64"]), ("version", "../../evil")]:
        data = manifest(); data[key] = value
        with pytest.raises(installer.InstallError): installer.validate_manifest(data)
    for key, value in [("url", "https://example.com/file"), ("sha256", "bad"), ("size", 0)]:
        data = manifest(); data["asset"][key] = value
        with pytest.raises(installer.InstallError): installer.validate_manifest(data)

def test_latest_release_cannot_substitute_manifest(tmp_path, monkeypatch):
    def download(url, path, maximum):
        path.write_text(json.dumps({"assets": [{"name": "nightr-release.json", "browser_download_url": "https://evil.example/manifest"}], "tag_name": "v0.1.0"}))
    monkeypatch.setattr(installer, "download", download)
    with pytest.raises(installer.InstallError, match="Unexpected release"): installer.latest_manifest(tmp_path)

def test_check_does_not_create_persistent_state(sandbox, monkeypatch, capsys):
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest())
    assert installer.main(["check", "--json"]) == 0
    assert not sandbox.state.exists()
    result = json.loads(capsys.readouterr().out)
    assert result == {"installed": False, "owner": None, "version": None, "availableVersion": "0.1.0", "updateAvailable": False}


@pytest.fixture
def desktop_candidate(sandbox, monkeypatch):
    info = sandbox.app / "Contents/Info.plist"
    info.parent.mkdir(parents=True)
    info.write_bytes(plistlib.dumps({"NightrTeamID": "ABCDE12345"}))
    data = manifest("0.1.1")
    payload = b"authorized synthetic package"
    data["asset"].update(size=len(payload), sha256=hashlib.sha256(payload).hexdigest())
    monkeypatch.setattr(installer, "latest_manifest", lambda _: data)
    monkeypatch.setattr(installer, "verify_installed_receipt", lambda _: "0.1.0")
    monkeypatch.setattr(installer, "homebrew_receipt", lambda *a, **kw: False)
    monkeypatch.setattr(installer, "download", lambda url, path, max_size: path.write_bytes(payload))
    monkeypatch.setattr(installer, "mounted_dmg", lambda image, directory: contextlib.nullcontext(directory))
    monkeypatch.setattr(installer, "verify_app", lambda *args: None)
    monkeypatch.setattr(installer, "verify_package", lambda *args: None)
    return data


def test_desktop_direct_cache_and_latest_release(sandbox, desktop_candidate, monkeypatch, capsys):
    def desktop(action, *args):
        assert installer.main([action, "--json", *args]) == 0
        return json.loads(capsys.readouterr().out)

    assert desktop("desktop-check") == {"state": "available", "version": "0.1.1"}
    assert not sandbox.state.exists()
    assert desktop("desktop-cached") == {"state": "idle"}
    assert desktop("desktop-stage", "--expected-version", "0.1.1") == {"state": "ready", "version": "0.1.1"}
    assert installer.read_record() is None
    assert not (sandbox.state / "packages").exists()
    assert desktop("desktop-cached") == {"state": "ready", "version": "0.1.1"}
    assert desktop("desktop-stage", "--expected-version", "0.1.1")["state"] == "ready"
    image = sandbox.state / "pending-update/Nightr.dmg"
    image.write_bytes(b"unverified")
    assert installer.main(["desktop-cached", "--json"]) == 1
    assert json.loads(capsys.readouterr().out)["state"] == "error"
    assert desktop("desktop-stage", "--expected-version", "0.1.1")["state"] == "ready"
    monkeypatch.setattr(installer, "verify_installed_receipt", lambda _: "0.1.1")
    assert desktop("desktop-check")["state"] == "current"
    assert desktop("desktop-cached")["state"] == "current"


def test_desktop_selection_and_protected_cache(sandbox, desktop_candidate, monkeypatch):
    with installer.user_package_lock():
        with pytest.raises(installer.InstallError, match="available release changed"):
            installer.desktop_operation("desktop-stage", sandbox.root, "0.1.2")
        assert installer.desktop_operation("desktop-stage", sandbox.root, "0.1.1")["state"] == "ready"
        folder = installer.pending_directory()
        manifest_file = folder / "manifest.json"
        manifest_file.chmod(0o644)
        with pytest.raises(installer.InstallError, match="Unsafe pending update manifest"):
            installer.read_pending()
        manifest_file.chmod(0o600)
        image = folder / "Nightr.dmg"
        image.unlink()
        image.symlink_to(manifest_file)
        with pytest.raises(installer.InstallError, match="Unsafe pending package"):
            installer.desktop_image(desktop_candidate, "direct", sandbox.root)
        folder.chmod(0o755)
        with pytest.raises(installer.InstallError, match="Unsafe pending update directory"):
            installer.pending_directory()
    monkeypatch.setattr(installer, "desktop_team", lambda: "ZZZZZ12345")
    with pytest.raises(installer.InstallError, match="signing team changed"):
        installer.desktop_operation("desktop-check", sandbox.root, None)


def test_desktop_homebrew_checks_receipt_and_cached_image(sandbox, desktop_candidate, monkeypatch):
    events = []
    brew = "/opt/homebrew/bin/brew"
    monkeypatch.setattr(installer, "homebrew_receipt", lambda **kw: True)
    monkeypatch.setattr(installer.shutil, "which", lambda _: brew)
    monkeypatch.setattr(installer, "verify_homebrew_receipt", lambda *args: events.append(args))
    monkeypatch.setattr(installer, "verified_homebrew_contract", lambda manifest: brew)
    image = installer.download_verified_package(desktop_candidate, sandbox.root)
    monkeypatch.setattr(installer, "run", lambda *a, **k: str(image))
    monkeypatch.setattr(installer, "run_passthrough", lambda args, **kw: events.append(args))
    with installer.user_package_lock():
        assert installer.desktop_operation("desktop-stage", sandbox.root, "0.1.1")["state"] == "ready"
        assert not (installer.pending_directory() / "Nightr.dmg").exists()
        assert events == [(brew, "0.1.0"), [brew, "fetch", "--cask", installer.HOMEBREW_CASK]]
        assert installer.desktop_operation("desktop-cached", sandbox.root, None)["state"] == "ready"
        monkeypatch.setattr(installer, "run", lambda *a, **k: "relative")
        with pytest.raises(installer.InstallError, match="invalid cache path"):
            installer.desktop_image(desktop_candidate, "homebrew", sandbox.root)
    installer.write_record("direct", "0.1.0", "ABCDE12345")
    with pytest.raises(installer.InstallError, match="ownership has changed"):
        installer.desktop_owner("ABCDE12345")
    installer.write_record("direct", "0.1.0", "ZZZZZ12345")
    with pytest.raises(installer.InstallError, match="signing team differ"):
        installer.desktop_owner("ABCDE12345")


def test_desktop_install_reverifies_before_authorization_and_reuses_image(sandbox, desktop_candidate, monkeypatch, capsys):
    monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: False))
    with installer.user_package_lock():
        with pytest.raises(installer.InstallError, match="Terminal session"):
            installer.desktop_update(desktop_candidate, sandbox.root, True, [])
        monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: True))
        with pytest.raises(installer.InstallError, match="no longer matches"):
            installer.desktop_update(desktop_candidate, sandbox.root, True, [])
        assert installer.desktop_operation("desktop-stage", sandbox.root, "0.1.1")["state"] == "ready"
    image = sandbox.state / "pending-update/Nightr.dmg"
    events = mock_direct_install(sandbox, monkeypatch)
    monkeypatch.setattr(installer, "write_install_request", lambda *args: events.append(("request", args[2])))
    monkeypatch.setattr(installer, "download_verified_package", lambda *a: pytest.fail("must reuse the staged image"))
    monkeypatch.setattr(installer, "install_pkg", lambda path: events.append(("install", path.name)))
    def cancel(*args, **kwargs): raise KeyboardInterrupt
    with monkeypatch.context() as cancelled:
        cancelled.setattr(installer, "run_passthrough", cancel)
        assert installer.main(["desktop-update", "--json"]) == 1
        assert "cancelled" in json.loads(capsys.readouterr().out)["error"]
    assert image.is_file() and installer.read_pending() == desktop_candidate
    assert not any(event in ("coordinate", "install") for event, _ in events)
    events.clear()
    assert installer.main(["desktop-update", "--json"]) == 0
    assert json.loads(capsys.readouterr().out)["version"] == "0.1.1"
    assert not image.exists() and installer.read_pending() is None
    assert [entry for entry in events if entry[0] not in ("mount", "verify")] == [
        ("authorize", None), ("coordinate", "prepare-update"), ("request", "0.1.1"), ("install", "Nightr.pkg"),
        ("guard-finish", "0.1.1"), ("coordinate", "finish-update"),
    ]

@pytest.mark.parametrize("owner", ["direct", "homebrew"])
def test_settings_update_refused_resume_runs_once_after_unlock(sandbox, desktop_candidate, owner, monkeypatch, capsys):
    events = []
    monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: True))
    monkeypatch.setattr(installer, "desktop_owner", lambda _: ("0.1.0", owner))
    image = installer.download_verified_package(desktop_candidate, sandbox.root)
    with installer.user_package_lock():
        installer.write_pending(desktop_candidate, image if owner == "direct" else None)
    if owner == "homebrew":
        monkeypatch.setattr(installer, "verified_homebrew_contract", lambda _: "/synthetic/brew")
        monkeypatch.setattr(installer, "run", lambda *a, **k: str(image))

    @contextlib.contextmanager
    def machine_lock(*, required):
        assert required
        events.append("locked")
        try:
            yield True
        finally:
            events.append("unlocked")

    def commit(action, manifest, directory, *, resume_after_unlock, staged, global_lock_held):
        assert action == "update" and manifest == desktop_candidate and global_lock_held
        assert (staged is not None) == (owner == "direct")
        events.append("committed")
        resume_after_unlock.append("finish-update")
        return {"version": manifest["version"], "owner": owner}

    def refuse(action):
        with installer.user_package_lock():
            assert installer.read_pending() is None
            assert not (installer.pending_directory() / "Nightr.dmg").exists()
            events.append(action)
        raise installer.InstallError("restoration unconfirmed")

    monkeypatch.setattr(installer, "global_installation_lock", machine_lock)
    monkeypatch.setattr(installer, "perform", commit)
    monkeypatch.setattr(installer, "coordinate", refuse)
    assert installer.main(["desktop-update"]) == 1
    assert events == ["locked", "committed", "unlocked", "finish-update"]
    assert "protection could not resume" in capsys.readouterr().err


def test_lock_excludes_concurrent_update_and_rejects_symlink(sandbox):
    with installer.installation_lock():
        with pytest.raises(installer.InstallError, match="Another"): 
            with installer.installation_lock(): pass
    (sandbox.state / "package.lock").unlink()
    (sandbox.state / "package.lock").symlink_to(sandbox.root / "unrelated")
    with pytest.raises(OSError):
        with installer.installation_lock(): pass
    assert not (sandbox.root / "unrelated").exists()

def test_record_never_converts_owner_implicitly(sandbox, monkeypatch):
    installer.write_record("direct", "0.1.0", "ABCDE12345", "a" * 64)
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest())
    monkeypatch.setattr(installer.shutil, "which", lambda _: "/opt/homebrew/bin/brew")
    monkeypatch.setattr(installer, "run", lambda *a, **k: "nightr 0.1.0")
    assert installer.main(["adopt-homebrew", "--json"]) == 1
    assert installer.read_record()["owner"] == "direct"

def test_update_never_installs_absent_app(sandbox):
    with pytest.raises(installer.InstallError, match="never installs"):
        installer.perform("update", manifest(), sandbox.root)

def test_checksum_failure_precedes_mount_or_install(sandbox, monkeypatch):
    def fake_download(url, target, maximum): target.write_bytes(b"bad"); return 3
    monkeypatch.setattr(installer, "download", fake_download)
    with pytest.raises(installer.InstallError, match="checksum"):
        installer.perform("install", manifest(), sandbox.root)
    assert not sandbox.app.exists()

def test_noninteractive_install_never_silently_elevates(monkeypatch, tmp_path):
    monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: False))
    monkeypatch.setattr(installer.subprocess, "run", lambda *a, **k: pytest.fail("must not run sudo"))
    with pytest.raises(installer.InstallError, match="Administrator authorization"):
        installer.install_pkg(tmp_path / "Nightr.pkg")

def test_fixed_system_installer_is_only_elevation(monkeypatch, tmp_path):
    calls = []
    monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: True))
    monkeypatch.setattr(installer.subprocess, "run", lambda args, **kwargs: calls.append(args))
    path = tmp_path / "Nightr.pkg"; installer.install_pkg(path)
    assert calls == [["/usr/bin/sudo", "--", "/usr/sbin/installer", "-pkg", str(path), "-target", "/"]]

@pytest.fixture
def mocked_update(sandbox, monkeypatch):
    sandbox.app.mkdir(parents=True)
    return mock_direct_install(sandbox, monkeypatch)

def mock_direct_install(sandbox, monkeypatch):
    sandbox.state.mkdir(parents=True, mode=0o700, exist_ok=True)
    cache = sandbox.state / "packages"; cache.mkdir()
    old = cache / "Nightr-0.1.0-universal.dmg"; old.write_bytes(b"old signed image")
    installer.write_record("direct", "0.1.0", "ABCDE12345", installer._sha256(old))
    new = sandbox.root / "new.dmg"; new.write_bytes(b"new signed image")
    mount = sandbox.root / "mounted"; mount.mkdir()
    (mount / "Nightr.pkg").write_bytes(b"signed pkg")
    events = []
    @contextlib.contextmanager
    def mounted(path, directory):
        events.append(("mount", path.name)); yield mount
    monkeypatch.setattr(installer, "mounted_dmg", mounted)
    monkeypatch.setattr(installer, "download_verified_package", lambda *a: new)
    installed = "0.1.0"
    def verify(path, team, version=None):
        nonlocal installed
        if path == sandbox.app and version:
            installed = version
        events.append(("verify", version)); return version or installed
    monkeypatch.setattr(installer, "verify_app", verify)
    monkeypatch.setattr(installer, "homebrew_receipt", lambda *a, **k: False)
    def machine_lock(*, required, path=None):
        assert required
        return contextlib.nullcontext(installer.PackageLockHandle(-1, path or installer.GLOBAL_LOCK))
    monkeypatch.setattr(installer, "global_installation_lock", machine_lock)
    monkeypatch.setattr(installer, "verify_installed_root", lambda: None)
    monkeypatch.setattr(installer, "verify_package", lambda *a: None)
    monkeypatch.setattr(installer, "check_owned_link", lambda: None)
    monkeypatch.setattr(installer, "coordinate", lambda action: events.append(("coordinate", action)))
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: True))
    def authorize(arguments, **kwargs):
        assert arguments == ["/usr/bin/sudo", "-v"]
        events.append(("authorize", None))
    monkeypatch.setattr(installer.subprocess, "run", authorize)
    monkeypatch.setattr(installer, "finish_install_transaction", lambda transaction, team, **kwargs: events.append(("guard-" + kwargs.get("operation", "finish"), installer.read_record()["version"])))
    def run(arguments, **kwargs):
        if arguments[0] == "/usr/bin/codesign":
            assert arguments[-1] == installer.INSTALL_GUARD
            return ""
        assert arguments == ["/usr/sbin/pkgutil", "--pkg-info-plist", "ai.nightr.package"]
        return plistlib.dumps({"pkg-version": installed}).decode()
    monkeypatch.setattr(installer, "run", run)
    return events

@pytest.mark.parametrize("outcome", ["no-tty", "denied", "timeout", "interrupt"])
@pytest.mark.parametrize("owner", ["direct", "homebrew"])
def test_failed_authorization_preserves_running_controller(sandbox, mocked_update, monkeypatch, capsys, outcome, owner):
    if owner == "homebrew":
        installer.write_record("homebrew", "0.1.0", "ABCDE12345")
        monkeypatch.setattr(installer, "verified_homebrew_contract", lambda data: "/brew")
        monkeypatch.setattr(installer, "verify_installed_receipt", lambda team: "0.1.0")
        monkeypatch.setattr(installer, "verify_homebrew_receipt", lambda *args: None)
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: outcome != "no-tty"))
    attempts = []
    def reject(command, **kwargs):
        attempts.append(command)
        if outcome == "interrupt":
            raise KeyboardInterrupt
        if outcome == "timeout":
            raise subprocess.TimeoutExpired(command, 180)
        raise subprocess.CalledProcessError(1, command)
    monkeypatch.setattr(installer.subprocess, "run", reject)
    assert installer.main(["update", "--json"]) == 1
    error = json.loads(capsys.readouterr().out)["error"]
    assert not [event for event in mocked_update if event[0].startswith(("coordinate", "guard-"))]
    assert attempts == ([] if outcome == "no-tty" else [["/usr/bin/sudo", "-v"]])
    assert "reboot" not in error and "rollback" not in error
    assert installer.read_record()["version"] == "0.1.0"
    assert not (sandbox.state / "install-request.json").exists()

@pytest.mark.parametrize("defect", ["receipt", "guard"])
def test_matching_direct_record_cannot_bypass_installed_verification(sandbox, mocked_update, monkeypatch, capsys, defect):
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    def run(arguments, **kwargs):
        if arguments[0] == "/usr/bin/codesign" and defect == "guard":
            raise installer.InstallError("guard signature invalid")
        return plistlib.dumps({"pkg-version": "0.1.9"}).decode()
    def write(*args): raise OSError("request not written")
    monkeypatch.setattr(installer, "run", run)
    monkeypatch.setattr(installer, "write_install_request", write)
    assert installer.main(["update", "--json"]) == 1
    assert defect in json.loads(capsys.readouterr().out)["error"]
    assert not [event for event, _ in mocked_update if event in ("authorize", "coordinate")]


@pytest.mark.parametrize("outcome", ["lost reply", "interrupt", "busy", "marker", "receipt", "owner"])
@pytest.mark.parametrize("owner", ["direct", "homebrew"])
def test_uncertain_prepare_requires_verified_clean_shutdown(sandbox, mocked_update, monkeypatch, capsys, outcome, owner):
    if owner == "homebrew":
        installer.write_record("homebrew", "0.1.0", "ABCDE12345")
        monkeypatch.setattr(installer, "verified_homebrew_contract", lambda data: "/brew")
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    monkeypatch.setattr(installer, "install_pkg", lambda _: pytest.fail("no mutation after a lost acknowledgement"))
    monkeypatch.setattr(installer, "write_install_request", lambda *args: pytest.fail("no request after a lost acknowledgement"))
    actions = []
    def coordinate(action):
        actions.append(action)
        if action == "prepare-update":
            if outcome == "marker": installer.ROOT_MARKER.touch()
            if outcome == "interrupt": raise KeyboardInterrupt
            raise installer.InstallError("lost prepare reply")
        if action == "check-update-recovery":
            if outcome == "busy": raise installer.InstallError("owner still draining")
        elif action == "finish-update":
            # The recovery check runs under the gate; the launch must not.
            with installer.user_package_lock(): pass
    def verify_brew(brew, version):
        assert (brew, version) == ("/brew", "0.1.0")
        if actions and outcome == "owner": raise installer.InstallError("owner changed")
    monkeypatch.setattr(installer, "coordinate", coordinate)
    monkeypatch.setattr(installer, "verify_installed_receipt",
                        lambda team: "0.1.9" if actions and outcome == "receipt" else "0.1.0")
    monkeypatch.setattr(installer, "verify_homebrew_receipt", verify_brew)
    monkeypatch.setattr(installer, "homebrew_receipt", lambda **kw: bool(actions) and outcome == "owner")
    assert installer.main(["update", "--json"]) == 1
    error = json.loads(capsys.readouterr().out)["error"]
    assert installer.read_record()["version"] == "0.1.0"
    if outcome in ("lost reply", "interrupt"):
        assert actions == ["prepare-update", "check-update-recovery", "finish-update"]
        assert ("interrupted" if outcome == "interrupt" else "lost prepare reply") in error
    else:
        assert actions == (["prepare-update", "check-update-recovery"] if outcome == "busy" else ["prepare-update"])
        assert "could not confirm" in error


@pytest.mark.parametrize("failure", ["request", "interrupt", "rollback", "wrong receipt", "changed before request"])
def test_direct_update_recovers_only_a_verified_payload(sandbox, mocked_update, monkeypatch, capsys, failure):
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    installs = []
    def install(package):
        installs.append(package)
        if failure == "interrupt": raise KeyboardInterrupt
        if len(installs) == 1: raise installer.InstallError("simulated package error")
    def receipt(team):
        mocked_update.append(("receipt", team))
        changed = failure == "changed before request" and ("coordinate", "prepare-update") in mocked_update
        return "0.1.1" if changed or (failure == "wrong receipt" and installs) else "0.1.0"
    monkeypatch.setattr(installer, "install_pkg", install)
    monkeypatch.setattr(installer, "verify_installed_receipt", receipt)
    if failure in ("request", "changed before request"):
        def write(*args): raise OSError("request not written")
        monkeypatch.setattr(installer, "write_install_request", write)
    assert installer.main(["update", "--json"]) == 1
    error = json.loads(capsys.readouterr().out)["error"]
    assert installer.read_record()["version"] == "0.1.0"
    assert len(installs) == {"request": 0, "changed before request": 0, "interrupt": 1, "rollback": 2, "wrong receipt": 2}[failure]
    commands = [action for event, action in mocked_update if event == "coordinate"]
    if failure in ("request", "rollback"):
        assert commands == ["prepare-update", "finish-update"]
        if failure == "request":
            assert "request not written" in error
            assert not any(event.startswith("guard-") for event, _ in mocked_update)
        else:
            assert "previous signed version was restored" in error
            assert mocked_update[-3:] == [("receipt", "ABCDE12345"), ("guard-finish", "0.1.0"), ("coordinate", "finish-update")]
    else:
        assert commands == ["prepare-update"]
        assert ("guard-finish", "0.1.0") not in mocked_update
        assert {"interrupt": "interrupted", "wrong receipt": "rollback version",
                "changed before request": "could not confirm"}[failure] in error

def test_successful_update_coordinates_and_preserves_external_state(sandbox, mocked_update, monkeypatch):
    config = sandbox.state / "config.json"; config.write_text("settings and enabled intent")
    monkeypatch.setattr(installer, "install_pkg", lambda p: mocked_update.append(("install", str(p))))
    post = []
    result = installer.perform("update", manifest("0.1.1"), sandbox.root, resume_after_unlock=post)
    assert post == ["finish-update"]
    assert result["version"] == "0.1.1"
    assert [event[1] for event in mocked_update if event[0] == "coordinate"] == ["prepare-update"]
    if os.geteuid() != 0:
        assert mocked_update.index(("authorize", None)) < mocked_update.index(("coordinate", "prepare-update"))
    assert config.read_text() == "settings and enabled intent"
    assert (sandbox.state / "packages/Nightr-0.1.0-universal.dmg").exists()

def test_failed_update_rolls_back_verified_prior_package(sandbox, mocked_update, monkeypatch):
    attempts = []
    monkeypatch.setattr(installer, "run", lambda *a, **k: plistlib.dumps({"pkg-version": "0.1.0"}).decode())
    def install(package):
        attempts.append(package)
        if len(attempts) == 1: raise installer.InstallError("simulated interruption")
    monkeypatch.setattr(installer, "install_pkg", install)
    with pytest.raises(installer.InstallError, match="previous signed version was restored"):
        installer.perform("update", manifest("0.1.1"), sandbox.root)
    assert len(attempts) == 2
    assert installer.read_record()["version"] == "0.1.0"
    assert ("coordinate", "finish-update") not in mocked_update

def test_failed_rollback_reports_partial_failure_preserving_owner(sandbox, mocked_update, monkeypatch):
    monkeypatch.setattr(installer, "install_pkg", lambda p: (_ for _ in ()).throw(installer.InstallError("disk failure")))
    with pytest.raises(installer.InstallError, match="Update could not roll back safely"):
        installer.perform("update", manifest("0.1.1"), sandbox.root)
    assert installer.read_record()["version"] == "0.1.0"
    assert ("coordinate", "finish-update") not in mocked_update

def test_tampered_rollback_prevents_stopping_or_installing(sandbox, mocked_update):
    (sandbox.state / "packages/Nightr-0.1.0-universal.dmg").write_bytes(b"tampered")
    with pytest.raises(installer.InstallError, match="rollback is unavailable"):
        installer.perform("update", manifest("0.1.1"), sandbox.root)
    assert ("coordinate", "prepare-update") not in mocked_update

def test_homebrew_update_coordinates_relinquishes_and_keeps_owner(sandbox, monkeypatch, capsys):
    sandbox.app.mkdir(parents=True)
    installer.write_record("homebrew", "0.1.0", "ABCDE12345")
    events = []
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: True))
    monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    monkeypatch.setattr(installer, "verified_homebrew_contract", lambda *a, **k: "/opt/homebrew/bin/brew")
    installed_versions = iter(["0.1.0", "0.1.1"])
    monkeypatch.setattr(installer, "verify_installed_receipt", lambda team: next(installed_versions))
    monkeypatch.setattr(installer, "verify_homebrew_receipt", lambda brew, version: events.append("receipt " + version))
    monkeypatch.setattr(installer, "assert_no_marker", lambda: events.append("no marker"))
    monkeypatch.setattr(installer, "coordinate", lambda action: events.append(action))
    monkeypatch.setattr(installer, "run_passthrough", lambda arguments, **kwargs: events.append(arguments))
    handle = installer.PackageLockHandle(-1, installer.GLOBAL_LOCK)
    monkeypatch.setattr(handle, "release", lambda: events.append("unlock update"))
    monkeypatch.setattr(handle, "acquire", lambda: events.append("lock update"))
    @contextlib.contextmanager
    def machine_lock(*, required, path=None):
        assert required
        if path == installer.CONTROLLER_LOCK:
            events.append("exclusive controller")
            yield True
        else:
            yield handle
            handle.release()
    monkeypatch.setattr(installer, "global_installation_lock", machine_lock)
    assert installer.main(["update", "--json"]) == 0
    result = json.loads(capsys.readouterr().out)
    assert result == installer.read_record()
    assert result["owner"] == "homebrew" and result["version"] == "0.1.1"
    assert events == [
        "no marker", "receipt 0.1.0", ["/usr/bin/sudo", "-v"], "prepare-update",
        "exclusive controller", "unlock update", ["/opt/homebrew/bin/brew", "upgrade", "--cask", "agenthangar/tap/nightr"],
        "lock update", "no marker", "receipt 0.1.1", "unlock update", "finish-update",
    ]


def test_main_resumes_only_after_update_lock_has_been_released(sandbox, monkeypatch):
    held = False
    events = []
    @contextlib.contextmanager
    def lock():
        nonlocal held
        held = True
        try: yield True
        finally: held = False; events.append("unlocked")
    def perform(*args, **kwargs):
        assert held
        events.append("metadata committed")
        kwargs["resume_after_unlock"].append("finish-update")
        return {"version": "0.1.1", "owner": "direct"}
    def coordinate(action):
        assert not held
        events.append(action)
    monkeypatch.setattr(installer, "installation_lock", lock)
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    monkeypatch.setattr(installer, "perform", perform)
    monkeypatch.setattr(installer, "coordinate", coordinate)
    assert installer.main(["update", "--json"]) == 0
    assert events == ["metadata committed", "unlocked", "finish-update"]


def test_resume_failure_never_rolls_back_committed_new_version(sandbox, monkeypatch, capsys):
    calls = []
    def perform(*args, **kwargs):
        kwargs["resume_after_unlock"].append("finish-update")
        calls.append("committed")
        return {"version": "0.1.1", "owner": "direct"}
    def coordinate(action):
        calls.append(action); raise installer.InstallError("restart unavailable")
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    monkeypatch.setattr(installer, "perform", perform)
    monkeypatch.setattr(installer, "coordinate", coordinate)
    assert installer.main(["update", "--json"]) == 1
    assert calls == ["committed", "finish-update"]
    assert "committed" in json.loads(capsys.readouterr().out)["error"]


def test_other_user_controller_prevents_replacement(sandbox, mocked_update, monkeypatch):
    @contextlib.contextmanager
    def occupied(**kwargs):
        raise installer.InstallError("Another user's controller is active")
        yield
    monkeypatch.setattr(installer, "global_installation_lock", occupied)
    monkeypatch.setattr(installer, "install_pkg", lambda _: pytest.fail("must preserve live controller's package"))
    post = []
    with pytest.raises(installer.InstallError, match="controller is active"):
        installer.perform("update", manifest("0.1.1"), sandbox.root, resume_after_unlock=post)
    assert post == ["finish-update"]
    assert installer.read_record()["version"] == "0.1.0"


def test_direct_update_refuses_detected_homebrew_owner(sandbox, mocked_update, monkeypatch):
    monkeypatch.setattr(installer, "homebrew_receipt", lambda *a, **k: True)
    with pytest.raises(installer.InstallError, match="Homebrew receipt"):
        installer.perform("update", manifest("0.1.1"), sandbox.root)
    assert ("coordinate", "prepare-update") not in mocked_update


def test_package_preinstall_preserves_existing_global_lock_inodes():
    source = (ROOT / "packaging/package-scripts/preinstall").read_text()
    assert 'exec "$scripts/ai.nightr.installguard" begin "$1" "$3"' in source
    assert "exit 78" in source
    assert "/bin/rm" not in source
    assert "/bin/mv" not in source


def test_machine_lock_excludes_independent_descriptors_without_root_mutation(tmp_path, monkeypatch):
    """Use a synthetic root metadata view; exercise real OS flock in temp only."""
    path = tmp_path / "update.lock"; path.write_text(""); path.chmod(0o666)
    original_fstat = os.fstat
    monkeypatch.setattr(Path, "lstat", lambda *a, **k: SimpleNamespace(st_uid=0, st_mode=0o040755))
    def root_file_metadata(fd):
        info = original_fstat(fd)
        return SimpleNamespace(**{name: (0 if name == "st_uid" else getattr(info, name)) for name in dir(info) if name.startswith("st_")})
    monkeypatch.setattr(installer.os, "fstat", root_file_metadata)
    with installer.global_installation_lock(required=True, path=path):
        with pytest.raises(installer.InstallError, match="Another user's"):
            with installer.global_installation_lock(required=True, path=path): pass


def test_machine_lock_rejects_wrong_owner_mode_and_link_count(tmp_path, monkeypatch):
    path = tmp_path / "update.lock"; path.write_text("")
    monkeypatch.setattr(Path, "lstat", lambda *a, **k: SimpleNamespace(st_uid=0, st_mode=0o040755))
    original_fstat = os.fstat
    for owner, mode, links in [(501, 0o100666, 1), (0, 0o100600, 1), (0, 0o100666, 2)]:
        def metadata(fd, owner=owner, mode=mode, links=links):
            info = original_fstat(fd)
            overrides = {"st_uid": owner, "st_mode": mode, "st_nlink": links}
            return SimpleNamespace(**{name: overrides.get(name, getattr(info, name)) for name in dir(info) if name.startswith("st_")})
        monkeypatch.setattr(installer.os, "fstat", metadata)
        with pytest.raises(installer.InstallError, match="Unsafe machine package lock"):
            with installer.global_installation_lock(required=True, path=path): pass


def test_private_request_is_bound_to_process_uid_uuid_and_exact_package(sandbox):
    sandbox.state.mkdir(mode=0o700)
    transaction = "877dedda-245d-4c6c-83ab-f3932d3fc663"
    package = Path("/Volumes/VerifiedImage/Nightr.pkg")
    installer.write_install_request(transaction, package, "0.1.1", "0.1.0", "ABCDE12345")
    path = sandbox.state / "install-request.json"
    request = json.loads(path.read_text())
    assert request["owner"] == installer.current_process_identity()
    assert request["transaction"] == transaction
    assert request["packagePath"] == str(package)
    assert request["version"] == "0.1.1"
    assert path.stat().st_mode & 0o777 == 0o600


def test_marker_blocks_managed_transaction_before_quiescing(sandbox, monkeypatch):
    marker = sandbox.root / "root-marker.json"; marker.write_text("pending")
    monkeypatch.setattr(installer, "ROOT_MARKER", marker)
    monkeypatch.setattr(installer, "coordinate", lambda *a: pytest.fail("must not quiesce an unrelated transaction"))
    with pytest.raises(installer.InstallError, match="transaction is pending"):
        with installer.installation_lock(): pass


def test_committed_new_package_is_never_rolled_back_after_finish_failure(sandbox, mocked_update, monkeypatch):
    installs = []
    monkeypatch.setattr(installer, "install_pkg", lambda path: installs.append(path))
    monkeypatch.setattr(installer, "finish_install_transaction", lambda *a: (_ for _ in ()).throw(installer.InstallError("marker retained")))
    post = []
    with pytest.raises(installer.InstallError, match="were committed"):
        installer.perform("update", manifest("0.1.1"), sandbox.root, resume_after_unlock=post)
    assert len(installs) == 1
    assert installer.read_record()["version"] == "0.1.1"
    assert post == []


def test_runtime_homebrew_contract_requires_exact_audited_template(monkeypatch):
    monkeypatch.setattr(installer, "HOMEBREW_CONTRACT_VERIFIED", True)
    monkeypatch.setattr(installer.shutil, "which", lambda _: "/opt/homebrew/bin/brew")
    data = manifest("0.1.1")
    source = installer.AUDITED_CASK_TEMPLATE.replace("{{VERSION}}", data["version"]).replace("{{SHA256}}", data["asset"]["sha256"])
    monkeypatch.setattr(installer, "run", lambda arguments, **k: "agenthangar/tap\n" if arguments[1] == "tap" else source)
    assert installer.verified_homebrew_contract(data) == str(Path("/opt/homebrew/bin/brew").resolve())
    monkeypatch.setattr(installer, "run", lambda arguments, **k: "agenthangar/tap\n" if arguments[1] == "tap" else source + '\nuninstall quit: "ai.nightr.app"\n')
    with pytest.raises(installer.InstallError, match="unreviewed actions"):
        installer.verified_homebrew_contract(data)


def test_unknown_homebrew_contract_falls_back_only_for_fresh_install(monkeypatch):
    monkeypatch.setattr(installer, "HOMEBREW_CONTRACT_VERIFIED", False)
    assert installer.verified_homebrew_contract(manifest(), required=False) is None
    with pytest.raises(installer.InstallError, match="no approved Homebrew"):
        installer.verified_homebrew_contract(manifest())


@pytest.fixture
def brew_test_state(sandbox, monkeypatch):
    brew = sandbox.root / "brew"
    link = sandbox.root / "brew-link"
    link.symlink_to(brew)
    caskroom = sandbox.root / "Caskroom"
    monkeypatch.setattr(installer.shutil, "which", lambda _: str(link))
    monkeypatch.setattr(installer, "ROOT_MARKER", sandbox.root / "package-transaction.json")
    monkeypatch.setattr(installer, "installation_lock", lambda: contextlib.nullcontext(False))
    monkeypatch.setattr(installer, "global_installation_lock", lambda **kwargs: contextlib.nullcontext(True))
    monkeypatch.setattr(installer, "check_owned_link", lambda: None)
    monkeypatch.setattr(installer, "download_verified_package", lambda *args: pytest.fail("must not choose the direct package"))
    return SimpleNamespace(brew=str(brew), caskroom=caskroom)


def cask_receipt(caskroom, version, tap="agenthangar/tap"):
    metadata = caskroom / "nightr" / ".metadata"
    metadata.mkdir(parents=True)
    path = metadata / "INSTALL_RECEIPT.json"
    path.write_text(json.dumps({"source": {"tap": tap, "version": version}}))
    return path


@pytest.mark.parametrize("variant,tap_added,installed", [
    ("missing tap", True, True),
    ("already tapped", False, True),
    ("tap failed", False, False),
    ("bad cask", True, False),
    ("app appeared", True, False),
    ("existing receipt", False, False),
    ("existing record", False, False),
    ("existing app symlink", False, False),
    ("unrelated link", False, False),
    ("pending marker", False, False),
    ("missing Homebrew", False, False),
])
def test_strict_homebrew_install_checks_before_mutating(sandbox, brew_test_state, monkeypatch, capsys, variant, tap_added, installed):
    brew, caskroom = brew_test_state.brew, brew_test_state.caskroom
    data = manifest()
    source = installer.AUDITED_CASK_TEMPLATE.replace("{{VERSION}}", data["version"]).replace("{{SHA256}}", data["asset"]["sha256"])
    events = []

    def release(directory):
        events.append("release checked")
        return data

    def query(arguments, *, env_updates, stdout_only):
        assert arguments[0] == brew and stdout_only
        assert env_updates["HOMEBREW_NO_AUTO_UPDATE"] == env_updates["HOMEBREW_NO_INSTALL_FROM_API"] == "1"
        action = arguments[1:]
        if action == ["--caskroom"]:
            return str(caskroom)
        if action == ["tap"]:
            return "agenthangar/tap\n" if variant == "already tapped" else "different/tap\n"
        assert action == ["cat", "--cask", "agenthangar/tap/nightr"]
        assert env_updates["HOMEBREW_BAT"] == "0" and env_updates["HOMEBREW_DEVELOPER"] == "1"
        events.append("audit")
        if variant == "bad cask":
            return source.replace("  pkg", '  preflight do\n    system_command "/tmp/extra"\n  end\n  pkg')
        return source

    def mutate(arguments, *, env_updates, timeout):
        assert arguments[0] == brew
        assert env_updates["HOMEBREW_NO_AUTO_UPDATE"] == env_updates["HOMEBREW_NO_INSTALL_FROM_API"] == "1"
        action = arguments[1:]
        if action == ["tap", "agenthangar/tap"]:
            if variant == "tap failed":
                raise installer.InstallError("tap failed")
            events.append("tap added")
            if variant == "app appeared":
                sandbox.app.mkdir(parents=True)
            return
        assert action == ["install", "--cask", "agenthangar/tap/nightr"]
        assert env_updates["HOMEBREW_NO_INSTALL_CLEANUP"] == env_updates["HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK"] == "1"
        events.append("cask installed")
        cask_receipt(caskroom, "0.1.0")

    def verified_package(team):
        assert team == data["teamID"]
        events.append("package verified")
        return "0.1.0"

    monkeypatch.setattr(installer, "latest_manifest", release)
    monkeypatch.setattr(installer, "run", query)
    monkeypatch.setattr(installer, "run_passthrough", mutate)
    monkeypatch.setattr(installer, "verify_installed_receipt", verified_package)
    if variant == "existing receipt":
        cask_receipt(caskroom, "0.1.0", tap="another/tap")
    elif variant == "existing record":
        installer.write_record("direct", "0.1.0", data["teamID"])
    elif variant == "existing app symlink":
        sandbox.app.parent.mkdir()
        sandbox.app.symlink_to(sandbox.root / "missing")
    elif variant == "unrelated link":
        def blocked_link():
            raise installer.InstallError("Unrelated Nightr link")
        monkeypatch.setattr(installer, "check_owned_link", blocked_link)
    elif variant == "pending marker":
        installer.ROOT_MARKER.touch()
    elif variant == "missing Homebrew":
        monkeypatch.setattr(installer.shutil, "which", lambda _: None)

    status = installer.main(["install", "--homebrew-only", "--json"])
    assert events[0] == "release checked"
    assert ("tap added" in events) is tap_added
    assert ("cask installed" in events) is installed
    result = json.loads(capsys.readouterr().out)
    if installed:
        assert events[-3:] == ["audit", "cask installed", "package verified"]
        assert status == 0 and result["owner"] == "homebrew"
    else:
        assert "package verified" not in events
        assert status == 1 and "error" in result
        assert installer.read_record() is None or installer.read_record()["owner"] == "direct"


@pytest.mark.parametrize("status,expected", [(404, "No public signed Nightr release"), (503, "HTTP Error 503")])
def test_guided_homebrew_unpublished_release_stops_before_brew(sandbox, brew_test_state, monkeypatch, capsys, status, expected):
    def download(url, *args):
        assert url == installer.API
        raise installer.HTTPError(url, status, "request failed", None, None)
    monkeypatch.setattr(installer, "download", download)
    monkeypatch.setattr(installer, "run", lambda *args, **kwargs: pytest.fail("release must be checked first"))
    assert installer.main(["install", "--homebrew-only", "--json"]) == 1
    assert expected in json.loads(capsys.readouterr().out)["error"]


def test_homebrew_only_is_limited_to_fresh_install(sandbox, brew_test_state, monkeypatch, capsys):
    monkeypatch.setattr(installer, "latest_manifest", lambda _: pytest.fail("invalid use should fail early"))
    assert installer.main(["update", "--homebrew-only", "--json"]) == 1
    assert "requires a fresh install" in json.loads(capsys.readouterr().out)["error"]


@pytest.mark.parametrize("variant", ["valid", "missing", "wrong tap", "missing tap", "wrong version", "malformed", "metadata symlink", "receipt symlink", "oversized"])
def test_qualified_homebrew_receipt_reads_only_the_real_installed_metadata(sandbox, tmp_path, monkeypatch, variant):
    caskroom = tmp_path / "Caskroom"
    receipt = cask_receipt(caskroom, "0.1.0")
    if variant == "missing":
        receipt.unlink()
    elif variant == "wrong tap":
        receipt.write_text(json.dumps({"source": {"tap": "other/tap", "version": "0.1.0"}}))
    elif variant == "missing tap":
        receipt.write_text(json.dumps({"source": {"version": "0.1.0"}}))
    elif variant == "wrong version":
        receipt.write_text(json.dumps({"source": {"tap": "agenthangar/tap", "version": "0.1.1"}}))
    elif variant == "malformed":
        receipt.write_text("{")
    elif variant == "metadata symlink":
        metadata = receipt.parent
        metadata.rename(tmp_path / "unrelated")
        metadata.symlink_to(tmp_path / "unrelated")
    elif variant == "receipt symlink":
        receipt.rename(tmp_path / "unrelated")
        receipt.symlink_to(tmp_path / "unrelated")
    elif variant == "oversized":
        receipt.write_bytes(b" " * (1024 * 1024 + 1))
    def query(arguments, **kwargs):
        assert arguments == ["/brew", "--caskroom"]
        return str(caskroom)
    monkeypatch.setattr(installer, "run", query)
    if variant == "valid":
        installer.verify_homebrew_receipt("/brew", "0.1.0")
    else:
        with pytest.raises(installer.InstallError, match="cask receipt"):
            installer.verify_homebrew_receipt("/brew", "0.1.0")


@pytest.mark.parametrize("version,action,tap,expected", [
    ("0.1.0", "update", "agenthangar/tap", "upgrade"),
    ("0.1.1", "update", "agenthangar/tap", "adopt"),
    ("0.1.2", "update", "agenthangar/tap", "adopt"),
    ("0.1.0", "update", "another/tap", "refuse"),
    ("0.1.0", "check", "agenthangar/tap", "read"),
])
def test_existing_unrecorded_homebrew_update_checks_ownership(sandbox, brew_test_state, monkeypatch, capsys, version, action, tap, expected):
    sandbox.app.mkdir(parents=True)
    cask_receipt(brew_test_state.caskroom, version, tap=tap)
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest("0.1.1"))
    events = []

    def query(arguments, **kwargs):
        assert expected != "read"
        assert arguments[-1] == "--caskroom"
        return str(brew_test_state.caskroom)

    def contract(data):
        events.append("audit")
        return brew_test_state.brew

    def signed_receipt(team):
        assert team == "ABCDE12345"
        events.append("signed receipt")
        return version

    def transaction(mode, data, handle, post, existing, *, brew):
        assert mode == "update" and existing and brew == brew_test_state.brew
        assert installer.read_record()["version"] == version
        events.append("upgrade")
        return installer.write_record("homebrew", data["version"], data["teamID"])

    monkeypatch.setattr(installer, "run", query)
    monkeypatch.setattr(installer, "verified_homebrew_contract", contract)
    monkeypatch.setattr(installer, "verify_installed_receipt", signed_receipt)
    monkeypatch.setattr(installer, "brew_transaction", transaction)
    status = installer.main([action, "--json"])
    result = json.loads(capsys.readouterr().out)
    if expected == "read":
        assert status == 0 and result["installed"] and result["owner"] is None
        assert events == [] and installer.read_record() is None
    elif expected == "refuse":
        assert status == 1 and "AgentHangar tap" in result["error"]
        assert installer.read_record() is None
    else:
        assert status == 0 and result["owner"] == "homebrew"
        assert result["version"] == ("0.1.1" if expected == "upgrade" else version)
        assert events == ["audit", "signed receipt"] + (["upgrade"] if expected == "upgrade" else [])


def test_whole_file_posix_gate_excludes_another_process(tmp_path, monkeypatch):
    import subprocess
    import sys
    path = tmp_path / "update.lock"; path.write_text(""); path.chmod(0o666)
    original_fstat = os.fstat
    monkeypatch.setattr(installer, "GLOBAL_LOCK", path)
    monkeypatch.setattr(Path, "lstat", lambda *a, **k: SimpleNamespace(st_uid=0, st_mode=0o040755))
    def root_metadata(fd):
        info = original_fstat(fd)
        return SimpleNamespace(**{name: (0 if name == "st_uid" else getattr(info, name)) for name in dir(info) if name.startswith("st_")})
    monkeypatch.setattr(installer.os, "fstat", root_metadata)
    code = "import fcntl,os,sys; fd=os.open(sys.argv[1],os.O_RDWR);\ntry: fcntl.lockf(fd,fcntl.LOCK_EX|fcntl.LOCK_NB,0,0,os.SEEK_SET)\nexcept BlockingIOError: sys.exit(0)\nelse: sys.exit(1)"
    environment = {key: value for key, value in os.environ.items() if not key.startswith("COV_CORE_")}
    with installer.global_installation_lock(required=True, path=path):
        result = subprocess.run([sys.executable, "-c", code, str(path)], env=environment, check=False, timeout=5)
        assert result.returncode == 0


def test_generated_cask_template_matches_runtime_audit_contract():
    assert (ROOT / "packaging/nightr.rb.in").read_text() == installer.AUDITED_CASK_TEMPLATE
    for action in ["uninstall", "quit", "launchctl", "pkgutil", "preflight", "postflight"]:
        assert action not in installer.AUDITED_CASK_TEMPLATE


@pytest.mark.skipif(installer.sys.platform != "darwin", reason="Darwin kernel identity API")
def test_darwin_process_identity_uses_kernel_birth_and_boot_session():
    identity = installer.current_process_identity()
    assert identity["pid"] == os.getpid()
    assert identity["uid"] == os.geteuid()
    assert identity["processStartSeconds"] > 0
    assert 0 <= identity["processStartMicroseconds"] < 1_000_000
    assert len(identity["bootID"]) == 36



@pytest.mark.parametrize("owned", [False, True])
def test_unknown_homebrew_query_never_adopts_or_replaces_existing_app(sandbox, monkeypatch, owned):
    sandbox.app.mkdir(parents=True)
    if owned: installer.write_record("direct", "0.1.0", "ABCDE12345", "a" * 64)
    monkeypatch.setattr(installer.shutil, "which", lambda _: "/broken/brew")
    monkeypatch.setattr(installer, "run", lambda *a, **k: (_ for _ in ()).throw(installer.InstallError("receipt unavailable")))
    monkeypatch.setattr(installer, "coordinate", lambda *a: pytest.fail("must not quiesce"))
    monkeypatch.setattr(installer, "install_pkg", lambda *a: pytest.fail("must not replace"))
    monkeypatch.setattr(installer, "write_record", lambda *a, **k: pytest.fail("must not adopt or change owner"))
    with pytest.raises(installer.InstallError, match="ownership could not be checked"):
        installer.perform("update", manifest("0.1.1"), sandbox.root)


def test_caskroom_uses_token_entry_to_check_ownership(sandbox, monkeypatch):
    monkeypatch.setattr(installer.shutil, "which", lambda _: "/brew")
    calls = []
    def query(arguments, **kwargs):
        calls.append(arguments)
        return str(sandbox.root)
    monkeypatch.setattr(installer, "run", query)
    assert installer.homebrew_receipt() is False
    (sandbox.root / "nightr").symlink_to(sandbox.root / "missing")
    assert installer.homebrew_receipt() is True
    assert calls == [["/brew", "--caskroom"]] * 2
    monkeypatch.setattr(installer, "run", lambda *args, **kwargs: "relative/path\n")
    with pytest.raises(installer.InstallError, match="ownership could not be checked"):
        installer.homebrew_receipt()


@pytest.fixture
def cask_prefixes(sandbox, monkeypatch):
    selected = sandbox.root / "selected/Caskroom/nightr"
    monkeypatch.setattr(installer, "homebrew_cask_directory", lambda _: selected)
    monkeypatch.setattr(installer.shutil, "which", lambda _: "/brew")
    return SimpleNamespace(selected=selected, standards=installer.STANDARD_CASKS)


@pytest.mark.parametrize("case", ["selected", "off-prefix", "dangling-off-prefix", "ambiguous", "unreadable"])
def test_homebrew_receipt_checks_all_prefixes(sandbox, cask_prefixes, monkeypatch, case):
    if case in ("selected", "ambiguous"):
        cask_prefixes.selected.mkdir(parents=True)
    if case in ("off-prefix", "dangling-off-prefix", "ambiguous"):
        other = cask_prefixes.standards[0]
        other.parent.mkdir(parents=True, exist_ok=True)
        if case == "dangling-off-prefix":
            other.symlink_to(other.parent / "missing")
        else:
            other.mkdir()
    if case == "unreadable":
        original = Path.lstat
        def attributes(path, *args, **kwargs):
            if path == cask_prefixes.standards[1]:
                raise PermissionError("synthetic unreadable receipt")
            return original(path, *args, **kwargs)
        monkeypatch.setattr(Path, "lstat", attributes)
    if case == "selected":
        # A lone custom-prefix receipt remains a valid Homebrew owner.
        assert installer.homebrew_receipt() is True
    else:
        match = {"off-prefix": "unresolved", "dangling-off-prefix": "unresolved",
                 "ambiguous": "ambiguous", "unreadable": "could not be checked"}[case]
        with pytest.raises(installer.InstallError, match=match):
            installer.homebrew_receipt()


def test_direct_adoption_rejects_off_prefix_receipt_without_mutation(sandbox, cask_prefixes, monkeypatch):
    cask_prefixes.standards[0].mkdir(parents=True)
    def unexpected():
        raise AssertionError("direct adoption continued with unresolved ownership")
    monkeypatch.setattr(installer, "verify_installed_root", unexpected)
    with pytest.raises(installer.InstallError, match="unresolved"):
        installer.adopt_direct(manifest(), sandbox.root)
    assert installer.read_record() is None


def test_first_update_rejects_off_prefix_receipt_before_adoption(sandbox, cask_prefixes, monkeypatch):
    sandbox.app.mkdir(parents=True)
    cask_prefixes.standards[0].mkdir(parents=True)
    def unexpected(*args, **kwargs):
        raise AssertionError("first update continued with unresolved ownership")
    monkeypatch.setattr(installer, "verify_installed_root", unexpected)
    monkeypatch.setattr(installer, "coordinate", unexpected)
    with pytest.raises(installer.InstallError, match="unresolved"):
        installer.perform("update", manifest("0.1.1"), sandbox.root)
    assert installer.read_record() is None


def test_desktop_stage_rejects_off_prefix_receipt_before_staging(sandbox, cask_prefixes, monkeypatch):
    make_app(sandbox.app)
    data = manifest("0.1.1")
    monkeypatch.setattr(installer, "latest_manifest", lambda _: data)
    monkeypatch.setattr(installer, "verify_installed_receipt", lambda _: "0.1.0")
    def unexpected(*args, **kwargs):
        raise AssertionError("desktop staging continued with unresolved ownership")
    monkeypatch.setattr(installer, "download_verified_package", unexpected)
    cask_prefixes.standards[0].mkdir(parents=True)
    with pytest.raises(installer.InstallError, match="unresolved"):
        installer.desktop_operation("desktop-stage", sandbox.root, "0.1.1")
    assert not (sandbox.state / "pending-update").exists()
    assert installer.read_record() is None


def test_explicit_homebrew_adoption_rejects_ambiguous_prefixes(sandbox, cask_prefixes, monkeypatch):
    cask_receipt(cask_prefixes.selected.parent, "0.1.0")
    cask_prefixes.standards[0].mkdir(parents=True)
    monkeypatch.setattr(installer, "verify_installed_receipt", lambda _: "0.1.0")
    with pytest.raises(installer.InstallError, match="ambiguous"):
        installer.adopt_homebrew(manifest(), None, "/brew")
    assert installer.read_record() is None


def test_missing_brew_requires_known_direct_owner_and_absent_standard_receipts(tmp_path, monkeypatch):
    standards = (tmp_path / "opt/Caskroom/nightr", tmp_path / "local/Caskroom/nightr")
    monkeypatch.setattr(installer, "STANDARD_CASKS", standards)
    monkeypatch.setattr(installer.shutil, "which", lambda _: None)
    original = Path.lstat
    def attributes(path, *args, **kwargs):
        if path in standards: raise FileNotFoundError
        return original(path, *args, **kwargs)
    monkeypatch.setattr(Path, "lstat", attributes)
    assert installer.homebrew_receipt(known_direct=True) is False
    with pytest.raises(installer.InstallError, match="ownership is unknown"):
        installer.homebrew_receipt()


def test_fresh_no_app_can_choose_direct_without_asserting_brew_receipt_absence(sandbox, monkeypatch):
    monkeypatch.setattr(installer, "homebrew_receipt", lambda *a, **k: pytest.fail("no existing app ownership claim is needed"))
    monkeypatch.setattr(installer, "download_verified_package", lambda *a: (_ for _ in ()).throw(installer.InstallError("direct release selected")))
    with pytest.raises(installer.InstallError, match="direct release selected"):
        installer.perform("install", manifest(), sandbox.root)


def test_pending_root_phase_prevents_starting_a_second_installer_for_rollback(sandbox, mocked_update, monkeypatch):
    installs = []
    def install(path): installs.append(path); raise installer.InstallError("client timed out while PackageKit may still be active")
    def guard(transaction, team, **kwargs):
        assert kwargs["operation"] == "rollback-ready"
        raise installer.InstallError("root phase is still pending; reboot required")
    monkeypatch.setattr(installer, "install_pkg", install)
    monkeypatch.setattr(installer, "finish_install_transaction", guard)
    post = []
    with pytest.raises(installer.InstallError, match="reboot"):
        installer.perform("update", manifest("0.1.1"), sandbox.root, resume_after_unlock=post)
    assert len(installs) == 1
    assert installer.read_record()["version"] == "0.1.0"
    assert post == []


def test_explicit_manual_direct_claim_verifies_package_when_brew_is_absent(sandbox, monkeypatch):
    sandbox.state.mkdir(mode=0o700)
    contents = sandbox.app / "Contents"; contents.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "0.1.0"}))
    image = sandbox.root / "verified.dmg"; image.write_bytes(b"verified release image")
    mount = sandbox.root / "mounted"; mount.mkdir()
    package = mount / "Nightr.pkg"; package.write_bytes(b"verified installer")
    verified = []
    original_lstat = Path.lstat
    def attributes(path, *args, **kwargs):
        if path in installer.STANDARD_CASKS: raise FileNotFoundError
        return original_lstat(path, *args, **kwargs)
    @contextlib.contextmanager
    def mounted(path, directory): yield mount
    monkeypatch.setattr(Path, "lstat", attributes)
    monkeypatch.setattr(installer, "verify_installed_root", lambda: verified.append("root ownership"))
    monkeypatch.setattr(installer, "run", lambda *a, **k: plistlib.dumps({"pkg-version": "0.1.0"}).decode())
    monkeypatch.setattr(installer, "verify_app", lambda path, team, version=None: verified.append(("app", path, team, version)))
    monkeypatch.setattr(installer, "download_verified_package", lambda *a: image)
    monkeypatch.setattr(installer, "mounted_dmg", mounted)
    monkeypatch.setattr(installer, "verify_package", lambda path, team: verified.append(("package", path, team)))
    with pytest.raises(installer.InstallError, match="ownership is unknown"):
        installer.adopt_direct(manifest(), sandbox.root)
    assert verified == []
    assert not (sandbox.state / "installation.json").exists()
    result = installer.adopt_direct(manifest(), sandbox.root, explicit_claim=True)
    assert result["owner"] == "direct" and result["version"] == "0.1.0"
    assert result["artifactSHA256"] == installer._sha256(image)
    expected = ["root ownership", ("app", sandbox.app, "ABCDE12345", "0.1.0"),
                ("app", mount / "Nightr.app", "ABCDE12345", "0.1.0"),
                ("package", package, "ABCDE12345")]
    assert verified == expected
    verified.clear()
    assert installer.adopt_direct(manifest(), sandbox.root, explicit_claim=True)["owner"] == "direct"
    assert verified == expected


class PackageHost:
    """Synthetic macOS boundaries for the complete repair and removal coordinators."""

    def __init__(self, sandbox, capsys):
        self.root, self.app, self.state = sandbox.root, sandbox.app, sandbox.state
        self.capsys = capsys
        self.release = manifest()
        self.payload = b"synthetic signed 0.1.0 image"
        self.digest = hashlib.sha256(self.payload).hexdigest()
        self.release["asset"].update(size=len(self.payload), sha256=self.digest)
        self.tap = installer.AUDITED_CASK_TEMPLATE.replace("{{VERSION}}", "0.1.0").replace("{{SHA256}}", self.digest)
        self.brew = str((self.root / "bin/brew").resolve())
        self.caskroom = self.root / "Caskroom"
        self.cask = self.caskroom / "nightr"
        self.brew_image = self.root / "brew-cache.dmg"
        self.cache = self.state / "packages" / self.release["asset"]["name"]
        self.request = self.state / "install-request.json"
        self.guard = self.root / "ai.nightr.installguard"
        self.guard.touch(mode=0o755)
        self.mount = self.root / "mounted"
        self.pkg = self.mount / "Nightr.pkg"
        for app in (self.app, self.mount / "Nightr.app"):
            make_app(app)
            app.chmod(0o755)
            (app / "Contents").chmod(0o755)
            binaries = app / "Contents/MacOS"
            binaries.mkdir(mode=0o755)
            for name in ("nightr-native", "nightr-powerhelper", "NightrNetworkWorker"):
                (binaries / name).touch(mode=0o755)
        self.pkg.write_bytes(b"synthetic installer")
        self.identity = self.app.stat()
        self.config = Path(os.environ["XDG_CONFIG_HOME"]) / "nosleep/config.json"
        assert self.root in self.config.parents
        self.config.parent.mkdir(parents=True)
        self.preferences = b'{"battery_below":23,"launch_at_login":false,"hotspot_ssid":"Sample"}'
        self.config.write_bytes(self.preferences)
        self.events, self.downloads, self.locks, self.held = [], [], [], []
        self.signed, self.assessed = set(), set()
        self.installed_at = 1700000000
        self.fault = None
        self.failure_stderr = None
        self.tty = True

    def seed(self, owner):
        self.record = installer.write_record(owner, "0.1.0", "ABCDE12345", self.digest if owner == "direct" else None)
        (self.state / "runtime").mkdir(mode=0o700)
        if owner == "homebrew":
            self.receipt = cask_receipt(self.caskroom, "0.1.0")
            self.recipe = self.receipt.parent / "0.1.0/20261230101010.001/Casks/nightr.internal.json"
            self.recipe.parent.mkdir(parents=True)
            self.recipe.write_text(json.dumps({"version": "0.1.0", "artifacts": []}))
            self.original_cask = (self.receipt.read_bytes(), self.recipe.read_bytes())
        else:
            self.cache.parent.mkdir(mode=0o700)
            self.cache.write_bytes(self.payload)

    def restore_signed_package(self):
        # Model /usr/sbin/installer from the matching read-only image. The
        # standalone package has no access to the account or Homebrew state.
        assert not self.app.exists() and not self.guard.exists()
        installer.assert_no_marker()
        installer.shutil.copytree(self.mount / "Nightr.app", self.app)
        self.identity = self.app.stat()
        self.guard.touch(mode=0o755)
        self.installed_at += 10

    def invoke(self, action, *, answer=None, status=0, json_output=True):
        def respond():
            assert answer is not None and not self.events, "unexpected interactive prompt"
            self.events.append("consent")
            return answer

        self.action = action
        installer.sys.stdin.readline = respond
        actual = installer.main([action, *(["--json"] if json_output else [])])
        output = self.capsys.readouterr()
        assert actual == status, output
        assert not self.held
        assert self.config.read_bytes() == self.preferences
        if not json_output:
            assert status and not output.out
            return output, output.err
        result = json.loads(output.out)
        if status:
            assert result["error"]
        return result, output.err

    def download(self, url, path, maximum):
        assert self.action in ("reinstall", "adopt-direct") and "authorize" not in self.events
        self.downloads.append(url)
        if url == "https://github.com/agenthangar/nightr/releases/download/v0.1.0/nightr-release.json":
            return path.write_text(json.dumps(self.release))
        assert url == self.release["asset"]["url"] and self.record["owner"] == "direct"
        return path.write_bytes(self.payload)

    def mounted(self, image, directory):
        assert image.read_bytes() == self.payload
        return contextlib.nullcontext(self.mount)

    @contextlib.contextmanager
    def machine_lock(self, *, required, path=None, **kwargs):
        path = path or installer.GLOBAL_LOCK
        assert required and path not in self.locks, "machine gate was dropped and reacquired"
        self.locks.append(path)
        if path == installer.CONTROLLER_LOCK:
            assert self.held == [installer.GLOBAL_LOCK] and self.events[-1] == "prepare-update"
            if self.action == "uninstall":
                assert kwargs.get("identify"), "the guard must be able to identify the controller lock owner"
            if self.fault == "controller-lock":
                raise installer.InstallError("Another Nightr controller is running. Stop it before removing Nightr.")
        self.held.append(path)
        try:
            yield True
        finally:
            released = self.held.pop()
            assert released == path

    def event(self, name, gates=2):
        assert self.held == [installer.GLOBAL_LOCK, installer.CONTROLLER_LOCK][:gates]
        if name == "finish-update":
            assert not installer.ROOT_MARKER.exists()
            with installer.user_package_lock(): pass
        else:
            with pytest.raises(installer.InstallError, match="Another"):
                with installer.user_package_lock(): pass
        self.events.append(name)
        if self.fault == name:
            raise subprocess.CalledProcessError(1, name, stderr=self.failure_stderr)

    def brew_command(self, args, env):
        assert env["HOMEBREW_NO_AUTO_UPDATE"] == env["HOMEBREW_NO_INSTALL_FROM_API"] == "1"
        if "authorize" in self.events:
            # Homebrew can invalidate sudo's ticket. Its next call must be after removal.
            assert "uninstall" in self.events and not self.guard.exists()
        if args == ["--caskroom"]:
            return str(self.caskroom)
        assert self.record["owner"] == "homebrew"
        if args == ["tap"]:
            return "agenthangar/tap\n"
        assert args[1:] == ["--cask", "agenthangar/tap/nightr"]
        if args[0] == "cat":
            return self.tap
        if args[0] == "fetch":
            self.brew_image.write_bytes(self.payload)
            return ""
        if args[0] == "--cache":
            return str(self.brew_image)
        if args[0] == "install":
            assert not self.held and not self.cask.exists() and installer.read_record() is None
            self.restore_signed_package()
            cask_receipt(self.caskroom, self.release["version"])
            self.events.append("brew-install")
            return ""
        assert args[0] == "uninstall" and self.action == "uninstall", args
        assert env["HOMEBREW_NO_AUTOREMOVE"] == "1" and installer.read_record() is None
        self.event("brew-uninstall")
        if self.fault != "pinned":
            self.cask.rename(self.root / "discarded-cask")
        return ""

    def packagekit(self, args):
        assert args == ["-pkg", str(self.pkg), "-target", "/"]
        request = json.loads(self.request.read_text())
        assert request["owner"] == installer.current_process_identity()
        assert request["packagePath"] == str(self.pkg)
        assert request["version"] == request["originalVersion"] == "0.1.0"
        operation = request["operation"]
        self.event(operation)
        if operation == "install":
            self.transaction = request["transaction"]
            if self.fault in ("refused", "changed-on-refusal"):
                if self.fault == "changed-on-refusal":
                    self.installed_at += 1
                raise subprocess.CalledProcessError(1, args)
            if self.fault == "timeout":
                raise subprocess.TimeoutExpired(args, 180)
            if self.fault == "pending":
                installer.ROOT_MARKER.write_text("pending")
                raise subprocess.CalledProcessError(1, args)
        else:
            assert operation == "rollback" and request["transaction"] == self.transaction
            assert self.events[-2] == "rollback-ready"
        installer.ROOT_MARKER.write_text("complete")
        if self.fault != "stale-time":
            self.installed_at += 10
        if self.fault == "receipt-swap":
            self.receipt.write_text(self.receipt.read_text() + "\n")
        if self.fault == "commit-tamper":
            self.cache.write_bytes(b"changed after package installation")
        if operation == "install" and self.fault in ("verified-rollback", "rollback-tamper"):
            if self.fault == "rollback-tamper":
                self.cache.write_bytes(b"replaced during repair")
            raise subprocess.CalledProcessError(1, args)

    def guard_command(self, operation, *args):
        self.event(operation, 0 if operation == "uninstall-check" else 2)
        if operation in ("finish", "rollback-ready"):
            assert args == (self.transaction,)
            if installer.ROOT_MARKER.read_text() != "complete":
                raise subprocess.CalledProcessError(1, operation)
            if operation == "finish":
                installer.ROOT_MARKER.unlink()
            return
        if operation == "uninstall-check":
            assert not args
            return
        assert args == ("0.1.0", str(self.identity.st_dev % (1 << 64)), str(self.identity.st_ino))
        if operation == "uninstall-check-services":
            return
        assert operation == "uninstall" and installer.read_record() == self.record
        if self.fault == "after-staging":
            installer.ROOT_MARKER.with_name("uninstall-transaction.json").write_text("authorized")
            self.app.rename(self.root / "removed.app")
            raise subprocess.CalledProcessError(130, operation)
        self.app.rename(self.root / "discarded-app")
        self.guard.unlink()
        if self.fault == "marker":
            installer.ROOT_MARKER.with_name("uninstall-completed.json").touch()
        elif self.fault == "changed-owner":
            installer.write_record("homebrew", "0.1.1", "ABCDE12345")
        elif self.fault == "changed-tab":
            self.receipt.write_text(self.receipt.read_text() + "\n")
        elif self.fault == "changed-recipe":
            self.recipe.write_text('{"artifacts":[]}')
        elif self.fault == "changed-prefix":
            self.caskroom = self.root / "other-Caskroom"
        elif self.fault == "changed-tap":
            self.tap += '\nuninstall quit: "ai.nightr.app"\n'

    def command(self, args, **kwargs):
        assert kwargs["check"] and 0 < kwargs["timeout"] <= 900
        tool, *arguments = args
        output = ""
        if tool == self.brew:
            output = self.brew_command(arguments, kwargs["env"])
        elif tool == "/usr/bin/codesign":
            assert "--verify" in arguments and 'subject.OU] = "ABCDE12345"' in arguments[-2]
            target = Path(arguments[-1])
            assert self.root in target.parents and target.exists()
            self.signed.add(target)
        elif tool == "/usr/sbin/spctl":
            assert "--assess" in arguments
            self.assessed.add(Path(arguments[-1]))
        elif args == ["/usr/sbin/pkgutil", "--check-signature", str(self.pkg)]:
            team = "OTHER12345" if self.fault == "signature" else "ABCDE12345"
            output = f"Developer ID Installer: Synthetic ({team})\n"
        elif args == ["/usr/sbin/pkgutil", "--pkg-info-plist", "ai.nightr.package"]:
            version = "0.1.1" if self.fault == "receipt-version" else "0.1.0"
            output = plistlib.dumps({"pkg-version": version, "install-time": self.installed_at}).decode()
        elif args == ["/usr/sbin/pkgutil", "--pkgs"]:
            assert self.held == [installer.GLOBAL_LOCK, installer.CONTROLLER_LOCK]
            output = "ai.nightr.package\n" if self.fault == "pkg-receipt" else "ai.nightr.package.other\n"
        elif tool == str(self.app / "Contents/MacOS/nightr-native"):
            if arguments == ["stop"]:
                self.event("stop", 1)
                (self.state / "runtime/stop.json").write_text('"877dedda-245d-4c6c-83ab-f3932d3fc663"')
            else:
                assert len(arguments) == 2 and arguments[0] == "package"
                action = arguments[1]
                self.event(action, {"prepare-update": 1, "finish-update": 0}.get(action, 2))
        elif args == ["/usr/bin/sudo", "-v"]:
            assert {self.app, self.guard} <= self.signed and self.app in self.assessed
            if self.action == "reinstall":
                assert self.mount / "Nightr.app" in self.signed
                assert {self.mount / "Nightr.app", self.pkg} <= self.assessed
            else:
                assert self.events == ["consent"]
            self.event("authorize", 0)
            if self.fault == "changed-during-approval":
                self.installed_at += 1
        elif args == ["/usr/bin/sudo", "-n", "-v"]:
            assert self.events[-1] == "authorize" and not self.held
            if self.fault == "uncached":
                raise subprocess.CalledProcessError(1, args, stderr="private approval detail")
        else:
            assert args[:3] == ["/usr/bin/sudo", "-n", "--"], args
            assert self.events.count("authorize") == 1
            if self.fault == "uncached":
                raise subprocess.CalledProcessError(1, args)
            if args[3] == "/usr/sbin/installer":
                self.packagekit(args[4:])
            else:
                assert args[3] == str(self.guard)
                self.guard_command(*args[4:])
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr="")


@pytest.fixture
def package_host(sandbox, monkeypatch, capsys):
    host = PackageHost(sandbox, capsys)
    monkeypatch.setattr(installer, "INSTALL_GUARD", host.guard)
    monkeypatch.setattr(installer, "STANDARD_CASKS", (host.cask, host.root / "other-prefix/nightr"))
    monkeypatch.setattr(installer, "Path", lambda path: host.root / "link" if path == "/usr/local/bin/nightr" else Path(path))
    monkeypatch.setattr(installer.tempfile, "tempdir", str(host.root))
    monkeypatch.setattr(installer.shutil, "which", lambda name: host.brew if name == "brew" else None)
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: host.tty))
    monkeypatch.setattr(installer.subprocess, "run", host.command)
    monkeypatch.setattr(installer, "global_installation_lock", host.machine_lock)
    monkeypatch.setattr(installer, "mounted_dmg", host.mounted)
    monkeypatch.setattr(installer, "download", host.download)

    # Preserve real device/inode and mode checks, with synthetic ownership for
    # the signed payload and (on root-run CI) a non-root invoking account.
    stat, fstat, lstat = Path.stat, os.fstat, Path.lstat
    def owned(info, uid):
        return os.stat_result((*info[:4], uid, *info[5:]))
    if os.getuid() == 0:
        monkeypatch.setattr(installer.os, "getuid", lambda: 501)
        monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
        monkeypatch.setattr(Path, "stat", lambda path, *a, **kw: owned(stat(path, *a, **kw), 501))
        monkeypatch.setattr(installer.os, "fstat", lambda fd: owned(fstat(fd), 501))
    def root_metadata(path, *args, **kwargs):
        if path in host.guard.parents:
            return SimpleNamespace(st_uid=0, st_mode=0o040755)
        info = lstat(path, *args, **kwargs)
        if path in (host.guard, host.app) or host.app in path.parents:
            return owned(info, 0)
        return info
    monkeypatch.setattr(Path, "lstat", root_metadata)
    return host


@pytest.mark.parametrize("owner", ["direct", "homebrew"])
def test_reinstall_repairs_exact_signed_version(package_host, owner):
    host = package_host
    host.seed(owner)
    before = host.installed_at
    result, progress = host.invoke("reinstall")
    assert result == installer.read_record() == host.record
    assert "Verified the signed 0.1.0" in progress
    assert host.events == ["authorize", "prepare-update", "install", "finish", "finish-update"]
    assert host.installed_at > before and not host.request.exists()
    assert host.downloads == ["https://github.com/agenthangar/nightr/releases/download/v0.1.0/nightr-release.json"]
    if owner == "homebrew":
        assert (host.receipt.read_bytes(), host.recipe.read_bytes()) == host.original_cask
        assert not host.cache.exists()
    else:
        assert host.cache.read_bytes() == host.payload


@pytest.mark.parametrize("answer", ["yes", "no"])
def test_reinstall_confirms_unrecorded_direct_owner(package_host, monkeypatch, answer):
    host = package_host
    host.seed("direct")
    (host.state / "installation.json").unlink()
    host.cache.unlink()
    monkeypatch.setattr(installer.shutil, "which", lambda _: None)
    result, progress = host.invoke("reinstall", answer=answer + "\n", status=int(answer == "no"))
    assert "install Nightr directly" in progress
    if answer == "no":
        assert "Cancelled" in result["error"] and host.events == ["consent"]
        assert not host.downloads and installer.read_record() is None
    else:
        assert result == host.record and host.cache.read_bytes() == host.payload
        assert host.downloads[-1] == host.release["asset"]["url"]
        assert host.events[:3] == ["consent", "authorize", "prepare-update"]


@pytest.mark.parametrize("defect", ["newer-tap", "brew-image", "direct-image", "signature", "release", "checksum"])
def test_reinstall_rejects_unverified_source(package_host, defect):
    host = package_host
    host.seed("homebrew" if defect in ("newer-tap", "brew-image") else "direct")
    if defect == "newer-tap":
        host.tap = host.tap.replace("0.1.0", "0.1.1")
    elif defect in ("brew-image", "direct-image"):
        host.payload = b"x" * len(host.payload)
        if defect == "direct-image":
            host.cache.write_bytes(host.payload)
    elif defect == "release":
        host.release = manifest("0.1.1")
    elif defect == "checksum":
        host.release["asset"]["sha256"] = "e" * 64
    else:
        host.fault = defect
    result, _ = host.invoke("reinstall", status=1)
    reason = {"release": "disagree", "signature": "signature"}.get(defect, "checksum")
    assert reason in result["error"].lower()
    assert not host.events and not host.request.exists() and installer.read_record() == host.record
    if defect == "newer-tap":
        assert not host.brew_image.exists()


@pytest.mark.parametrize("owner", ["direct", "homebrew"])
@pytest.mark.parametrize("action", ["reinstall", "uninstall"])
def test_package_guides_stale_version_to_verified_refresh(package_host, monkeypatch, action, owner):
    host = package_host
    host.seed(owner)
    stale = installer.write_record(owner, "0.0.9", host.record["teamID"])
    result, _ = host.invoke(action, status=1)
    assert not host.events and not host.downloads and not host.locks
    assert installer.read_record() == stale
    assert "0.0.9" in result["error"] and "0.1.0" in result["error"]
    # Exercise the recommended public command's installer entry point. The
    # current release already matches the signed package on disk.
    monkeypatch.setattr(installer, "latest_manifest", lambda _: host.release)
    if owner == "direct":
        assert "nightr setup --direct-updates" in result["error"]
        refreshed, _ = host.invoke("adopt-direct")
    else:
        assert "nightr update" in result["error"] and "may upgrade" in result["error"]
        assert "--direct-updates" not in result["error"]
        refreshed, _ = host.invoke("update")
    assert refreshed == installer.read_record() == host.record
    assert not host.events and not host.request.exists()


@pytest.mark.parametrize("case", ["missing", "no-tty", "conflict", "other-prefix", "receipt-version", "unsafe-recipe",
                                  "marker", "denied", "uncached", "changed-during-approval", "team", "downgrade"])
@pytest.mark.parametrize("action", ["reinstall", "uninstall"])
def test_package_refuses_before_protection_changes(package_host, action, case):
    host = package_host
    host.seed("direct" if case == "conflict" else "homebrew")
    if case == "missing":
        host.app.rename(host.root / "absent.app")
    elif case == "no-tty":
        host.tty = False
    elif case == "conflict":
        cask_receipt(host.caskroom, "0.1.0")
    elif case == "team":
        host.record = installer.write_record("homebrew", "0.0.9", "OTHER12345")
    elif case == "downgrade":
        host.record = installer.write_record("homebrew", "0.1.1", host.record["teamID"])
    elif case == "other-prefix":
        installer.STANDARD_CASKS[1].mkdir(parents=True)
    elif case == "unsafe-recipe":
        host.recipe.write_text('{"artifacts":[{"uninstall":[{"quit":"ai.nightr.app"}]}]}')
    elif case == "marker":
        installer.ROOT_MARKER.with_name("uninstall-transaction.json").write_text("staged")
    else:
        host.fault = "authorize" if case == "denied" else case
    approval = case in ("denied", "uncached", "changed-during-approval")
    answer = "yes\n" if approval and action == "uninstall" else None
    result, progress = host.invoke(action, answer=answer, status=1)
    reason = {"missing": "not installed", "no-tty": "interactive", "conflict": "disagree",
              "other-prefix": "unresolved", "unsafe-recipe": "unreviewed", "marker": "incomplete",
              "receipt-version": "receipt differs", "denied": "approval failed",
              "uncached": "reuse administrator approval", "team": "disagree", "downgrade": "disagree",
              "changed-during-approval": "installation changed"}[case]
    assert reason in result["error"].lower()
    if case == "uncached":
        assert "administrator" in result["error"] and "sudo" in result["error"]
        assert "private approval detail" not in result["error"] + progress
        assert not host.locks and not (host.state / "runtime/stop.json").exists()
    if case in ("conflict", "team", "downgrade"):
        assert "--direct-updates" not in result["error"] and "nightr update" not in result["error"]
    assert host.events == (["consent"] if answer else []) + (["authorize"] if approval else [])
    assert not host.request.exists() and installer.read_record() == host.record
    if case == "marker":
        assert installer.ROOT_MARKER.with_name("uninstall-transaction.json").read_text() == "staged"


@pytest.mark.parametrize("outcome", ["refused", "changed-on-refusal", "timeout", "pending", "verified-rollback",
                                     "stale-time", "finish"])
@pytest.mark.parametrize("owner", ["direct", "homebrew"])
def test_reinstall_resumes_only_verified_payload(package_host, owner, outcome):
    host = package_host
    host.seed(owner)
    host.fault = outcome
    result, _ = host.invoke("reinstall", status=1)
    expected = {
        "refused": ["check-update-recovery", "finish-update"],
        "changed-on-refusal": [],
        "timeout": [],
        "pending": ["rollback-ready"],
        "verified-rollback": ["rollback-ready", "rollback", "finish", "finish-update"],
        "stale-time": ["rollback-ready", "rollback"],
        "finish": ["finish"],
    }
    assert host.events == ["authorize", "prepare-update", "install", *expected[outcome]]
    assert installer.read_record() == host.record
    if owner == "homebrew":
        assert (host.receipt.read_bytes(), host.recipe.read_bytes()) == host.original_cask
    if outcome == "verified-rollback":
        assert "restored" in result["error"] and not host.request.exists()
    elif outcome == "refused":
        assert "before package replacement" in result["error"]
        assert not host.request.exists()
    elif outcome == "changed-on-refusal":
        assert "installation changed" in result["error"]
    else:
        assert "stopped" in result["error"].lower() and "restored" not in result["error"]
        if outcome != "timeout":
            assert installer.ROOT_MARKER.exists() and host.request.exists()


@pytest.mark.parametrize("fault", ["rollback-tamper", "receipt-swap", "commit-tamper"])
def test_reinstall_rechecks_image_and_owner_before_rollback(package_host, fault):
    host = package_host
    host.seed("homebrew" if fault == "receipt-swap" else "direct")
    host.fault = fault
    result, _ = host.invoke("reinstall", status=1)
    assert "could not roll back safely" in result["error"]
    assert host.events == ["authorize", "prepare-update", "install", "rollback-ready"]
    assert installer.ROOT_MARKER.exists() and installer.read_record() == host.record


@pytest.mark.parametrize("reply", ["return", "no", "eof"])
def test_uninstall_requires_affirmative_consent(package_host, reply):
    host = package_host
    host.seed("homebrew")
    result, progress = host.invoke("uninstall", answer={"return": "\n", "no": "no\n", "eof": ""}[reply])
    assert "credentials will be kept. [y/N]" in progress
    assert result["removed"] is False and "Cancelled" in result["message"]
    assert host.events == ["consent"] and not host.locks
    assert host.app.exists() and host.receipt.exists() and installer.read_record() == host.record


REMOVAL_EVENTS = ["consent", "authorize", "uninstall-check", "stop", "prepare-update", "close-for-removal",
                  "uninstall-check-services", "unregister-services", "uninstall"]
UNREGISTER_SERVICES_GUIDANCE = "Review System Settings → General → Login Items, then retry."


@pytest.mark.parametrize("owner", ["direct", "homebrew"])
def test_uninstall_removes_only_confirmed_package(package_host, owner):
    host = package_host
    host.seed(owner)
    image = host.root / "update.dmg"
    image.write_bytes(b"staged update")
    installer.write_pending(manifest("0.1.1"), image)
    pending = installer.pending_directory()
    host.cache.parent.mkdir(mode=0o700, exist_ok=True)
    obsolete = host.cache.parent / "Nightr-0.0.9-universal.dmg"
    obsolete.write_bytes(b"old rollback")
    host.cache.write_bytes(host.payload)
    removed = [host.cache, obsolete, pending / "manifest.json", pending / "Nightr.dmg"]
    kept = [host.state / "runtime/state.json", host.config.with_name("network-security.json"),
            pending / "notes", host.cache.parent / "personal.dmg"]
    for path in kept:
        path.write_bytes(b"preserve unrelated user data")
    alias = host.cache.parent / "Nightr-0.1.2-universal.dmg"
    alias.symlink_to(kept[0])
    result, _ = host.invoke("uninstall", answer="Y\n")
    assert result["removed"] and (result["owner"], result["version"]) == (owner, "0.1.0")
    assert "Preferences and saved hotspot credentials kept" in result["message"]
    assert ("brew install --cask agenthangar/tap/nightr" if owner == "homebrew" else "Nightr.pkg") in result["message"]
    assert host.events == REMOVAL_EVENTS + (["brew-uninstall"] if owner == "homebrew" else [])
    assert not host.app.exists() and not host.guard.exists() and not host.cask.exists()
    assert installer.read_record() is None and not any(path.exists() for path in removed)
    assert alias.is_symlink() and all(path.read_bytes() == b"preserve unrelated user data" for path in kept)
    assert (host.state / "runtime/stop.json").read_text() == '"877dedda-245d-4c6c-83ab-f3932d3fc663"'


@pytest.mark.parametrize("failure", [*REMOVAL_EVENTS[2:], "controller-lock", "marker", "pkg-receipt"])
def test_uninstall_stops_at_failed_boundary(package_host, failure):
    host = package_host
    host.seed("homebrew")
    host.fault = failure
    result, _ = host.invoke("uninstall", answer="yes\n", status=1)
    if failure == "controller-lock":
        assert "controller is running" in result["error"]
        last = "prepare-update"
    elif failure in ("marker", "pkg-receipt"):
        assert ("incomplete" if failure == "marker" else "receipt") in result["error"]
        last = "uninstall"
    else:
        assert host.guard.exists() and host.app.exists()
        last = failure
    assert host.events == REMOVAL_EVENTS[:REMOVAL_EVENTS.index(last) + 1]
    assert installer.read_record() == host.record and host.receipt.exists()


@pytest.mark.parametrize("json_output", [True, False], ids=["json", "terminal"])
@pytest.mark.parametrize("operation,service,detail", [
    ("disable", "Nightr menu bar app", "The operation couldn’t be completed. Operation not permitted"),
    ("disable", "Nightr background controller",
     "Die Operation konnte nicht abgeschlossen werden. Error Domain=NSCocoaErrorDomain private=/Users/alice/secret"),
    ("verify removal of", "Power helper", "macOS could not confirm its registration status."),
], ids=["menu-bar", "background-controller", "power-helper"])
def test_uninstall_unregister_native_error_is_sanitized(package_host, operation, service, detail, json_output):
    host = package_host
    host.seed("homebrew")
    host.fault = "unregister-services"
    host.failure_stderr = (f"nightr: Could not {operation} {service}. {detail} "
                           f"{UNREGISTER_SERVICES_GUIDANCE}\n")
    result, progress = host.invoke("uninstall", answer="yes\n", status=1, json_output=json_output)
    expected = (f"Could not {operation} {service}. Nightr is still installed and protection is Off. "
                "If Nightr appears in System Settings → General → Login Items, review its entries before retrying "
                "nightr uninstall. If macOS still cannot confirm removal, report the error.")
    if json_output:
        assert result["error"] == expected
        diagnostics = result["error"]
    else:
        assert result.err.splitlines()[-1] == "nightr: " + expected
        diagnostics = result.err
    assert detail not in diagnostics + progress and "private=/Users/alice/secret" not in diagnostics + progress
    assert "Command failed" not in diagnostics
    assert host.events == REMOVAL_EVENTS[:REMOVAL_EVENTS.index("unregister-services") + 1]
    assert host.app.exists() and host.guard.exists() and host.receipt.exists()
    assert installer.read_record() == host.record
    assert (host.state / "runtime/stop.json").read_bytes() == b'"877dedda-245d-4c6c-83ab-f3932d3fc663"'
    assert host.config.read_bytes() == host.preferences


@pytest.mark.parametrize("stderr", [
    "nightr: unrelated private fixture detail\n",
    "nightr: Could not disable Nightr menu bar app. private fixture detail\n",
    f"nightr: Could not disable Nightr menu bar app. private fixture detail {UNREGISTER_SERVICES_GUIDANCE}\nprivate fixture detail\n",
    f"nightr: Could not disable Nightr menu bar app. private fixture detail\u2028other output {UNREGISTER_SERVICES_GUIDANCE}\n",
    "nightr: Could not disable Nightr menu bar app. " + "x" * 513 + f" {UNREGISTER_SERVICES_GUIDANCE}\n",
], ids=["unrelated", "malformed", "multiline", "control", "overlong"])
def test_uninstall_unregister_hides_unsafe_or_unrelated_stderr(package_host, stderr):
    host = package_host
    host.seed("homebrew")
    host.fault = "unregister-services"
    host.failure_stderr = stderr
    result, output = host.invoke("uninstall", answer="yes\n", status=1)
    assert "Command failed" in result["error"]
    assert "Could not disable Nightr menu bar app" not in result["error"]
    assert "private fixture detail" not in result["error"] + output
    assert "x" * 100 not in result["error"] + output
    assert host.events == REMOVAL_EVENTS[:REMOVAL_EVENTS.index("unregister-services") + 1]
    assert host.app.exists() and host.guard.exists() and host.receipt.exists()
    assert installer.read_record() == host.record


@pytest.mark.parametrize("step", ["stop", "prepare-update", "close-for-removal"])
def test_uninstall_does_not_promote_native_error_for_other_steps(package_host, step):
    host = package_host
    host.seed("homebrew")
    host.fault = step
    host.failure_stderr = (f"nightr: Could not disable Nightr menu bar app. private fixture detail "
                           f"{UNREGISTER_SERVICES_GUIDANCE}\n")
    result, output = host.invoke("uninstall", answer="yes\n", status=1)
    assert "Command failed" in result["error"]
    assert "Could not disable Nightr menu bar app" not in result["error"] + output
    assert host.events == REMOVAL_EVENTS[:REMOVAL_EVENTS.index(step) + 1]
    assert host.app.exists() and host.guard.exists() and host.receipt.exists()
    assert installer.read_record() == host.record


def test_uninstall_clean_shutdown_refusal_keeps_off_and_services(package_host):
    host = package_host
    host.seed("homebrew")
    host.fault = "prepare-update"
    host.failure_stderr = "nightr: controller did not record a clean shutdown\n"
    result, _ = host.invoke("uninstall", answer="yes\n", status=1)
    message = result["error"]
    for guidance in ("clean shutdown", "open the lid", "nightr setup", "reopen Nightr", "protection Off", "nightr uninstall"):
        assert guidance in message
    assert "Command failed" not in message
    assert host.events == REMOVAL_EVENTS[:REMOVAL_EVENTS.index("prepare-update") + 1]
    assert host.app.exists() and host.guard.exists() and host.receipt.exists()
    assert installer.read_record() == host.record
    assert (host.state / "runtime/stop.json").read_bytes() == b'"877dedda-245d-4c6c-83ab-f3932d3fc663"'


@pytest.mark.parametrize("phase", ["stop", "prepare-update"])
def test_uninstall_live_restoration_refusal_keeps_services_and_guides_retry(package_host, phase):
    host = package_host
    host.seed("homebrew")
    host.fault = phase
    host.failure_stderr = "nightr: Unable to confirm power restoration: private fixture detail\n"
    result, output = host.invoke("uninstall", answer="yes\n", status=1)
    for guidance in ("power restoration", "open the lid", "nightr setup", "reopen Nightr", "protection Off", "nightr uninstall"):
        assert guidance in result["error"]
    assert "private fixture detail" not in output + result["error"]
    assert host.events == REMOVAL_EVENTS[:REMOVAL_EVENTS.index(phase) + 1]
    assert host.app.exists() and host.guard.exists() and host.receipt.exists()
    assert installer.read_record() == host.record


@pytest.mark.parametrize("stderr", ["nightr: arbitrary child output\n", "nightr: controller did not record a clean shutdown",
                                    "nightr: Unable to confirm power restoration: partial",
                                    "nightr: Unable to confirm power restoration: one\nanother error\n"],
                         ids=["unrelated", "partial", "partial-live", "combined"])
def test_uninstall_preparation_preserves_unrelated_failures(package_host, stderr):
    host = package_host
    host.seed("homebrew")
    host.fault = "prepare-update"
    host.failure_stderr = stderr
    result, _ = host.invoke("uninstall", answer="yes\n", status=1)
    assert "Command failed" in result["error"]
    assert "nightr setup" not in result["error"]
    assert "arbitrary child output" not in result["error"]
    assert host.events == REMOVAL_EVENTS[:REMOVAL_EVENTS.index("prepare-update") + 1]
    assert host.app.exists() and host.guard.exists() and host.receipt.exists()
    assert installer.read_record() == host.record


@pytest.mark.parametrize("failure", ["changed-tab", "changed-recipe", "changed-prefix", "changed-tap", "pinned", "brew-uninstall"])
def test_uninstall_rechecks_homebrew_after_guard(package_host, failure):
    host = package_host
    host.seed("homebrew")
    host.fault = failure
    result, _ = host.invoke("uninstall", answer="yes\n", status=1)
    assert "Nightr was removed" in result["error"] and "Homebrew" in result["error"]
    assert host.events == REMOVAL_EVENTS + (["brew-uninstall"] if failure in ("pinned", "brew-uninstall") else [])
    assert not host.app.exists() and not host.guard.exists()
    assert host.receipt.exists() and installer.read_record() is None


def test_uninstall_keeps_superseding_owner_after_guard(package_host):
    host = package_host
    host.seed("homebrew")
    host.fault = "changed-owner"
    result, _ = host.invoke("uninstall", answer="yes\n", status=1)
    assert "owner changed" in result["error"] and host.events == REMOVAL_EVENTS
    assert installer.read_record()["version"] == "0.1.1"
    assert (host.receipt.read_bytes(), host.recipe.read_bytes()) == host.original_cask


@pytest.mark.parametrize("outcome", ["complete", "cancel", "newer", "unreviewed"])
def test_interrupted_homebrew_removal_through_fresh_install(package_host, outcome):
    host = package_host
    host.seed("homebrew")
    host.fault = "after-staging"
    _, progress = host.invoke("uninstall", answer="yes\n", status=1)
    assert host.events == REMOVAL_EVENTS and not host.app.exists()
    stop = host.state / "runtime/stop.json"
    saved_stop = stop.read_bytes()
    assert saved_stop and host.guard.exists()
    # Standalone guard recovery can finish only the machine transaction.
    # Simulate the fixed-path effects without calling sudo or a real guard.
    marker = installer.ROOT_MARKER.with_name("uninstall-transaction.json")
    assert marker.read_text() == "authorized"
    (host.root / "removed.app").rename(host.root / "discarded-staging")
    host.guard.unlink()
    marker.unlink()
    host.fault = None
    host.events.clear()
    host.locks.clear()
    with pytest.raises(installer.InstallError) as blocked:
        installer.perform("install", host.release, host.root, homebrew_only=True)
    assert installer.read_record() == host.record and not host.events
    assert (host.receipt.read_bytes(), host.recipe.read_bytes()) == host.original_cask
    for guidance in (progress, str(blocked.value)):
        assert "0.1.0" in guidance and "Nightr.pkg" in guidance and "nightr uninstall" in guidance

    host.restore_signed_package()
    assert stop.read_bytes() == saved_stop and installer.read_record() == host.record
    if outcome == "newer":
        host.receipt.write_text(host.receipt.read_text().replace("0.1.0", "0.1.1"))
    if outcome == "unreviewed":
        host.recipe.write_text('{"artifacts":[{"uninstall":[{"quit":"ai.nightr.app"}]}]}')
    receipts = host.receipt.read_bytes(), host.recipe.read_bytes()
    if outcome in ("newer", "unreviewed"):
        result, _ = host.invoke("uninstall", status=1)
        assert ("version" if outcome == "newer" else "unreviewed") in result["error"].lower()
        assert not host.events
    else:
        result, prompt = host.invoke("uninstall", answer="\n" if outcome == "cancel" else "yes\n")
        assert "0.1.0 · Homebrew" in prompt
        assert result["removed"] == (outcome == "complete")
    if outcome != "complete":
        assert host.app.exists() and host.guard.exists() and installer.read_record() == host.record
        assert (host.receipt.read_bytes(), host.recipe.read_bytes()) == receipts
        assert stop.read_bytes() == saved_stop
        return
    assert host.events == REMOVAL_EVENTS + ["brew-uninstall"]
    assert not host.cask.exists() and installer.read_record() is None
    host.events.clear()
    host.locks.clear()
    off = stop.read_bytes()
    installed = installer.perform("install", host.release, host.root, global_lock_held=False, homebrew_only=True)
    assert host.events == ["brew-install"] and installed == installer.read_record() == host.record
    assert host.app.exists() and host.guard.exists() and host.receipt.exists()
    assert off and stop.read_bytes() == off and host.config.read_bytes() == host.preferences


def test_explicit_direct_claim_preserves_known_homebrew_owner(sandbox, monkeypatch):
    installer.write_record("homebrew", "0.1.0", "ABCDE12345")
    monkeypatch.setattr(installer, "homebrew_receipt", lambda **kwargs: pytest.fail("existing owner already forbids conversion"))
    with pytest.raises(installer.InstallError, match="Homebrew installation ownership was preserved"):
        installer.adopt_direct(manifest(), sandbox.root, explicit_claim=True)
    assert installer.read_record()["owner"] == "homebrew"


def test_explicit_claim_never_bypasses_unknown_brew_query(sandbox, monkeypatch):
    monkeypatch.setattr(installer.shutil, "which", lambda _: "/broken/brew")
    monkeypatch.setattr(installer, "run", lambda *a, **k: (_ for _ in ()).throw(installer.InstallError("query failed")))
    monkeypatch.setattr(installer, "verify_installed_root", lambda: pytest.fail("ownership must be known first"))
    with pytest.raises(installer.InstallError, match="ownership could not be checked"):
        installer.adopt_direct(manifest(), sandbox.root, explicit_claim=True)
    assert not (sandbox.state / "installation.json").exists()


def test_main_adopt_direct_makes_only_the_explicit_claim(sandbox, monkeypatch):
    claims = []
    monkeypatch.setattr(installer, "latest_manifest", lambda _: manifest())
    def adopt(data, directory, *, explicit_claim=False):
        claims.append(explicit_claim); return {"owner": "direct", "version": "0.1.0"}
    monkeypatch.setattr(installer, "adopt_direct", adopt)
    assert installer.main(["adopt-direct", "--json"]) == 0
    assert claims == [True]


def test_download_enforces_transport_and_stream_size_before_acceptance(tmp_path, monkeypatch):
    requests = []
    def open_response(request, timeout):
        requests.append((request, timeout)); return io.BytesIO(b"signed image")
    monkeypatch.setattr(installer.urllib.request, "build_opener", lambda handler: SimpleNamespace(open=open_response))
    target = tmp_path / "image"
    assert installer.download("https://example.test/image", target, 12) == 12
    assert target.read_bytes() == b"signed image"
    assert requests[0][0].get_header("User-agent") == "Nightr/1"
    assert requests[0][1] == 30
    with pytest.raises(installer.InstallError, match="size limit"):
        installer.download("https://example.test/image", target, 11)
    with pytest.raises(installer.InstallError, match="require HTTPS"):
        installer.download("http://example.test/image", target, 12)
    assert len(requests) == 2
    request = installer.urllib.request.Request("https://example.test/image")
    handler = installer.HTTPSOnly()
    with pytest.raises(installer.InstallError, match="redirected away"):
        handler.redirect_request(request, None, 302, "Found", {}, "http://example.test/image")
    redirected = handler.redirect_request(request, None, 302, "Found", {}, "https://cdn.example.test/image")
    assert redirected.full_url == "https://cdn.example.test/image"


@pytest.mark.parametrize("passthrough", [False, True])
def test_subprocess_wrappers_bound_execution_preserve_policy_and_report_failure(monkeypatch, passthrough):
    calls = []
    def command(arguments, **kwargs):
        calls.append((arguments, kwargs)); return SimpleNamespace(stdout="out", stderr="err")
    monkeypatch.setattr(installer.subprocess, "run", command)
    function = installer.run_passthrough if passthrough else installer.run
    result = function([Path("/fixed/tool"), "argument with spaces"], timeout=7, env_updates={"HOMEBREW_NO_AUTO_UPDATE": "1"})
    arguments, options = calls[0]
    assert arguments == ["/fixed/tool", "argument with spaces"]
    assert options["timeout"] == 7 and options["check"] is True
    assert options["env"]["LC_ALL"] == "C" and options["env"]["HOMEBREW_NO_AUTO_UPDATE"] == "1"
    if passthrough:
        assert options["stdout"] is installer.sys.stderr and options["stderr"] is installer.sys.stderr
    else:
        assert result == "outerr" and options["capture_output"] and options["text"]
    for failure in [OSError("unavailable"), subprocess.TimeoutExpired("tool", 7)]:
        def fail(*args, **kwargs): raise failure
        monkeypatch.setattr(installer.subprocess, "run", fail)
        with pytest.raises(installer.InstallError, match="Command failed: /fixed/tool"):
            function(["/fixed/tool"], timeout=7)


@pytest.mark.parametrize("change", ["list", "schema", "owner", "path", "version", "team", "symlink"])
def test_installation_record_rejects_untrusted_or_incompatible_metadata(sandbox, change):
    installer.write_record("direct", "0.1.0", "ABCDE12345")
    path = sandbox.state / "installation.json"
    data = json.loads(path.read_text())
    if change == "symlink":
        target = sandbox.root / "foreign.json"; path.rename(target); path.symlink_to(target)
    else:
        mutations = {"schema": ("schemaVersion", 2), "owner": ("owner", "unknown"), "path": ("appPath", "/tmp/Other.app"), "version": ("version", "1.0.0"), "team": ("teamID", "untrusted")}
        if change == "list": data = []
        else: key, value = mutations[change]; data[key] = value
        path.write_text(json.dumps(data))
    with pytest.raises(installer.InstallError): installer.read_record()


def test_private_state_symlinks_never_redirect_writes_or_locks(sandbox):
    target = sandbox.root / "unrelated"; target.mkdir()
    sandbox.state.symlink_to(target, target_is_directory=True)
    with pytest.raises(installer.InstallError, match="Unsafe installation state"):
        installer.write_record("direct", "0.1.0", "ABCDE12345")
    with pytest.raises(installer.InstallError, match="Unsafe installation state"):
        with installer.installation_lock(): pass
    with pytest.raises(installer.InstallError, match="private owned"):
        installer.write_install_request("uuid", Path("/Volumes/image/Nightr.pkg"), "0.1.0", None, "ABCDE12345")
    assert list(target.iterdir()) == []


def test_lock_rejects_public_local_lock_and_unsafe_machine_parent(sandbox, monkeypatch):
    sandbox.state.mkdir(mode=0o700)
    local = sandbox.state / "package.lock"; local.write_text(""); local.chmod(0o644)
    with pytest.raises(installer.InstallError, match="Unsafe package lock"):
        with installer.installation_lock(): pass
    missing = sandbox.root / "absent.lock"
    with pytest.raises(installer.InstallError, match="machine package lock is missing"):
        with installer.global_installation_lock(required=True, path=missing): pass
    monkeypatch.setattr(Path, "lstat", lambda *args: SimpleNamespace(st_uid=501, st_mode=0o040755))
    with pytest.raises(installer.InstallError, match="lock directory"):
        with installer.global_installation_lock(path=local): pass


@pytest.mark.parametrize("variant", ["valid", "draft", "prerelease", "no manifest", "tag mismatch"])
def test_latest_release_only_accepts_matching_published_manifest(tmp_path, monkeypatch, variant):
    release = {"tag_name": "v0.1.0", "assets": [{"name": "nightr-release.json", "browser_download_url": f"https://github.com/{installer.REPOSITORY}/releases/download/v0.1.0/nightr-release.json"}]}
    if variant in ("draft", "prerelease"): release[variant] = True
    if variant == "no manifest": release["assets"] = []
    data = manifest("0.1.1" if variant == "tag mismatch" else "0.1.0")
    calls = []
    def acquire(url, path, maximum):
        calls.append(url); path.write_text(json.dumps(release if url == installer.API else data))
    monkeypatch.setattr(installer, "download", acquire)
    if variant == "valid":
        assert installer.latest_manifest(tmp_path) == data
        assert len(calls) == 2
    else:
        with pytest.raises(installer.InstallError): installer.latest_manifest(tmp_path)
        assert len(calls) == (2 if variant == "tag mismatch" else 1)


def make_app(path, **overrides):
    contents = path / "Contents"; contents.mkdir(parents=True)
    info = {"CFBundleIdentifier": installer.BUNDLE_ID, "NightrTeamID": "ABCDE12345", "CFBundleShortVersionString": "0.1.0", **overrides}
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))


def test_app_verifies_nested_identities_and_propagates_signature_rejection(sandbox, monkeypatch):
    make_app(sandbox.app)
    calls = []
    monkeypatch.setattr(installer, "run", lambda arguments: calls.append(arguments))
    assert installer.verify_app(sandbox.app, "ABCDE12345", "0.1.0") == "0.1.0"
    assert len(calls) == 5
    for identifier, arguments in zip(["ai.nightr.app", "ai.nightr.controller", "ai.nightr.powerhelper", "ai.nightr.networkworker"], [calls[0], *calls[2:]]):
        assert arguments[-2] == f'-R=anchor apple generic and identifier "{identifier}" and certificate leaf[subject.OU] = "ABCDE12345"'
        assert "-R" not in arguments
    assert calls[1][:4] == ["/usr/sbin/spctl", "--assess", "--type", "execute"]
    with pytest.raises(installer.InstallError, match="identity or version"):
        installer.verify_app(sandbox.app, "OTHER12345", "0.1.0")
    with pytest.raises(installer.InstallError, match="identity or version"):
        installer.verify_app(sandbox.app, "ABCDE12345", "0.1.1")
    monkeypatch.setattr(installer, "run", lambda *args: (_ for _ in ()).throw(installer.InstallError("signature rejected")))
    with pytest.raises(installer.InstallError, match="signature rejected"): installer.verify_app(sandbox.app, "ABCDE12345")
    with pytest.raises(installer.InstallError, match="missing"): installer.verify_app(sandbox.root / "missing", "ABCDE12345")


def test_package_requires_installer_certificate_and_notarization(tmp_path, monkeypatch):
    package = tmp_path / "Nightr.pkg"; package.write_bytes(b"package")
    calls = []
    def verify(arguments):
        calls.append(arguments); return "Developer ID Installer: Publisher (ABCDE12345)\n"
    monkeypatch.setattr(installer, "run", verify)
    installer.verify_package(package, "ABCDE12345")
    assert calls[1][0:4] == ["/usr/sbin/spctl", "--assess", "--type", "install"]
    calls.clear()
    with pytest.raises(installer.InstallError, match="release team"): installer.verify_package(package, "OTHER12345")
    assert len(calls) == 1
    link = tmp_path / "alias.pkg"; link.symlink_to(package)
    with pytest.raises(installer.InstallError, match="regular file"): installer.verify_package(link, "ABCDE12345")


@pytest.mark.parametrize("read_only", [True, False])
def test_read_only_mount_is_verified_and_detached_even_after_client_failure(tmp_path, monkeypatch, read_only):
    calls = []
    monkeypatch.setattr(Path, "lstat", lambda *args: SimpleNamespace(st_uid=0, st_mode=0o040755))
    monkeypatch.setattr(installer, "run", lambda arguments, **kwargs: calls.append((arguments, kwargs)))
    monkeypatch.setattr(installer.os.path, "ismount", lambda _: True)
    monkeypatch.setattr(installer.os, "statvfs", lambda _: SimpleNamespace(f_flag=1 if read_only else 0))
    with pytest.raises((installer.InstallError, RuntimeError)):
        with installer.mounted_dmg(tmp_path / "release.dmg", tmp_path) as mount:
            assert read_only and mount.parent == Path("/Volumes")
            raise RuntimeError("verification failed")
    assert "-readonly" in calls[0][0] and calls[0][1]["timeout"] == 60
    assert calls[-1][0][1] == "detach"
    monkeypatch.setattr(Path, "lstat", lambda *args: SimpleNamespace(st_uid=501, st_mode=0o040755))
    with pytest.raises(installer.InstallError, match="protected system mount"):
        with installer.mounted_dmg(tmp_path / "release.dmg", tmp_path): pass
    assert len(calls) == 2


def test_installed_root_validation_rejects_writable_or_replaced_trust_paths(sandbox, monkeypatch):
    unsafe = None
    def metadata(path): return SimpleNamespace(st_uid=0, st_mode=0o040777 if path == unsafe else 0o040755)
    monkeypatch.setattr(Path, "lstat", metadata)
    installer.verify_installed_root()
    unsafe = sandbox.app / "Contents"
    with pytest.raises(installer.InstallError, match="root-owned"): installer.verify_installed_root()
    unsafe = installer.INSTALL_GUARD
    with pytest.raises(installer.InstallError, match="installer guard"): installer.verify_installed_root()


def test_download_checksum_and_cache_are_bound_to_actual_bytes(sandbox, monkeypatch):
    sandbox.state.mkdir(mode=0o700)
    data = manifest(); data["asset"].update(size=12, sha256=installer.hashlib.sha256(b"signed image").hexdigest())
    def acquire(url, path, maximum): path.write_bytes(b"signed image"); return 12
    monkeypatch.setattr(installer, "download", acquire)
    image = installer.download_verified_package(data, sandbox.root)
    cached = installer.cache_artifact(image, "0.1.0")
    assert cached.read_bytes() == image.read_bytes()
    cached.unlink(); cached.symlink_to(image)
    with pytest.raises(installer.InstallError, match="Unsafe cached package"): installer.cache_artifact(image, "0.1.0")
    cache = sandbox.state / "packages"; cached.unlink(); cache.rmdir(); cache.symlink_to(sandbox.root)
    with pytest.raises(installer.InstallError, match="Unsafe package cache"): installer.cache_artifact(image, "0.1.0")


@pytest.mark.parametrize("failure", ["ownership", "receipt", "manifest", "valid"])
def test_adoption_of_older_release_binds_receipt_and_published_version(sandbox, monkeypatch, failure):
    sandbox.state.mkdir(mode=0o700); make_app(sandbox.app)
    monkeypatch.setattr(installer, "homebrew_receipt", lambda **kwargs: failure == "ownership")
    monkeypatch.setattr(installer, "verify_installed_root", lambda: None)
    monkeypatch.setattr(installer, "run", lambda *args: plistlib.dumps({"pkg-version": "0.1.9" if failure == "receipt" else "0.1.0"}).decode())
    monkeypatch.setattr(installer, "download", lambda url, path, maximum: path.write_text(json.dumps(manifest("0.1.9" if failure == "manifest" else "0.1.0"))))
    image = sandbox.root / "old.dmg"; image.write_bytes(b"old signed image")
    monkeypatch.setattr(installer, "download_verified_package", lambda *args: image)
    monkeypatch.setattr(installer, "mounted_dmg", lambda *args: contextlib.nullcontext(sandbox.root))
    monkeypatch.setattr(installer, "verify_app", lambda *args: None)
    monkeypatch.setattr(installer, "verify_package", lambda *args: None)
    if failure == "valid": assert installer.adopt_direct(manifest("0.1.1"), sandbox.root)["version"] == "0.1.0"
    else:
        with pytest.raises(installer.InstallError): installer.adopt_direct(manifest("0.1.1"), sandbox.root)
        assert installer.read_record() is None


@pytest.mark.parametrize("query", ["installed", "unreadable"])
def test_missing_brew_never_discards_receipt_evidence(tmp_path, monkeypatch, query):
    monkeypatch.setattr(installer, "STANDARD_CASKS", (tmp_path / "opt/Caskroom/nightr", tmp_path / "local/Caskroom/nightr"))
    monkeypatch.setattr(installer.shutil, "which", lambda _: None)
    def receipt(path):
        if query == "unreadable": raise PermissionError("receipt unreadable")
        return SimpleNamespace()
    monkeypatch.setattr(Path, "lstat", receipt)
    if query == "installed": assert installer.homebrew_receipt(known_direct=True)
    else:
        with pytest.raises(installer.InstallError, match="ownership remains unknown"):
            installer.homebrew_receipt(known_direct=True)


@pytest.mark.parametrize("variant", ["missing tap", "wrong version", "query failure"])
def test_brew_contract_failure_never_authorizes_execution(monkeypatch, variant):
    monkeypatch.setattr(installer.shutil, "which", lambda _: "/brew")
    def query(arguments, **kwargs):
        if variant == "query failure": raise installer.InstallError("brew failed")
        if arguments[1] == "tap": return "other/tap" if variant == "missing tap" else "agenthangar/tap"
        return installer.AUDITED_CASK_TEMPLATE.replace("{{VERSION}}", "0.1.2").replace("{{SHA256}}", "a" * 64)
    monkeypatch.setattr(installer, "run", query)
    with pytest.raises(installer.InstallError): installer.verified_homebrew_contract(manifest())
    assert installer.verified_homebrew_contract(manifest(), required=False) is None


def test_receipt_verification_includes_root_guard_and_matching_app_version(sandbox, monkeypatch):
    calls = []
    monkeypatch.setattr(installer, "verify_app", lambda *args: "0.1.0")
    monkeypatch.setattr(installer, "verify_installed_root", lambda: calls.append("root"))
    def query(arguments):
        calls.append(arguments)
        return plistlib.dumps({"pkg-version": "0.1.0"}).decode()
    monkeypatch.setattr(installer, "run", query)
    assert installer.verify_installed_receipt("ABCDE12345") == "0.1.0"
    assert calls[0] == "root" and calls[1][-1] == installer.INSTALL_GUARD
    assert calls[1][-2] == '-R=anchor apple generic and identifier "ai.nightr.installguard" and certificate leaf[subject.OU] = "ABCDE12345"'
    monkeypatch.setattr(installer, "run", lambda *args: plistlib.dumps({"pkg-version": "0.1.1"}).decode())
    with pytest.raises(installer.InstallError, match="receipt differs"): installer.verify_installed_receipt("ABCDE12345")


@pytest.mark.parametrize("outcome", ["failure", "interrupt", "timeout", "signal", "shell signal", "marker", "receipt",
                                     "other-prefix", "old version", "third version"])
def test_brew_every_exit_reacquires_and_verifies_before_adoption(sandbox, cask_prefixes, monkeypatch, outcome):
    events = []
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: True))
    monkeypatch.setattr(installer, "verified_homebrew_contract", lambda *args: "/brew")
    monkeypatch.setattr(installer, "coordinate", lambda action: events.append(action))
    monkeypatch.setattr(installer, "global_installation_lock", lambda **kwargs: contextlib.nullcontext(True))
    handle = installer.PackageLockHandle(-1, installer.GLOBAL_LOCK)
    monkeypatch.setattr(handle, "release", lambda: events.append("released"))
    monkeypatch.setattr(handle, "acquire", lambda: events.append("reacquired"))
    def execute(command, **kwargs):
        if command == ["/usr/bin/sudo", "-v"]: return
        assert command == ["/brew", "upgrade", "--cask", "agenthangar/tap/nightr"]
        events.append("brew")
        if outcome != "receipt":
            cask_receipt(cask_prefixes.selected.parent, installed)
        if outcome == "other-prefix":
            cask_prefixes.standards[1].mkdir(parents=True)
        if outcome == "failure": raise subprocess.CalledProcessError(1, command)
        if outcome == "timeout": raise subprocess.TimeoutExpired(command, kwargs["timeout"])
        if outcome == "signal": raise subprocess.CalledProcessError(-15, command)
        if outcome == "shell signal": raise subprocess.CalledProcessError(130, command)
        if outcome == "interrupt": raise KeyboardInterrupt
    def marker():
        events.append("marker checked")
        if outcome == "marker": raise installer.InstallError("pending transaction")
    monkeypatch.setattr(installer.subprocess, "run", execute)
    monkeypatch.setattr(installer, "assert_no_marker", marker)
    installed = "0.1.0" if outcome in ("old version", "timeout", "signal") else "0.1.1"
    if outcome == "third version": installed = "0.1.2"
    monkeypatch.setattr(installer, "verify_installed_receipt", lambda team: installed)
    post = []
    with pytest.raises(installer.InstallError, match="ambiguous" if outcome == "other-prefix" else None):
        installer.brew_transaction("update", manifest("0.1.1"), handle, post, manifest("0.1.0"))
    assert events[:5] == ["prepare-update", "released", "brew", "reacquired", "marker checked"]
    if outcome in ("marker", "receipt", "other-prefix", "interrupt", "timeout", "signal", "shell signal", "third version"):
        assert post == []
        assert installer.read_record() is None
    else:
        assert post == ["finish-update"]


@pytest.mark.parametrize("owner,receipt", [("direct", "valid"), ("direct", "wrong"), ("direct", "wrong manifest"), ("homebrew", "valid"), ("homebrew", "missing")])
def test_stale_per_user_metadata_is_reconciled_from_actual_signed_package(sandbox, monkeypatch, owner, receipt):
    sandbox.state.mkdir(mode=0o700)
    record = installer.write_record(owner, "0.1.0", "ABCDE12345")
    monkeypatch.setattr(installer, "verify_app", lambda *args: "0.1.1")
    monkeypatch.setattr(installer, "verify_installed_root", lambda: None)
    monkeypatch.setattr(installer, "homebrew_receipt", lambda: receipt != "missing")
    monkeypatch.setattr(installer, "run", lambda *args: plistlib.dumps({"pkg-version": "0.1.0" if receipt == "wrong" else "0.1.1"}).decode())
    def download(url, path, maximum):
        data = manifest("0.1.1")
        if receipt == "wrong manifest": data["teamID"] = "OTHER12345"
        path.write_text(json.dumps(data))
    monkeypatch.setattr(installer, "download", download)
    image = sandbox.root / "installed.dmg"; image.write_bytes(b"actual signed image")
    monkeypatch.setattr(installer, "download_verified_package", lambda *args: image)
    monkeypatch.setattr(installer, "mounted_dmg", lambda *args: contextlib.nullcontext(sandbox.root))
    monkeypatch.setattr(installer, "verify_package", lambda *args: None)
    if receipt == "valid":
        result = installer.refreshed_record(record, manifest("0.1.2"), sandbox.root)
        assert result["version"] == "0.1.1" and result["owner"] == owner
        if owner == "direct": assert result["artifactSHA256"] == installer._sha256(image)
    else:
        with pytest.raises(installer.InstallError): installer.refreshed_record(record, manifest("0.1.2"), sandbox.root)
        assert installer.read_record() == record


@pytest.mark.parametrize("outcome", ["success", "noninteractive", "failure", "unsafe"])
def test_fixed_root_guard_finish_keeps_request_until_success(sandbox, monkeypatch, outcome):
    sandbox.state.mkdir(mode=0o700)
    request = sandbox.state / "install-request.json"; request.write_text("bound request")
    monkeypatch.setattr(Path, "lstat", lambda path: SimpleNamespace(st_uid=501 if outcome == "unsafe" else 0, st_mode=0o100755))
    verified = []
    monkeypatch.setattr(installer, "run", lambda args: verified.append(args))
    monkeypatch.setattr(installer.os, "geteuid", lambda: 501)
    monkeypatch.setattr(installer.sys, "stdin", SimpleNamespace(isatty=lambda: outcome != "noninteractive"))
    calls = []
    def execute(arguments, **kwargs):
        calls.append(arguments)
        if outcome == "failure": raise subprocess.TimeoutExpired(arguments[0], 30)
    monkeypatch.setattr(installer.subprocess, "run", execute)
    if outcome == "success":
        installer.finish_install_transaction("transaction", "ABCDE12345", operation="rollback-ready")
        assert request.exists()
        installer.finish_install_transaction("transaction", "ABCDE12345")
        assert not request.exists()
        assert calls[-1] == ["/usr/bin/sudo", "--", str(installer.INSTALL_GUARD), "finish", "transaction"]
    else:
        with pytest.raises(installer.InstallError): installer.finish_install_transaction("transaction", "ABCDE12345")
        assert request.exists()
        if outcome in ("unsafe", "noninteractive"): assert calls == []


def test_first_install_reacquires_new_machine_gate_before_committing(sandbox, monkeypatch):
    sandbox.state.mkdir(mode=0o700)
    image = sandbox.root / "image.dmg"; image.write_bytes(b"verified image")
    events = []
    monkeypatch.setattr(installer, "verified_homebrew_contract", lambda *args, **kwargs: None)
    monkeypatch.setattr(installer, "check_owned_link", lambda: None)
    monkeypatch.setattr(installer, "download_verified_package", lambda *args: image)
    monkeypatch.setattr(installer, "mounted_dmg", lambda *args: contextlib.nullcontext(sandbox.root))
    monkeypatch.setattr(installer, "verify_app", lambda *args: events.append("verify app"))
    monkeypatch.setattr(installer, "verify_package", lambda *args: None)
    monkeypatch.setattr(installer, "verify_installed_root", lambda: events.append("verify root"))
    monkeypatch.setattr(installer, "assert_no_marker", lambda: events.append("no marker"))
    monkeypatch.setattr(installer, "install_pkg", lambda *args: events.append("install"))
    @contextlib.contextmanager
    def machine(**kwargs):
        assert kwargs["required"]
        events.append("lock"); yield True; events.append("unlock")
    monkeypatch.setattr(installer, "global_installation_lock", machine)
    monkeypatch.setattr(installer, "run", lambda *args: plistlib.dumps({"pkg-version": "0.1.0"}).decode())
    assert installer.perform("install", manifest(), sandbox.root, global_lock_held=False)["version"] == "0.1.0"
    assert events == ["verify app", "install", "lock", "verify app", "verify root", "no marker", "unlock"]


def test_first_install_failure_leaves_no_owner_and_cannot_resume(sandbox, monkeypatch):
    sandbox.state.mkdir(mode=0o700)
    image = sandbox.root / "image.dmg"; image.write_bytes(b"verified image")
    monkeypatch.setattr(installer, "verified_homebrew_contract", lambda *args, **kwargs: None)
    monkeypatch.setattr(installer, "check_owned_link", lambda: None)
    monkeypatch.setattr(installer, "download_verified_package", lambda *args: image)
    monkeypatch.setattr(installer, "mounted_dmg", lambda *args: contextlib.nullcontext(sandbox.root))
    monkeypatch.setattr(installer, "verify_app", lambda *args: None)
    monkeypatch.setattr(installer, "verify_package", lambda *args: None)
    monkeypatch.setattr(installer, "global_installation_lock", lambda **kwargs: contextlib.nullcontext(True))
    monkeypatch.setattr(installer, "install_pkg", lambda *args: (_ for _ in ()).throw(installer.InstallError("PackageKit failed")))
    post = ["unexpected"]
    with pytest.raises(installer.InstallError, match="PackageKit failed"):
        installer.perform("install", manifest(), sandbox.root, global_lock_held=False, resume_after_unlock=post)
    assert post == [] and installer.read_record() is None


def test_installer_failure_is_reported_without_swallowing_timeout(monkeypatch):
    monkeypatch.setattr(installer.os, "geteuid", lambda: 0)
    monkeypatch.setattr(installer.subprocess, "run", lambda *args, **kwargs: (_ for _ in ()).throw(subprocess.TimeoutExpired("installer", 180)))
    with pytest.raises(installer.CommandInterrupted, match="timed out") as interrupted:
        installer.install_pkg(Path("/Volumes/image/Nightr.pkg"))
    assert isinstance(interrupted.value.__cause__, subprocess.TimeoutExpired)


def test_controller_coordination_invokes_only_fixed_installed_cli(sandbox, monkeypatch):
    calls = []
    monkeypatch.setattr(installer, "run", lambda args, **kwargs: calls.append((args, kwargs)))
    installer.coordinate("prepare-update")
    assert calls == [([sandbox.app / "Contents/MacOS/nightr-native", "package", "prepare-update"], {"timeout": 30})]
    installer.coordinate("finish-update")
    command, options = calls[1]
    assert command == [sandbox.app / "Contents/MacOS/nightr-native", "package", "finish-update"]
    # A slow first status can be followed by the full readiness loop, a
    # final managed reply and visible recovery (including old-app shutdown).
    assert 28 + 11 + 15 + 11 + 5 + 2 * 2 < options["timeout"] <= 90
    assert options["env_updates"] == {"NIGHTR_FINISH_UPDATE_SECONDS": str(options["timeout"])}


@pytest.mark.parametrize("action,variant", [("adopt-homebrew", "valid"), ("adopt-homebrew", "unavailable"), ("adopt-homebrew", "no receipt"), ("adopt-homebrew", "direct owner"), ("check", "not macOS"), ("install", "resume failure")])
def test_cli_reports_ownership_and_recovery_errors_as_json(sandbox, monkeypatch, capsys, action, variant):
    monkeypatch.setattr(installer, "latest_manifest", lambda *args: manifest())
    def contract(*args):
        if variant == "unavailable": raise installer.InstallError("Homebrew unavailable")
        return "/brew"
    def receipt(*args):
        if variant == "no receipt": raise installer.InstallError("No cask receipt")
    monkeypatch.setattr(installer, "verified_homebrew_contract", contract)
    monkeypatch.setattr(installer, "verify_homebrew_receipt", receipt)
    monkeypatch.setattr(installer, "verify_installed_receipt", lambda team: "0.1.0")
    if variant == "direct owner": installer.write_record("direct", "0.1.0", "ABCDE12345")
    if variant == "not macOS": monkeypatch.setattr(installer.sys, "platform", "linux")
    if variant == "resume failure":
        def perform(*args, **kwargs):
            kwargs["resume_after_unlock"].append("finish-update")
            raise installer.InstallError("failed before commit")
        monkeypatch.setattr(installer, "perform", perform)
        monkeypatch.setattr(installer, "coordinate", lambda *args: (_ for _ in ()).throw(installer.InstallError("could not restart")))
    result = installer.main([action, "--json"])
    output = json.loads(capsys.readouterr().out)
    assert result == (0 if variant == "valid" else 1)
    if variant == "valid": assert output["owner"] == "homebrew"
    else: assert "error" in output
    if variant == "resume failure": assert "failed before commit" in output["error"] and "could not restart" in output["error"]


def test_cli_human_error_and_status_remain_separate_from_progress(sandbox, monkeypatch, capsys):
    monkeypatch.setattr(installer, "latest_manifest", lambda *args: manifest())
    assert installer.main(["check"]) == 0
    output = capsys.readouterr()
    assert output.out.strip() == "Nightr not installed · unmanaged"
    assert "Checking Nightr release" in output.err
    monkeypatch.setattr(installer, "latest_manifest", lambda *args: (_ for _ in ()).throw(ValueError("malformed manifest")))
    assert installer.main(["check"]) == 1
    output = capsys.readouterr()
    assert not output.out and "nightr: malformed manifest" in output.err


def test_process_identity_fails_closed_on_missing_birth_or_boot(monkeypatch):
    """Exercise Darwin ABI handling on every host without querying a real kernel."""
    outcome = "valid"
    def process_info(pid, flavor, argument, pointer, size):
        info = pointer._obj
        info.pid = pid; info.uid = os.geteuid()
        info.startSeconds = 123; info.startMicroseconds = 456
        return 0 if outcome == "process failure" else size
    def boot_info(name, buffer, size, new, new_size):
        assert name == b"kern.bootsessionuuid"
        buffer.value = b"12345678-abcd-4abc-8abc-123456789abc"
        return -1 if outcome == "boot failure" else 0
    def library(name, **kwargs):
        return SimpleNamespace(proc_pidinfo=process_info) if name.endswith("libproc.dylib") else SimpleNamespace(sysctlbyname=boot_info)
    monkeypatch.setattr(installer.ctypes, "CDLL", library)
    assert installer.current_process_identity() == {"pid": os.getpid(), "uid": os.geteuid(), "processStartSeconds": 123,
                                                    "processStartMicroseconds": 456, "bootID": "12345678-ABCD-4ABC-8ABC-123456789ABC"}
    outcome = "process failure"
    with pytest.raises(installer.InstallError, match="process identity"): installer.current_process_identity()
    outcome = "boot failure"
    with pytest.raises(installer.InstallError, match="boot session"): installer.current_process_identity()


def test_state_uses_current_home_and_unrelated_public_command_is_preserved(tmp_path, monkeypatch):
    monkeypatch.setattr(Path, "home", lambda: tmp_path)
    assert installer.state_directory() == tmp_path / "Library/Application Support/Nightr"
    unrelated = tmp_path / "nightr"; unrelated.write_text("unrelated executable")
    original_path = installer.Path
    monkeypatch.setattr(installer, "Path", lambda value: unrelated if str(value) == "/usr/local/bin/nightr" else original_path(value))
    with pytest.raises(installer.InstallError, match="belongs to another installation"): installer.check_owned_link()
    assert unrelated.read_text() == "unrelated executable"
    unrelated.unlink(); unrelated.symlink_to("/Applications/Nightr.app/Contents/MacOS/nightr")
    installer.check_owned_link()


def test_fresh_install_delegates_to_brew_only_after_verified_contract(sandbox, monkeypatch):
    monkeypatch.setattr(installer, "verified_homebrew_contract", lambda *args, **kwargs: "/brew")
    calls = []
    def brew(mode, data, handle, post, existing, *, brew):
        calls.append((mode, handle, existing, brew)); return {"owner": "homebrew", "version": data["version"]}
    monkeypatch.setattr(installer, "brew_transaction", brew)
    assert installer.perform("install", manifest(), sandbox.root, global_lock_held=False)["owner"] == "homebrew"
    assert calls == [("install", False, False, "/brew")]


def test_settings_presentation_does_not_register_cold_launch_urls():
    source = (ROOT / "scripts/build_release.py").read_text()
    assert "CFBundleURLTypes" not in source
    assert "CFBundleURLSchemes" not in source
    delegate = (ROOT / "Sources/NightrApp/ApplicationEvents.swift").read_text()
    assert "open urls:" not in delegate
    assert "postToAllSessions" not in delegate
    cli = (ROOT / "Sources/NightrCLI/NightrCLI.swift").read_text()
    route = cli[cli.index("static func openSettings("):cli.index("static func launchApp(")]
    assert "openApplication(at: app" in route
    assert "createsNewApplicationInstance = false" in route
    assert "allowsRunningApplicationSubstitution = false" in route
    assert "GUIStartupMode.settingsArguments" in route
    assert "GUISettingsAcknowledgement.wait" in route
    assert "open([" not in route
