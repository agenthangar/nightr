#!/usr/bin/env python3
"""Nightr's stdlib package owner/verified-release installer. No source builds.

Acquisition authority is the repository's HTTPS GitHub
release API. The artifact additionally needs Apple Developer ID/notary approval.
Updates and repairs preserve enabled intent. Confirmed removal requires Stop.
"""
from __future__ import annotations
import argparse
import contextlib
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError, URLError
import urllib.request
import uuid

REPOSITORY = "agenthangar/nightr"
API = f"https://api.github.com/repos/{REPOSITORY}/releases/latest"
APP = Path("/Applications/Nightr.app")
BUNDLE_ID = "ai.nightr.app"
MAX_ARTIFACT = 2 * 1024**3
GLOBAL_LOCK = Path("/Library/Application Support/Nightr/update.lock")
CONTROLLER_LOCK = GLOBAL_LOCK.parent / "controller.lock"
ROOT_MARKER = GLOBAL_LOCK.parent / "install-transaction.json"
INSTALL_GUARD = Path("/Library/PrivilegedHelperTools/ai.nightr.installguard")
UNREGISTER_SERVICES_GUIDANCE = "Review System Settings → General → Login Items, then retry."
UNINSTALL_SERVICE_RETRY = (
    "Nightr is still installed and protection is Off. If Nightr appears in System Settings → General → Login Items, "
    "review its entries before retrying nightr uninstall. If macOS still cannot confirm removal, report the error."
)
UNREGISTER_SERVICES_ERROR_PATTERN = re.compile(
    r"nightr: Could not (disable|verify removal of) "
    r"(Nightr menu bar app|Nightr background controller|Power helper)\. "
    r"[^\x00-\x1f\x7f-\x9f\u2028\u2029]{1,512} " + re.escape(UNREGISTER_SERVICES_GUIDANCE) + r"\n"
)

class InstallError(RuntimeError):
    pass

class CommandInterrupted(InstallError):
    """The client stopped without proving its transaction is complete."""

class NoPublicRelease(InstallError):
    pass

class HTTPSOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not newurl.startswith("https://"):
            raise InstallError("Release download redirected away from HTTPS")
        return super().redirect_request(req, fp, code, msg, headers, newurl)

def download(url, target, maximum):
    if not url.startswith("https://"):
        raise InstallError("Release downloads require HTTPS")
    request = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json", "User-Agent": "Nightr/1"})
    deadline = time.monotonic() + 900
    with urllib.request.build_opener(HTTPSOnly).open(request, timeout=30) as response, target.open("wb") as output:
        count = 0
        while True:
            if time.monotonic() >= deadline: raise InstallError("Release download timed out")
            block = response.read1(1024 * 1024)
            if not block:
                break
            count += len(block)
            if count > maximum:
                raise InstallError("Release download exceeds its size limit")
            output.write(block)
    return count

def phase(message):
    print(message, file=sys.stderr, flush=True)

def run(arguments, *, timeout=30, env_updates=None, stdout_only=False):
    try:
        result = subprocess.run([str(x) for x in arguments], check=True, capture_output=True, text=True,
                                timeout=timeout, env={**os.environ, "LC_ALL": "C", **(env_updates or {})})
    except (subprocess.SubprocessError, OSError) as error:
        raise InstallError(f"Command failed: {arguments[0]}: {error}") from error
    return result.stdout if stdout_only else result.stdout + result.stderr

def run_passthrough(arguments, *, timeout, env_updates=None):
    try:
        subprocess.run([str(value) for value in arguments], check=True, timeout=timeout,
                       stdout=sys.stderr, stderr=sys.stderr,
                       env={**os.environ, "LC_ALL": "C", **(env_updates or {})})
    except (subprocess.SubprocessError, OSError) as error:
        if (isinstance(error, subprocess.TimeoutExpired) or
                isinstance(error, subprocess.CalledProcessError) and (error.returncode < 0 or error.returncode >= 128)):
            raise CommandInterrupted(f"Command failed: {arguments[0]}: {error}") from error
        raise InstallError(f"Command failed: {arguments[0]}: {error}") from error


def state_directory():
    return Path.home() / "Library/Application Support/Nightr"

def read_record():
    path = state_directory() / "installation.json"
    if not path.exists():
        return None
    if path.is_symlink() or not path.is_file() or path.stat().st_uid != os.getuid():
        raise InstallError("Unsafe Nightr installation record")
    data = json.loads(path.read_text())
    if not isinstance(data, dict): raise InstallError("Invalid Nightr installation record")
    if data.get("schemaVersion") != 1 or data.get("owner") not in ("direct", "homebrew") or data.get("appPath") != str(APP):
        raise InstallError("Unrecognized Nightr installation owner; repair setup first")
    version_key(data.get("version"))
    if not re.fullmatch(r"[A-Z0-9]{10}", data.get("teamID", "")):
        raise InstallError("Invalid installation signing team")
    return data

def write_record(owner, version, team, artifact_sha256=None):
    directory = state_directory()
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_uid != os.getuid():
        raise InstallError("Unsafe installation state directory")
    record = {"schemaVersion": 1, "owner": owner, "appPath": str(APP), "version": version, "teamID": team}
    if artifact_sha256 is not None: record["artifactSHA256"] = artifact_sha256
    fd, name = tempfile.mkstemp(prefix=".installation-", dir=directory)
    try:
        with os.fdopen(fd, "w") as output:
            json.dump(record, output, sort_keys=True); output.write("\n"); output.flush(); os.fsync(output.fileno())
        os.replace(name, directory / "installation.json")
    finally:
        with contextlib.suppress(FileNotFoundError): os.unlink(name)
    return record

class PackageLockHandle:
    def __init__(self, fd, path, *, identify=False):
        self.fd = fd
        self.path = path
        self.held = False
        self.identified = identify or path == GLOBAL_LOCK

    def acquire(self):
        try:
            if self.identified: fcntl.lockf(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB, 0, 0, os.SEEK_SET)
            else: fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except (BlockingIOError, PermissionError) as error:
            if self.path == CONTROLLER_LOCK and self.identified:
                raise InstallError("Another Nightr controller is running. Stop it before removing Nightr.") from error
            raise InstallError("Another user's Nightr installation or update is running") from error
        self.held = True
    def release(self):
        if self.held:
            if self.identified: fcntl.lockf(self.fd, fcntl.LOCK_UN, 0, 0, os.SEEK_SET)
            else: fcntl.flock(self.fd, fcntl.LOCK_UN)
            self.held = False

@contextlib.contextmanager
def global_installation_lock(*, required=False, path=None, identify=False):
    path = GLOBAL_LOCK if path is None else path
    # On Darwin a POSIX write lock excludes a controller's shared flock and,
    # unlike an exclusive flock, identifies the coordinator to F_GETLK. Avoid
    # opening the inode again in this process until the claim is released.
    if not path.exists() and not path.is_symlink():
        if required: raise InstallError("The machine package lock is missing; repair the signed Nightr.pkg installation")
        yield False
        return
    current = path.parent
    while current != Path("/"):
        metadata = current.lstat()
        if metadata.st_uid != 0 or metadata.st_mode & 0o022 or stat.S_ISLNK(metadata.st_mode):
            raise InstallError("Unsafe machine package lock directory")
        current = current.parent
    fd = os.open(path, (os.O_RDWR if identify or path == GLOBAL_LOCK else os.O_RDONLY) | os.O_NOFOLLOW)
    try:
        metadata = os.fstat(fd)
        if metadata.st_uid != 0 or not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1 or stat.S_IMODE(metadata.st_mode) != 0o666:
            raise InstallError("Unsafe machine package lock")
        handle = PackageLockHandle(fd, path, identify=identify)
        handle.acquire()
        try: yield handle
        finally: handle.release()
    finally: os.close(fd)

