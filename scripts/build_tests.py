#!/usr/bin/env python3
# 목적: 제공자별 공통 검사와 변경 검사를 중복 없이 실행하고 필수 항목의 누락 차단
# 이용처: 로컬 앱 패키징 전 선별 검사 및 배포물 별도 검사
# 사용방법: python3 scripts/build_tests.py [--core-only | --release] [--list]
import argparse
from collections import Counter
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
CORE = """
AppLifecycleCoordinatorTests/testLaunchReadsStatusRendersLoadingAndStartsRefreshInOrder
AccountRegistrationTests/testVerifiedRegistrationReconfiguresVisibleAccountAndSurvivesRelaunch
AccountStoreTests/testOneAccountFailureDoesNotBlockOtherAccountResults
AccountStoreTests/testSuccessfulQuotaSnapshotRestoresAfterRestartOnlyForTheSameAccountPath
CodexQuotaServiceTests/testSuccessfulQueryWaitsForInitializeThenReadsBothAccountResponses
DualQuotaTests/testCodexQuotaServiceMapsPrimaryToFiveHourAndSecondaryToOverall
CodexQuotaServiceTests/testMissingAuthReturnsLoginRequiredWithoutLaunchingProcess
CodexQuotaServiceTests/testVerifiedIdentitySurvivesOnlyLimitFailureAndMissingBucketIsNotUnlimited
ClaudeIntegrationTests/testClaudeSetupAndStoreRestoreSharedQuotaCache
ClaudeManualRefreshTests/testManualRefreshReadsNewQuotaAndLocalTokensWithoutCollection
ClaudeUsageQueryTests/testOfficialTextAndResetTimeZones
ClaudeIntegrationTests/testClaudeFailureRetainsMatchingCacheAndRejectsDifferentIdentity
AntigravityTests/testFixedSchedulesAreReadyImmediatelyAndCacheVerifiedQuota
AntigravityTests/testSQLiteRestartWaitsForLoginAndRetainsOnlyVerifiedQuotaOnTimeout
AntigravityTests/testChangedLoginOrLogoutNeverReusesPreviousQuotaAfterFailure
AntigravityTests/testExpiredCacheNeverSynthesizesFullQuotaOrOverridesFreshReading
GeminiDashboardTests/testTransientLoginDoesNotWriteSQLiteOrDisplayOtherAccountsCounters
RefreshServiceTests/testManualRefreshIsImmediateAndDoesNotOverlapAnInFlightRefresh
RefreshServiceTests/testAutomaticRefreshResumesAfterBlockedManualRefreshCompletes
AccountStoreTests/testOverlappingRefreshesDiscardOlderGenerationResults
AccountStoreTests/testReturnedTransientStatesPreservePreviousSnapshotButDefinitiveStatesDoNot
OfflineDisplayTests/testLossKeepsAllProviderWindowsAndDisablesLiveActions
NotchDisplayStyleTests/testSlotPrecisionOnlyRoundsDisplayAndPreservesMissingValues
QuotaPresentationTests/testStandardDetailSlotsAreStableWithoutChangingReportedWindows
PreferencesStoreTests/testEverySettingRoundTripsThroughBundleInsteadOfIndividualKeys
QuotaResetSchedulerTests/testReminderAndBoundaryRefreshAreIndependentAndDeduplicated
AutomaticResetPingTests/testConfirmedResetSendsOnce
ResetCreditRedemptionTests/testSingleRequestAndSuccessfulCreditCannotBeReused
""".split()

