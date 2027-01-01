"""Exercise native terminal and controller handoffs without sudo or installation."""
import argparse
import contextlib
import errno
import io
import json
import os
from pathlib import Path
import plistlib
import pty
import select
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import textwrap
import time
from unittest.mock import patch

import check_mcp
import nightr_install as installer

ROOT = Path(__file__).resolve().parents[1]
PROMPT = b"Simulated approval"
# Keep a member of the original foreground group alive after the CLI exits.
# A shell doing its own job control would mask a missing terminal handback.
CALLER = """import os, subprocess, sys
status = subprocess.run(sys.argv[1:]).returncode
if os.tcgetpgrp(0) != os.getpgrp():
    sys.exit("Installer did not restore the caller's foreground group")
sys.exit(status)
"""
FIXTURE = """import os, signal, subprocess, sys, time
if sys.argv[1:] != os.environ["EXPECTED_ARGS"].split():
    sys.exit("Unexpected installer arguments")
if bool(sys.flags.isolated) != (sys.argv[1] in ("desktop-update", "reinstall", "uninstall")):
    sys.exit("Unexpected interpreter isolation")
if os.getpgrp() != os.tcgetpgrp(0):
    sys.exit("Installer is outside the terminal foreground process group")
outcome = os.environ["TEST_OUTCOME"]
if outcome in ("stalled", "watchdog"):
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    # Stay alive even after a PTY hangup so the launcher has to clean up the
    # whole job, including an uncooperative child of the interpreter.
    worker = subprocess.Popen([sys.executable, "-I", "-c",
        "import signal,time; signal.signal(signal.SIGHUP, signal.SIG_IGN); print('ready',flush=True); time.sleep(20)"],
        stdout=subprocess.PIPE)
    assert worker.stdout.readline() == b"ready\\n"
    print("Worker", worker.pid, flush=True)
with open("/dev/tty", "r") as terminal:
    try:
        print(os.getpid(), "Simulated approval", flush=True)
        if terminal.readline().strip() != "test input":
            sys.exit("Missing terminal input")
    except KeyboardInterrupt:
        # A second SIGINT forwarded after a terminal-wide Ctrl-C would
        # interrupt the cleanup path as well.
        if outcome == "double-interrupt":
            # Run a real verification subprocess using the installer's runner.
            # It is still in the terminal group when a second Ctrl-C arrives.
            verifier = ("import time; t=open('/dev/tty','w'); "
                        "print('Verifying original',file=t,flush=True); time.sleep(0.3); print('verified')")
            if run([sys.executable, "-I", "-c", verifier], timeout=3).strip() != "verified":
                sys.exit("Verification did not finish")
            print("Verification finished", flush=True)
        time.sleep(0.2)
        print("Interrupted before shutdown", flush=True)
        sys.exit(130)
if os.environ["TEST_OUTCOME"] == "signal":
    os.kill(os.getpid(), signal.SIGTERM)
if outcome == "handoff":
    # A successful updater launches the new controller before the interpreter
    # exits. It must be independent of the foreground job's cleanup.
    subprocess.run([os.environ["SMOKE_CLI"], "package", "finish-update"], check=True, timeout=10)
    sys.exit(0)
sys.exit(int(os.environ["TEST_OUTCOME"]))
"""


def check(command, environment, arguments, outcome, expected):
    # PID-directed tests must target the launcher itself, not this observer.
    if outcome not in ("interrupt-pid", "stalled"):
        command = [sys.executable, "-I", "-c", CALLER, *command]
    child, terminal = pty.fork()
    if child == 0:
        os.execve(command[0], command, dict(environment, EXPECTED_ARGS=arguments, TEST_OUTCOME=outcome))
    log = bytearray()
    answered = reaped = repeated = False
    worker = None
    deadline = time.monotonic() + 15
    try:
        while time.monotonic() < deadline:
            if select.select([terminal], [], [], 0.1)[0]:
                try:
                    log.extend(os.read(terminal, 4096))
                except OSError as error:
                    if error.errno != errno.EIO:  # Closed PTY on Linux.
                        raise
                if not answered and PROMPT in log:
                    interpreter = int(log.split(PROMPT)[0].split()[-1])
                    if outcome in ("stalled", "watchdog"):
                        worker = int(log.split(b"Worker ")[1].split()[0])
                    if outcome == "watchdog":
                        pass  # Exercise the total deadline without a signal.
                    elif outcome == "suspend":
                        os.write(terminal, b"\x1a")  # Ctrl-Z at the simulated approval prompt.
                    elif outcome in ("interrupt-pid", "stalled"):
                        os.kill(child, signal.SIGINT)
                    else:
                        os.write(terminal, b"\x03" if outcome in ("interrupt", "double-interrupt") else b"test input\n")
                    answered = True
                if outcome == "double-interrupt" and not repeated and b"Verifying original" in log:
                    os.write(terminal, b"\x03")
                    repeated = True
            pid, status = os.waitpid(child, os.WNOHANG)
            if pid:
                reaped = True
                if (not answered or os.waitstatus_to_exitcode(status) != expected or
                        (outcome == "double-interrupt" and (not repeated or b"Verification finished" not in log)) or
                        ((outcome.startswith("interrupt") or outcome == "suspend") and b"Interrupted before shutdown" not in log)):
                    raise RuntimeError(f"{arguments} ({outcome}) failed: {log.decode(errors='replace')}")
                for role, process in (("interpreter", interpreter), ("worker", worker)):
                    if process is None:
                        continue
                    # Allow init to reap a killed grandchild.
                    until = time.monotonic() + 1
                    while True:
                        try:
                            os.kill(process, 0)
                        except ProcessLookupError:
                            break
                        if time.monotonic() >= until:
                            raise RuntimeError(f"Launcher left a live {role} during {arguments} ({outcome})")
                        time.sleep(0.01)
                worker = None
                return
        raise TimeoutError(f"Terminal stalled during {arguments}: {log.decode(errors='replace')}")
    finally:
        if worker is not None:
            try:
                os.kill(worker, signal.SIGKILL)
            except ProcessLookupError:
                pass
        os.close(terminal)
        if not reaped:
            try:
                os.killpg(child, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.waitpid(child, 0)


def expect_start_rejection(cli, env, args, *, message, mcp_code):
    """Check the same refusal through the CLI, foreground or MCP entry point."""
    if args != ("mcp",):
        result = subprocess.run([cli, *args], env=env, capture_output=True, text=True, timeout=6)
        if result.returncode != 1 or message not in result.stderr:
            raise RuntimeError(f"Expected an explained Start rejection for {args}: {result}")
        return

    with subprocess.Popen([cli, "mcp"], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            reply = check_mcp.exchange(process, {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {"_meta": check_mcp.META, "name": "nightr_start", "arguments": {}}})
            process.stdin.close()
            result = reply["result"]
            if (process.wait(timeout=5) or result.get("isError") is not True
                    or result.get("structuredContent", {}).get("code") != mcp_code):
                raise RuntimeError(f"Expected MCP Start rejection {mcp_code}: {reply}")
        finally:
            if process.poll() is None:
                process.kill()


def desktop_command(base, cli, env):
    # Both the .command and its native guard pin /Applications/Nightr.app.
    # Relocate that constant in a disposable *test build*, never add a runtime
    # override to the distributed launcher or touch the installed application.
    app = cli.parents[2]
    canonical = "/Applications/Nightr.app"
    source = base / "source"
    source.mkdir()
    shutil.copy2(ROOT / "Package.swift", source)
    for name in ("Sources", "native-tests", "packaging"):
        shutil.copytree(ROOT / name, source / name, symlinks=True, ignore=shutil.ignore_patterns("NightrApp"))
    # Run the real IPC and journal path with a synthetic platform instead of
    # AppKit. NSHomeDirectory() can ignore HOME on macOS: pin a private path in
    # both test executables and fail before building if the source has drifted.
    companion = source / "Sources/NightrApp"
    companion.mkdir()
    shutil.copy2(ROOT / "native-tests/UpdateControllerSmoke.swift", companion)
    paths = source / "Sources/NightrController/SettingsStore.swift"
    original = 'URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Nightr/runtime")'
    text = paths.read_text()
    if text.count(original) != 1:
        raise RuntimeError("Cannot isolate the controller runtime")
    paths.write_text(text.replace(original, f'URL(fileURLWithPath: "{base}/smoke-runtime")'))
    native = source / "Sources/NightrCLI/NightrCLI.swift"
    # Foundation can spell /private/tmp and /private/var without /private.
    # Resolve the fixture's constant the same way as the CLI executable URL.
    pinned = f'URL(fileURLWithPath: "{canonical}", isDirectory: true)'
    relocated = str(app).replace("\\", "\\\\").replace('"', '\\"')
    temporary = f'URL(fileURLWithPath: "{relocated}", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()'
    text = native.read_text().replace(pinned, temporary, 1)
    # The published updater delegates a refused resume to the new CLI. Keep
    # its real parent check, locks and decision; record the NSWorkspace call.
    reopen = "_ = try await openUpdatedDesktop()"
    if text.count(reopen) != 1 or temporary not in text:
        raise RuntimeError("Cannot isolate desktop recovery")
    text = text.replace(reopen, """
        try JSONEncoder().encode(GUILaunchConfiguration.setupHelperAfterUpdateArguments)
            .write(to: NightrPaths.runtime.appendingPathComponent("opened-desktop"), options: .withoutOverwriting)
    """)
    # The foreground command can own its controller in the CLI process.
    # Use the same synthetic adapter there as in the headless companion.
    owner = "ControllerService(platform: MacControllerPlatform())"
    if text.count(owner) != 1:
        raise RuntimeError("Cannot isolate foreground controller")
    adapter, _ = (companion / "UpdateControllerSmoke.swift").read_text().split("@main enum UpdateControllerSmoke")
    text = text.replace(owner, "ControllerService(platform: SamplePlatform())") + "\n" + adapter
    # Observe the actual foreground adapter's selected executable, without
    # launching a worker, starting a controller or touching network settings.
    platform = source / "Sources/NightrPlatform/MacControllerPlatform.swift"
    with platform.open("a") as output:
        output.write("""
extension MacControllerPlatform {
    package func smokeWorkerPath() -> String {
        let selected: NetworkWorkerClient? = worker
        return selected?.executable.path ?? ""
    }
}
""")
    entry = "static func run(_ arguments: [String]) async throws {"
    if text.count(entry) != 1:
        raise RuntimeError("Cannot observe the foreground worker path")
    text = text.replace(entry, entry + """
        if arguments == ["--smoke-worker"] {
            print(await MacControllerPlatform().smokeWorkerPath())
            return
        }
    """)
    smoke = companion / "UpdateControllerSmoke.swift"
    app_entry = "static func main() async throws {"
    if smoke.read_text().count(app_entry) != 1:
        raise RuntimeError("Cannot observe the desktop worker path")
    smoke.write_text("import NightrPlatform\n" + smoke.read_text().replace(app_entry, app_entry + """
        if CommandLine.arguments.dropFirst() == ["--smoke-worker"] {
            print(await MacControllerPlatform().smokeWorkerPath())
            return
        }
    """))
    # Deliver a synthetic sleep at observer registration, before any async
    # controller startup. Never subscribe this fixture to the host workspace.
    events = source / "Sources/NightrPlatform/MacSystemEvents.swift"
    events.write_text("""import Foundation
import NightrCore
@MainActor public final class MacSystemEvents {
    public init(send: @escaping @Sendable (MonitorEvent) -> Void) {
        if ProcessInfo.processInfo.environment["SMOKE_EARLY_SLEEP"] == "1" {
            send(.sleep)
            send(.maintenanceWake)
        }
    }
}
""")
    watchdog = "nightr_run_in_terminal(&argv, 3600, 120, &status)"
    if text.count(watchdog) != 1:
        raise RuntimeError("Cannot shorten installer timeouts for the stalled interpreter fixture")
    native.write_text(text.replace(watchdog, "nightr_run_in_terminal(&argv, 3, 1, &status)"))
    for product in ("nightr-native", "NightrApp"):
        subprocess.run(["swift", "build", "--product", product], cwd=source, env=env,
                       check=True, timeout=240)
        (cli.parent / product).unlink(missing_ok=True)
        shutil.copy2(source / ".build/debug" / product, cli.parent / product)
    command = base / "Install Nightr Update.command"
    script = (ROOT / "libexec" / command.name).read_text()
    if script.splitlines()[-1] != f"exec {canonical}/Contents/MacOS/nightr-native package desktop-update":
        raise RuntimeError("Unexpected desktop update entry point")
    command.write_text(script.replace(canonical, shlex.quote(str(app))))
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "0.1.0"}))
    return ["/bin/sh", str(command)]


