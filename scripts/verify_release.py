#!/usr/bin/env python3
"""Read-only verification of the actual mounted notarized release (no install)."""
import argparse
from pathlib import Path
import plistlib
import re
import tempfile
import nightr_install


def verify_location_access(app):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    for key in ("NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription",
                "NSLocationAlwaysAndWhenInUseUsageDescription"):
        if not isinstance(info.get(key), str) or not info[key].strip():
            raise ValueError(f"{app}: missing Location purpose string {key}")
    for arch in ("arm64", "x86_64"):
        xml = nightr_install.run(["/usr/bin/codesign", "--display", "--arch", arch,
                                  "--entitlements", "-", "--xml", app], stdout_only=True)
        entitlements = plistlib.loads(xml.encode()) if xml.strip() else {}
        if entitlements.get("com.apple.security.personal-information.location") is not True:
            raise ValueError(f"{app}: {arch} app signature lacks the Location entitlement")


def verify_service_build(app):
    contents = app / "Contents"
    generation = plistlib.loads((contents / "Info.plist").read_bytes()).get("NightrServiceBuild")
    if not isinstance(generation, str) or not re.fullmatch(r"nightr-v2-[0-9a-f]{32}", generation):
        raise ValueError(f"{app}: missing release service build")
    for directory, label in (("LaunchAgents", "ai.nightr.agent"), ("LaunchDaemons", "ai.nightr.powerhelper")):
        job = plistlib.loads((contents / "Library" / directory / (label + ".plist")).read_bytes())
        if job.get("Label") != label or job.get("EnvironmentVariables", {}).get("NIGHTR_SERVICE_BUILD") != generation:
            raise ValueError(f"{app}: {label} registration build mismatch")
    with tempfile.TemporaryDirectory(prefix="nightr-build-check-") as scratch:
        for name in ("NightrApp", "nightr-native", "nightr-powerhelper"):
            for arch in ("arm64", "x86_64"):
                thin = Path(scratch) / (name + "-" + arch)
                nightr_install.run(["/usr/bin/lipo", contents / "MacOS" / name, "-thin", arch, "-output", thin])
                if generation.encode() not in thin.read_bytes():
                    raise ValueError(f"{app}: {name} {arch} service build mismatch")
    return generation


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dmg", required=True, type=Path)
    parser.add_argument("--team-id", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--current-candidate", action="store_true",
                        help="Require the current desktop permission contract")
    args = parser.parse_args()
    nightr_install.run(["/usr/bin/codesign", "--verify", "--strict", f'-R=anchor apple generic and certificate leaf[subject.OU] = "{args.team_id}"', args.dmg])
    nightr_install.run(["/usr/sbin/spctl", "--assess", "--type", "open", "--context", "context:primary-signature", "--verbose=2", args.dmg])
    nightr_install.run(["/usr/bin/xcrun", "stapler", "validate", args.dmg])
    with tempfile.TemporaryDirectory(prefix="nightr-verify-") as temporary:
        with nightr_install.mounted_dmg(args.dmg, Path(temporary)) as mount:
            app = mount / "Nightr.app"
            nightr_install.verify_app(app, args.team_id, args.version)
            nightr_install.verify_package(mount / "Nightr.pkg", args.team_id)
            expanded = Path(temporary) / "expanded"
            nightr_install.run(["/usr/sbin/pkgutil", "--expand-full", mount / "Nightr.pkg", expanded], timeout=120)
            if args.current_candidate:
                payload_app = expanded / "Payload/Applications/Nightr.app"
                nightr_install.verify_app(payload_app, args.team_id, args.version)
                verify_location_access(app)
                verify_location_access(payload_app)
                if verify_service_build(app) != verify_service_build(payload_app):
                    raise ValueError("The two signed copies have different service builds")
            guard = expanded / "Payload/Library/PrivilegedHelperTools/ai.nightr.installguard"
            script_guard = expanded / "Scripts/ai.nightr.installguard"
            requirement = f'anchor apple generic and identifier "ai.nightr.installguard" and certificate leaf[subject.OU] = "{args.team_id}"'
            for binary in [guard, script_guard]:
                nightr_install.run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", "-R=" + requirement, binary])
                if sorted(nightr_install.run(["/usr/bin/lipo", "-archs", binary]).split()) != ["arm64", "x86_64"]:
                    raise RuntimeError("Installer guard is not universal")
            if nightr_install._sha256(guard) != nightr_install._sha256(script_guard):
                raise RuntimeError("Installer script and installed guards differ")
            nightr_install.run(["/usr/bin/xcrun", "stapler", "validate", mount / "Nightr.pkg"])
            for name in ["NightrApp", "nightr-native", "nightr-powerhelper", "NightrNetworkWorker"]:
                output = nightr_install.run(["/usr/bin/lipo", "-archs", app / "Contents/MacOS" / name])
                if sorted(output.split()) != ["arm64", "x86_64"]:
                    raise RuntimeError("Release binary is not universal: " + name)
            # No app launch: validate both bundled interpreters without loading UI
            # or touching real HOME; config/editor modules are compiled offline.
            resources = app / "Contents/Resources"
            for arch in ["arm64", "x86_64"]:
                interpreter = resources / "runtime" / arch / "bin/python3"
                nightr_install.run(["/usr/bin/codesign", "--verify", "--strict", interpreter])
                if not interpreter.exists(): raise RuntimeError("Bundled runtime is missing: " + arch)
            if not (resources / "libexec/nightr_install.py").is_file(): raise RuntimeError("Package installer is missing")
    print("Verified signed universal app, helper, controller, runtimes, installer and stapled DMG")
    return 0
if __name__ == "__main__": raise SystemExit(main())