@contextlib.contextmanager
def user_package_lock():
    directory = state_directory()
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_uid != os.getuid():
        raise InstallError("Unsafe installation state directory")
    fd = os.open(directory / "package.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if info.st_uid != os.getuid() or info.st_nlink != 1 or not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
            raise InstallError("Unsafe package lock")
        try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error: raise InstallError("Another Nightr installation or update is running") from error
        yield
    finally: os.close(fd)

@contextlib.contextmanager
def installation_lock():
    with user_package_lock(), global_installation_lock(required=APP.exists()) as global_locked:
        assert_no_marker()
        yield global_locked

def validate_manifest(data):
    if not isinstance(data, dict): raise InstallError("Release manifest must be an object")
    version = data.get("version", "")
    if not isinstance(version, str): raise InstallError("Invalid release version")
    if not re.fullmatch(r"0\.[0-9]+\.[0-9]+", version):
        raise InstallError("Invalid release version")
    name = f"Nightr-{version}-universal.dmg"
    asset = data.get("asset", {})
    url = f"https://github.com/{REPOSITORY}/releases/download/v{version}/{name}"
    if not isinstance(asset, dict): raise InstallError("Invalid release asset")
    if (data.get("schemaVersion") != 1 or data.get("bundleID") != BUNDLE_ID or
        data.get("controllerID") != "ai.nightr.controller" or data.get("helperID") != "ai.nightr.powerhelper" or
        data.get("protocolVersion") != 1 or data.get("platform") != "macos" or data.get("minVersion") != "13.0" or
        sorted(data.get("architectures", [])) != ["arm64", "x86_64"] or
        not re.fullmatch(r"[A-Z0-9]{10}", data.get("teamID", "")) or
        asset.get("name") != name or asset.get("url") != url or
        not re.fullmatch(r"[0-9a-f]{64}", asset.get("sha256", "")) or
        not isinstance(asset.get("size"), int) or not 0 < asset["size"] <= MAX_ARTIFACT):
        raise InstallError("Release manifest is incompatible or incomplete")
    return data

def latest_manifest(directory):
    release_file = directory / "release.json"
    try:
        download(API, release_file, 1024 * 1024)
    except HTTPError as error:
        if error.code != 404: raise
        raise NoPublicRelease("No public signed Nightr release is available yet") from error
    release = json.loads(release_file.read_text())
    asset = next((a for a in release.get("assets", []) if a.get("name") == "nightr-release.json"), None)
    if release.get("draft") or release.get("prerelease") or not asset:
        raise NoPublicRelease("No public signed Nightr release is available yet")
    expected = f"https://github.com/{REPOSITORY}/releases/download/{release.get('tag_name')}/nightr-release.json"
    if asset.get("browser_download_url") != expected:
        raise InstallError("Unexpected release manifest URL")
    path = directory / "manifest.json"
    download(expected, path, 1024 * 1024)
    data = validate_manifest(json.loads(path.read_text()))
    if release.get("tag_name") != "v" + data["version"]:
        raise InstallError("Release tag and manifest version differ")
    return data

def verify_app(path, team, version=None):
    if path.is_symlink() or not path.is_dir():
        raise InstallError("Expected canonical Nightr application is missing")
    with (path / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    if info.get("CFBundleIdentifier") != BUNDLE_ID or info.get("NightrTeamID") != team or (version and info.get("CFBundleShortVersionString") != version):
        raise InstallError("Application identity or version differs from release")
    requirement = f'anchor apple generic and identifier "{BUNDLE_ID}" and certificate leaf[subject.OU] = "{team}"'
    run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", "-R=" + requirement, path])
    run(["/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=2", path])
    for binary, identifier in [("nightr-native", "ai.nightr.controller"), ("nightr-powerhelper", "ai.nightr.powerhelper"), ("NightrNetworkWorker", "ai.nightr.networkworker")]:
        requirement = f'anchor apple generic and identifier "{identifier}" and certificate leaf[subject.OU] = "{team}"'
        run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", "-R=" + requirement, path / "Contents/MacOS" / binary])
    return info["CFBundleShortVersionString"]

def verify_package(path, team):
    phase("Verifying Nightr package...")
    if path.is_symlink() or not path.is_file(): raise InstallError("Installer package must be a regular file on the verified read-only image")
    output = run(["/usr/sbin/pkgutil", "--check-signature", path])
    if not re.search(r"Developer ID Installer: [^\n]+ \(" + re.escape(team) + r"\)", output):
        raise InstallError("Installer signature does not match the release team")
    run(["/usr/sbin/spctl", "--assess", "--type", "install", "--verbose=2", path])

@contextlib.contextmanager
def mounted_dmg(path, directory):
    # A user-writable temporary parent would allow mountpoint path substitution
    # between signature verification and the privileged system installer.
    parent = Path("/Volumes")
    current = parent
    while current != Path("/"):
        metadata = current.lstat()
        if metadata.st_uid != 0 or metadata.st_mode & 0o022 or stat.S_ISLNK(metadata.st_mode):
            raise InstallError("A protected system mount directory is required")
        current = current.parent
    mount = parent / ("Nightr-" + uuid.uuid4().hex)
    run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, path], timeout=60)
    try:
        if not os.path.ismount(mount) or not (os.statvfs(mount).f_flag & getattr(os, "ST_RDONLY", 1)):
            raise InstallError("Release image is not mounted read-only")
        yield mount
    finally: run(["/usr/bin/hdiutil", "detach", mount], timeout=60)

def verify_installed_root():
    current = APP / "Contents/MacOS/nightr-powerhelper"
    # /Applications itself is normally root:admin 0775. Apple ServiceManagement
    # validates the signed embedded daemon at this shared namespace boundary.
    # No executable in that namespace is ever invoked through sudo.
    while current != APP.parent:
        metadata = current.lstat()
        if metadata.st_uid != 0 or metadata.st_mode & 0o022 or stat.S_ISLNK(metadata.st_mode):
            raise InstallError("The canonical app and embedded helper must be root-owned and not writable by other users; reinstall the signed Nightr.pkg")
        current = current.parent
    current = INSTALL_GUARD
    while current != Path("/"):
        info = current.lstat()
        if info.st_uid != 0 or info.st_mode & 0o022 or stat.S_ISLNK(info.st_mode): raise InstallError("Unsafe canonical installer guard")
        current = current.parent

def download_verified_package(manifest, directory):
    phase("Downloading Nightr...")
    asset = manifest["asset"]
    dmg = directory / asset["name"]
    size = download(asset["url"], dmg, asset["size"])
    if size != asset["size"] or _sha256(dmg) != asset["sha256"]:
        raise InstallError("Release checksum mismatch; nothing was installed")
    return dmg

def cache_artifact(source, version, *, expected_digest=None):
    cache = state_directory() / "packages"
    cache.mkdir(mode=0o700, exist_ok=True)
    if cache.is_symlink() or cache.stat().st_uid != os.getuid(): raise InstallError("Unsafe package cache")
    cached = cache / ("Nightr-" + version + "-universal.dmg")
    if cached.is_symlink(): raise InstallError("Unsafe cached package")
    fd, temporary = tempfile.mkstemp(prefix=".package-", dir=cache)
    try:
        with source.open("rb") as input_file, os.fdopen(fd, "wb") as output:
            shutil.copyfileobj(input_file, output); output.flush(); os.fsync(output.fileno())
        if expected_digest is not None and _sha256(Path(temporary)) != expected_digest:
            raise InstallError("The signed repair image changed before the package could be cached.")
        os.replace(temporary, cached)
    finally:
        with contextlib.suppress(FileNotFoundError): os.unlink(temporary)
    return cached

def adopt_direct(manifest, directory, *, explicit_claim=False):
    existing = read_record()
    if existing and existing["owner"] == "homebrew": raise InstallError("Homebrew installation ownership was preserved")
    if homebrew_receipt(known_direct=bool(explicit_claim or (existing and existing["owner"] == "direct"))):
        raise InstallError("This app belongs to Homebrew; use adopt-homebrew without transferring ownership")
    verify_installed_root()
    receipt = plistlib.loads(run(["/usr/sbin/pkgutil", "--pkg-info-plist", "ai.nightr.package"]).encode())
    with (APP / "Contents/Info.plist").open("rb") as source: info = plistlib.load(source)
    version = info.get("CFBundleShortVersionString")
    if receipt.get("pkg-version") != version or not re.fullmatch(r"0\.[0-9]+\.[0-9]+", version or ""):
        raise InstallError("The installed app has no matching Nightr package receipt")
    if manifest["version"] != version:
        path = directory / "previous-manifest.json"
        download(f"https://github.com/{REPOSITORY}/releases/download/v{version}/nightr-release.json", path, 1024 * 1024)
        manifest = validate_manifest(json.loads(path.read_text()))
        if manifest["version"] != version: raise InstallError("Installed release manifest version differs")
    verify_app(APP, manifest["teamID"], version)
    dmg = download_verified_package(manifest, directory)
    with mounted_dmg(dmg, directory) as mount:
        verify_app(mount / "Nightr.app", manifest["teamID"], version)
        package = mount / "Nightr.pkg"; verify_package(package, manifest["teamID"])
        cached = cache_artifact(dmg, version)
    return write_record("direct", version, manifest["teamID"], _sha256(cached))

