"""Headless setup and battery regressions are mandatory even without a physical lab."""
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_desktop_tests as desktop


def test_pr_nightly_and_release_require_the_same_desktop_checks():
    ci = yaml.safe_load((ROOT / ".github/workflows/cli.yml").read_text())
    events = ci.get("on", ci.get(True))
    assert "pull_request" in events and events["schedule"]
    release = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    for job in (ci["jobs"]["desktop-contracts"], release["jobs"]["candidate"]):
        check, = [step for step in job["steps"]
                  if "check_desktop_tests.py python-results.xml swift-results.log" in step.get("run", "")]
        assert not check.get("continue-on-error") and "if" not in check
        assert check["shell"] == "bash"
        assert "--junitxml=python-results.xml" in check["run"]
        assert "swift test" in check["run"] and "tee swift-results.log" in check["run"]
    preview = ci["jobs"]["preview"]
    assert "if" not in preview and not preview.get("continue-on-error")
    assert any("node design-preview/check-browser.cjs" in step.get("run", "") and
               "grep -F 'Setup choices" in step["run"] for step in preview["steps"])


def test_missing_or_skipped_swift_regression_is_not_a_pass():
    log = "".join(f"Test Case '-[Module.{suite} {test}]' passed (0.001 seconds).\n"
                  for suite, tests in desktop.SWIFT.items() for test in tests)
    desktop.require_swift(log)
    for name in ("testControllerServiceReachesTheProductionCommandRecorder",
                 "testUnansweredRequestOffersSettingsAndAcceptsLateGrant",
                 "testReopeningBeforeContinueOrAfterSkippingKeepsExplicitChoices"):
        with pytest.raises(SystemExit, match=name):
            desktop.require_swift(log.replace(f"{name}]' passed", f"{name}]' skipped"))
        with pytest.raises(SystemExit, match=name):
            desktop.require_swift(log.replace(name, "unrelatedTest"))


def test_missing_or_skipped_signing_test_is_not_a_pass(tmp_path):
    report = tmp_path / "tests.xml"
    suite = ET.Element("testsuite")
    for name in desktop.SIGNING:
        case = ET.SubElement(suite, "testcase", name=name)
    ET.ElementTree(suite).write(report)
    desktop.require_tests(report, desktop.SIGNING)
    ET.SubElement(case, "skipped")
    ET.ElementTree(suite).write(report)
    with pytest.raises(SystemExit, match="did not pass"):
        desktop.require_tests(report, desktop.SIGNING)
    suite.remove(case)
    ET.ElementTree(suite).write(report)
    with pytest.raises(SystemExit, match="Missing required tests"):
        desktop.require_tests(report, desktop.SIGNING)