# 브랜치 병합 후에도 유지할 해당 버전의 변경 검사
CHANGES = {
    "0.9.0": """
ClaudeManualRefreshTests/testCleanupHandlesMissingScriptAndLeavesUnrelatedFilesAndLinks
ClaudeManualRefreshTests/testSuccessfulRefreshLeavesCollectorsUntilExplicitCleanup
ClaudeTelemetryTests/testConnectionPreservesOtherSettingsAndRestores
ClaudeIntegrationTests/testLegacyClaudeSnapshotMigratesBeforeStartupQuery
ClaudeTranscriptMetadataTests/testLegacyMetadataStillWins
LegacyCleanupTests/testEditedScriptAndSharedSettingsAreNotDetached
LegacyCleanupTests/testSameNameReplacementAndSettingsEditsInvalidateApproval
LegacyCleanupTests/testFailureRestoresOriginalFilesAndRetryCreatesPrivateBackup
LegacyCleanupTests/testBackupNeverOverwritesConcurrentChangesDuringRollback
LegacyCleanupTests/testBusyCollectorAndDirectorySymlinkBlockChanges
LegacyCleanupTests/testLegacyQuotaAndSessionMetadataRemainReadable
LegacyCleanupTests/testUnknownArtifactsAloneNeverAuthorizeCleanup
LegacyCleanupTests/testRollbackRechecksAnEditAtTheSwapBoundary
LegacyCleanupTests/testPartialStagingFailureLeavesNoFalseBackupAndCanRetry
ConnectionFoundationTests/testLegacyAmbiguousAndMissingHomesRemainPendingUntilSelected
ConnectionFoundationTests/testDowngradeRestoresOmittedPrecisionOnlyForTheSameConnection
ConnectionFoundationTests/testMigrationPinsProviderAndPreservesOrderWithoutRewritingBackup
ConnectionFoundationTests/testUnknownProviderDoesNotFallBackToCodexOrOverwriteSettings
ConnectionFoundationTests/testRegisteredCachesMigrateOnceAndCannotReturnAfterReconnection
AppConfigurationFileTests/testLegacyConfigBacksUpSettingsAndRegistrationBeforeMigration
PreferencesStoreTests/testCacheRestoreRetryReimportsOnlyMatchingUnmodifiedPaths
NotchDisplayStyleTests/testSlotPrecisionPersistsAcrossReorderAndRollsBackOnSaveFailure
ConnectionFoundationTests/testLegacyRemovedPathsDoNotReopenSetupOrLosePingChoices
PreferencesStoreTests/testCorruptSQLiteReportsCacheErrorAndRecoversWithoutSettingsWrites
ConnectionFoundationTests/testPendingMigrationNeverAssignsAnotherProvidersSnapshot
ConnectionFoundationTests/testImmediateLegacyConfirmationRestoresSameProviderOnce
PreferencesStoreTests/testBrokenDefaultsCacheDoesNotBlockSQLiteOrWriteRetry
UpdateSettingsTransactionTests/testFailedLaunchAndStaleResultsLeaveLegacySettingsReadable
UpdateSettingsTransactionTests/testConfirmedInstallCommitsPreparedUUIDAndDefersDatabaseUntilThen
UpdateSettingsTransactionTests/testExternalEditAfterReadinessIsNotOverwritten
UpdateSettingsTransactionTests/testInvalidSettingsWithholdReadiness
AppUpdateStateTests/testReadinessRequiresMatchingInstallRequest
AppUpdateInstallerTests/testHelperRestoresWhenReadinessNeverArrivesAndRetainsResult
UpdateSettingsTransactionTests/testChangedDefaultsAndInvalidCandidateWithholdReadiness
UpdateSettingsTransactionTests/testEditsDuringConfirmationStayStagedAndCompletionIsRequired
UpdateSettingsTransactionTests/testMissingHistoryAndSymlinksCannotConfirmInstallation
UpdateSettingsTransactionTests/testPublicationPreservesConcurrentEditsAndUnexpectedFiles
AppReleaseUpdateTests/testReleaseVersionsCompareNumerically
AppReleaseUpdateTests/testOnlyMatchingAppArchiveIsSelected
AppReleaseUpdateTests/testInvalidReleaseMetadataIsRejected
AppReleaseUpdateTests/testDailyCachePersistsAndManualCheckBypassesIt
AppReleaseUpdateTests/testFailedCheckRetainsPriorReleaseAndShowsFailure
AppReleaseUpdateTests/testIncompleteOrMismatchedPairsCannotBeOfferedOrInstalled
AppReleaseUpdateTests/testIncompleteUploadsRetryThenOfferOnlyNewerCompleteVersion
AppReleaseUpdateTests/testNoticeActionsPersistPerVersionAndNeverStartInstallation
AppReleaseUpdateTests/testDailyChecksCoalesceAndResumeAfterNetworkLossAndCancellation
AppReleaseUpdateTests/testLegacyAndStaleCachesRequireFreshMetadata
AppReleaseUpdateTests/testNextCheckUsesCompletionTimeAndEarlierSnoozedReminder
AppReleaseUpdateTests/testSystemActionsExcludeQuotaNotificationsAndUnknownVersions
AppReleaseUpdateTests/testDeniedOrFailedSystemDeliveryKeepsMenuAndSuppressesDuplicates
AppReleaseUpdateTests/testSkipDuringDeliveryCannotRestoreNoticeOrHideNewVersion
SettingsConsolidationTests/testUpdateNavigationReusesStateAndOnlyResetsGeneralScroll
AppReleaseUpdateTests/testDeliveredNoticeSurvivesTransientFailureAndIsWithdrawnAfterDecisionOrUpgrade
SettingsConsolidationTests/testUpdateRestoresExistingWindowBeforeBringingItForward
AccountSetupTests/testRegistrationBlocksDuplicateSubmissionAndAllowsRetryAfterFailure
AccountSetupTests/testFailedChecksAllowSavingRecognizedFolder
AccountSetupTests/testRemovedDirectoryCannotBeRegistered
AccountSetupTests/testGuideQuotaPreviewDistinguishesEmptyExhaustedAndUnlimited
AccountConnectionGuideTests/testWelcomeAndCandidateDiscoveryNeverQueryBeforeExplicitSelection
AccountConnectionGuideTests/testThreeServicesVerifyAndRegisterOnceInDisplayOrder
AccountConnectionGuideTests/testPartialQueryAndSaveFailureRetryOnlyFailedAccount
AccountConnectionGuideTests/testCurrentLoginFailureNeverOffersFolderSaveOrDuplicateLogin
AccountConnectionGuideTests/testFailedFolderCanBeSavedExplicitlyWithoutShowingAConnectedAccount
AccountConnectionGuideTests/testPendingOfflineAndRecoveryOnlyRunCurrentSelection
AccountConnectionGuideTests/testStopOrEditWhileWaitingDoesNotResurrectQueuedChecks
AccountConnectionGuideTests/testClosingOrLosingNetworkDuringSecondCheckKeepsFirstSlot
AccountConnectionGuideTests/testDuplicateAndFullSlotsRejectNewChecksWithoutChangingExistingAccounts
AccountSetupWindowTests/testDisplayedWindowPreservesMinimumContentSize
AccountSetupWindowTests/testReopeningWindowPreservesContentSize
InstallationHistoryTests/testFirstRegistrationDateSurvivesReregistrationAndRemovalOfAllAccounts
InstallationHistoryTests/testEmptyAccountMessagesFitPopover
AccountRegistrationTests/testFullSlotsRejectNewAccountWithoutOverwritingExistingAccounts
AccountRegistrationTests/testExplicitRemovalSurvivesRelaunchAndAllowsReconnection
AccountConnectionGuideTests/testFastReconnectWaitsForTheCancelledRequestBeforeRetrying
AccountConnectionGuideTests/testReplacedCandidateCannotSaveAnotherHomeAndRealSlotsSurviveRestart
AccountConnectionGuideTests/testMissingCurrentLoginPromptsForLoginRatherThanAFolder
AccountConnectionGuideTests/testDirectCancellationStopsTheUnderlyingCheck
AccountConnectionGuideTests/testCurrentLoginPickerRejectsWrongFolderAndKeepsSelectionForCorrection
AccountConnectionGuideTests/testCurrentLoginFolderAliasResolvesToTheLoginHome
AccountConnectionGuideTests/testOfflineEditsAreBlockedUntilStopAndQueuedWorkCannotResurrect
AccountConnectionGuideTests/testResultOrderFollowsSavedSlotsAndPartialSuccessAllowsEntry
OfflineDisplayTests/testQueuedOnlineEventWithUnsatisfiedLivePathDoesNotLoseStartupOrRecovery
AccountConnectionGuideTests/testAllFailedSelectionsRemainIndividuallyRetryable
AccountConnectionGuideTests/testMissingLoginFolderUsesCLIInstructionsWithoutQuery
AccountSetupWindowTests/testEscapeOnCompletedGuideClosesWithoutLosingRegistration
AccountConnectionGuideTests/testUnreadableCurrentLoginPreservesFolderError
ServiceMenuTests/testMenuUsesOriginalTemplateAtStatusBarSize
ServiceMenuTests/testMenuPreservesFirstAppearanceOrderAndGroupsAccountsWithoutExposingContent
ServiceMenuTests/testOnlyVerifiedWorkingSessionsHaveActivityAndUnknownOperationsStayGeneric
ServiceMenuTests/testNoConnectionsHiddenAndPendingRequireDifferentActions
SessionActivityMonitorTests/testMenuRejectsOldSnapshotsAfterConnectionOrProviderReplacementAtSamePath
SettingsConsolidationTests/testSettingsProviderBadgesUseExistingDetection
SettingsConsolidationTests/testChangedAccountPathNeedsExplicitResolutionBeforeCommitOrCleanup
SettingsConsolidationTests/testExternalPathChangesPreserveEditedSlotsAndUpdateValidationBaseline
QuotaPresentationTests/testSettingsContentContractKeepsRefreshAndLaunchControlsNamed
QuotaResetNotificationDeliveryTests/testAuthorizationButtonRequestsOnceThenRefreshesWithoutPromptingOrSending
QuotaResetNotificationDeliveryTests/testInFlightNotificationTestIsNotSentTwice
QuotaResetNotificationDeliveryTests/testReadFailureClearsOnDeniedWithoutClearingAnActualRequestFailure
AppReleaseUpdateTests/testExpiredInstallActionRefreshesMetadataWithoutStartingAnInstall
PingModelPreferenceTests/testProtectedModelRoundTripAndRollback
PingModelPreferenceTests/testDefaultsIsolationAndRestrictedSlugs
GeminiDashboardTests/testExplicitModelMustExistInTheFreshGeminiList
GeminiDashboardTests/testPingUsesOnlyAvailableGeminiModelAndChecksLoginOnBothSides
PingModelCatalogTests/testScopedFileCacheCoalescesPreservesGoodListAndRejectsCorruption
AccountTokenFallbackTests/testServerZeroTakesPriorityOverLocalUsage
TokenUsageInformationButtonTests/testInformationButtonPresentsAndDismissesHelpWithoutRefreshingAccount
AccountSetupTests/testSetupViewPreservesMinimumSize
ClaudeQuotaTests/testReinstallWithoutOriginalAndUserChanges
ClaudeQuotaTests/testMissingLegacyCollectorDoesNotBlockQuotaDisplay
ClaudeQuotaTests/testInstallReinstallFailOpenAndRestore
UsageWindowProbeTests/testEmptyAssistantOutputSucceedsWithTurnCompletion
UsageWindowProbeTests/testCompletionCannotOverrideFailedTurnOrProcessExit
UsageWindowProbeTests/testEmptyStreamFails
UsageWindowProbeTests/testCommandBuilderUsesExactReadOnlyLunaContract
UsageWindowProbeTests/testExecutionIsolationContainsAuthLinkMinimalInstructionsAndEmptyWorkingDirectory
UsageWindowProbeTests/testLiveRunnerAddsExecutableDirectoryToRestrictedPath
UsageWindowProbeTests/testUnsupportedCatalogFailsWithoutExecutingProbe
AntigravityTests/testMissingCurrentLoginPathWaitsForConfirmationAcrossRestarts
""".split(),
}

