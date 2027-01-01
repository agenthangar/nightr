"""Exercise the release signing path on disposable universal code, without launching it."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import build_release
import verify_release

pytestmark = pytest.mark.skipif(sys.platform != 'darwin', reason='requires macOS codesign')


@pytest.fixture(scope='module')
def universal_binary(tmp_path_factory):
    binary = tmp_path_factory.mktemp('location-fixture') / 'executable'
    source = binary.with_suffix('.c')
    source.write_text('int main(void) { return 0; }\n')
    subprocess.run(['/usr/bin/clang', '-arch', 'arm64', '-arch', 'x86_64', source, '-o', binary],
                   check=True, timeout=60)
    return binary


@pytest.fixture
def app(tmp_path, universal_binary):
    bundle = tmp_path / 'Nightr.app'
    macos = bundle / 'Contents/MacOS'
    macos.mkdir(parents=True)
    shutil.copy2(universal_binary, macos / 'NightrApp')
    build_release.write_app_info(bundle, '0.1.0', 'TESTTEAM00', 'fixture', 'nightr-v2-' + 'a' * 32)
    return bundle


def test_production_app_signature_allows_location(app):
    build_release.sign(app, '-', 'ai.nightr.app')
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '--all-architectures', app],
                   check=True, timeout=30)
    verify_release.verify_location_access(app)


def test_signing_another_executable_does_not_grant_location(tmp_path, universal_binary):
    worker = tmp_path / 'NightrNetworkWorker'
    shutil.copy2(universal_binary, worker)
    build_release.sign(worker, '-', 'ai.nightr.networkworker')
    for arch in ('arm64', 'x86_64'):
        xml = subprocess.check_output(['/usr/bin/codesign', '--display', '--arch', arch,
                                       '--entitlements', '-', '--xml', worker], timeout=30)
        assert not xml.strip() or 'com.apple.security.personal-information.location' not in plistlib.loads(xml)


@pytest.mark.parametrize('defect', ['missing', 'false', 'worker-only'])
def test_valid_signature_with_wrong_location_access_is_rejected(app, tmp_path, universal_binary, defect):
    sign = ['/usr/bin/codesign', '--force', '--options', 'runtime', '--timestamp=none', '--sign', '-']
    key = 'com.apple.security.personal-information.location'
    entitlements = tmp_path / 'fixture.plist'
    if defect == 'worker-only':
        worker = app / 'Contents/MacOS/NightrNetworkWorker'
        shutil.copy2(universal_binary, worker)
        entitlements.write_bytes(plistlib.dumps({key: True}))
        subprocess.run([*sign, '--entitlements', entitlements, worker], check=True, timeout=30)
    if defect == 'false':
        entitlements.write_bytes(plistlib.dumps({key: False}))
        sign += ['--entitlements', entitlements]
    subprocess.run([*sign, app], check=True, timeout=30)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '--deep', '--all-architectures', app],
                   check=True, timeout=30)
    with pytest.raises(ValueError, match='app signature lacks the Location entitlement'):
        verify_release.verify_location_access(app)


@pytest.mark.parametrize('key', ['NSLocationUsageDescription', 'NSLocationWhenInUseUsageDescription',
                                 'NSLocationAlwaysAndWhenInUseUsageDescription'])
def test_signed_bundle_requires_location_purpose_strings(app, key):
    path = app / 'Contents/Info.plist'
    info = plistlib.loads(path.read_bytes())
    del info[key]
    path.write_bytes(plistlib.dumps(info))
    build_release.sign(app, '-', 'ai.nightr.app')
    with pytest.raises(ValueError, match=key):
        verify_release.verify_location_access(app)
