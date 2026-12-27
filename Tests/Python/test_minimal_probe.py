"""Run the minimal Ping contracts against the shipped Swift implementation and a synthetic CLI."""
import unittest

from scripts.build_tests import run_tests


class MinimalProbeTests(unittest.TestCase):
    def check_swift(self, *methods):
        self.assertEqual(run_tests(["UsageWindowProbeTests/" + name for name in methods]), 0)

    def test_empty_completion_and_failures(self):
        self.check_swift("testTurnCompletionRequiresAReplyOrPositiveReturnedUsage",
                         "testCompletionCannotOverrideFailedTurnOrProcessExit",
                         "testEmptyStreamFails")

    def test_catalog_isolation_and_empty_reply(self):
        self.check_swift("testCommandBuilderUsesExactReadOnlyLunaContract",
                         "testExecutionIsolationContainsAuthLinkMinimalInstructionsAndEmptyWorkingDirectory",
                         "testLiveRunnerAddsExecutableDirectoryToRestrictedPath")

    def test_catalog_failure_does_not_fall_back(self):
        self.check_swift("testUnsupportedCatalogFailsWithoutExecutingProbe")
