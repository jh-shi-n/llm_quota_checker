"""Offline release rehearsal. All GitHub, signing and build commands are replaced."""
from contextlib import ExitStack, redirect_stdout
from io import StringIO
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from scripts import publish_release as release

SHA = "a" * 40
VERSION = "1.0.1"
PREVIOUS = "1.0.0"
NAMES = [archive + suffix for archive in release.archives(VERSION) for suffix in ("", ".sig")]


def notes():
    links = "\n".join(f"- [{name}]({release.URL}/releases/download/{VERSION}/{name})" for name in NAMES)
    return f"""## Codex Quota Checker {VERSION}

- 앱 버전: `{VERSION}`, 빌드: `61`
- 지원 환경: Apple Silicon, macOS 14 이상
### 변경
- App
### 동작 기준
- Settings
### 설치 및 업데이트
{links}
### 검증
- Local
### PR 목록
- [#1]({release.URL}/pull/1) Title
**Full Changelog**: {release.URL}/compare/{PREVIOUS}...{VERSION}
"""


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(redirect_stdout(StringIO()))
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.path = self.root / "notes.md"
        self.path.write_text(notes())
        self.source = self.root / "resource/Info.plist"
        self.source.parent.mkdir()
        self.source.write_bytes(plistlib.dumps({"CFBundleVersion": "61", "CFBundleShortVersionString": VERSION,
                                                "LSMinimumSystemVersion": "14.0"}))
        self.args = [VERSION, "--notes-file", str(self.path)]
        self.events, self.files = [], {}
        self.remote = None
        self.problem = ""
        self.branch, self.dirty, self.extra = "main", "", ""
        self.latest = {"tag_name": PREVIOUS, "body": "빌드: `60`"}
        stack.enter_context(patch.object(release, "ROOT", self.root))
        stack.enter_context(patch.dict(release.build_tests.CHANGES, {VERSION: ["Sample/testRequired"]}))
        stack.enter_context(patch.object(release.sys, "platform", "darwin"))
        stack.enter_context(patch.dict(os.environ, {"QUOTA_FULL_SUITE_PASSED": "1", "QUOTA_TEST_BASE": "other",
                                                   "CODEX_UPDATE_ARCHIVE_VERSION": "stale"},
                                       clear=True))
        stack.enter_context(patch.object(release.ci, "api", self.api))
        stack.enter_context(patch.object(release.ci, "git", self.git))
        self.proof = stack.enter_context(patch.object(release.ci, "verified_main", return_value=23))
        stack.enter_context(patch.object(subprocess, "run", self.command))
        stack.enter_context(patch.object(subprocess, "check_output", self.output))

    def git(self, command, *args):
        return {"rev-parse": SHA, "branch": self.branch, "status": self.dirty, "ls-files": self.extra}[command]

    def api(self, repo, path):
        self.assertEqual(repo, release.REPO)
        if self.problem == "api":
            raise OSError("no connection")
        if path == "releases/latest":
            return self.latest
        if path == "commits/main":
            stale = self.problem == "stale" or (self.problem == "moved" and self.remote is not None)
            return {"sha": "b" * 40 if stale else SHA}
        if path == "git/matching-refs/tags/" + VERSION:
            return [{"ref": "refs/tags/" + VERSION}] if self.problem == "tag" else []
        if path == "releases/42":
            if self.problem == "changed" and "download" in self.events:
                self.remote["body"] = "edited"
            return self.remote
        if path == "git/ref/tags/" + VERSION:
            return {"object": {"type": "commit", "sha": SHA}}
        self.fail(path)

    def output(self, args, **kwargs):
        self.assertEqual(args[:2], ["gh", "api"])
        if "--paginate" in args:
            self.assertIn(f'select(.tag_name == "{VERSION}")', args[-1])
            if self.problem == "multiple" and self.remote:
                return "41\n42\n"
            return "42\n" if self.problem == "draft" or self.remote else ""
        self.assertIn("Accept: application/octet-stream", args)
        idx = int(args[2].split("/")[-1])
        self.events.append("download")
        return b"unexpected" if self.problem == "download" else self.files[NAMES[idx]]

    def command(self, args, **kwargs):
        self.assertTrue(kwargs["check"])
        if args[0] == "scripts/package_app.sh":
            self.events.append("package")
            self.assertNotIn("QUOTA_FULL_SUITE_PASSED", kwargs["env"])
            self.assertNotIn("QUOTA_TEST_BASE", kwargs["env"])
            self.assertNotIn("CODEX_UPDATE_ARCHIVE_VERSION", kwargs["env"])
            self.assertIn(self.root / ".build", args[-1].parents)
        elif args[0] == "ditto":
            args[-1].write_bytes(b"verified archive")
        elif args[:2] == ["swift", "scripts/sign_release.swift"]:
            self.events.append("sign")
            if self.problem == "sign":
                raise subprocess.CalledProcessError(1, args)
            path = args[-1]
            Path(str(path) + ".sig").write_bytes(bytes(3 if self.problem == "signature" else 64))
        elif args[1:] == ["scripts/build_tests.py", "--release"]:
            self.events.append("smoke")
            self.assertEqual(kwargs["env"]["CODEX_UPDATE_ARCHIVE_VERSION"], VERSION)
            if self.problem == "smoke":
                raise subprocess.CalledProcessError(1, args)
        elif args[:3] == ["gh", "release", "create"]:
            self.events.append("draft")
            self.assertIn("--draft", args)
            self.assertEqual(args[args.index("--target") + 1], SHA)
            self.assertNotIn("--clobber", args)
            self.assertEqual([path.name for path in args[-4:]], NAMES)
            if self.problem == "upload":
                raise subprocess.CalledProcessError(1, args)
            self.files = {path.name: path.read_bytes() for path in args[-4:]}
            self.assertEqual(self.files[NAMES[0]], self.files[NAMES[2]])
            assets = [{"name": name, "size": len(data), "state": "uploaded", "id": idx,
                       "digest": "sha256:" + hashlib.sha256(data).hexdigest(),
                       "browser_download_url": f"{release.URL}/releases/download/{VERSION}/{name}"}
                      for idx, (name, data) in enumerate(self.files.items())]
            self.remote = {"tag_name": VERSION, "target_commitish": SHA, "draft": True, "id": 42,
                           "name": VERSION, "body": args[args.index("--notes-file") + 1].read_text(),
                           "assets": assets, "prerelease": False}
            if self.problem == "missing":
                assets.pop()
            if self.problem == "digest":
                assets[-1]["digest"] = "bad"
        elif args[:4] == ["gh", "api", "--method", "PATCH"]:
            self.events.append("publish")
            self.assertIn("draft=false", args)
            self.assertIn("make_latest=true", args)
            self.assertEqual(args[4], f"repos/{release.REPO}/releases/42")
            self.remote["draft"] = False
            self.latest = self.remote
            if self.problem == "post":
                self.latest["assets"][0]["state"] = "failed"
        else:
            self.fail(args)

    def test_read_only_by_default_then_explicit_publication(self):
        release.main(self.args)
        self.assertEqual(self.events, [])
        release.main(self.args + ["--publish"])
        self.assertEqual(self.events, ["package", "sign", "smoke", "sign", "smoke", "draft",
                                       "download", "download", "download", "download", "publish"])
        self.assertEqual(self.proof.call_count, 3)
        self.assertFalse(list((self.root / ".build").iterdir()))

    def test_invalid_notes_versions_or_worktrees_cannot_publish(self):
        for version in ("0.9", "v1.0.0", "01.0.1", "1.0.1_test", "1.0.2"):
            with self.subTest(version=version), self.assertRaises(ValueError):
                release.main([version, *self.args[1:], "--publish"])
        for bad in ("", notes().replace("61", "62"), notes().replace("설치 및 업데이트", "setup"),
                    notes().replace(NAMES[2], "bad"), notes().replace("Local", "{{test}}")):
            self.path.write_text(bad)
            with self.assertRaises(ValueError):
                release.main(self.args + ["--publish"])
        self.path.write_text(notes())
        for key, value in (("branch", "test"), ("dirty", "M Swift"), ("extra", "new.swift")):
            with patch.object(self, key, value), self.assertRaises(ValueError):
                release.main(self.args + ["--publish"])
        with patch.dict(self.latest, {"body": "빌드: `61`"}), self.assertRaises(ValueError):
            release.main(self.args + ["--publish"])
        with patch.dict(os.environ, {"GITHUB_ACTIONS": "true"}), self.assertRaises(ValueError):
            release.main(self.args + ["--publish"])
        self.proof.side_effect = ValueError("missing proof")
        with self.assertRaises(ValueError):
            release.main(self.args + ["--publish"])
        self.assertEqual(self.events, [])

    def test_publication_stops_before_patch_on_failure(self):
        for problem in ("api", "tag", "draft", "stale", "sign", "signature", "smoke", "upload", "digest",
                        "missing", "multiple", "download", "moved", "changed"):
            self.problem, self.remote = problem, None
            self.events.clear()
            with self.subTest(problem=problem), self.assertRaises((OSError, ValueError, subprocess.CalledProcessError)):
                release.main(self.args + ["--publish"])
            self.assertNotIn("publish", self.events)

    def test_post_publish_failure_is_reported_without_retry(self):
        self.problem = "post"
        with self.assertRaisesRegex(ValueError, "Invalid asset"):
            release.main(self.args + ["--publish"])
        self.assertEqual(self.events.count("publish"), 1)
