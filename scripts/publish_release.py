#!/usr/bin/env python3
"""Verify and publish a signed Mac release from the merged main commit.

python3 scripts/publish_release.py X.Y.Z --notes-file RELEASE.md [--publish]
Without --publish, only read the local sources and GitHub state.
"""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

if __package__:
    from . import build_tests, ci_policy as ci
else:
    import build_tests
    import ci_policy as ci

ROOT = ci.ROOT
REPO = "jh-shi-n/llm_quota_checker"
URL = f"https://github.com/{REPO}"
APP = "CodexQuotaChecker.app"


def version_tuple(version):
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", version):
        raise ValueError("Expected a numeric x.y.z version")
    return tuple(map(int, version.split(".")))


def archives(version):
    return [f"{name}-{version}-macos-arm64.zip" for name in ("LLMQuotaChecker", "CodexQuotaChecker")]


def validate_notes(notes, version, build, previous):
    if re.search(r"{{|}}|/Users/|PRIVATE KEY|gh[pousr]_|github_pat_", notes):
        raise ValueError("Remove placeholders or private information from release notes")
    parts = notes.strip().split("\n### ")
    header = f"## Codex Quota Checker {version}\n"
    if (len(parts) < 6 or not parts[0].startswith(header)
            or f"- 앱 버전: `{version}`, 빌드: `{build}`" not in parts[0]
            or "지원 환경:" not in parts[0]
            or [part.split("\n")[0] for part in parts[-4:]] != ["동작 기준", "설치 및 업데이트", "검증", "PR 목록"]
            or any(not section.partition("\n")[2].strip() for section in parts[1:])
            or not re.search(re.escape(URL) + r"/pull/[1-9][0-9]*\)", parts[-1])
            or not notes.strip().endswith(f"**Full Changelog**: {URL}/compare/{previous}...{version}")):
        raise ValueError("Check the version, build, sections, PRs and changelog in the release template")
    for archive in archives(version):
        for name in (archive, archive + ".sig"):
            if f"]({URL}/releases/download/{version}/{name})" not in parts[-3]:
                raise ValueError(f"Missing release link: {name}")


def clean_main():
    if ci.git("branch", "--show-current") != "main" or ci.git("status", "--porcelain", "-uno"):
        raise ValueError("Start from a clean main branch")
    if ci.git("ls-files", "--others", "--exclude-standard", "--",
              "Sources", "Tests", "resource", "scripts", ".github", "Package*"):
        raise ValueError("Untracked build inputs")
    sha = ci.git("rev-parse", "HEAD")
    if ci.api(REPO, "commits/main")["sha"] != sha:
        raise ValueError("Local and remote main differ")
    return sha


def check_target(version, sha, previous):
    if clean_main() != sha or ci.api(REPO, "releases/latest")["tag_name"] != previous:
        raise ValueError("main or the latest release changed")
    refs = ci.api(REPO, "git/matching-refs/tags/" + version)
    if any(ref["ref"] == "refs/tags/" + version for ref in refs):
        raise ValueError("Release tag already exists")
    return ci.verified_main(REPO, sha)


def release_ids(version):
    # The authenticated list includes drafts. Never pick an entry by page position.
    result = subprocess.check_output(["gh", "api", f"repos/{REPO}/releases?per_page=100", "--paginate",
                                      "--jq", f'.[] | select(.tag_name == "{version}") | .id'],
                                     text=True, timeout=90)
    return [int(line) for line in result.splitlines()]


def build_assets(folder, version):
    app = folder / APP
    env = dict(os.environ)
    for key in ("GITHUB_ACTIONS", "QUOTA_FULL_SUITE_PASSED", "QUOTA_TEST_BASE",
                "QUOTA_PACKAGED_APP", "CODEX_UPDATE_ARCHIVE_SMOKE", "CODEX_UPDATE_ARCHIVE_VERSION"):
        env.pop(key, None)
    subprocess.run(["scripts/package_app.sh", "--configuration", "release", "--output", app],
                   cwd=ROOT, env=env, check=True)
    first, second = [folder / name for name in archives(version)]
    subprocess.run(["ditto", "-c", "-k", "--norsrc", "--noextattr", "--noacl", "--keepParent",
                    app, first], cwd=ROOT, check=True)
    shutil.copyfile(first, second)
    files = {}
    for path in (first, second):
        subprocess.run(["swift", "scripts/sign_release.swift", path], cwd=ROOT, check=True)
        env.update(QUOTA_PACKAGED_APP=str(app), CODEX_UPDATE_ARCHIVE_SMOKE=str(path),
                   CODEX_UPDATE_ARCHIVE_VERSION=version)
        subprocess.run([sys.executable, "scripts/build_tests.py", "--release"],
                       cwd=ROOT, env=env, check=True)
        for name in (path.name, path.name + ".sig"):
            files[name] = (folder / name).read_bytes()
    if not files[first.name] or files[first.name] != files[second.name] or any(
            len(files[name + ".sig"]) != 64 for name in archives(version)):
        raise ValueError("Inconsistent compatibility bundle or signature")
    return files