def check_worker_path(base, cli, env):
    link = base / "bin/nightr"
    link.parent.mkdir()
    wrapper = cli.with_name("nightr")
    script = (ROOT / "packaging/nightr").read_text()
    target = "/Applications/Nightr.app/Contents/MacOS/nightr-native"
    if script.count(target) != 1:
        raise RuntimeError("Cannot relocate the installed CLI wrapper")
    wrapper.write_text(script.replace(target, shlex.quote(str(cli))))
    wrapper.chmod(0o700)
    link.symlink_to(wrapper)
    alias = link.with_name("nightr-direct")
    alias.symlink_to(cli)
    working = base / "project"
    working.mkdir()
    expected = cli.with_name("NightrNetworkWorker")
    for invocation in (str(cli), str(link), "nightr", str(alias), "nightr-direct", str(cli.with_name("NightrApp"))):
        observed = subprocess.run([invocation, "--smoke-worker"], cwd=working, capture_output=True,
                                  env=dict(env, PATH=str(link.parent) + os.pathsep + env["PATH"]),
                                  check=True, timeout=10, text=True)
        if not observed.stdout.strip() or Path(observed.stdout.strip()).resolve() != expected.resolve():
            raise RuntimeError(f"Unexpected worker for {invocation}: {observed.stdout!r}")
    print("Desktop and foreground owners selected the packaged worker through direct, linked and PATH launches.")


def check_owner_updates(base, cli, expect_protection):
    """Run the production coordinator and real IPC, mocking package and OS boundaries."""
    journal = base / "smoke-runtime/state.json"
    image = base / "synthetic.dmg"
    image.write_bytes(b"test image")
    team = "ABCDE12345"
    target = {"version": "0.1.1", "teamID": team}
    native = installer.run
    probe = installer.homebrew_receipt

    @contextlib.contextmanager
    def machine_lock(*, required, path=None):
        with (path or installer.GLOBAL_LOCK).open("a+b") as file:
            handle = installer.PackageLockHandle(file.fileno(), path or installer.GLOBAL_LOCK)
            handle.acquire()
            try:
                yield handle
            finally:
                handle.release()

    def run(command, **options):
        if command == ["/synthetic/brew", "--caskroom"]:
            return str(base / "selected/Caskroom")
        if command[0] == cli:
            output = native(command, **options)
            if scenario == "lost-reply" and command[1:] == ["package", "prepare-update"]:
                raise installer.InstallError("Simulated lost reply")
            return output
        if command == ["/usr/sbin/pkgutil", "--pkg-info-plist", "ai.nightr.package"]:
            return plistlib.dumps({"pkg-version": installed}).decode()
        raise AssertionError(f"Unexpected command: {command}")

    def replace_package(*args):
        nonlocal installed
        if not approved or json.loads(journal.read_text())["uncleanShutdown"]:
            raise AssertionError("Replacement without authorization and a clean journal")
        installer.coordinate("check-update-recovery")
        if scenario == "stop":
            native([cli, "stop"], timeout=5)
        installed = "0.1.2" if scenario == "unexpected-version" else target["version"]

    def passthrough(command, **options):
        nonlocal approved
        if command == ["/usr/bin/sudo", "-v"]:
            expect_protection(True)
            if scenario == "cancel":
                raise KeyboardInterrupt
            approved = True
        elif command == ["/synthetic/brew", "upgrade", "--cask", installer.HOMEBREW_CASK]:
            replace_package()
        else:
            raise AssertionError(f"Unexpected passthrough: {command}")

    def noop(*args, **kwargs):
        pass

    with (patch.object(sys.stdin, "isatty", return_value=True), patch.object(os, "geteuid", return_value=501),
          patch.multiple(installer, GLOBAL_LOCK=base / "update.lock", CONTROLLER_LOCK=base / "controller.lock",
                         ROOT_MARKER=base / "marker", state_directory=lambda: base / "package-state",
                         global_installation_lock=machine_lock,
                         latest_manifest=lambda _: target, download_verified_package=lambda *a: image,
                         mounted_dmg=lambda *a: contextlib.nullcontext(base), check_owned_link=noop,
                         verify_app=noop, verify_package=noop, verify_installed_root=noop,
                         verify_installed_receipt=lambda _: installed, homebrew_receipt=lambda **kw: False,
                         verified_homebrew_contract=lambda _: "/synthetic/brew", verify_homebrew_receipt=noop,
                         write_install_request=noop, finish_install_transaction=noop,
                         run=run, run_passthrough=passthrough, install_pkg=replace_package)):
        installer.state_directory().mkdir(mode=0o700)
        for owner in ("direct", "homebrew"):
            scenarios = ["cancel", "lost-reply", "resume", "stop"]
            scenarios.append("unexpected-version" if owner == "homebrew" else "other-prefix")
            for scenario in scenarios:
                approved, installed = False, "0.1.0"
                native([cli, "start"], timeout=10)
                expect_protection(True)
                old = installer.cache_artifact(image, installed) if owner == "direct" else None
                original = installer.write_record(owner, installed, team, installer._sha256(old) if old else None)
                if scenario == "other-prefix":
                    # A different prefix has acquired a cask since this account
                    # recorded direct ownership. Refuse before the live handoff.
                    endpoint = journal.parent / "controller.sock"
                    before = endpoint.stat()
                    other = base / "other/Caskroom/nightr"
                    other.mkdir(parents=True)
                    with (patch.object(shutil, "which", return_value="/synthetic/brew"),
                          patch.multiple(installer, homebrew_receipt=probe,
                                         STANDARD_CASKS=(base / "selected/Caskroom/nightr", other)),
                          contextlib.redirect_stdout(io.StringIO()) as output):
                        result = installer.main(["update", "--json"])
                    if (result != 1 or "Homebrew" not in json.loads(output.getvalue())["error"]
                            or approved or installed != "0.1.0" or installer.read_record() != original
                            or not os.path.samestat(before, endpoint.stat())):
                        raise RuntimeError(f"An alternate cask did not block direct update: {output.getvalue()}")
                    expect_protection(True)
                    print("Conflicting Homebrew prefix refused before authorization; same controller still holding.")
                    continue
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    result = installer.main(["update", "--json"])
                if scenario == "unexpected-version":
                    if (result != 1 or "unexpected version" not in json.loads(output.getvalue())["error"]
                            or installed != "0.1.2" or installer.read_record() != original
                            or (journal.parent / "controller.sock").exists()):
                        raise RuntimeError(f"Unexpected Homebrew version adopted or resumed: {output.getvalue()}")
                    continue
                if scenario in ("cancel", "lost-reply"):
                    expected = "cancelled" if scenario == "cancel" else "Simulated lost reply"
                    if result != 1 or installed != "0.1.0" or expected not in json.loads(output.getvalue())["error"]:
                        raise RuntimeError(f"Unexpected {owner} {scenario} outcome: {output.getvalue()}")
                elif result or installed != target["version"] or installer.read_record()["owner"] != owner:
                    raise RuntimeError(f"{owner} update failed: {output.getvalue()}")
                expect_protection(scenario != "stop")
    print("Direct and Homebrew coordinator handoffs passed: cancellation, lost reply, resume, Stop and unexpected version.")