def check_owned_link():
    link = Path("/usr/local/bin/nightr")
    if (link.exists() or link.is_symlink()) and (not link.is_symlink() or os.readlink(link) != "/Applications/Nightr.app/Contents/MacOS/nightr"):
        raise InstallError("/usr/local/bin/nightr belongs to another installation; it was preserved")

def install_pkg(path, *, preauthorized=False):
    phase("Installing Nightr...")
    arguments = ["/usr/sbin/installer", "-pkg", str(path), "-target", "/"]
    if os.geteuid() != 0:
        if not sys.stdin.isatty():
            raise InstallError("Administrator authorization is required; run the downloaded signed Nightr.pkg interactively, then nightr setup")
        arguments = ["/usr/bin/sudo", *(["-n"] if preauthorized else []), "--", *arguments]
    try: run_passthrough(arguments, timeout=180)
    except CommandInterrupted: raise
    except InstallError as error: raise InstallError("The signed package installation failed") from error

def coordinate(action):
    # Budget for the maintenance child (28s), the initial and final managed
    # status replies (11s each), 15s of bootstrap and visible app recovery.
    command = [APP / "Contents/MacOS/nightr-native", "package", action]
    if action != "finish-update":
        run(command, timeout=30)
        return
    # The replacement CLI can also be invoked by a running 0.1.5 installer,
    # whose fixed 30-second deadline requires a shorter maintenance attempt.
    output = run(command, timeout=90, env_updates={"NIGHTR_FINISH_UPDATE_SECONDS": "90"})
    if output and output.strip():
        phase(output.strip())


def coordinate_unregister_services():
    try:
        coordinate("unregister-services")
    except InstallError as error:
        cause = error.__cause__
        if not isinstance(cause, subprocess.CalledProcessError) or cause.returncode != 1:
            raise
        detail = cause.stderr
        # Match the fixed native shape, but never forward its localized NSError
        # reason: it can contain private paths or other sensitive detail.
        match = UNREGISTER_SERVICES_ERROR_PATTERN.fullmatch(detail) if isinstance(detail, str) else None
        if match is None:
            raise
        operation, service = match.groups()
        raise InstallError(f"Could not {operation} {service}. {UNINSTALL_SERVICE_RETRY}") from error


def authorize_package(*, require_reuse=False):
    if not sys.stdin.isatty():
        raise InstallError("Administrator authorization is required; run this command in an interactive terminal")
    phase("Administrator approval required. Terminal hides what you type.")
    try:
        run_passthrough(["/usr/bin/sudo", "-v"], timeout=180)
    except KeyboardInterrupt as error:
        raise InstallError("Administrator authorization was cancelled") from error
    except InstallError as error:
        raise InstallError("Administrator approval failed. Nothing changed.") from error
    if require_reuse:
        # Repair and removal use only noninteractive privileged steps after
        # shutdown. A successful interactive validation can expire immediately.
        try:
            run(["/usr/bin/sudo", "-n", "-v"], timeout=15)
        except InstallError as error:
            raise InstallError("Nightr could not reuse administrator approval. Protection has not been stopped. "
                               "Ask your administrator whether sudo permits repeated commands in this Terminal "
                               "session before retrying.") from error

@contextlib.contextmanager
def prepare_update(post, record, *, brew=None, repair=None):
    # CLI, Settings and Homebrew must all reach the same authorization gate
    # before telling the live controller to release protection.
    if repair:
        repair.revalidate()
    elif os.geteuid() != 0:
        authorize_package()
    prepared = False
    try:
        coordinate("prepare-update")
        prepared = True
        yield  # Acquire controller exclusion and stage a request, never start an installer here.
    except (Exception, KeyboardInterrupt) as original:
        # No package mutation has started. The machine update lock still bars
        # new owners. Never infer a safe restart from a lost reply or user record.
        try:
            assert_no_marker()
            actual = verify_installed_receipt(record["teamID"])
            if actual != record["version"]:
                raise InstallError("The installed version changed during preparation")
            if repair:
                repair.check_owner()
            elif brew:
                verify_homebrew_receipt(brew, actual)
            elif homebrew_receipt(known_direct=True):
                raise InstallError("The installation now belongs to Homebrew")
            if not prepared:
                coordinate("check-update-recovery")
        except Exception as recovery:
            raise InstallError(f"Update preparation failed; could not confirm a safe restart. Check Nightr status. {recovery}") from original
        post.append("finish-update")
        raise

# Becomes true only after the reviewed PKG-only template is accepted.
HOMEBREW_CONTRACT_VERIFIED = True
HOMEBREW_TAP = "agenthangar/tap"
HOMEBREW_CASK = f"{HOMEBREW_TAP}/nightr"
STANDARD_CASKS = (Path("/opt/homebrew/Caskroom/nightr"), Path("/usr/local/Caskroom/nightr"))
HOMEBREW_POLICY = {"HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_INSTALL_FROM_API": "1"}
AUDITED_CASK_TEMPLATE = 'cask "nightr" do\n  version "{{VERSION}}"\n  sha256 "{{SHA256}}"\n\n  url "https://github.com/agenthangar/nightr/releases/download/v#{version}/Nightr-#{version}-universal.dmg"\n  name "Nightr"\n  desc "Keep a Mac awake for coding-agent work"\n  homepage "https://nightr.ai"\n  depends_on macos: ">= :ventura"\n\n  pkg "Nightr.pkg"\nend\n'

def homebrew_cask_directory(brew):
    lines = run([brew, "--caskroom"], env_updates=HOMEBREW_POLICY, stdout_only=True).splitlines()
    if len(lines) != 1 or not Path(lines[0]).is_absolute():
        raise InstallError("Homebrew returned an invalid Caskroom path")
    return Path(lines[0]) / "nightr"


def existing_cask_entries(paths):
    # lstat counts dangling links and incomplete cask entries too. Check every
    # distinct prefix before deciding whether ownership is safe to infer.
    found = []
    for path in dict.fromkeys(paths):
        try: path.lstat()
        except FileNotFoundError: continue
        except OSError as error:
            raise InstallError("Homebrew receipt locations could not be checked; installation ownership remains unknown") from error
        found.append(path)
    return found


def selected_cask_present(directory):
    # Use the same paths for initial ownership, receipt verification after a
    # handoff, and revalidation while brew may no longer be queried.
    paths = (directory, *STANDARD_CASKS) if directory is not None else STANDARD_CASKS
    found = existing_cask_entries(paths)
    if len(found) > 1:
        raise InstallError("Homebrew ownership is ambiguous across multiple Caskroom prefixes; installation ownership is unresolved")
    if found and found[0] != directory:
        raise InstallError("Homebrew ownership is unresolved. Check the installed cask and brew on PATH.")
    return bool(found)


def homebrew_receipt(brew=None, *, known_direct=False):
    brew = brew or shutil.which("brew")
    if not brew:
        if not known_direct:
            raise InstallError("Homebrew ownership is unknown because its receipt query is unavailable. If this app was installed directly and no custom-prefix Homebrew owns it, use nightr setup --direct-updates")
        # Without brew any receipt prevents a direct ownership claim.
        return bool(existing_cask_entries(STANDARD_CASKS))
    try:
        directory = homebrew_cask_directory(brew)
    except (InstallError, OSError) as error:
        raise InstallError("Homebrew ownership could not be checked; repair Homebrew before adopting or replacing the installed app") from error
    return selected_cask_present(directory)


def audit_cask(source):
    version = re.search(r'^  version "(0\.[0-9]+\.[0-9]+)"$', source, re.MULTILINE)
    digest = re.search(r'^  sha256 "([0-9a-f]{64})"$', source, re.MULTILINE)
    if not version or not digest:
        raise InstallError("Homebrew cask version or checksum differs from the verified release")
    expected = AUDITED_CASK_TEMPLATE.replace("{{VERSION}}", version[1]).replace("{{SHA256}}", digest[1])
    if source.rstrip() != expected.rstrip():
        raise InstallError("Homebrew cask contains unreviewed actions; package ownership was preserved")
    return version[1], digest[1]


def audited_tap_cask(brew):
    # Read without evaluating Ruby. Keep developer mode local to this subprocess.
    policy = {**HOMEBREW_POLICY, "HOMEBREW_BAT": "0", "HOMEBREW_DEVELOPER": "1"}
    return audit_cask(run([brew, "cat", "--cask", HOMEBREW_CASK], env_updates=policy, stdout_only=True))


