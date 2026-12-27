#!/usr/bin/env python3
"""Route compatibility checks and verify their GitHub record before local publication."""
import json
import os
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = "macos-compatibility.yml"
WORKFLOW_PATH = ".github/workflows/" + WORKFLOW
PLATFORMS = ("macos-15 / Xcode 16.4", "macos-26 / Xcode 26.5")
CHECKS = ("Run tests", "Package and verify release app", "Verify app startup")
GUIDES = ("README.md", "README.en.md")
SHA = re.compile(r"[0-9a-f]{40}")
PROOF_ERRORS = (KeyError, TypeError, ValueError, IndexError, AttributeError, OSError, subprocess.SubprocessError)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True, timeout=30).rstrip("\n")


def api(repo, path):
    return json.loads(subprocess.check_output(
        ["gh", "api", f"repos/{repo}/{path}"], cwd=ROOT, timeout=30))


def docs_only(paths):
    return bool(paths) and all(p in GUIDES or re.fullmatch(r"assets/screenshots/[^/]+\.png", p)
                               for p in paths)


def validate_guides():
    for name in GUIDES:
        text = (ROOT / name).read_text()
        images = re.findall(r"""\bsrc=["'](assets/screenshots/[^"']+)["']""", text)
        images += re.findall(r"!\[[^\]]*\]\((assets/screenshots/[^\s)]+)", text)
        for src in images:
            if not docs_only([src]) or not (ROOT / src).is_file() or (ROOT / src).is_symlink():
                raise ValueError(f"Missing or invalid screenshot referenced by {name}: {src}")


def passed_matrix(repo, run):
    """A skipped matrix can never serve as a source of validation."""
    if run["status"] != "completed" or run["conclusion"] != "success":
        return False
    jobs = api(repo, f"actions/runs/{int(run['id'])}/jobs?per_page=100")["jobs"]
    for platform in PLATFORMS:
        match = [job for job in jobs if job["name"] == platform]
        if len(match) != 1 or match[0]["conclusion"] != "success":
            return False
        for name in CHECKS:
            if [s["conclusion"] for s in match[0]["steps"] if s["name"] == name] != ["success"]:
                return False
    return True


def latest_run(repo, event, sha):
    """Use the most recent run for this workflow, repository, event and head."""
    if not SHA.fullmatch(sha):
        raise ValueError("Invalid commit")
    runs = api(repo, f"actions/workflows/{WORKFLOW}/runs?event={event}&head_sha={sha}&per_page=1")
    run = runs["workflow_runs"][0]
    if (run["event"] != event or run["head_sha"] != sha or run["path"] != WORKFLOW_PATH
            or run["repository"]["full_name"] != repo or run["head_repository"]["full_name"] != repo):
        raise ValueError("Inconsistent GitHub run identity")
    return run


def tested_pr(repo, sha, base, changes):
    """A PR run's head_sha is its branch tip. Its trusted run name records the tested merge."""
    if not changes or any(p.startswith(".github/") or p == "scripts/ci_policy.py" for p in changes):
        return None
    merged = api(repo, f"git/commits/{sha}")
    parents = [p["sha"] for p in merged["parents"]]
    if len(parents) != 2 or parents[0] != base:
        return None
    prs = api(repo, f"commits/{sha}/pulls")
    matches = [p for p in prs if p.get("merged_at") and p["merge_commit_sha"] == sha
               and p["base"]["ref"] == "main" and p["base"]["repo"]["full_name"] == repo
               and p["head"]["repo"]["full_name"] == repo and p["head"]["sha"] == parents[1]]
    if len(matches) != 1:
        return None
    run = latest_run(repo, "pull_request", parents[1])
    title = re.fullmatch(r"PR #(\d+) ([0-9a-f]{40})", run["display_title"])
    if not title or int(title[1]) != matches[0]["number"]:
        return None
    tested = api(repo, f"git/commits/{title[2]}")
    if ([p["sha"] for p in tested["parents"]] != parents
            or tested["tree"]["sha"] != merged["tree"]["sha"]):
        return None
    return run["id"] if passed_matrix(repo, run) else None


def changed_files(base, sha):
    if not SHA.fullmatch(base) or not SHA.fullmatch(sha) or base == "0" * 40:
        raise ValueError("No comparable Git commits")
    raw = git("diff", "--no-ext-diff", "--name-only", "--no-renames", "-z", base, sha, "--")
    return raw.rstrip("\0").split("\0") if raw else []


def verified_main(repo, sha):
    """Independently recheck the main run and its evidence before publishing."""
    run = latest_run(repo, "push", sha)
    if run["head_branch"] != "main" or run["status"] != "completed":
        raise ValueError("Wait for the main workflow to finish")
    if passed_matrix(repo, run):
        return run["id"]
    if run["conclusion"] == "success":
        base = git("rev-parse", sha + "^1")
        changes = changed_files(base, sha)
        try:
            if not docs_only(changes) and (proof := tested_pr(repo, sha, base, changes)):
                return proof
        except PROOF_ERRORS:
            pass
    # A fresh manual full run on this exact main commit can restore unavailable evidence.
    try:
        manual = latest_run(repo, "workflow_dispatch", sha)
        if (manual["head_branch"] == "main" and manual["run_started_at"] > run["updated_at"]
                and passed_matrix(repo, manual)):
            return manual["id"]
    except PROOF_ERRORS:
        pass
    raise ValueError("Run the full compatibility workflow on this main commit before publishing")


def route(repo, event, sha, base):
    if event not in ("pull_request", "push"):
        return "full"
    try:
        paths = changed_files(base, sha)
        if docs_only(paths):
            return "docs"
        if event == "push" and paths:
            proof = tested_pr(repo, sha, base, paths)
            if proof:
                print(f"Verified matching PR merge in Actions run {proof}")
                return "reuse"
    except PROOF_ERRORS as error:
        print(f"Unable to establish prior checks ({type(error).__name__}). Running both platforms.")
    return "full"


def main():
    if git("rev-parse", "HEAD") != os.environ["GITHUB_SHA"]:
        raise ValueError("Checkout does not match the workflow commit")
    validate_guides()
    mode = route(os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_EVENT_NAME"],
                 os.environ["GITHUB_SHA"], os.getenv("BASE_SHA", ""))
    print("Compatibility checks:", mode)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print(f"mode={mode}", file=output)


if __name__ == "__main__":
    main()