RELEASE = [
    "AppStartupValidatorTests/testPackagedApplicationWhenSupplied",
    "AppUpdateInstallerTests/testPackagedReleaseArchiveWhenProvided",
]

# macOS XCTest의 개별 종료 행만 집계한다. 전체 성공 코드만으로는 생략을 구분할 수 없다.
RESULT = re.compile(
    r"^Test Case '-\[CodexQuotaMonitorTests\.(\w+) (\w+)\]' (passed|skipped|failed)\b"
)


# 메서드와 바로 위의 속성을 함께 비교한다. 본문의 닫는 괄호는 선언과 같은 들여쓰기다.
METHOD = re.compile(
    r"^([ \t]+)(?:@[\w.]+(?:\([^\n]*?\))?\s+)*(?:\w+[ \t]+)*"
    r"func[ \t]+(test\w+)\s*\(\s*\)[^{]*\{"
    r"(?:[^\n]*?\}[ \t]*$|.*?^\1\}[ \t]*$)", re.MULTILINE | re.DOTALL
)


def test_methods(source, path):
    suites = list(re.finditer(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b|^extension\s+(\w+)\b", source, re.M))
    tests = {}
    for method in METHOD.finditer(source):
        suite = next((s for s in reversed(suites) if s.start() < method.start()), None)
        name = (suite[1] or suite[2]) if suite else Path(path).stem
        tests[f"{name}/{method[2]}"] = method[0]
    if len(tests) != len(re.findall(r"\bfunc\s+test\w+\s*\(\s*\)", source)):
        raise ValueError(f"Cannot identify every XCTest method in {path}")
    return tests


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True)


def branch_tests():
    if not (ROOT / ".git").exists():
        return []
    override = os.environ.get("QUOTA_TEST_BASE")
    if override:
        refs = [git("rev-parse", "--verify", "--end-of-options", override + "^{commit}").strip()]
    else:
        refs = git("for-each-ref", "--format=%(refname)", "refs/heads/main", "refs/remotes/origin/main").splitlines()
    if not refs:
        refs = git("tag", "--merged", "HEAD", "--sort=-version:refname", "--list", "[0-9]*.[0-9]*.[0-9]*").splitlines()[:1]
    if not refs:
        print("No main or release base. Comparing to HEAD only. Set QUOTA_TEST_BASE for committed changes.", file=sys.stderr)
    base = git("merge-base", "HEAD", *refs).strip() if refs else "HEAD"
    pattern = "Tests/CodexQuotaMonitorTests/*.swift"
    files = git("diff", "--name-status", "--no-renames", "--diff-filter=AM", "-z", base, "--", pattern)
    fields = files.rstrip("\0").split("\0") if files else []
    changed = dict(zip(fields[1::2], fields[::2]))
    for path in git("ls-files", "--others", "--exclude-standard", "-z", "--", pattern).split("\0"):
        if path:
            changed[path] = "A"
    result = []
    for path, status in changed.items():
        old = test_methods(git("show", f"{base}:{path}"), path) if status == "M" else {}
        current = test_methods((ROOT / path).read_text(), path)
        for test, body in current.items():
            if test not in RELEASE and old.get(test) != body:
                result.append(test)
    return result


def select_tests(version, *, core_only=False, release=False, ci=False):
    if release:
        return RELEASE
    if len(CORE) != 28 or len(set(CORE)) != 28:
        raise ValueError("Expected exactly 28 distinct core tests")
    changes = [] if core_only else CHANGES.get(version, [])
    if not (core_only or ci):
        changes = changes + branch_tests()
    return list(dict.fromkeys(CORE + changes))


def validate_release(source):
    app = Path(os.environ.get("QUOTA_PACKAGED_APP", ""))
    archive = Path(os.environ.get("CODEX_UPDATE_ARCHIVE_SMOKE", ""))
    signature = Path(str(archive) + ".sig")
    version = os.environ.get("CODEX_UPDATE_ARCHIVE_VERSION")
    if not app.is_absolute() or app.suffix != ".app" or not app.is_dir():
        raise ValueError("QUOTA_PACKAGED_APP must point to a real .app using an absolute path")
    if not archive.is_absolute() or archive.suffix != ".zip" or not archive.is_file():
        raise ValueError("CODEX_UPDATE_ARCHIVE_SMOKE must point to a real .zip using an absolute path")
    if not signature.is_file() or signature.stat().st_size != 64:
        raise ValueError(f"Missing or malformed release signature: {signature}")
    if not version or version != source["CFBundleShortVersionString"]:
        raise ValueError("CODEX_UPDATE_ARCHIVE_VERSION must match the source version")
    with (app / "Contents/Info.plist").open("rb") as file:
        bundle = plistlib.load(file)
    for key in ("CFBundleShortVersionString", "CFBundleVersion"):
        if bundle.get(key) != source[key]:
            raise ValueError(f"Release app {key} does not match the source")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)


