"""Require the same headless macOS regressions in PR, nightly and signing jobs."""
from pathlib import Path
import re
import sys

from check_agent_tests import require_tests


SIGNING = [
    "test_production_app_signature_allows_location",
    "test_signing_another_executable_does_not_grant_location",
    *[f"test_valid_signature_with_wrong_location_access_is_rejected[{defect}]"
      for defect in ("missing", "false", "worker-only")],
    *[f"test_signed_bundle_requires_location_purpose_strings[{key}]"
      for key in ("NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription",
                  "NSLocationAlwaysAndWhenInUseUsageDescription")],
    *[f"test_location_signature_requires_boolean_true_in_each_slice[{arch}]"
      for arch in ("arm64", "x86_64")],
]
SWIFT = {
    "SetupChoicesTests": [
        "testUnselectedPreferencesFollowExistingGrantsWithoutSavingThem",
        "testReopeningBeforeContinueOrAfterSkippingKeepsExplicitChoices",
        "testChangingOnlyNearbyLeavesNotificationsAndSetupCompletionAlone",
    ],
    "SetupLocationAccessTests": [
        "testSingleRequestUntilDecisionOrLeavingTheStep",
        "testDenialRestrictionAndDisabledServicesOpenSettings",
        "testUnansweredRequestOffersSettingsAndAcceptsLateGrant",
    ],
    "BatterySleepTests": [
        "testRestorationMustBeConfirmedBeforeSleep",
        "testFreshPowerReadingRejectsACUnknownAndRecoveredBattery",
        "testDisabledCutoffAndStopNeverRequestSleep",
        "testControllerServiceReachesTheProductionCommandRecorder",
        "testACDuringReleaseSuppressesSystemSleep",
        "testOptOutDuringReleaseSuppressesSystemSleep",
        "testHelperFailureDuringReleaseSuppressesSystemSleep",
    ],
    "ProtectionInterleavingTests": ["testBatterySleepFollowsRelease", "testStopDuringBatteryReleaseCancelsSleep"],
    "CoreTests": ["testMaintenanceSleepAndBatteryGuards", "testFreshNormalWakeAndSingleVerificationCadence",
                  "testDesktopInstallRestoresEnabledIntentIndependentlyOfLoginPreference"],
    "DesktopRegistrationTests": ["testEnabledAndPendingAreIdempotent", "testPartialFailureOnlyUndoesNewEnabledRegistration",
                                 "testNewPendingApprovalSurvivesLaterFailure", "testRollbackFailureIsReported"],
    "LeaseEngineTests": ["testJournalBeforeMutationAndRecoveryAtEveryCrashPhase"],
    "InstallPolicyTests": ["testReusedPIDOrAnotherBootCannotReplayAnInterruptedOwner",
                           "testPendingTransactionsRequireRebootAndAuthenticatedRepairInstall"],
    "GUIRoutingTests": ["testColdSettingsLaunchIsPresentationOnlyAndWarmDeliveryKeepsState"],
}


def require_swift(log):
    # macOS XCTest prints Test Case '-[Module.Suite testName]' passed (0.001 seconds).
    passed = set(re.findall(r"^Test Case '-\[(?:\w+\.)?(\w+) (\w+)\]' passed ", log, re.MULTILINE))
    missing = [f"{suite}.{test}" for suite, tests in SWIFT.items() for test in tests if (suite, test) not in passed]
    if missing:
        sys.exit("Missing successful macOS tests: " + ", ".join(missing))


if __name__ == "__main__":
    if sys.argv[1:] == ["--filter"]:
        print("|".join(f"{suite}/{test}$" for suite, tests in SWIFT.items() for test in tests))
    else:
        python_report, swift_log = sys.argv[1:]
        require_tests(python_report, SIGNING)
        require_swift(Path(swift_log).read_text())
        print("Required desktop permissions, battery, registration and recovery checks passed.")