def verify_release(release, version, sha, notes, files, *, draft, download=False):
    if (release["tag_name"] != version or release["target_commitish"] != sha
            or release["name"] != version or release["draft"] is not draft or release["prerelease"]
            or release["body"].replace("\r\n", "\n").strip() != notes.strip()):
        raise ValueError("Release identity or notes changed")
    assets = release["assets"]
    if len(assets) != 4 or {a["name"] for a in assets} != set(files):
        raise ValueError("Expected both ZIPs and both signatures")
    for asset in assets:
        name = asset["name"]
        expected = files[name]
        if (asset["state"] != "uploaded" or asset["size"] != len(expected)
                or asset["digest"] != "sha256:" + hashlib.sha256(expected).hexdigest()
                or (not draft and asset["browser_download_url"] != f"{URL}/releases/download/{version}/{name}")):
            raise ValueError(f"Invalid asset: {name}")
        if download:
            data = subprocess.check_output(["gh", "api", f"repos/{REPO}/releases/assets/{int(asset['id'])}",
                                            "-H", "Accept: application/octet-stream"], timeout=120)
            if data != expected:
                raise ValueError(f"Download differs: {name}")


def publish(folder, version, sha, previous, notes):
    files = build_assets(folder, version)
    body = folder / "notes.md"
    body.write_text(notes)
    if clean_main() != sha:
        raise ValueError("main changed during packaging")
    subprocess.run(["gh", "release", "create", version, "--repo", REPO, "--draft", "--target", sha,
                    "--title", version, "--notes-file", body, *(folder / name for name in files)],
                   check=True, timeout=240)
    ids = release_ids(version)
    if len(ids) != 1:
        raise ValueError("Cannot identify the new draft")
    path = f"releases/{ids[0]}"
    draft = ci.api(REPO, path)
    verify_release(draft, version, sha, notes, files, draft=True, download=True)
    check_target(version, sha, previous)
    verify_release(ci.api(REPO, path), version, sha, notes, files, draft=True)
    print(f"Publishing verified draft {draft['id']} at {sha}", flush=True)
    subprocess.run(["gh", "api", "--method", "PATCH", f"repos/{REPO}/{path}", "-F", "draft=false",
                    "-f", "make_latest=true", "--silent"], check=True, timeout=90)
    latest = ci.api(REPO, "releases/latest")
    tag = ci.api(REPO, "git/ref/tags/" + version)["object"]
    if latest["id"] != draft["id"] or tag["type"] != "commit" or tag["sha"] != sha:
        raise ValueError("Check the published tag and latest release")
    verify_release(latest, version, sha, notes, files, draft=False)
    print(f"Verified {URL}/releases/tag/{version}")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("--notes-file", type=Path, required=True)
    parser.add_argument("--publish", action="store_true", help="Build, sign, verify and publish from this Mac")
    args = parser.parse_args(argv)
    version = args.version
    target = version_tuple(version)
    source = plistlib.loads((ROOT / "resource/Info.plist").read_bytes())
    build = source["CFBundleVersion"]
    if (source["CFBundleShortVersionString"] != version or not re.fullmatch("[1-9][0-9]*", build)
            or version not in build_tests.CHANGES or source["LSMinimumSystemVersion"] != "14.0"):
        raise ValueError("Check the release version, build, minimum OS and version-specific tests")
    if args.publish and (sys.platform != "darwin" or os.getenv("GITHUB_ACTIONS")):
        raise ValueError("Publish only from the signing Mac")
    sha = ci.git("rev-parse", "HEAD")
    latest = ci.api(REPO, "releases/latest")
    previous = latest["tag_name"]
    last_build = re.search(r"빌드: `([0-9]+)`", latest["body"])
    if target <= version_tuple(previous) or not last_build or int(build) <= int(last_build[1]):
        raise ValueError("Expected a newer version and build")
    notes = args.notes_file.read_text()
    validate_notes(notes, version, build, previous)
    if release_ids(version):
        raise ValueError("A draft or release for this version already exists")
    proof = check_target(version, sha, previous)
    print(f"{version} ({build}) at {sha} verified by run {proof}")
    if not args.publish:
        print("Read-only check complete. Use --publish to publish.")
        return
    output = ROOT / ".build"
    output.mkdir(exist_ok=True)
    with TemporaryDirectory(dir=output, prefix="publish-") as temp:
        publish(Path(temp), version, sha, previous, notes)


if __name__ == "__main__":
    try:
        main()
    except ci.PROOF_ERRORS + (plistlib.InvalidFileException,) as error:
        sys.exit(f"Release stopped. Check GitHub before retrying. {error}")