# A headless CI worker can lack SwiftUI accessibility. Local packaging always requires the click.
GUI_TEST = "TokenUsageInformationButtonTests/testInformationButtonPresentsAndDismissesHelpWithoutRefreshingAccount"
GUI_SKIP = "-[CodexQuotaMonitorTests." + GUI_TEST.replace("/", " ") + "] : Test skipped - 기본 SwiftUI Button 접근성 press 미제공 환경"


def collect_results(lines, *, unavailable=None):
    results = Counter()
    for line in lines:
        print(line, end="", flush=True)
        if unavailable is not None and GUI_SKIP in line:
            unavailable.add(GUI_TEST)
        match = RESULT.match(line)
        if match:
            suite, method, status = match.groups()
            results[(f"{suite}/{method}", status)] += 1
    return results


def run_tests(tests, *, ci=False):
    if not tests or any(not re.fullmatch(r"\w+/test\w+", name) for name in tests):
        raise ValueError("Expected XCTest identifiers in Class/testMethod form")
    if ci:
        # CI 전체 실행의 결과에서 필수 항목만 대조한다. Swift 자체 실패는 pipefail로 전달한다.
        unavailable = set()
        observed = collect_results(sys.stdin, unavailable=unavailable)
        results = Counter({key: count for key, count in observed.items() if key[0] in tests})
        for test in unavailable:
            if len(tests) > 1 and test in tests and results[(test, "skipped")] == 1:
                del results[(test, "skipped")]
                tests = [name for name in tests if name != test]
                print(f"CI accessibility unavailable, local package must verify: {test}")
        code = 0
    else:
        pattern = r"^CodexQuotaMonitorTests\.(" + "|".join(map(re.escape, tests)) + ")$"
        command = ["swift", "test", "--disable-swift-testing", "--filter", pattern]
        print(f"Running {len(tests)} required XCTest cases", flush=True)
        with subprocess.Popen(command, cwd=ROOT, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True) as process:
            results = collect_results(process.stdout)
            code = process.wait()
    expected = Counter((test, "passed") for test in tests)
    if code or results != expected:
        print(f"Swift exit {code}. Missing passes: {list((expected - results).elements())}. "
              f"Unexpected results: {list((results - expected).elements())}", file=sys.stderr)
        return 1
    print(f"Required tests passed: {len(tests)}/{len(tests)}")
    return 0


def main():
    parser = argparse.ArgumentParser(description="Run the required macOS XCTest cases")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--core-only", action="store_true", help="Run just the 28 shared tests")
    mode.add_argument("--release", action="store_true", help="Check a signed release app and archive")
    mode.add_argument("--check-ci", action="store_true", help="Verify required cases in the full Swift test log on stdin")
    parser.add_argument("--list", action="store_true", help="Print selected test IDs without running them")
    args = parser.parse_args()
    with (ROOT / "resource/Info.plist").open("rb") as file:
        source = plistlib.load(file)
    tests = select_tests(source["CFBundleShortVersionString"], core_only=args.core_only, release=args.release, ci=args.check_ci)
    if args.list:
        print(*tests, sep="\n")
        return 0
    if args.release:
        validate_release(source)
    return run_tests(tests, ci=args.check_ci)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        sys.exit(f"Build tests: {error}")
