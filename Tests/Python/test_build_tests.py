"""빌드 검사 도구를 변경할 때만 루트에서 python3 -m unittest Tests.Python.test_build_tests 실행."""
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import plistlib
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from scripts import build_tests as build


class BuildTests(unittest.TestCase):
    """공통·변경 검사 합산과 필수 검사 실패 시 패키징 중단 조건."""

    def test_selection_is_unique_and_version_scoped(self):
        extra = "NewFeatureTests/testRetry"
        with patch.object(build, "branch_tests", return_value=[extra, extra, build.CORE[0]]):
            current = plistlib.loads((build.ROOT / "resource/Info.plist").read_bytes())["CFBundleShortVersionString"]
            expected = list(dict.fromkeys(build.CORE + build.CHANGES[current]))
            self.assertEqual(build.select_tests(current), expected + [extra])
            self.assertEqual(build.select_tests(current, ci=True), expected)
            self.assertEqual(build.select_tests("next"), build.CORE + [extra])
            self.assertEqual(build.select_tests("next", core_only=True), build.CORE)
            self.assertEqual(build.select_tests("next", release=True), build.RELEASE)

    def test_identifies_edited_and_new_tests_without_release_artifacts(self):
        edited = "Tests/CodexQuotaMonitorTests/SampleTests.swift"
        new = "Tests/CodexQuotaMonitorTests/NewTests.swift"
        old_source = """final class SampleTests: XCTestCase {
    func testUnchanged() {}
    @MainActor func testChange() throws {
        XCTAssertTrue(false)
    }
}
"""
        sources = {edited: old_source.replace("false", "true"), new: """final class NewTests: XCTestCase {
    func testNew() {}
}
final class AppStartupValidatorTests: XCTestCase {
    func testPackagedApplicationWhenSupplied() {}
}
"""}
        git_output = ["refs/heads/main\n", "base\n", f"M\0{edited}\0", f"{new}\0", old_source]
        with patch.dict(build.os.environ, {}, clear=True), \
             patch.object(build, "git", side_effect=git_output), \
             patch.object(Path, "exists", return_value=True), \
             patch.object(Path, "read_text", autospec=True, side_effect=lambda path: sources[str(path.relative_to(build.ROOT))]):
            self.assertEqual(build.branch_tests(), ["SampleTests/testChange", "NewTests/testNew"])

    def test_attribute_only_edits_are_included(self):
        path = "ExampleTests.swift"
        method = "    func testValue() {}"
        variants = [method, "    @MainActor\n" + method, "    @available(macOS 14, *)" + method]
        bodies = [build.test_methods(text, path)["ExampleTests/testValue"] for text in variants]
        self.assertEqual(len(set(bodies)), 3)
        with self.assertRaises(ValueError):
            build.test_methods("    func testBroken() {", path)

    def test_ci_allows_optional_skips_but_requires_declared_passes(self):
        required = "Test Case '-[CodexQuotaMonitorTests.ExampleTests testRequired]' passed (0.01 seconds).\n"
        optional = required.replace("testRequired", "testOptional").replace("passed", "skipped")
        for line, expected in ((required, 0), ("", 1), (required.replace("passed", "skipped"), 1), (required * 2, 1)):
            with self.subTest(line=line), patch.object(build.sys, "stdin", StringIO(optional + line)), \
                 redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                self.assertEqual(build.run_tests(["ExampleTests/testRequired"], ci=True), expected)

    def test_gui_skip_requires_the_named_ci_environment_failure(self):
        required = "Test Case '-[CodexQuotaMonitorTests.SampleTests testOther]' passed (0.01 seconds).\n"
        for test, message in build.GUI_REASONS.items():
            name = f"-[CodexQuotaMonitorTests.{test.replace('/', ' ')}]"
            skipped = f"Test Case '{name}' skipped (0.01 seconds).\n"
            reason = f"Fixture.swift:10: {name} : Test skipped - {message}\n"
            for lines, expected in (
                (reason + skipped, 0), (skipped, 1), (reason, 1), (reason + skipped * 2, 1),
                (reason + skipped.replace("skipped", "failed"), 1),
                (reason.replace(name, name + "Other") + skipped, 1),
                (reason.replace(message, message + " changed") + skipped, 1),
            ):
                with self.subTest(lines=lines), patch.object(build.sys, "stdin", StringIO(required + lines)), \
                     redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                    self.assertEqual(build.run_tests(["SampleTests/testOther", test], ci=True), expected)

    def test_headless_toggle_deferral_cannot_replace_all_passes_or_a_local_click(self):
        toggles = [name for name in build.GUI_REASONS if name.startswith("AutomaticResetPingCheckboxTests/")]
        self.assertEqual(len(toggles), 4)
        lines = ""
        for test in toggles:
            name = f"-[CodexQuotaMonitorTests.{test.replace('/', ' ')}]"
            lines += f"{name} : Test skipped - {build.TOGGLE_SKIP}\nTest Case '{name}' skipped (0.01 seconds).\n"
        with patch.object(build.sys, "stdin", StringIO(lines)), redirect_stdout(StringIO()), redirect_stderr(StringIO()):
            self.assertEqual(build.run_tests(toggles, ci=True), 1)
        with patch.object(build.subprocess, "Popen") as popen, redirect_stdout(StringIO()), redirect_stderr(StringIO()):
            process = popen.return_value.__enter__.return_value
            process.stdout = StringIO(lines)
            process.wait.return_value = 0
            self.assertEqual(build.run_tests(toggles), 1)

    def test_exact_passes_are_required_even_if_swift_exits_successfully(self):
        tests = ["SampleTests/testFirst", "SampleTests/testSecond"]
        first = "Test Case '-[CodexQuotaMonitorTests.SampleTests testFirst]' passed (0.01 seconds).\n"
        second = first.replace("testFirst", "testSecond")
        for output, exit_code, expected in (
            (first + second, 0, 0),
            ("", 0, 1),
            (first, 0, 1),
            (first + first, 0, 1),
            (first + second + first, 0, 1),
            (first + second.replace("passed", "skipped"), 0, 1),
            (first + second.replace("passed", "failed"), 0, 1),
            (first + second, 1, 1),
        ):
            with self.subTest(output=output, code=exit_code), patch.object(build.subprocess, "Popen") as popen:
                process = popen.return_value.__enter__.return_value
                process.stdout = StringIO(output)
                process.wait.return_value = exit_code
                with redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                    self.assertEqual(build.run_tests(tests), expected)

    def test_invalid_ids_never_run_a_broad_filter(self):
        for tests in ([], ["ExampleTests/.*"], ["testMissingSuite"], ["Sample/testCase"] * 2):
            with self.subTest(tests=tests), self.assertRaises(ValueError):
                build.run_tests(tests)

    def test_release_requires_real_inputs(self):
        with patch.dict(build.os.environ, {}, clear=True), self.assertRaisesRegex(ValueError, "QUOTA_PACKAGED_APP"):
            build.validate_release({})

    def test_release_requires_signature_and_matching_build_before_codesign(self):
        with TemporaryDirectory(dir=build.ROOT) as root:
            app = Path(root) / "Release.app"
            (app / "Contents").mkdir(parents=True)
            archive = Path(root) / "Release.zip"
            archive.touch()
            source = {"CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1"}
            env = {"QUOTA_PACKAGED_APP": str(app), "CODEX_UPDATE_ARCHIVE_SMOKE": str(archive),
                   "CODEX_UPDATE_ARCHIVE_VERSION": "1.0.0"}
            with patch.dict(build.os.environ, env), patch.object(build.subprocess, "run") as codesign:
                with self.assertRaisesRegex(ValueError, "signature"):
                    build.validate_release(source)
                Path(str(archive) + ".sig").write_bytes(bytes(64))
                (app / "Contents/Info.plist").write_bytes(plistlib.dumps(source))
                with self.assertRaisesRegex(ValueError, "CFBundleVersion"):
                    build.validate_release(dict(source, CFBundleVersion="2"))
                codesign.assert_not_called()
                build.validate_release(source)
                codesign.assert_called_once_with(
                    ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