def check_controller_handoff(base, cli, env):
    """Use the installer's native commands across real process boundaries."""
    config = Path(env["XDG_CONFIG_HOME"]) / "nosleep/config.json"
    config.parent.mkdir(parents=True)
    config.write_text('{"forever":true,"launch_at_login":false}')
    directory = base / "smoke-runtime"
    journal = directory / "state.json"

    def expect_protection(enabled):
        deadline = time.monotonic() + 5
        while True:
            response = json.loads(installer.run([cli, "status", "--json"], timeout=5, stdout_only=True))
            status = response["status"]
            if (status["state"]["desiredEnabled"] is enabled and status["holding"] is enabled
                    and status["settings"]["launch_at_login"] is False):
                return
            if time.monotonic() >= deadline:
                raise RuntimeError(f"Unexpected protection state: {status}")
            time.sleep(0.05)

    def expect_rejection(action):
        result = subprocess.run([cli, "package", action], timeout=3, capture_output=True, text=True)
        if result.returncode != 1 or "nightr:" not in result.stderr:
            raise RuntimeError(f"{action} did not reject unsafe state: {result}")

    def disconnect_before_reply(command):
        frame = json.dumps({"version": 1, "command": command}).encode()
        with socket.socket(socket.AF_UNIX) as sender:
            sender.settimeout(2)
            sender.connect(str(directory / "controller.sock"))
            sender.sendall(len(frame).to_bytes(4, "big") + frame)
            if command == "prepareUpdate":
                # Closing before the server verifies peer identity may reject
                # the request entirely. Wait for the synthetic release to start.
                deadline = time.monotonic() + 5
                while not (directory / "releasing").is_file():
                    if time.monotonic() >= deadline:
                        raise TimeoutError("Controller never began update preparation")
                    time.sleep(0.01)

    def close_during_stop():
        # Model the retiring process exiting after accepting the frame but
        # before it can dispatch Stop. The CLI must rediscover the owner.
        endpoint = directory / "controller.sock"
        with socket.socket(socket.AF_UNIX) as retiring:
            retiring.bind(str(endpoint))
            endpoint.chmod(0o600)
            retiring.listen(1)
            retiring.settimeout(3)
            with subprocess.Popen([cli, "stop"], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as stop:
                connection, _ = retiring.accept()
                with connection:
                    connection.settimeout(3)
                    size = int.from_bytes(connection.recv(4, socket.MSG_WAITALL), "big")
                    if not 0 < size <= 65536 or json.loads(connection.recv(size, socket.MSG_WAITALL))["command"] != "stop":
                        raise RuntimeError("Expected a Stop request at the retiring endpoint")
                    endpoint.unlink()
                _, error = stop.communicate(timeout=5)
                if stop.returncode or json.loads(journal.read_text())["desiredEnabled"]:
                    raise RuntimeError(f"Stop was lost at controller retirement: {error!r}")

    def legacy_stop_during_handoff(replace):
        # A surviving 0.1.5 client cannot retry a rejected or lost Stop. Split
        # its v1 frame so an accepted peer outlives the app's ownership lock.
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        frame = json.dumps({"version": 1, "command": "stop"}).encode()
        with socket.socket(socket.AF_UNIX) as sender:
            sender.settimeout(2)
            sender.connect(str(directory / "controller.sock"))
            sender.sendall(len(frame).to_bytes(4, "big"))
            installer.coordinate("prepare-update")
            if replace:
                installer.coordinate("finish-update")
                expect_protection(True)
            sender.sendall(frame)
            with sender.makefile("rb") as stream:
                length = int.from_bytes(stream.read(4), "big")
                if not 0 < length <= 65536:
                    raise RuntimeError("Missing Stop reply from the retiring controller")
                reply = json.loads(stream.read(length))
        saved = json.loads(journal.read_text())
        if (reply.get("error") or reply["status"]["state"]["desiredEnabled"] or saved["desiredEnabled"]
                or reply["status"]["state"]["lastStopID"] != saved["lastStopID"]):
            raise RuntimeError("An accepted legacy Stop did not confirm durable Off")
        if not replace:
            installer.coordinate("finish-update")
        expect_protection(False)
        installer.coordinate("prepare-update")
        print(f"Legacy Stop accepted before retirement confirmed Off with replacement={replace}.")

    def supersede_cold_start(command, *, reset=None):
        gate = directory / "block-sample"
        fixture = directory / "sample.json"
        acquired = directory / "acquired"
        acquired.unlink(missing_ok=True)
        (directory / "sampling").unlink(missing_ok=True)
        gate.touch()
        # With no subcommand the CLI itself owns the foreground controller.
        argv = [cli, "start"] if command == "start" else [cli]
        with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as pending:
            try:
                deadline = time.monotonic() + 5
                while not (directory / "sampling").is_file():
                    if pending.poll() is not None:
                        raise RuntimeError(f"Early {command} exit: {pending.stderr.read()!r}")
                    if time.monotonic() >= deadline:
                        raise TimeoutError("Cold Start never reached its initial sample")
                    time.sleep(0.01)
                if reset:
                    # The CLI has already captured intent. The controller
                    # learns of the reset with its first machine sample.
                    fixture.write_text(json.dumps(dict(onBattery=False, agentActive=False, lidClosed=False,
                                                       setupReady=True, powerOwnershipLoss=reset)))
                else:
                    installer.run([cli, "stop"], timeout=5)
                    if json.loads(journal.read_text())["desiredEnabled"]:
                        raise RuntimeError("Stop was not persisted before the delayed sample")
                gate.unlink()
                _, error = pending.communicate(timeout=8)
            finally:
                gate.unlink(missing_ok=True)
                if pending.poll() is None:
                    pending.kill()
            if pending.returncode != 1 or (b"revoked" if reset else b"Stop") not in error:
                raise RuntimeError(f"Delayed {command} was not rejected: {error!r}")
        if command == "start":
            expect_protection(False)
            installer.coordinate("prepare-update")
        installer.coordinate("finish-update")
        expect_protection(False)
        if acquired.exists():
            raise RuntimeError("A superseded Start attempted protection")
        if reset:
            state = json.loads(journal.read_text())
            if not state.get("powerOwnershipResetRequired") or state.get("lastPowerOwnershipLoss") != reset:
                raise RuntimeError("The replacement did not retain the unacknowledged reset")
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            if not acquired.exists() or json.loads(journal.read_text()).get("powerOwnershipResetRequired"):
                raise RuntimeError("Fresh CLI Start did not acknowledge the observed reset")
            fixture.unlink()
            installer.run([cli, "stop"], timeout=5)
            print(f"Cold CLI {command} refused a newer reset; fresh Start after replacement succeeded.")
        else:
            print(f"Cold CLI {command} superseded by Stop remained off across a controller restart.")
        installer.coordinate("prepare-update")

    def interrupt_cold_foreground(number):
        # Seed an enabled journal and a policy that would resume on bootstrap.
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        installer.coordinate("prepare-update")
        saved = config.read_bytes()
        config.write_text('{"launch_at_login":true,"hotspot":true,"hotspot_ssid":"Synthetic","hotspot_after":0}')
        gate = directory / "block-sample"
        inherited = directory / "power.pending"
        for name in ("sampling", "acquired", "verified", "joined", "queried-helper"):
            (directory / name).unlink(missing_ok=True)
        if number == signal.SIGTERM:
            # Stopping during startup must still drain earlier obligations.
            inherited.touch(mode=0o600)
        gate.touch()
        with subprocess.Popen([cli], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as owner:
            try:
                deadline = time.monotonic() + 5
                while not (directory / "sampling").exists():
                    if owner.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("Foreground owner did not reach its first sample")
                    time.sleep(0.01)
                before = json.loads(journal.read_text())
                if not before["desiredEnabled"]:
                    raise RuntimeError("Missing enabled intent before foreground cancellation")
                owner.send_signal(number)
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    stopped = json.loads(journal.read_text())
                    if not stopped["desiredEnabled"] and stopped.get("pause") == "stopped":
                        break
                    time.sleep(0.01)
                gate.unlink()
                _, error = owner.communicate(timeout=8)
            finally:
                gate.unlink(missing_ok=True)
                config.write_bytes(saved)
                if owner.poll() is None:
                    owner.kill()
        effects = [name for name in ("acquired", "verified", "joined") if (directory / name).exists()]
        if (owner.returncode or stopped["desiredEnabled"] or stopped.get("lastStopID") == before.get("lastStopID")
                or effects or inherited.exists()
                or (number == signal.SIGTERM and not (directory / "queried-helper").exists())):
            raise RuntimeError(f"{number.name} during startup: enabled={stopped['desiredEnabled']}, "
                               f"effects={effects}, recovery pending={inherited.exists()}, error={error!r}")
        installer.coordinate("check-update-recovery")
        installer.coordinate("finish-update")
        expect_protection(False)
        installer.coordinate("prepare-update")
        if (directory / "acquired").exists():
            raise RuntimeError("Foreground interruption did not survive replacement")
        print(f"Cold CLI foreground {number.name} stopped before bootstrap and remained off after restart.")

    def check_foreground_sleep():
        gate = directory / "block-sample"
        fixture = directory / "sample.json"
        acquired = directory / "acquired"
        acquired.unlink(missing_ok=True)
        (directory / "sampling").unlink(missing_ok=True)
        fixture.write_text(json.dumps(dict(onBattery=False, agentActive=False, lidClosed=False,
                                           setupReady=True, displayAwake=True)))
        gate.touch()
        with subprocess.Popen([cli], env=dict(env, SMOKE_EARLY_SLEEP="1"),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as owner:
            try:
                deadline = time.monotonic() + 5
                while not (directory / "sampling").exists():
                    if owner.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("Foreground owner did not reach its first sample")
                    time.sleep(0.01)
                if not json.loads(journal.read_text()).get("awaitingNormalWake"):
                    raise RuntimeError("Sleep was not captured before foreground sampling")
                gate.unlink()
                deadline = time.monotonic() + 5
                while True:
                    state = json.loads(journal.read_text())
                    if state["desiredEnabled"] and state.get("pause") == "maintenanceWake":
                        break
                    if owner.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError(f"Foreground Start overrode a live sleep: {state}")
                    time.sleep(0.01)
                owner.send_signal(signal.SIGINT)
                _, error = owner.communicate(timeout=8)
                if owner.returncode or acquired.exists() or json.loads(journal.read_text())["desiredEnabled"]:
                    raise RuntimeError(f"Foreground startup failed to preserve sleep or Stop: {error!r}")
            finally:
                gate.unlink(missing_ok=True)
                if owner.poll() is None:
                    owner.kill()
        # Only a new owner can use the awake fixture to reconcile a missed wake.
        installer.coordinate("finish-update")
        expect_protection(False)
        if json.loads(journal.read_text()).get("awaitingNormalWake"):
            raise RuntimeError("Replacement did not reconcile the missed wake")
        installer.coordinate("prepare-update")
        fixture.unlink()
        print("Foreground sleep before sampling blocked protection through Start and Stop.")

    def check_start_cutoff(command):
        saved = config.read_bytes()
        gate, raise_cutoff = directory / "block-sample", directory / "raise-cutoff"
        fixture, acquired = directory / "sample.json", directory / "acquired"
        if command == "resume":
            # Unlike a cold Start from Off, this owner can acquire on its very
            # first sample, before the client gets a chance to send Start.
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            installer.coordinate("prepare-update")
            config.write_text('{"battery_below":20,"launch_at_login":true,"forever":true,"grace":41}')
            argv = [cli, "start"]
        else:
            config.write_text('{"battery_below":20,"launch_at_login":false}')
            argv = [cli, *(["start"] if command == "start" else []), "-f", "--grace", "41"]
        acquired.unlink(missing_ok=True)
        (directory / "sampling").unlink(missing_ok=True)
        fixture.write_text(json.dumps(dict(onBattery=True, batteryPercent=25, agentActive=False,
                                           lidClosed=False, setupReady=True)))
        gate.touch()
        with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as pending:
            try:
                deadline = time.monotonic() + 6
                while not (directory / "sampling").is_file():
                    if pending.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError(f"{command} never reached the gated sample")
                    time.sleep(0.01)
                raise_cutoff.touch()
                gate.unlink()
                if command == "foreground":
                    while not journal.exists() or not json.loads(journal.read_text())["desiredEnabled"]:
                        if time.monotonic() >= deadline:
                            raise RuntimeError(f"{command} never accepted Start after the desktop save")
                        time.sleep(0.01)
                else:
                    _, error = pending.communicate(timeout=8)
                status = json.loads(installer.run([cli, "status", "--json"], timeout=5, stdout_only=True))["status"]
                if command == "foreground":
                    pending.send_signal(signal.SIGINT)
                    _, error = pending.communicate(timeout=8)
                else:
                    installer.run([cli, "stop"], timeout=5)
                    installer.coordinate("prepare-update")
                policy = status["settings"]
                if (pending.returncode or raise_cutoff.exists() or acquired.exists() or status["holding"]
                        or status["state"].get("pause") != "battery" or policy["battery_below"] != 30
                        or policy["lock"] or not policy["forever"] or policy["grace"] != 41):
                    raise RuntimeError(f"Delayed {command}: expected 30% pause, -f and grace 41; got {policy}, {error!r}")
            finally:
                if pending.poll() is None:
                    pending.kill()
                for path in (gate, raise_cutoff, fixture):
                    path.unlink(missing_ok=True)
                config.write_bytes(saved)
        if command == "resume":
            print("Enabled bootstrap accepted the new 30% cutoff at 25% without acquiring.")
        else:
            print(f"Delayed {command} preserved explicit flags and respected a new 30% cutoff at 25%.")

    def check_racing_login(*, delayed_approval=False):
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        installer.coordinate("prepare-update")
        acquired = directory / "acquired"
        acquired.unlink()
        endpoint = directory / "controller.sock"
        unavailable = directory / "helper-unavailable"
        if delayed_approval:
            unavailable.touch()
        with subprocess.Popen([cli.with_name("NightrApp"), "--controller-only"]) as login:
            try:
                deadline = time.monotonic() + 5
                while json.loads(journal.read_text()).get("pause") != "loginOptOut":
                    if login.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("Ordinary replacement did not pause for disabled login")
                    time.sleep(0.01)
                before = endpoint.stat()
                if acquired.exists():
                    raise RuntimeError("Login-disabled replacement acquired before managed confirmation")
                if delayed_approval:
                    status = json.loads(installer.run([cli, "status", "--json"], stdout_only=True))["status"]
                    if status["sample"]["setupReady"]:
                        raise RuntimeError("Login did not observe the unavailable helper")
                    unavailable.unlink()
                installer.coordinate("finish-update")
                expect_protection(True)
                if not acquired.exists() or not os.path.samestat(before, endpoint.stat()):
                    raise RuntimeError("Managed confirmation did not resume through the racing owner")
                installer.run([cli, "stop"], timeout=5)
                installer.coordinate("prepare-update")
                if login.wait(timeout=5):
                    raise RuntimeError("Racing owner failed to retire cleanly")
            finally:
                unavailable.unlink(missing_ok=True)
                if login.poll() is None:
                    login.kill()
        if delayed_approval:
            print("Managed confirmation refreshed an earlier negative login sample on the original socket.")
        else:
            print("Managed confirmation resumed the racing login-disabled controller on its original socket.")

    def check_nonreusable_approval():
        endpoint = directory / "controller.sock"
        before = endpoint.stat()
        terminal = io.StringIO("y\n")
        terminal.isatty = lambda: True
        # Run the real approval sequence. Neither the prompt nor validation
        # may invoke sudo, and a refusal must happen before a Stop or guard.
        with (patch.object(sys, "stdin", terminal),
              patch.object(installer, "InstalledPackage", autospec=True),
              patch.object(installer, "user_package_lock", contextlib.nullcontext),
              patch.object(installer, "run_passthrough") as approve,
              patch.object(installer, "run", side_effect=installer.InstallError("no cached ticket")) as verify,
              patch.object(installer, "remove_guard", side_effect=AssertionError("unexpected guard"))):
            try:
                installer.uninstall_package()
            except installer.InstallError as error:
                if "reuse administrator approval" not in str(error):
                    raise
            else:
                raise RuntimeError("Uninstall continued without reusable approval")
            approve.assert_called_once_with(["/usr/bin/sudo", "-v"], timeout=180)
            verify.assert_called_once_with(["/usr/bin/sudo", "-n", "-v"], timeout=15)
        expect_protection(True)
        if not os.path.samestat(before, endpoint.stat()):
            raise RuntimeError("The controller changed during failed administrator approval")
        print("Non-reusable approval refused before Stop; same controller still holding.")

    def check_configuration_source():
        # Runtime ownership is per user, even if this client's config root is
        # different. An Off controller must never apply its 20% cutoff on
        # behalf of a caller that sees a 30% cutoff at 25% charge.
        other = base / "other-config"
        (other / "nosleep").mkdir(parents=True)
        client = dict(env, XDG_CONFIG_HOME=str(other))
        (other / "nosleep/config.json").write_text('{"forever":true,"battery_below":30}')
        fixture = directory / "sample.json"
        acquired = directory / "acquired"
        acquired.unlink(missing_ok=True)
        fixture.write_text(json.dumps(dict(onBattery=True, batteryPercent=25, agentActive=False,
                                           lidClosed=False, setupReady=True)))
        try:
            installer.coordinate("finish-update")
            expect_protection(False)
            before = json.loads(journal.read_text())["lastStopID"]
            visible = subprocess.check_output([cli, "config", "--show"], env=client, timeout=5)
            if json.loads(visible)["battery_below"] != 30:
                raise RuntimeError("The alternate configuration was not read")
            for args in (("start", "--forever"), ("--forever",), ("mcp",)):
                expect_start_rejection(cli, client, args, message="different configuration files",
                                       mcp_code="config_source_mismatch")
                expect_protection(False)
                if acquired.exists() or json.loads(journal.read_text())["lastStopID"] != before:
                    raise RuntimeError(f"A rejected {args} changed protection or Stop")
            alias = base / "linked-config"
            alias.symlink_to(config.parents[1], target_is_directory=True)
            subprocess.run([cli, "start", "--forever"], env=dict(env, XDG_CONFIG_HOME=str(alias)),
                           check=True, capture_output=True, timeout=8)
            expect_protection(True)
            installer.run([cli, "stop"], timeout=5)
            installer.coordinate("prepare-update")
        finally:
            fixture.unlink(missing_ok=True)
        print("CLI, foreground and MCP rejected a different config root; an alias of the same config worked.")

    def check_next_run_cutoff():
        saved = config.read_bytes()
        fixture = directory / "sample.json"
        decision = directory / "sleep-cutoff"
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        # Use the shipped editor path with synthetic input, never the user's
        # editor. The confirmed run started with the default cutoff of 20%.
        shutil.copy2(ROOT / "libexec/nosleep_config.py", cli.parents[1] / "Resources/libexec/nosleep_config.py")
        edit = ("import json,sys,pathlib; p=pathlib.Path(sys.argv[1]); "
                "p.write_text(json.dumps(dict(json.loads(p.read_text()),battery_below=10)))")
        editor = shlex.join([sys.executable, "-I", "-c", edit])
        master, slave = pty.openpty()
        try:
            subprocess.run([cli, "config", "--edit"], stdin=slave, stdout=slave,
                           env=dict(env, VISUAL=editor), timeout=8, check=True)
        finally:
            os.close(slave)
            os.close(master)
        if json.loads(config.read_text())["battery_below"] != 10:
            raise RuntimeError("CLI edit did not persist the next-run cutoff")
        fixture.write_text(json.dumps(dict(onBattery=True, batteryPercent=19, agentActive=False,
                                           lidClosed=False, setupReady=True)))
        deadline = time.monotonic() + 5
        while True:
            state = json.loads(journal.read_text())
            if state.get("pause") == "battery" and state.get("powerRestorationPending") is False:
                break
            if time.monotonic() >= deadline:
                raise TimeoutError("The active run did not release at 19%")
            time.sleep(0.02)
        if not decision.exists() or decision.read_text() != "20":
            raise RuntimeError("Next-run CLI edit overrode the active 20% battery cutoff")
        installer.run([cli, "stop"], timeout=5)
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        status = json.loads(installer.run([cli, "status", "--json"], timeout=5, stdout_only=True))["status"]
        if status["settings"]["battery_below"] != 10:
            raise RuntimeError("Next Start did not apply the saved 10% battery cutoff")
        installer.run([cli, "stop"], timeout=5)
        installer.coordinate("prepare-update")
        fixture.unlink()
        config.write_bytes(saved)
        print("CLI config --edit preserved the active 20% cutoff and applied 10% on the next Start.")

    def check_legacy_removal(legacy):
        # Real offline Stop, preparation and recovery; no package, service or
        # authorization commands may escape the relocated fixture.
        journal.write_text(json.dumps(legacy))
        acquired = directory / "acquired"
        queried = directory / "queried-helper"
        pending = directory / "power.pending"
        unavailable = directory / "helper-unavailable"
        acquired.unlink(missing_ok=True)
        queried.unlink(missing_ok=True)
        native = installer.coordinate
        services = []

        def coordinate(action):
            if action == "prepare-update":
                return native(action)
            if action not in ("close-for-removal", "unregister-services"):
                raise AssertionError(f"Unexpected removal action: {action}")
            native("check-update-recovery")
            services.append(action)

        def wait_for_restoration(owner, *, blocked):
            deadline = time.monotonic() + 8
            while owner.poll() is None and time.monotonic() < deadline:
                if queried.exists():
                    reply = installer.run([cli, "status", "--json"], timeout=4, stdout_only=True)
                    status = json.loads(reply).get("status")
                    if status:
                        if status["holding"] or status["state"]["desiredEnabled"] or acquired.exists():
                            raise RuntimeError("Recovery during removal restarted protection")
                        failed = "Unable to confirm power restoration" in (status.get("message") or "")
                        if failed == blocked and pending.exists() == blocked:
                            return
                time.sleep(0.03)
            raise RuntimeError(f"Restoration did not track helper availability: blocked={blocked}")

        with (patch.object(sys, "stdin", io.StringIO("y\ny\ny\n")),
              patch.object(installer, "InstalledPackage", autospec=True) as package,
              patch.object(installer, "remove_guard") as guard,
              patch.object(installer, "finish_removal") as finish,
              patch.multiple(installer, coordinate=coordinate, authorize_package=lambda **kw: None,
                             user_package_lock=contextlib.nullcontext,
                             global_installation_lock=lambda **kw: contextlib.nullcontext())):
            package.return_value.brew = None
            package.return_value.version = "0.1.6"
            package.return_value.owner = "direct"
            unavailable.touch()
            try:
                try:
                    installer.uninstall_package()
                except installer.InstallError as error:
                    if not all(s in str(error) for s in ("clean shutdown", "nightr setup", "nightr uninstall")):
                        raise RuntimeError(f"Unhelpful offline uninstall refusal: {error}") from error
                else:
                    raise RuntimeError("Uninstall accepted unverified legacy restoration")
                guard.assert_called_once_with("uninstall-check")
                finish.assert_not_called()
                if services or not pending.exists() or json.loads(journal.read_text())["desiredEnabled"]:
                    raise RuntimeError("Offline removal bypassed Stop or lost the restoration obligation")
                with subprocess.Popen([cli.with_name("NightrApp"), "--controller-only"]) as owner:
                    try:
                        wait_for_restoration(owner, blocked=True)
                        try:
                            installer.uninstall_package()
                        except installer.InstallError as error:
                            if not all(s in str(error) for s in ("power restoration", "nightr setup", "nightr uninstall")):
                                raise RuntimeError(f"Unhelpful live uninstall refusal: {error}") from error
                        else:
                            raise RuntimeError("Uninstall ignored the live owner's failed restoration")
                        if owner.wait(timeout=5) or services or not pending.exists() or json.loads(journal.read_text())["desiredEnabled"]:
                            raise RuntimeError("Failed live restoration bypassed Stop or removed services")
                        finish.assert_not_called()
                    finally:
                        if owner.poll() is None:
                            owner.kill()
                with subprocess.Popen([cli.with_name("NightrApp"), "--controller-only"]) as owner:
                    try:
                        wait_for_restoration(owner, blocked=True)
                        queried.unlink()
                        unavailable.unlink()
                        wait_for_restoration(owner, blocked=False)
                        if not installer.uninstall_package()["removed"] or owner.wait(timeout=5):
                            raise RuntimeError("Verified restoration did not allow removal")
                        finish.assert_called_once()
                        if services != ["close-for-removal", "unregister-services"] or acquired.exists():
                            raise RuntimeError("Expected removal only after recovery while Off")
                    finally:
                        if owner.poll() is None:
                            owner.kill()
            finally:
                unavailable.unlink(missing_ok=True)
        print("Offline legacy uninstall: actionable refusal, helper recovery and retry while Off passed.")
        print("Live uninstall: failed restoration preserved services and Stop until verified recovery.")

    def check_legacy_shutdown():
        # 0.1.5 wrote a clean lifecycle bit before release, and offline Stop
        # also cleared it after process loss. Neither proves helper cleanup.
        state = json.loads(journal.read_text())
        legacy = {key: state[key] for key in (
            "schemaVersion", "desiredEnabled", "pause", "crashRestarts", "uncleanShutdown",
            "internet", "lastInternetVerified", "agentSamples", "conditionRetries",
        )}
        if legacy["desiredEnabled"] or legacy["uncleanShutdown"] or legacy["pause"] != "stopped":
            raise RuntimeError("Expected a stopped handoff before the legacy rewrite")
        for enabled in (True, False):
            saved = dict(legacy, desiredEnabled=enabled)
            if enabled:
                saved.pop("pause")
            journal.write_text(json.dumps(saved))
            for name in ("queried-helper", "acquired", "stop.json"):
                (directory / name).unlink(missing_ok=True)
            expect_rejection("prepare-update")
            expect_rejection("check-update-recovery")
            installer.coordinate("finish-update")
            expect_protection(enabled)
            if not (directory / "queried-helper").exists() or (directory / "acquired").exists() != enabled:
                raise RuntimeError("Legacy shutdown requires a restoration check and preservation of intent")
            installer.coordinate("prepare-update")
            installer.coordinate("check-update-recovery")
            intent = "enabled" if enabled else "stopped"
            print(f"Legacy {intent} journal required helper confirmation before a clean handoff.")
        check_legacy_removal(legacy)

    def check_published_settings_update():
        # The old coordinator runs *after* the package has changed, using
        # its original interpreter and argv but the replacement's CLI. Only
        # the visible Settings launcher runs this isolated desktop action.
        # Match the published Swift launcher's Foundation URL spelling. In
        # this relocated bundle Python Path.resolve() would add /private.
        resources = Path("/tmp") / base.name / "Nightr.app/Contents/Resources"
        if not resources.samefile(cli.parents[1] / "Resources"):
            raise RuntimeError("Unexpected relocated app directory")
        runtime = resources / "runtime/bin/python3"
        native = runtime.parents[1] / os.uname().machine / "bin/python3"
        source = resources / "libexec/nightr_install.py"
        opened = directory / "opened-desktop"
        blocked = directory / "helper-unavailable"
        queried = directory / "queried-helper"
        acquired = directory / "acquired"
        original = source.read_bytes()
        runtime.unlink()
        shutil.copy2(ROOT / "packaging/python3", runtime)
        runtime.chmod(0o755)
        native.parent.mkdir(parents=True)
        # Framework Python's launcher re-execs Python.app with a different
        # argv[0]. Use its interpreter directly so the fixture preserves the
        # wrapper's exact invocation, like the packaged standalone runtime.
        interpreter = Path(sys.base_prefix) / "Resources/Python.app/Contents/MacOS/Python"
        native.symlink_to(interpreter if interpreter.is_file() else sys.executable)
        source.write_text("""import subprocess, sys
from pathlib import Path
cli = Path(__file__).parents[2] / "MacOS/nightr-native"
sys.exit(subprocess.run([cli, "package", "finish-update"], timeout=30).returncode)
""")

        def claim():
            frame = json.dumps({"version": 1, "command": "status", "claimDesktopHandoff": True}).encode()
            with socket.socket(socket.AF_UNIX) as peer:
                peer.settimeout(3)
                peer.connect(str(directory / "controller.sock"))
                peer.sendall(len(frame).to_bytes(4, "big") + frame)
                with peer.makefile("rb") as stream:
                    size = int.from_bytes(stream.read(4), "big")
                    if not 0 < size <= 65536:
                        raise RuntimeError("No desktop handoff reply")
                    reply = json.loads(stream.read(size))
                    if reply.get("error") or not reply.get("status"):
                        raise RuntimeError("Unsuccessful status reply during desktop handoff")
                    return reply.get("desktopHandoff") is True

        try:
            for args, available in [(["-I", source, "desktop-update"], True), ([source, "update"], True),
                                    ([source, "desktop-update"], True), (["-I", source, "desktop-update", "extra"], True),
                                    ([source, "update"], False), (["-I", source, "desktop-update"], False),
                                    (["-I", source, "desktop-update"], None)]:
                desktop = args == ["-I", source, "desktop-update"]
                saved = json.loads(journal.read_text())
                saved.pop("powerRestorationPending", None)
                saved.pop("lastStopID", None)
                if not available:
                    saved["desiredEnabled"] = True
                    saved.pop("pause", None)
                    blocked.touch()
                journal.write_text(json.dumps(saved))
                for path in (queried, acquired, opened):
                    path.unlink(missing_ok=True)
                # Simulate an enabled older daemon. The installed CLI must
                # run the dedicated maintenance app before querying the owner,
                # including under the original Settings updater's deadline.
                attempted = directory / "refresh-attempt"
                attempted.unlink(missing_ok=True)
                blocked.touch()
                outcome = "delayed" if available is None else "idle" if available else "refused"
                (directory / "stale-service").write_text(outcome)
                historical = {k: v for k, v in os.environ.items() if k != "NIGHTR_FINISH_UPDATE_SECONDS"}
                result = subprocess.run([runtime, *args], capture_output=True, text=True, timeout=35, env=historical)
                if (not attempted.exists() or result.returncode != (0 if available else 1)
                        or not queried.exists() or acquired.exists()):
                    raise RuntimeError(f"Unexpected legacy restoration outcome: {result}")
                if available:
                    # The real 0.1.5 launcher checks status and opens with no arguments.
                    expect_protection(False)
                    offers = (claim(), claim())
                    if opened.exists() or offers != (desktop, False):
                        raise RuntimeError(f"Missing, repeated or unsolicited Settings handoff: {args}")
                else:
                    if (opened.exists() != desktop
                            or (desktop and json.loads(opened.read_text()) != ["--setup-helper-after-update"])
                            or not (directory / "power.pending").exists()
                            or not json.loads(journal.read_text()).get("powerOwnershipResetRequired")):
                        raise RuntimeError(f"Refused resume lost the setup or Start requirements: {args}")
                    blocked.unlink()
                    queried.unlink()
                    installer.run([cli, "start"], timeout=10)
                    expect_protection(True)
                    if not acquired.exists() or not queried.exists():
                        raise RuntimeError("New Start did not verify previous restoration")
                    installer.run([cli, "stop"], timeout=5)
                installer.coordinate("prepare-update")
            print("Published Settings updater: one-shot visible handoff, quiet CLI, refused resume and fresh Start passed.")
            print("Installed service refresh ran before legacy recovery and preserved refusal on failure.")
            print("Slow legacy maintenance left time for durable refusal, visible recovery and fresh Start.")
            # With the current coordinator, the same maintenance operation
            # gets the larger budget and finishes before an Off reopen.
            attempted.unlink()
            blocked.touch()
            (directory / "stale-service").write_text("delayed")
            installer.coordinate("finish-update")
            expect_protection(False)
            if not attempted.exists() or blocked.exists():
                raise RuntimeError("Current coordinator interrupted a progressing service refresh")
            installer.coordinate("prepare-update")
            print("Current coordinator allowed the same slow maintenance to complete while Off.")
            # A *current* journal records successful power restoration. That
            # does not establish that the new helper is ready to resume.
            for desktop, unavailable in ((False, blocked), (True, directory / "helper-restoration-blocked")):
                installer.run([cli, "start"], timeout=10)
                expect_protection(True)
                installer.coordinate("prepare-update")
                saved = json.loads(journal.read_text())
                if saved.get("powerRestorationPending") is not False or not saved["desiredEnabled"]:
                    raise RuntimeError("Expected a clean enabled journal before replacement")
                for path in (queried, acquired, opened):
                    path.unlink(missing_ok=True)
                unavailable.touch()
                try:
                    args = ["-I", source, "desktop-update"] if desktop else [source, "update"]
                    refused = subprocess.run([runtime, *args], capture_output=True, text=True, timeout=35)
                    paused = json.loads(journal.read_text())
                    if (refused.returncode != 1 or opened.exists() != desktop or acquired.exists()
                            or (desktop and json.loads(opened.read_text()) != ["--setup-helper-after-update"])
                            or paused.get("powerOwnershipResetRequired") is not True or paused.get("pause") != "ownership"
                            or paused.get("powerRestorationPending") is not False or paused["uncleanShutdown"]):
                        raise RuntimeError(f"Clean enabled handoff ignored helper refusal: {refused}")
                    installer.coordinate("check-update-recovery")
                finally:
                    unavailable.unlink(missing_ok=True)
                installer.run([cli, "start"], timeout=10)
                expect_protection(True)
                installer.run([cli, "stop"], timeout=5)
                installer.coordinate("prepare-update")
            print("Clean enabled handoff refused a missing helper, preserved Settings recovery and required Start.")

            # Login can win the race to open the replacement socket. Run the
            # published coordinator against a live owner, including a cached
            # positive sample after the helper registration is withdrawn.
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            endpoint = directory / "controller.sock"
            owner = endpoint.stat()
            opened.unlink(missing_ok=True)
            desktop_update = [runtime, "-I", source, "desktop-update"]
            subprocess.run(desktop_update, check=True, timeout=35)
            if opened.exists() or (claim(), claim()) != (True, False):
                raise RuntimeError("Live owner did not offer exactly one Settings handoff")
            expect_protection(True)
            acquired.unlink()
            disabled = directory / "registration-disabled"
            disabled.touch()
            try:
                refused = subprocess.run(desktop_update, capture_output=True, text=True, timeout=35)
                if (refused.returncode != 1 or "Protection could not resume" not in refused.stderr
                        or not opened.exists() or json.loads(opened.read_text()) != ["--setup-helper-after-update"]
                        or claim() or not os.path.samestat(owner, endpoint.stat())):
                    raise RuntimeError(f"Live refusal lost its owner or Settings recovery: {refused}")
            finally:
                disabled.unlink(missing_ok=True)
            deadline = time.monotonic() + 5
            while True:
                status = json.loads(installer.run([cli, "status", "--json"], timeout=5, stdout_only=True))["status"]
                state = status["state"]
                if (status["holding"] or not state["desiredEnabled"] or state.get("pause") != "ownership"
                        or state.get("powerOwnershipResetRequired") is not True or acquired.exists()):
                    raise RuntimeError("Restoring registration bypassed the live owner's Start requirement")
                if status["sample"]["setupReady"] and state.get("powerRestorationPending") is False:
                    break
                if time.monotonic() >= deadline:
                    raise TimeoutError("The live owner did not release and observe restored registration")
                time.sleep(0.05)
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            if not acquired.exists() or not os.path.samestat(owner, endpoint.stat()):
                raise RuntimeError("Fresh Start did not reacquire through the original owner")
            installer.run([cli, "stop"], timeout=5)
            installer.coordinate("prepare-update")
            print("Live Settings owner: one offer, visible refusal, preserved owner and fresh Start passed.")
        finally:
            blocked.unlink(missing_ok=True)
            source.write_bytes(original)
            runtime.unlink()
            runtime.symlink_to(sys.executable)

    def check_orderly_exit():
        # Exercise launchd's signal with the real lifecycle witness, owner
        # lock and release lane. The companion substitutes the OS adapters.
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        installer.coordinate("prepare-update")
        saved = config.read_bytes()
        ready, acquired = directory / "signal-ready", directory / "acquired"
        barrier, releasing = directory / "block-release", directory / "releasing"
        config.write_text('{"forever":true,"launch_at_login":true}')
        try:
            for attempt in range(5):
                for path in (ready, acquired, releasing):
                    path.unlink(missing_ok=True)
                with subprocess.Popen([cli.with_name("NightrApp"), "--controller-only"]) as owner:
                    try:
                        deadline = time.monotonic() + 6
                        while not (ready.exists() and acquired.exists()):
                            if owner.poll() is not None or time.monotonic() >= deadline:
                                raise RuntimeError(f"Failed to resume enabled protection after {attempt} orderly exits")
                            time.sleep(0.02)
                        barrier.touch()
                        owner.terminate()
                        while not releasing.exists():
                            if owner.poll() is not None or time.monotonic() >= deadline:
                                raise RuntimeError("SIGTERM did not drain the desktop's hold")
                            time.sleep(0.02)
                        if not json.loads(journal.read_text())["uncleanShutdown"]:
                            raise RuntimeError("Desktop exit certified a blocked release")
                        if attempt == 4:
                            installer.run([cli, "stop"], timeout=5)
                        barrier.unlink()
                        if owner.wait(timeout=6):
                            raise RuntimeError("The synthetic launch agent did not exit successfully")
                    finally:
                        if owner.poll() is None:
                            owner.kill()
                installer.coordinate("check-update-recovery")
                state = json.loads(journal.read_text())
                if state["crashRestarts"] != 0 or state["desiredEnabled"] != (attempt != 4):
                    raise RuntimeError("Orderly launch-agent exit lost Stop, changed intent or counted a crash")
        finally:
            barrier.unlink(missing_ok=True)
            config.write_bytes(saved)
        print("Five orderly SIGTERM exits drained the desktop owner, preserved intent and accepted a racing Stop.")

    def check_crash_limit():
        # Leave an enabled, clean journal. Kill only the relocated synthetic
        # owner, before it can return the first sample or run any effects.
        for command in ("start", "foreground"):
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            installer.coordinate("prepare-update")
            state = json.loads(journal.read_text())
            saved = config.read_bytes()
            gate, sampling = directory / "block-sample", directory / "sampling"
            acquired = directory / "acquired"
            acquired.unlink()
            config.write_text('{"forever":true,"launch_at_login":true}')
            gate.touch()
            attempts = []
            try:
                for _ in range(4):
                    sampling.unlink(missing_ok=True)
                    with subprocess.Popen([cli.with_name("NightrApp"), "--controller-only"]) as owner:
                        try:
                            deadline = time.monotonic() + 5
                            while not sampling.is_file():
                                if owner.poll() is not None or time.monotonic() >= deadline:
                                    raise RuntimeError("Synthetic owner did not reach startup sampling")
                                time.sleep(0.01)
                            attempts.append(json.loads(journal.read_text())["crashRestarts"])
                        finally:
                            owner.kill()
                if attempts != [0, 1, 2, 3] or acquired.exists():
                    raise RuntimeError(f"Interrupted startups did not spend their restart budget: {attempts}")
            finally:
                gate.unlink(missing_ok=True)
                config.write_bytes(saved)
            # The request captures intent before the fifth owner records
            # exhaustion. It must not authorize a restart it never observed.
            argv = [cli, "start"] if command == "start" else [cli]
            pending = subprocess.run(argv, timeout=10, capture_output=True, text=True)
            if pending.returncode != 1 or "restart limit" not in pending.stderr:
                raise RuntimeError(f"{command} acknowledged an unobserved crash limit: {pending}")
            if command == "start":
                installer.coordinate("prepare-update")
            exhausted = json.loads(journal.read_text())
            if (acquired.exists() or exhausted.get("pause") != "crashLimit" or
                    exhausted["crashRestarts"] != 4 or exhausted.get("lastCrashLimit") == state.get("lastCrashLimit")):
                raise RuntimeError("The interrupted run lost its crash recovery requirement")
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            installer.run([cli, "stop"], timeout=5)
            installer.coordinate("prepare-update")
            print(f"Cold CLI {command} refused a new crash limit; fresh Start after replacement succeeded.")
        print("Interrupted first samples consumed all three automatic restarts.")

    def check_acquire_timeout():
        # An attached menu can only send Stop. Exercise that same socket
        # operation against both kinds of owner, with a healthy setup sample.
        timeout = directory / "acquire-timeout"
        acquired = directory / "acquired"
        queried = directory / "queried-helper"
        endpoint = directory / "controller.sock"
        for foreground in (False, True):
            acquired.unlink(missing_ok=True)
            queried.unlink(missing_ok=True)
            timeout.touch()
            argv = [cli] if foreground else [cli.with_name("NightrApp"), "--controller-only"]
            with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as owner:
                try:
                    deadline = time.monotonic() + 8
                    started = foreground
                    while True:
                        if owner.poll() is not None or time.monotonic() >= deadline:
                            raise RuntimeError(f"Owner never reported an acquisition timeout: {argv}")
                        observed = json.loads(installer.run([cli, "status", "--json"], timeout=4, stdout_only=True))
                        status = observed.get("status")
                        if status and not started:
                            installer.run([cli, "start"], timeout=5)
                            started = True
                        if status and status.get("controllerRestartRequired"):
                            break
                        time.sleep(0.03)
                    if status["holding"] or "Stop and Quit" not in status["message"] or not status["sample"]["setupReady"]:
                        raise RuntimeError(f"Missing restart guidance after unconfirmed acquire: {status}")
                    for args in (("start",), ("mcp",)):
                        expect_start_rejection(cli, env, args, message="nightr stop", mcp_code="controller_restart_required")
                    stopped = installer.run([cli, "stop"], timeout=5)
                    if "Power restoration is unconfirmed" not in stopped:
                        raise RuntimeError(f"Stop concealed outstanding restoration: {stopped}")
                    deadline = time.monotonic() + 5
                    while endpoint.exists():
                        if time.monotonic() >= deadline:
                            raise TimeoutError("Timed-out controller did not retire after external Stop")
                        time.sleep(0.01)
                    if not foreground and owner.wait(timeout=5) != 0:
                        raise RuntimeError("Headless owner failed while retiring")
                    state = json.loads(journal.read_text())
                    if (state["desiredEnabled"] or not state["powerRestorationPending"] or acquired.exists()
                            or not (directory / "power.pending").is_file() or queried.exists()):
                        raise RuntimeError(f"Old owner cleared its unresolved acquire: {state}")
                    expect_rejection("check-update-recovery")
                    timeout.unlink()
                    installer.run([cli, "start"], timeout=10)
                    expect_protection(True)
                    if not queried.exists() or not acquired.exists():
                        raise RuntimeError("Replacement failed to check prior restoration and acquire")
                    if foreground:
                        # A foreground client keeps observing across owner changes.
                        owner.send_signal(signal.SIGINT)
                        if owner.wait(timeout=6) != 0:
                            raise RuntimeError(f"Foreground cleanup failed: {owner.stderr.read()!r}")
                    else:
                        installer.run([cli, "stop"], timeout=5)
                    expect_protection(False)
                    installer.coordinate("prepare-update")
                    installer.coordinate("check-update-recovery")
                finally:
                    timeout.unlink(missing_ok=True)
                    if owner.poll() is None:
                        owner.kill()
        print("Unconfirmed acquisition: external Stop retired headless and foreground owners before verified recovery.")

    def check_display_recovery():
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        original = {"displayID": "B0143556-CA3C-4CBA-8919-F4DD446B1079", "brightness": 0.625}
        display = directory / "display.json"
        display.write_text(json.dumps(original))
        display.chmod(0o600)
        # A successful helper release alone cannot authorize a clean shutdown.
        expect_rejection("prepare-update")
        installer.run([cli, "stop"], timeout=5)
        expect_rejection("finish-update")
        acquired = directory / "acquired"
        acquired.unlink()
        installer.run([cli, "start"], timeout=10)
        expect_rejection("prepare-update")
        if acquired.exists() or json.loads(display.read_text()) != original:
            raise RuntimeError("Replacement rearmed or lost the original brightness before recovery")
        (directory / "restore-display").touch()
        installer.run([cli, "start"], timeout=10)
        expect_protection(True)
        if display.exists() or json.loads((directory / "restored-display").read_text()) != original:
            raise RuntimeError("Replacement did not restore the recorded display")
        installer.run([cli, "stop"], timeout=5)
        installer.coordinate("prepare-update")
        installer.coordinate("check-update-recovery")
        print("Display recovery across processes passed with an inactive helper and synthetic brightness.")

    with patch.dict(os.environ, env, clear=True), patch.object(installer, "APP", cli.parents[2]):
        try:
            # A never-started controller can be updated, but cannot provide
            # evidence that a previous owner finished restoring power.
            installer.coordinate("prepare-update")
            installer.run([cli, "stop"], timeout=5)
            expect_rejection("check-update-recovery")
            if journal.exists():
                raise RuntimeError("Offline preparation or Stop manufactured a journal")
            for command in ("start", "foreground"):
                supersede_cold_start(command)
                check_start_cutoff(command)
            check_start_cutoff("resume")
            check_racing_login()
            check_racing_login(delayed_approval=True)
            supersede_cold_start("start", reset="A082F446-F79F-4FF8-A2E0-F12474B60701")
            supersede_cold_start("foreground", reset="7154790E-9639-409B-B9BE-060530952542")
            for number in (signal.SIGINT, signal.SIGTERM):
                interrupt_cold_foreground(number)
            check_foreground_sleep()
            check_configuration_source()
            check_next_run_cutoff()
            check_owner_updates(base, cli, expect_protection)
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            check_nonreusable_approval()
            disconnect_before_reply("status")
            expect_protection(True)
            for stop in (False, True):
                installer.coordinate("prepare-update")
                if json.loads(journal.read_text())["uncleanShutdown"] or (directory / "controller.sock").exists():
                    raise RuntimeError("Shutdown replied before clean handoff")
                if stop:
                    installer.run([cli, "stop"], timeout=5)
                installer.coordinate("check-update-recovery")
                if stop:
                    installer.coordinate("finish-update")
                else:
                    check([str(cli), "update"], dict(env, SMOKE_CLI=str(cli)), "update", "handoff", 0)
                expect_protection(not stop)
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            installer.coordinate("prepare-update")
            close_during_stop()
            installer.coordinate("finish-update")
            expect_protection(False)
            installer.run([cli, "start"], timeout=10)
            expect_protection(True)
            gate = directory / "block-release"
            gate.touch()
            try:
                disconnect_before_reply("prepareUpdate")
                installer.run([cli, "stop"], timeout=5)
                if not json.loads(journal.read_text())["uncleanShutdown"]:
                    raise RuntimeError("Stop certified a release still in progress")
            finally:
                gate.unlink()
            installer.coordinate("check-update-recovery")
            if json.loads(journal.read_text())["desiredEnabled"]:
                raise RuntimeError("Stop during the lost prepare reply was not preserved")
            check_legacy_shutdown()
            check_published_settings_update()
            check_orderly_exit()
            check_crash_limit()
            check_acquire_timeout()
            for replace in (False, True):
                legacy_stop_during_handoff(replace)
            check_display_recovery()
            dirty = dict(json.loads(journal.read_text()), desiredEnabled=True, uncleanShutdown=True)
            dirty.pop("pause", None)
            journal.write_text(json.dumps(dirty))
            expect_rejection("prepare-update")
            expect_rejection("finish-update")
            installer.run([cli, "stop"], timeout=5)
            expect_rejection("check-update-recovery")
            journal.write_text("{")
            expect_rejection("prepare-update")
            journal.unlink()
            os.mkfifo(journal, 0o600)
            for action in ("prepare-update", "check-update-recovery"):
                expect_rejection(action)
        finally:
            if (directory / "controller.sock").exists():
                installer.coordinate("prepare-update")
    print("Native update handoff, clean recovery, login opt-out, offline Stop and unsafe journals passed.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    args = parser.parse_args()
    # Leave room for the Unix socket name in Darwin's 104-byte sun_path.
    with tempfile.TemporaryDirectory(prefix="nightr-foreground-", dir="/tmp" if sys.platform == "darwin" else None) as directory:
        base = Path(directory).resolve()
        contents = base / "Nightr.app/Contents"
        cli = contents / "MacOS/nightr-native"
        runtime = contents / "Resources/runtime/bin/python3"
        scripts = contents / "Resources/libexec"
        for path in (cli.parent, runtime.parent, scripts):
            path.mkdir(parents=True)
        shutil.copy2(args.binary, cli)
        runtime.symlink_to(sys.executable)
        (scripts / "nosleep_config.py").write_text(FIXTURE)
        # Keep the production interpreter's signal handling. Substitute only
        # the entry point, so no installation code can run in the PTY.
        source = (ROOT / "scripts/nightr_install.py").read_text()
        before, entry = source.split("def main(argv=None):")
        _, tail = entry.split("def interrupt_once(number, frame):")
        (scripts / "nightr_install.py").write_text(
            before + "def main():\n" + textwrap.indent(FIXTURE, "    ") + "\ndef interrupt_once(number, frame):" + tail)
        env = {key: value for key, value in os.environ.items() if not key.startswith("COV_CORE_")}
        env.update(HOME=str(base), XDG_CONFIG_HOME=str(base / "config"),
                   XDG_CACHE_HOME=str(base / "cache"), XDG_STATE_HOME=str(base / "state"))
        for outcome, expected in [("0", 0), ("7", 7), ("signal", 128 + signal.SIGTERM),
                                  ("interrupt", 130), ("interrupt-pid", 130), ("double-interrupt", 130)]:
            check([str(cli), "update"], env, "update", outcome, expected)
        check([str(cli), "config", "--edit"], env, "config --edit", "0", 0)
        if sys.platform == "darwin":
            command = desktop_command(base, cli, env)
            check_worker_path(base, cli, env)
            # Both exits precede the real app relaunch and leave the system alone.
            check(command, env, "desktop-update", "7", 7)
            check(command, env, "desktop-update", "interrupt", 130)
            check(command, env, "desktop-update", "interrupt-pid", 130)
            check(command, env, "desktop-update", "suspend", 130)
            print("Suspended installer prompt cancelled and returned the foreground terminal.")
            check(command, env, "desktop-update", "stalled", 130)
            check(command, env, "desktop-update", "watchdog", 1)
            for operation in ("reinstall", "uninstall"):
                check([str(cli), operation], env, operation, "7", 7)
                check([str(cli), operation], env, operation, "interrupt", 130)
                rejected = subprocess.run([cli, operation, "--force"], stdin=subprocess.DEVNULL,
                                          capture_output=True, text=True, env=env, timeout=5)
                if rejected.returncode != 1 or f"usage: nightr {operation}" not in rejected.stderr:
                    raise RuntimeError(f"Unexpected {operation} option accepted")
            print("Reinstall and uninstall isolated terminal handoffs, cancellation and option rejection passed.")
            check_controller_handoff(base, cli, env)
    print("Foreground prompts, terminal input, exit status, Ctrl-C and PID cancellation passed.")


if __name__ == "__main__":
    main()