def verified_homebrew_contract(manifest, *, required=True, allow_tap=False):
    brew = shutil.which("brew")
    if brew: brew = str(Path(brew).resolve())
    if not HOMEBREW_CONTRACT_VERIFIED or not brew:
        if allow_tap and not brew: raise InstallError("Homebrew is unavailable; install Homebrew first or choose the signed Nightr package")
        if required: raise InstallError("This release has no approved Homebrew upgrade contract; use or repair the signed direct package")
        return None
    try:
        if allow_tap and homebrew_receipt(brew):
            raise InstallError("A Nightr cask receipt already exists; repair the existing installation in Homebrew")
        taps = run([brew, "tap"], env_updates=HOMEBREW_POLICY, stdout_only=True).splitlines()
        if HOMEBREW_TAP not in taps:
            if not allow_tap: raise InstallError("The reviewed Nightr tap is not installed; use the verified direct package")
            phase("Adding the AgentHangar Homebrew tap...")
            run_passthrough([brew, "tap", HOMEBREW_TAP], timeout=180, env_updates=HOMEBREW_POLICY)
        if audited_tap_cask(brew) != (manifest["version"], manifest["asset"]["sha256"]):
            raise InstallError("Homebrew cask version or checksum differs from the verified release")
        return brew
    except InstallError:
        if required or allow_tap: raise
        return None


