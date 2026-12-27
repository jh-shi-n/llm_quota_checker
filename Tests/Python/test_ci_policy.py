"""Exercise the same proof in the Linux gate and on the publishing Mac."""
from copy import deepcopy
from contextlib import redirect_stdout
from io import StringIO
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from scripts import ci_policy as ci

REPO = "example/app"
BASE, TIP, MERGE, TESTED = (c * 40 for c in "abcd")


def jobs():
    return [{"name": platform, "conclusion": "success",
             "steps": [{"name": check, "conclusion": "success"} for check in ci.CHECKS]}
            for platform in ci.PLATFORMS]


def run(event, head, number):
    return {"event": event, "head_sha": head, "head_branch": "main" if event == "push" else "test",
            "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
            "path": ci.WORKFLOW_PATH, "status": "completed", "conclusion": "success",
            "display_title": "PR #8 " + TESTED, "id": number}


class CompatibilityPolicyTests(unittest.TestCase):
    def setUp(self):
        capture = redirect_stdout(StringIO())
        capture.__enter__()
        self.addCleanup(capture.__exit__, None, None, None)
        self.pr = run("pull_request", TIP, 8)
        self.main = run("push", MERGE, 9)
        self.record = {"parents": [{"sha": BASE}, {"sha": TIP}], "tree": {"sha": "1" * 40}}
        self.pull = {"number": 8, "merged_at": "now", "merge_commit_sha": MERGE,
                     "base": {"ref": "main", "repo": {"full_name": REPO}},
                     "head": {"sha": TIP, "repo": {"full_name": REPO}}}
        self.entries = {
            f"git/commits/{MERGE}": self.record,
            f"git/commits/{TESTED}": deepcopy(self.record),
            f"commits/{MERGE}/pulls": [self.pull],
            "actions/runs/8/jobs?per_page=100": {"jobs": jobs()},
            "actions/runs/9/jobs?per_page=100": {"jobs": []},
        }
        for item in (self.pr, self.main):
            path = f"actions/workflows/{ci.WORKFLOW}/runs?event={item['event']}&head_sha={item['head_sha']}&per_page=1"
            self.entries[path] = {"workflow_runs": [item]}

    def api(self, repo, path):
        self.assertEqual(repo, REPO)
        return self.entries[path]

    def test_same_merge_reuses_both_checks_and_mac_verifies_independently(self):
        with patch.object(ci, "api", self.api), patch.object(ci, "git", return_value=BASE), \
                patch.object(ci, "changed_files", return_value=["Sources/Model.swift"]):
            self.assertEqual(ci.route(REPO, "push", MERGE, BASE), "reuse")
            self.assertEqual(ci.verified_main(REPO, MERGE), 8)
            self.pr["status"] = "in_progress"
            with self.assertRaises(ValueError):
                ci.verified_main(REPO, MERGE)
            self.entries["actions/runs/9/jobs?per_page=100"]["jobs"] = jobs()
            self.assertEqual(ci.verified_main(REPO, MERGE), 9)
            self.main["conclusion"] = "failure"
            with self.assertRaises(ValueError):
                ci.verified_main(REPO, MERGE)

    def test_only_later_manual_full_run_on_exact_main_can_recover(self):
        manual = run("workflow_dispatch", MERGE, 10)
        manual.update(head_branch="main", run_started_at="2026-12-27T01:01:00Z")
        self.main["updated_at"] = "2026-12-27T01:00:00Z"
        path = f"actions/workflows/{ci.WORKFLOW}/runs?event=workflow_dispatch&head_sha={MERGE}&per_page=1"
        self.entries[path] = {"workflow_runs": [manual]}
        matrix = self.entries["actions/runs/10/jobs?per_page=100"] = {"jobs": jobs()}
        with patch.object(ci, "api", self.api), patch.object(ci, "git", return_value=BASE), \
                patch.object(ci, "changed_files", return_value=["README.md"]):
            self.assertEqual(ci.verified_main(REPO, MERGE), 10)
            self.main["conclusion"] = "failure"
            self.assertEqual(ci.verified_main(REPO, MERGE), 10)
            for item, key, value in (
                (manual, "head_sha", TIP), (manual, "head_branch", "feature"),
                (manual, "run_started_at", self.main["updated_at"]), (manual, "conclusion", "failure"),
                (matrix, "jobs", jobs()[:1]), (self.main, "status", "queued")
            ):
                with self.subTest(key=key), patch.dict(item, {key: value}), self.assertRaises(ValueError):
                    ci.verified_main(REPO, MERGE)

    def test_missing_or_inconsistent_evidence_requires_full_tests(self):
        checked = self.entries[f"git/commits/{TESTED}"]
        matrix = self.entries["actions/runs/8/jobs?per_page=100"]
        for obj, key, value in (
            (self.pr, "head_sha", MERGE), (self.pr, "status", "queued"),
            (self.pr, "conclusion", "cancelled"), (self.pr, "event", "push"),
            (self.pr, "path", "different"), (self.pr, "display_title", "PR #10 " + TESTED),
            (self.pr, "display_title", None), (self.pr, "head_repository", {"full_name": "fork"}),
            (self.record, "parents", [{"sha": BASE}]), (checked, "tree", {"sha": "other"}),
            (checked, "parents", [{"sha": TIP}, {"sha": BASE}]),
            (self.pull, "merged_at", None), (self.pull["head"], "sha", "different"),
            (self.pull["base"], "ref", "other"), (self.pull["head"], "repo", None),
            (matrix, "jobs", jobs()[:1]), (matrix["jobs"][1], "conclusion", "skipped"),
            (matrix["jobs"][1], "name", "wrong OS"), (matrix["jobs"][0], "steps", []),
            (matrix["jobs"][0]["steps"][0], "conclusion", "skipped"),
        ):
            with self.subTest(key=key, value=value), patch.dict(obj, {key: value}), \
                    patch.object(ci, "api", self.api), patch.object(ci, "changed_files", return_value=["Sources/X"]):
                self.assertEqual(ci.route(REPO, "push", MERGE, BASE), "full")
        with patch.object(ci, "api", side_effect=OSError), patch.object(ci, "changed_files", return_value=["X"]):
            self.assertEqual(ci.route(REPO, "push", MERGE, BASE), "full")

    def test_workflow_bootstrap_manual_event_and_docs_exceptions(self):
        for event, paths, expected in (
            ("pull_request", ["README.en.md", "assets/screenshots/panel.png"], "docs"),
            ("push", ["README.md"], "docs"), ("push", [], "full"),
            ("push", [ci.WORKFLOW_PATH], "full"), ("push", ["scripts/ci_policy.py"], "full"),
            ("workflow_dispatch", ["README.md"], "full"),
            ("pull_request", ["README.md", "Sources/X.swift"], "full"),
            ("pull_request", ["resource/Info.plist"], "full"),
            ("pull_request", ["assets/screenshots/new/app.png"], "full"),
        ):
            with self.subTest(paths=paths), patch.object(ci, "changed_files", return_value=paths), \
                    patch.object(ci, "api") as api:
                self.assertEqual(ci.route(REPO, event, MERGE, BASE), expected)
                api.assert_not_called()
        self.assertEqual(ci.route(REPO, "push", MERGE, "0" * 40), "full")
        with patch.object(ci, "git", return_value="Sources/app.swift\0README.md\0") as git:
            self.assertEqual(ci.route(REPO, "pull_request", MERGE, BASE), "full")
            self.assertIn("--no-renames", git.call_args.args)

    def test_checkout_and_missing_images(self):
        env = {"GITHUB_REPOSITORY": REPO, "GITHUB_EVENT_NAME": "pull_request", "GITHUB_SHA": MERGE,
               "BASE_SHA": BASE}
        with TemporaryDirectory() as directory, patch.object(ci, "ROOT", Path(directory)):
            for guide in ci.GUIDES:
                (ci.ROOT / guide).write_text('<img src="assets/screenshots/missing.png">')
            with self.assertRaises(ValueError):
                ci.validate_guides()
            screen = ci.ROOT / "assets/screenshots/panel.png"
            screen.parent.mkdir(parents=True)
            screen.touch()
            for guide in ci.GUIDES:
                (ci.ROOT / guide).write_text('![App](assets/screenshots/panel.png "Title")')
            output = ci.ROOT / "output"
            env["GITHUB_OUTPUT"] = str(output)
            with patch.dict(os.environ, env), patch.object(ci, "git", return_value=TIP):
                with self.assertRaises(ValueError):
                    ci.main()
            with patch.dict(os.environ, env), patch.object(ci, "git", side_effect=[MERGE, "README.md\0"]):
                ci.main()
            self.assertEqual(output.read_text(), "mode=docs\n")

    def test_workflow_keeps_both_platforms_and_a_read_only_gate(self):
        workflow = (ci.ROOT / ci.WORKFLOW_PATH).read_text()
        for name in ci.PLATFORMS:
            os_name, version = name.split(" / Xcode ")
            self.assertIn(f"os: {os_name}\n            xcode: '{version}'", workflow)
        for step in ci.CHECKS:
            self.assertIn("name: " + step, workflow)
        self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", workflow)
        self.assertIn("format('PR #{0} {1}', github.event.number, github.sha)", workflow)
        self.assertNotIn(": write", workflow)
        self.assertNotIn("pull_request_target:", workflow)
        self.assertNotIn("sign_release.swift", workflow)
