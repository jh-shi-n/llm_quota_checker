# LLM Quota Checker

Check **remaining quotas and reset times for Codex, Claude, and Gemini** from the macOS menu bar or notch. Click an account to see its quota windows, token usage, and recent CLI sessions. LLM Quota Checker is an unofficial app.

[Download the latest release](https://github.com/jh-shi-n/llm_quota_checker/releases/latest) · [한국어](README.md) · [MIT license](LICENSE)

<img src="assets/screenshots/quota-cluster.png" alt="Four notch styles showing rings, numbers with horizontal bars, numbers with vertical bars, and stacked numbers" width="424">

## Installation

Requires **macOS 14 or later**. The release ZIP is for Apple silicon. On an Intel Mac, [build from source](#build-from-source).

1. Download `LLMQuotaChecker-<version>-macos-arm64.zip` from the [latest release](https://github.com/jh-shi-n/llm_quota_checker/releases/latest).
2. Unzip the file, move `CodexQuotaChecker.app` to `/Applications`, and open it. The app appears as **LLM Quota Checker**.
3. Sign in to the CLI for each service you want to use, then connect your accounts in the app.

The release build uses an ad hoc signature and has neither a Developer ID signature nor Apple notarization. If macOS blocks the first launch, verify the download source and follow [Apple’s guide to opening apps](https://support.apple.com/en-us/102445).

## Connect accounts

You can connect up to four accounts across all three services. On first launch, follow the setup guide. To add another account, open **Settings → Accounts → Account setup** (설정 → 계정 → 계정 연결 가이드).

| Service | CLI | How to connect |
|---|---|---|
| Codex | Codex CLI | Select the folder specified by `CODEX_HOME`. The default is `~/.codex`. |
| Claude | Claude Code | Select the folder specified by `CLAUDE_CONFIG_DIR`. The default is `~/.claude`. |
| Gemini | Antigravity CLI | Run `agy login`, then select **Gemini · 현재 agy 로그인 연결** to connect the current login. Only one Gemini account can be connected at a time. |

For Codex and Claude, select the folder and click **Check connection** (연결 확인). For Gemini, the check starts automatically. Once you see the sign-in status and quota, click **Connect this account** (이 계정 연결).

> We recommend using only one paid account per service on each device. Check each service’s terms of use.

<details>
<summary>Change account names, visibility, and display order</summary>

In **Settings → Accounts**, edit names, show or hide accounts, and drag the handles to reorder them. Click **Apply names** (이름 적용) or press Enter to save name changes. Hidden accounts still receive quota checks and reset alerts.

<img src="assets/screenshots/settings.png" alt="Accounts tab showing account folders, names, visibility, and display order" width="560">

</details>

## Check quotas and sessions

Click an account in the menu bar or notch to open its details. Click **Refresh** (새로고침) in the upper right to update that account’s quotas and token usage.

- **Quota windows** — The five-hour quota appears on the left and the weekly quota on the right. A dash (`—`) indicates unavailable data. Weekly limits for individual models appear below.
- **Notch display** — In **Settings → Display** (설정 → 표시), choose a display style and set each slot to zero, one, or two decimal places. Rounding affects only the displayed values. Reset detection uses the original values.
- **Linked CLIs** — In **Settings → Display → Active sessions**, turn on **Show linked CLIs** (연결된 CLI 표시). While account details are open, running child CLIs appear under their parent session. This feature uses session IDs and process relationships without collecting command arguments or conversation content.

<details>
<summary>Account details preview</summary>

<img src="assets/screenshots/account-detail.png" alt="Account details showing quota windows and a grid of token usage over the last 24 weeks" width="640">

</details>

### Reset alerts and automatic Ping

In **Settings → Quota** (설정 → 할당량), choose a refresh interval and how far in advance to receive reset alerts. Even with periodic refresh off, the app checks quotas at launch, when your Mac wakes, and at confirmed reset times. Allow notifications for the app in macOS to receive alerts.

- **Set time** (시간 설정) and **Automatic Ping after reset** (초기화 후 자동 Ping) send model requests that consume quota. The service determines the reset time. Routine Gemini quota checks use `agy usage --json` without calling a model.
- Automatic Ping applies to all connected Codex accounts. For Gemini, it uses a lightweight model under the current login. The app skips automatic Ping unless it can confirm that more than 10% of the weekly quota remains.
- On supported Codex accounts, you can see how many reset credits remain and when they expire. Spending a credit requires confirmation and cannot be undone.

### How token usage is counted

The app groups usage by UTC date. Choose a weekly chart or a grid covering the last 24 weeks. Click the info button next to token usage to see how the app calculates totals and whether the latest lookup succeeded.

| Service | What counts |
|---|---|
| Codex | The app uses server records first. If today’s total is zero or unavailable, it uses today’s local records from the connected folder. |
| Claude | The app combines cached statistics and session records from the connected Claude folder. |
| Gemini | The app counts only Gemini model activity recorded by Antigravity CLI on this Mac. It excludes Claude and GPT model usage. |

Local totals for Claude and Gemini exclude web activity and usage on other devices. If you switch accounts in the same folder, the totals may include records from the previous account.

## Settings, cached data, and updates

- **Storage** — The app stores settings in `config.json` and cached data in `app.sqlite` under `~/Library/Application Support/CodexQuotaMonitor/`.
- **Gemini quotas** — On launch, the app restores cached quotas only after confirming that the current `agy` login matches the saved account. If you start offline, the app waits for that check before displaying quotas.
- **App updates** — Open **Settings → General → App Update** (설정 → 일반 → 앱 업데이트) and click **Check for Updates** (업데이트 확인). When you click **Install Update and Restart** (업데이트 설치 후 재실행), the app verifies the ZIP against its detached signature (`.zip.sig`), installs the update, and restarts.

## Build from source

You’ll need a Swift 6.0-compatible toolchain, the macOS SDK, and Python 3. The packaging script checks module dependencies and runs the required tests. It then bundles the executable, icon, and resources and applies an ad hoc signature.

```bash
git clone https://github.com/jh-shi-n/llm_quota_checker.git
cd llm_quota_checker
scripts/package_app.sh --output "$PWD/dist" --configuration release
open "$PWD/dist/CodexQuotaChecker.app"
```