def read_cask_metadata(path):
    maximum = 1024 * 1024
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as receipt:
        info = os.fstat(receipt.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > maximum:
            raise InstallError("Unsafe Homebrew cask receipt")
        data = receipt.read(maximum + 1)
    if len(data) > maximum:
        raise InstallError("Homebrew cask receipt exceeds its size limit")
    return data.decode("utf-8")


def verify_homebrew_receipt(brew, version):
    directory = homebrew_cask_directory(brew)
    if not selected_cask_present(directory):
        raise InstallError("The Nightr cask receipt is missing; repair ownership in Homebrew.")
    return read_installed_cask(directory, version)[0]


def read_installed_cask(directory, version):
    metadata = directory / ".metadata"
    # Use Homebrew's recorded source rather than current cask resolution,
    # which can infer a tap when the installed receipt is missing one.
    try:
        if any(not stat.S_ISDIR(path.lstat().st_mode) for path in (directory, metadata)):
            raise InstallError("Unsafe Homebrew cask metadata")
        raw = read_cask_metadata(metadata / "INSTALL_RECEIPT.json")
        receipt = json.loads(raw)
        source = receipt["source"]
        if not isinstance(source, dict) or source.get("tap") != HOMEBREW_TAP:
            raise InstallError("The Nightr cask receipt does not identify the AgentHangar tap")
    except (InstallError, OSError, ValueError, TypeError, KeyError) as error:
        raise InstallError(f"The AgentHangar Nightr cask receipt could not be verified; repair ownership in Homebrew. {error}") from error
    if source.get("version") != version:
        raise InstallError("The Homebrew cask receipt version differs from the signed Nightr package")
    return receipt, raw


def removal_receipts(directory, version):
    """Pin the installed recipe and tab. Audit the current tap separately,
    before sudo, since Homebrew itself can invalidate cached authorization.
    """
    if not HOMEBREW_CONTRACT_VERIFIED:
        raise InstallError("No approved Homebrew removal contract")
    receipt, raw = read_installed_cask(directory, version)
    if receipt.get("uninstall_artifacts") not in (None, []) or receipt.get("uninstall_flight_blocks", False) is not False:
        raise InstallError("Homebrew recorded unexpected removal actions")
    metadata = directory / ".metadata"
    # Reject ambiguous histories rather than guessing which version a given
    # Homebrew release will prefer. Never evaluate an installed Ruby recipe.
    versions = [p for p in metadata.iterdir() if p.is_symlink() or p.is_dir()]
    if versions != [metadata / version] or versions[0].is_symlink():
        raise InstallError("Ambiguous Homebrew installed cask versions")
    stamps = list(versions[0].iterdir())
    if len(stamps) != 1 or not stat.S_ISDIR(stamps[0].lstat().st_mode):
        raise InstallError("Ambiguous Homebrew installed cask history")
    recipes = stamps[0] / "Casks"
    if not stat.S_ISDIR(recipes.lstat().st_mode):
        raise InstallError("Unsafe Homebrew installed recipe directory")
    paths = list(recipes.iterdir())
    if len(paths) != 1 or paths[0].name not in ("nightr.json", "nightr.internal.json", "nightr.rb"):
        raise InstallError("Unrecognized Homebrew installed recipe")
    source = read_cask_metadata(paths[0])
    if paths[0].suffix == ".rb":
        if audit_cask(source)[0] != version:
            raise InstallError("Installed Homebrew recipe version differs from the package")
    else:
        # Current Homebrew records only the uninstall artifacts for this cask.
        recorded = json.loads(source)
        if (not isinstance(recorded, dict) or set(recorded) - {"version", "artifacts", "url_specs"}
                or recorded.get("version", version) != version or recorded.get("artifacts") != []
                or recorded.get("url_specs", {}) not in ({}, {"only_path": "Nightr.pkg"})):
            raise InstallError("Unreviewed Homebrew installed removal actions")
    return raw, paths[0], source


def verify_installed_receipt(team):
    actual = verify_app(APP, team); verify_installed_root()
    version_key(actual)
    requirement = f'anchor apple generic and identifier "ai.nightr.installguard" and certificate leaf[subject.OU] = "{team}"'
    run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", "-R=" + requirement, INSTALL_GUARD])
    receipt = plistlib.loads(run(["/usr/sbin/pkgutil", "--pkg-info-plist", "ai.nightr.package"]).encode())
    if receipt.get("pkg-version") != actual: raise InstallError("Installed package receipt differs from the signed app")
    return actual

def adopt_homebrew(manifest, existing, brew):
    if existing and existing["owner"] != "homebrew":
        raise InstallError("Direct installation ownership was preserved")
    if existing and existing["teamID"] != manifest["teamID"]:
        raise InstallError("Release signing team changed; installation was preserved")
    version = verify_installed_receipt(manifest["teamID"])
    verify_homebrew_receipt(brew, version)
    if existing and existing["version"] == version: return existing
    return write_record("homebrew", version, manifest["teamID"])


def brew_transaction(mode, manifest, global_handle, post, existing, *, brew=None):
    brew = brew or verified_homebrew_contract(manifest)
    if global_handle and not isinstance(global_handle, PackageLockHandle):
        raise InstallError("Homebrew updates require the machine transaction coordinator")
    if existing:
        with prepare_update(post, existing, brew=brew):
            with global_installation_lock(required=True, path=CONTROLLER_LOCK): pass
    if global_handle: global_handle.release()
    failure = None
    try:
        phase("Installing Nightr with Homebrew...")
        install_policy = {**HOMEBREW_POLICY, "HOMEBREW_NO_INSTALL_CLEANUP": "1", "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1"}
        action = "upgrade" if existing else "install"
        run_passthrough([brew, action, "--cask", HOMEBREW_CASK], timeout=600, env_updates=install_policy)
    except BaseException as error: failure = error
    # The audited cask mutates payload only through its guarded PKG. Every exit
    # reacquires the machine gate; no Python rollback or foreign marker clearing.
    reacquire = contextlib.nullcontext(global_handle) if global_handle else global_installation_lock(required=True)
    if global_handle: global_handle.acquire()
    with reacquire:
        assert_no_marker()
        actual = verify_installed_receipt(manifest["teamID"])
        verify_homebrew_receipt(brew, actual)
        # A timeout or signal may leave an installer about to enter PackageKit.
        # An unchanged receipt at this instant cannot authorize a restart.
        if failure and (isinstance(failure, CommandInterrupted) or not isinstance(failure, Exception)):
            raise InstallError("Homebrew was interrupted; protection remains stopped. Check package and protection status before retrying.") from failure
        if actual != manifest["version"] and (not existing or actual != existing["version"]):
            raise InstallError("Homebrew installed an unexpected version; check package ownership and protection status before retrying.")
        result = write_record("homebrew", actual, manifest["teamID"])
    if existing: post.append("finish-update")
    if failure: raise failure
    if actual != manifest["version"]: raise InstallError("Homebrew kept a different verified version; check the tap before retrying")
    return result

def refreshed_record(record, manifest, directory):
    actual = verify_installed_receipt(record["teamID"])
    if actual == record["version"]: return record
    # Another user may have updated this machine. Never drive the new controller
    # or choose rollback from stale per-user metadata.
    if record["owner"] == "homebrew":
        if not homebrew_receipt(): raise InstallError("Homebrew receipt is missing; repair package ownership")
        return write_record("homebrew", actual, record["teamID"])
    prior_manifest = manifest
    if actual != manifest["version"]:
        path = directory / "installed-manifest.json"
        download(f"https://github.com/{REPOSITORY}/releases/download/v{actual}/nightr-release.json", path, 1024 * 1024)
        prior_manifest = validate_manifest(json.loads(path.read_text()))
    if prior_manifest["version"] != actual or prior_manifest["teamID"] != record["teamID"]:
        raise InstallError("Installed release metadata does not match the signed package")
    image = download_verified_package(prior_manifest, directory)
    with mounted_dmg(image, directory) as mount:
        verify_app(mount / "Nightr.app", record["teamID"], actual)
        verify_package(mount / "Nightr.pkg", record["teamID"])
        cached = cache_artifact(image, actual)
    return write_record("direct", actual, record["teamID"], _sha256(cached))

def assert_no_marker():
    for name in ("uninstall-transaction.json", "uninstall-completed.json"):
        try: ROOT_MARKER.with_name(name).lstat()
        except FileNotFoundError: continue
        raise InstallError(f"Nightr removal is incomplete. If the installed guard remains, run sudo {INSTALL_GUARD} uninstall. Otherwise open the signed Nightr.pkg.")
    try: ROOT_MARKER.lstat()
    except FileNotFoundError: return
    raise InstallError("A protected package transaction is pending; let installation finish, or reboot before repairing with its signed Nightr.pkg")

def current_process_identity():
    # Public Darwin proc_bsdinfo layout, from the macOS SDK sys/proc_info.h.
    class BSDInfo(ctypes.Structure):
        _fields_ = [(name, ctypes.c_uint32) for name in ("flags", "status", "xstatus", "pid", "ppid", "uid", "gid", "ruid", "rgid", "svuid", "svgid", "reserved")]
        _fields_ += [("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32)]
        _fields_ += [(name, ctypes.c_uint32) for name in ("nfiles", "pgid", "pjobc", "dev", "tpgid")]
        _fields_ += [("nice", ctypes.c_int32), ("startSeconds", ctypes.c_uint64), ("startMicroseconds", ctypes.c_uint64)]
    library = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    library.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
    info = BSDInfo()
    if library.proc_pidinfo(os.getpid(), 3, 0, ctypes.byref(info), ctypes.sizeof(info)) != ctypes.sizeof(info) or info.pid != os.getpid() or info.uid != os.geteuid():
        raise InstallError("Cannot authenticate this package coordinator's process identity")
    system = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    system.sysctlbyname.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t]
    size = ctypes.c_size_t(128); buffer = ctypes.create_string_buffer(128)
    if system.sysctlbyname(b"kern.bootsessionuuid", buffer, ctypes.byref(size), None, 0) != 0:
        raise InstallError("Cannot authenticate this boot session")
    return {"pid": info.pid, "uid": info.uid, "processStartSeconds": info.startSeconds, "processStartMicroseconds": info.startMicroseconds, "bootID": str(uuid.UUID(buffer.value.decode("ascii"))).upper()}


def write_install_request(transaction, package, version, original_version, team, operation="install"):
    directory = state_directory()
    if directory.is_symlink() or directory.stat().st_uid != os.geteuid() or stat.S_IMODE(directory.stat().st_mode) != 0o700:
        raise InstallError("Package transaction requests require a private owned Nightr state directory")
    request = {"schemaVersion": 1, "transaction": str(transaction), "owner": current_process_identity(),
               "packagePath": str(package), "version": version, "originalVersion": original_version, "teamID": team, "operation": operation}
    fd, name = tempfile.mkstemp(prefix=".install-request-", dir=directory)
    try:
        with os.fdopen(fd, "w") as output:
            json.dump(request, output, sort_keys=True); output.flush(); os.fsync(output.fileno())
        os.replace(name, directory / "install-request.json")
    finally:
        with contextlib.suppress(FileNotFoundError): os.unlink(name)

def finish_install_transaction(transaction, team, *, operation="finish", preauthorized=False):
    phase("Finishing Nightr installation..." if operation == "finish" else "Checking verified rollback readiness...")
    current = INSTALL_GUARD
    while current != Path("/"):
        info = current.lstat()
        if info.st_uid != 0 or info.st_mode & 0o022 or stat.S_ISLNK(info.st_mode): raise InstallError("Unsafe canonical installer guard")
        current = current.parent
    requirement = f'anchor apple generic and identifier "ai.nightr.installguard" and certificate leaf[subject.OU] = "{team}"'
    run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", "-R=" + requirement, INSTALL_GUARD])
    arguments = [str(INSTALL_GUARD), operation, str(transaction)]
    if os.geteuid() != 0:
        if not sys.stdin.isatty(): raise InstallError("Administrator authorization is needed to finish the verified package transaction")
        arguments = ["/usr/bin/sudo", *(["-n"] if preauthorized else []), "--", *arguments]
    try: subprocess.run(arguments, check=True, timeout=30, stdout=sys.stderr, stderr=sys.stderr)
    except (subprocess.SubprocessError, OSError) as error: raise InstallError("The protected package transaction remains pending; reboot before repairing with its signed Nightr.pkg") from error
    if operation == "finish":
        with contextlib.suppress(FileNotFoundError): (state_directory() / "install-request.json").unlink()


def interrupted_removal_guidance(version):
    return ("If removal was interrupted and the app and guard are gone, restore the signed Nightr.pkg "
            f"for {version} with the command-line installer. Then run nightr uninstall as the original user "
            "and confirm the same owner and version to finish receipt cleanup.")


def perform(mode, manifest, directory, *, global_lock_held=True, resume_after_unlock=None, homebrew_only=False, staged=None):
    post = resume_after_unlock if resume_after_unlock is not None else []
    post.clear()
    record = read_record()
    exists = APP.exists() or APP.is_symlink()
    if mode == "install" and not exists and record and (homebrew_only or record["owner"] == "homebrew"):
        raise InstallError("The app is missing but an ownership record remains. " +
                           interrupted_removal_guidance(record["version"]))
    if homebrew_only and (exists or record):
        raise InstallError("A Nightr installation or ownership record already exists; use nightr update or repair the existing installation")
    if mode == "update" and not exists:
        raise InstallError("Nightr is not installed; update never installs a missing app")
    if ((record and record["owner"] == "homebrew") or
            (mode == "update" and exists and not record and homebrew_receipt())):
        if not exists: raise InstallError("The Homebrew-owned app is missing; repair it with Homebrew")
        if mode == "install": return refreshed_record(record, manifest, directory)
        brew = verified_homebrew_contract(manifest)
        record = adopt_homebrew(manifest, record, brew)
        if version_key(record["version"]) >= version_key(manifest["version"]): return record
        return brew_transaction(mode, manifest, global_lock_held, post, record, brew=brew)
    if not exists and not record and mode == "install":
        if homebrew_only:
            assert_no_marker()
            check_owned_link()
        brew = verified_homebrew_contract(manifest, required=homebrew_only, allow_tap=homebrew_only)
        if brew:
            if homebrew_only:
                assert_no_marker()
                if APP.exists() or APP.is_symlink():
                    raise InstallError("A Nightr installation appeared while checking Homebrew; use nightr update or repair the existing installation")
                check_owned_link()
            return brew_transaction(mode, manifest, global_lock_held, post, False, brew=brew)
    if exists and not record: record = adopt_direct(manifest, directory)
    if record and exists:
        if homebrew_receipt(known_direct=True): raise InstallError("The machine now has a Homebrew receipt; direct ownership was not transferred")
        record = refreshed_record(record, manifest, directory)
        if record["teamID"] != manifest["teamID"]: raise InstallError("Release signing team changed; installation was preserved")
        if version_key(record["version"]) >= version_key(manifest["version"]): return record
    check_owned_link()
    dmg = staged if staged is not None else download_verified_package(manifest, directory)
    return install_verified_package(manifest, directory, dmg, record if exists else None, global_lock_held, post)


def install_verified_package(manifest, directory, dmg, record, managed, post, *, repair=None):
    """One guarded PackageKit path, including exact-version Homebrew repair."""
    transaction = uuid.uuid4()
    authorized = {"preauthorized": True} if repair else {}

    def commit_owner(image, release):
        if repair:
            repair.verify_replacement()
            if repair.brew:
                return write_record("homebrew", repair.version, repair.team)
            # On both replacement and rollback the exact verified image is
            # the only acceptable future rollback source. Pin the approved
            # digest, never a value inferred from a mutable cache path.
            digest = manifest["asset"]["sha256"]
            cache_artifact(image, repair.version, expected_digest=digest)
            return write_record("direct", repair.version, repair.team, digest)
        cached = cache_artifact(image, release["version"])
        return write_record("direct", release["version"], release["teamID"], _sha256(cached))

    with mounted_dmg(dmg, directory) as mount:
        verify_app(mount / "Nightr.app", manifest["teamID"], manifest["version"])
        package = mount / "Nightr.pkg"; verify_package(package, manifest["teamID"])
        cache = state_directory() / "packages"; cache.mkdir(mode=0o700, exist_ok=True)
        if cache.is_symlink() or cache.stat().st_uid != os.getuid(): raise InstallError("Unsafe package cache")
        previous = None
        if record:
            # Repair uses the verified exact-version image for both operations,
            # including when a manual installation has no cached rollback.
            previous = dmg if repair else cache / ("Nightr-" + record["version"] + "-universal.dmg")
            if previous.is_symlink() or not previous.is_file() or _sha256(previous) != record.get("artifactSHA256"):
                raise InstallError("The prior signed installer needed for rollback is unavailable; repair from its original release before updating")
            if not repair:
                with mounted_dmg(previous, directory) as prior_mount:
                    verify_app(prior_mount / "Nightr.app", record["teamID"], record["version"])
                    verify_package(prior_mount / "Nightr.pkg", record["teamID"])
        with contextlib.ExitStack() as locks:
            if repair:
                phase(f"Verified the signed {repair.version} package for repair.")
                authorize_package(require_reuse=True)
                managed = locks.enter_context(global_installation_lock(required=True))
            with prepare_update(post, record, repair=repair) if previous else contextlib.nullcontext():
                if managed:
                    locks.enter_context(global_installation_lock(required=True, path=CONTROLLER_LOCK))
                    if repair: repair.revalidate()
                    write_install_request(transaction, package, manifest["version"], record["version"] if record else None, manifest["teamID"])
            # From here PackageKit may still be running even if its client exits.
            # Only a verified finish (including rollback) permits a restart.
            committed = False
            try:
                install_pkg(package, **authorized)
                # Fresh installs have no machine lock until the signed preinstall
                # creates it. Reacquire and verify the actual installed package.
                update_guard = contextlib.nullcontext(True) if managed else global_installation_lock(required=True)
                with update_guard:
                    verify_app(APP, manifest["teamID"], manifest["version"]); verify_installed_root()
                    if not managed: assert_no_marker()
                    receipt = plistlib.loads(run(["/usr/sbin/pkgutil", "--pkg-info-plist", "ai.nightr.package"]).encode())
                    if receipt.get("pkg-version") != manifest["version"]: raise InstallError("Installed package receipt differs from the release")
                    result = commit_owner(dmg, manifest)
                    committed = True
                    if managed: finish_install_transaction(transaction, manifest["teamID"], **authorized)
                    if previous: post.append("finish-update")
                    return result
            except CommandInterrupted as error:
                raise InstallError("Installer interrupted. Protection remains stopped. Check package status; if a transaction is pending, reboot before opening the signed Nightr.pkg.") from error
            except Exception as original:
                if committed:
                    raise InstallError(f"The signed package and metadata were committed, but its protected transaction could not finish; protection remains stopped. {original}") from original
                if previous:
                    if repair and not os.path.lexists(ROOT_MARKER):
                        # An ordinary preinstall refusal can safely resume only
                        # the original, unchanged package. Never infer this from
                        # a matching version alone or a timed-out installer.
                        repair.revalidate()
                        coordinate("check-update-recovery")
                        (state_directory() / "install-request.json").unlink(missing_ok=True)
                        post.append("finish-update")
                        raise InstallError(f"Repair failed before package replacement. {original}") from original
                    try:
                        finish_install_transaction(transaction, record["teamID"], operation="rollback-ready", **authorized)
                        if repair: repair.verify_owner_receipts()
                        if _sha256(previous) != record["artifactSHA256"]: raise InstallError("Rollback image checksum changed")
                        prior = contextlib.nullcontext(mount) if repair else mounted_dmg(previous, directory)
                        with prior as prior_mount:
                            verify_app(prior_mount / "Nightr.app", record["teamID"], record["version"])
                            verify_package(prior_mount / "Nightr.pkg", record["teamID"])
                            write_install_request(transaction, prior_mount / "Nightr.pkg", record["version"], record["version"], record["teamID"], "rollback")
                            install_pkg(prior_mount / "Nightr.pkg", **authorized)
                        if verify_installed_receipt(record["teamID"]) != record["version"]:
                            raise InstallError("The installed package does not match the rollback version")
                        if repair: commit_owner(previous, record)
                        else: write_record("direct", record["version"], record["teamID"], record["artifactSHA256"])
                        finish_install_transaction(transaction, record["teamID"], **authorized)
                    except Exception as rollback:
                        raise InstallError(f"Update could not roll back safely; protection remains stopped. If a package transaction is pending, reboot before repairing or reinstalling its signed package. Update: {original}; rollback: {rollback}") from original
                    post.append("finish-update")
                    raise InstallError(f"Update failed and the previous signed version was restored: {original}") from original
                raise

def version_key(value):
    if not isinstance(value, str) or not re.fullmatch(r"0\.[0-9]+\.[0-9]+", value):
        raise InstallError("Invalid installed version")
    return tuple(int(part) for part in value.split("."))

def _sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""): digest.update(block)
    return digest.hexdigest()

def desktop_team():
    with (APP / "Contents/Info.plist").open("rb") as source:
        team = plistlib.load(source).get("NightrTeamID", "")
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise InstallError("The installed app has no release signing team")
    return team


def desktop_owner(team):
    installed = verify_installed_receipt(team)
    record = read_record()
    if record and record["teamID"] != team:
        raise InstallError("Installation owner and signing team differ")
    owned_by_brew = homebrew_receipt(known_direct=bool(record and record["owner"] == "direct"))
    owner = "homebrew" if owned_by_brew else "direct"
    if record and record["owner"] != owner:
        raise InstallError("Installation ownership has changed; repair update setup")
    if owned_by_brew:
        brew = shutil.which("brew")
        if not brew: raise InstallError("Homebrew is unavailable")
        verify_homebrew_receipt(str(Path(brew).resolve()), installed)
    return installed, owner


def pending_directory():
    directory = state_directory() / "pending-update"
    directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise InstallError("Unsafe pending update directory")
    return directory


def read_pending():
    path = pending_directory() / "manifest.json"
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o077 or info.st_size > 16384:
                raise InstallError("Unsafe pending update manifest")
            return validate_manifest(json.loads(source.read(16385)))
    except FileNotFoundError:
        return None


def verify_desktop_image(image, manifest, directory):
    info = image.stat()
    asset = manifest["asset"]
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size != asset["size"] or _sha256(image) != asset["sha256"]:
        raise InstallError("Pending Nightr package checksum differs from the release")
    with mounted_dmg(image, directory) as mount:
        verify_app(mount / "Nightr.app", manifest["teamID"], manifest["version"])
        verify_package(mount / "Nightr.pkg", manifest["teamID"])


def desktop_image(manifest, owner, directory, *, allow_download=False):
    if owner == "homebrew":
        brew = verified_homebrew_contract(manifest)
        if allow_download:
            run_passthrough([brew, "fetch", "--cask", HOMEBREW_CASK], timeout=900, env_updates=HOMEBREW_POLICY)
        location = run([brew, "--cache", "--cask", HOMEBREW_CASK], env_updates=HOMEBREW_POLICY, stdout_only=True).strip()
        image = Path(location)
        if not image.is_absolute() or "\n" in location:
            raise InstallError("Homebrew returned an invalid cache path")
        image = image.resolve(strict=True)  # Homebrew may use a cache symlink.
    elif allow_download:
        image = download_verified_package(manifest, directory)
    else:
        image = pending_directory() / "Nightr.dmg"
        if image.is_symlink(): raise InstallError("Unsafe pending package")
    verify_desktop_image(image, manifest, directory)
    return image


def write_pending(manifest, direct_image):
    directory = pending_directory()
    # Staging's temporary directory lives in pending_directory so replacement
    # is atomic even if the user's home and system temp are on different disks.
    if direct_image is not None: os.replace(direct_image, directory / "Nightr.dmg")
    else: (directory / "Nightr.dmg").unlink(missing_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=directory, delete=False) as temporary:
        path = Path(temporary.name)
        try:
            json.dump(manifest, temporary); temporary.flush(); os.fsync(temporary.fileno())
            os.replace(path, directory / "manifest.json")
        finally:
            path.unlink(missing_ok=True)


def desktop_operation(action, directory, expected_version):
    team = desktop_team()
    pending = read_pending() if action == "desktop-cached" else None
    if action == "desktop-cached" and pending is None:
        return {"state": "idle"}
    manifest = pending if pending is not None else latest_manifest(directory)
    if team != manifest["teamID"]:
        raise InstallError("Release signing team changed")
    if action == "desktop-check":
        installed = verify_installed_receipt(team)
        if version_key(manifest["version"]) <= version_key(installed): return {"state": "current"}
        return {"state": "available", "version": manifest["version"]}
    installed, owner = desktop_owner(team)
    version = manifest["version"]
    if version_key(version) <= version_key(installed): return {"state": "current"}
    if action == "desktop-stage":
        if version != expected_version:
            raise InstallError("The available release changed. Check for updates again.")
        if read_pending() == manifest:
            try:
                desktop_image(manifest, owner, directory)
                return {"state": "ready", "version": version}
            except (InstallError, OSError):
                pass  # Re-fetch a removed or damaged cache entry.
        with tempfile.TemporaryDirectory(prefix="stage-", dir=pending_directory()) as staging:
            image = desktop_image(manifest, owner, Path(staging), allow_download=True)
            write_pending(manifest, image if owner == "direct" else None)
    else:
        desktop_image(manifest, owner, directory)
    return {"state": "ready", "version": version}


def desktop_update(manifest, directory, global_locked, post):
    if not sys.stdin.isatty() or os.geteuid() == 0:
        raise InstallError("Open Nightr Settings to install the update in your own Terminal session")
    if read_pending() != manifest or desktop_team() != manifest["teamID"]:
        raise InstallError("The pending package no longer matches the current release. Check for updates again.")
    installed, owner = desktop_owner(manifest["teamID"])
    if version_key(installed) >= version_key(manifest["version"]):
        raise InstallError("This update is already installed. Open the installed Nightr app.")
    image = desktop_image(manifest, owner, directory)
    result = perform("update", manifest, directory, global_lock_held=global_locked,
                     resume_after_unlock=post, staged=image if owner == "direct" else None)
    with contextlib.suppress(OSError, InstallError):
        pending = pending_directory()
        (pending / "manifest.json").unlink(missing_ok=True)
        (pending / "Nightr.dmg").unlink(missing_ok=True)
    return result


class InstalledPackage:
    """One verified owner and app identity, pinned before interactive consent."""
    def __init__(self, *, removing=False):
        if os.geteuid() == 0 or not sys.stdin.isatty():
            raise InstallError("Run this command from your own macOS account in an interactive Terminal.")
        assert_no_marker()
        try: self.identity = APP.lstat()
        except FileNotFoundError:
            raise InstallError("Nightr is not installed. Open the signed Nightr.pkg or use brew install --cask agenthangar/tap/nightr.") from None
        self.team = desktop_team()
        self.record = read_record()
        self.version = verify_installed_receipt(self.team)
        self.installed_at = self.package_time()
        brew = shutil.which("brew")
        self.cask = homebrew_cask_directory(brew) if brew else None
        self.brew = str(Path(brew).resolve()) if self.has_cask() else None
        self.owner = "homebrew" if self.brew else "direct"
        if self.record and (self.record["teamID"], self.record["version"], self.record["owner"]) != (self.team, self.version, self.owner):
            if (self.record["teamID"] == self.team and self.record["owner"] == self.owner
                    and version_key(self.record["version"]) < version_key(self.version)):
                if self.brew:
                    read_installed_cask(self.cask, self.version)
                    refresh = "Run nightr update to refresh the Homebrew record. This may upgrade Nightr."
                else:
                    refresh = "Run nightr setup --direct-updates to refresh the signed package record."
                raise InstallError(f"This account records Nightr {self.record['version']}, "
                                   f"but {self.version} is installed. {refresh} Check the version before retrying.")
            raise InstallError("Recorded and installed Nightr ownership or versions disagree. Check the installation receipts before retrying.")
        if not self.record and not brew:
            # A custom-prefix cask cannot be ruled out from PATH alone.
            phase("Did you install Nightr directly with Nightr.pkg? Type yes to confirm, or press Return to cancel.")
            if sys.stdin.readline().strip().lower() != "yes":
                raise InstallError("Cancelled. Nothing changed.")
        if self.brew:
            self.receipts = removal_receipts(self.cask, self.version)
            if removing:
                if not all(os.access(path, os.W_OK | os.X_OK) for path in (self.cask.parent, self.cask, self.cask / ".metadata")):
                    raise InstallError("Homebrew cannot remove this account’s cask receipt. Check Caskroom permissions first.")
                audited_tap_cask(self.brew)
        self.check_owner()
        phase(f"Nightr {self.version} · {'Homebrew' if self.brew else 'signed package'}")

    def has_cask(self):
        # Pin the paths while brew can still be queried. No brew subprocess
        # between authorization and the last privileged operation.
        return selected_cask_present(self.cask)

    def package_time(self):
        receipt = plistlib.loads(run(["/usr/sbin/pkgutil", "--pkg-info-plist", "ai.nightr.package"]).encode())
        stamp = receipt.get("install-time")
        if receipt.get("pkg-version") != self.version or type(stamp) is not int or stamp <= 0:
            raise InstallError("Could not verify the installed package receipt and installation time.")
        return stamp

    def verify_owner_receipts(self):
        if (read_record() != self.record or self.has_cask() != bool(self.brew)
                or self.brew and removal_receipts(self.cask, self.version) != self.receipts):
            raise InstallError("The installation owner or Homebrew receipt changed. Check the current package.")

    def check_owner(self):
        assert_no_marker()
        check_owned_link()
        self.verify_owner_receipts()
        if not os.path.samestat(self.identity, APP.lstat()) or self.package_time() != self.installed_at:
            raise InstallError("The installation changed. Retry to review the current package.")

    def revalidate(self):
        if verify_installed_receipt(self.team) != self.version:
            raise InstallError("The installed version changed. Retry to review the current package.")
        self.check_owner()

    def verify_replacement(self):
        self.verify_owner_receipts()
        check_owned_link()
        if verify_installed_receipt(self.team) != self.version or self.package_time() <= self.installed_at:
            raise InstallError("Could not confirm same-version package replacement.")

    def confirmation(self):
        return [self.version, str(self.identity.st_dev % (1 << 64)), str(self.identity.st_ino)]


def reinstall_package(directory, post):
    installed = InstalledPackage()
    version = installed.version
    path = directory / "installed-release.json"
    download(f"https://github.com/{REPOSITORY}/releases/download/v{version}/nightr-release.json", path, 1024 * 1024)
    manifest = validate_manifest(json.loads(path.read_text()))
    if manifest["version"] != version or manifest["teamID"] != installed.team:
        raise InstallError("The installed package and published release disagree")
    record = {"owner": installed.owner, "version": version, "teamID": installed.team}
    asset = manifest["asset"]
    if installed.record and installed.record.get("artifactSHA256", asset["sha256"]) != asset["sha256"]:
        raise InstallError("The recorded and published repair checksums differ")
    record["artifactSHA256"] = asset["sha256"]
    if installed.brew:
        # brew reinstall purges its receipt *before* PackageKit runs and
        # follows the tap's current version. Fetch only the audited exact DMG.
        image = desktop_image(manifest, "homebrew", directory, allow_download=True)
    else:
        image = state_directory() / "packages" / asset["name"]
        if (image.parent.is_symlink() or image.is_symlink() or not image.is_file()
                or image.stat().st_size != asset["size"] or _sha256(image) != asset["sha256"]):
            image = download_verified_package(manifest, directory)
    installed.check_owner()
    return install_verified_package(manifest, directory, image, record, False, post, repair=installed)


def clear_removed_package_state():
    # Never recurse through user state. Keep the config, Keychain, runtime
    # (including durable Stop), login preferences and all unrelated files.
    directory = state_directory()
    (directory / "installation.json").unlink(missing_ok=True)
    if (directory / "pending-update").is_dir():
        pending = pending_directory()
        for name in ("manifest.json", "Nightr.dmg"):
            (pending / name).unlink(missing_ok=True)
    cache = directory / "packages"
    if cache.is_dir() and not cache.is_symlink() and cache.stat().st_uid == os.getuid():
        for item in cache.iterdir():
            if re.fullmatch(r"Nightr-0\.[0-9]+\.[0-9]+-universal\.dmg", item.name) and stat.S_ISREG(item.lstat().st_mode):
                item.unlink()


def remove_guard(action, *confirmation):
    run_passthrough(["/usr/bin/sudo", "-n", "--", INSTALL_GUARD, action, *confirmation],
                    timeout=180 if action == "uninstall" else 60)


def finish_removal(installed):
    assert_no_marker()
    for path in (APP, INSTALL_GUARD):
        try: path.lstat()
        except FileNotFoundError: continue
        raise InstallError("Package removal did not finish. Check the installed package before retrying.")
    if "ai.nightr.package" in run(["/usr/sbin/pkgutil", "--pkgs"], stdout_only=True).splitlines():
        raise InstallError("Nightr’s package receipt was not removed.")
    if read_record() != installed.record:
        raise InstallError("The installation owner changed during removal. Check the current package receipts.")
    # The payload is gone. Even a failed cask cleanup must not leave a stale
    # per-user owner that blocks a subsequent fresh installation.
    clear_removed_package_state()
    if installed.brew:
        # This version of the cask has no uninstall stanza. Only the signed
        # guard removes the payload. Homebrew owns its own receipt and staging.
        try:
            if (homebrew_cask_directory(installed.brew) != installed.cask or
                    removal_receipts(installed.cask, installed.version) != installed.receipts):
                raise InstallError("The installed Homebrew receipt changed.")
            audited_tap_cask(installed.brew)
            run_passthrough([installed.brew, "uninstall", "--cask", HOMEBREW_CASK], timeout=600,
                            env_updates={**HOMEBREW_POLICY, "HOMEBREW_NO_AUTOREMOVE": "1"})
            if installed.has_cask():
                raise InstallError("Homebrew still reports Nightr installed. Check whether the cask is pinned.")
        except (InstallError, OSError, ValueError, KeyboardInterrupt) as error:
            raise InstallError(f"Nightr was removed. Check the remaining Homebrew record before running brew uninstall --cask {HOMEBREW_CASK}. {error}") from error
    link = Path("/usr/local/bin/nightr")
    if link.is_symlink() and os.readlink(link) == str(APP / "Contents/MacOS/nightr"):
        phase("Your writable /usr/local/bin still contains the Nightr link. To remove it, run rm -i /usr/local/bin/nightr.")


def uninstall_package():
    with user_package_lock():
        installed = InstalledPackage(removing=True)
        phase("Verified the installation and its owner.")
        phase("Remove Nightr and its background services?\nYour settings and saved hotspot credentials will be kept. [y/N]")
        if sys.stdin.readline().strip().lower() not in ("y", "yes"):
            return {"removed": False, "message": "Cancelled. Nothing changed."}
        authorize_package(require_reuse=True)
        installed.revalidate()
        remove_guard("uninstall-check")
        with global_installation_lock(required=True):
            installed.revalidate()
            phase("Stopping protection and restoring power settings…")
            stopped = False
            try:
                run([APP / "Contents/MacOS/nightr-native", "stop"], timeout=45)
                stopped = True
                coordinate("prepare-update")
            except InstallError as error:
                cause = error.__cause__
                if not isinstance(cause, subprocess.CalledProcessError) or cause.returncode != 1:
                    raise
                if stopped and cause.stderr == "nightr: controller did not record a clean shutdown\n":
                    reason = "the controller did not record a clean shutdown"
                elif re.fullmatch(r"nightr: Unable to confirm power restoration: [^\r\n]+\n", cause.stderr or ""):
                    reason = "Nightr could not confirm power restoration"
                else:
                    raise
                raise InstallError(
                    f"Nightr removal was refused because {reason}. "
                    "If you were using Dim, open the lid. Keep protection Off and reopen Nightr "
                    "to verify restoration. If the helper needs "
                    "attention, run nightr setup and finish approval. Once restoration is confirmed, "
                    "retry nightr uninstall without starting protection.") from error
            with global_installation_lock(required=True, path=CONTROLLER_LOCK, identify=True):
                coordinate("close-for-removal")
                installed.check_owner()
                remove_guard("uninstall-check-services", *installed.confirmation())
                phase("Unregistering Nightr services…")
                coordinate_unregister_services()
                installed.check_owner()
                # Never release either machine gate between unregistering the
                # services and publishing the protected removal marker.
                phase("Removing the verified Nightr package…\n"
                      f"If interrupted after staging and the guard remains, run sudo {INSTALL_GUARD} uninstall.\n"
                      + interrupted_removal_guidance(installed.version))
                remove_guard("uninstall", *installed.confirmation())
                finish_removal(installed)
        fresh = f"Install with brew install --cask {HOMEBREW_CASK}." if installed.brew else "Open Nightr.pkg from the signed DMG to install."
        return {"removed": True, "owner": installed.owner, "version": installed.version,
                "message": "Nightr removed. Preferences and saved hotspot credentials kept.\n" + fresh}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["install", "update", "reinstall", "uninstall", "check", "adopt-homebrew", "adopt-direct", "desktop-check", "desktop-stage", "desktop-cached", "desktop-update"])
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--homebrew-only", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--expected-version", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    post = []
    try:
        if args.homebrew_only and args.action != "install":
            raise InstallError("--homebrew-only requires a fresh install")
        if sys.platform != "darwin": raise InstallError("Nightr packages support macOS 13 or later")
        if args.action == "uninstall":
            result = uninstall_package()
            print(json.dumps(result, sort_keys=True) if args.json else result["message"])
            return 0
        if args.action in ("desktop-check", "desktop-stage", "desktop-cached"):
            lock = contextlib.nullcontext() if args.action == "desktop-check" else user_package_lock()
            with lock, tempfile.TemporaryDirectory(prefix="nightr-desktop-update-") as temporary:
                result = desktop_operation(args.action, Path(temporary), args.expected_version)
            print(json.dumps(result))
            return 0
        if args.action == "check": lock = contextlib.nullcontext(False)
        elif args.action == "reinstall": lock = user_package_lock()
        else: lock = installation_lock()
        with lock as global_locked, tempfile.TemporaryDirectory(prefix="nightr-package-") as temporary:
            directory = Path(temporary)
            if args.action != "reinstall":
                phase("Checking Nightr release...")
                manifest = latest_manifest(directory)
                record = read_record()
            if args.action == "reinstall":
                result = reinstall_package(directory, post)
            elif args.action == "check":
                result = {"installed": APP.is_dir(), "owner": record["owner"] if record else None,
                          "version": record["version"] if record else None, "availableVersion": manifest["version"],
                          "updateAvailable": bool(record and version_key(record["version"]) < version_key(manifest["version"]))}
            elif args.action == "adopt-direct":
                result = adopt_direct(manifest, directory, explicit_claim=True)
            elif args.action == "adopt-homebrew":
                brew = verified_homebrew_contract(manifest)
                result = adopt_homebrew(manifest, record, brew)
            elif args.action == "desktop-update":
                result = desktop_update(manifest, directory, global_locked, post)
            else:
                result = perform(args.action, manifest, directory, global_lock_held=global_locked,
                                 resume_after_unlock=post, homebrew_only=args.homebrew_only)
        if post:
            post.clear()
            try: coordinate("finish-update")
            except Exception as error:
                raise InstallError(f"Package changes committed, but protection could not resume. Run nightr start after repairing setup: {error}") from error
        print(json.dumps(result, sort_keys=True) if args.json else ("Nightr " + str(result.get("version") or "not installed") + " · " + str(result.get("owner") or "unmanaged")))
        return 0
    except (InstallError, OSError, ValueError, KeyError, TypeError, AttributeError, KeyboardInterrupt) as error:
        if isinstance(error, KeyboardInterrupt):
            error = InstallError("Nightr operation interrupted; check package and protection status before retrying")
        if post:
            try: coordinate("finish-update")
            except Exception as resume_error: error = InstallError(f"{error}; protection could not resume: {resume_error}")
        if args.json:
            result = {"error": str(error)}
            if args.action.startswith("desktop-"):
                result["state"] = "unpublished" if isinstance(error, NoPublicRelease) else "offline" if isinstance(error, (URLError, TimeoutError)) else "error"
            print(json.dumps(result, sort_keys=True))
        else: print(f"nightr: {error}", file=sys.stderr)
        return 1

def interrupt_once(number, frame):
    # SIG_IGN survives exec, unlike a caught signal. Verification and deferred
    # restart children stay in our terminal group during cancellation cleanup.
    signal.signal(number, signal.SIG_IGN)
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGINT, interrupt_once)
    raise SystemExit(main())
