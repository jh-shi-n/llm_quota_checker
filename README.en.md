# LLM Quota Checker

> **[2026-10-31]** In accordance with Codex's policy on using multiple paid accounts on a single device, registering multiple accounts for the same service in this app is not recommended.

[KOR](README.md) | **ENG**

- Connect up to four Codex and Claude accounts in total, in any combination
- View connected accounts' quotas, session activity, and token usage in the macOS menu bar and notch
- An unofficial, independent app built with Codex/Claude
- App version **0.7.2** · Build **44** · [Latest stable release](https://github.com/jh-shi-n/llm_quota_checker/releases/latest) · [All releases](https://github.com/jh-shi-n/llm_quota_checker/releases)

## Quota display and Codex reset checks in 0.7.2

- Account details for Codex and Claude show the five-hour quota on the left and the weekly quota on the right. Missing values appear as “—”. Model-specific weekly limits appear below.
- Claude now shows the remaining percentage even when the CLI omits the reset time. Countdowns and reset alerts require a reported time.
- For Codex accounts with only a weekly limit, **Set time** (`시간 설정`) finishes as soon as the weekly reset time is confirmed. The request consumes quota to start a usage window. An existing reset time may stay the same.

## Claude usage fix in 0.7.1

The app now reads the elapsed time and day counters in Claude Code 2.1.346 `/usage` responses without rejecting valid quotas. Earlier formats still work. If a refresh fails, the account details show the reason near the top.

## What's new in 0.7.0

- **Account connections** — Each slot from C1 to C4 remembers its provider and folder. Replacing a folder clears the slot name and cached data. You can save a folder before installing the CLI or signing in. The app checks the connection on the next refresh.
- **Quota windows** — Account details distinguish account limits from model-specific weekly limits.
- **Reset alerts** — In **Settings → Quota** (`할당량`), choose a refresh interval and reminder time. Even with periodic refresh off, the app checks quotas at launch, on wake, and at confirmed reset times. Windows that reset together share one refresh per account.
- **Codex Ping** — Choose the latest Luna model automatically or specify a model in the same tab. Automatic Ping applies to all connected Codex accounts and consumes quota.

On first launch, the app migrates your settings. It stores settings in `config.json` and cached data in `app.sqlite` under `~/Library/Application Support/CodexQuotaMonitor/`. It backs up existing v2 settings to `config.v2.backup.json`. To remove files left by the earlier Claude collector, choose `이전 버전 파일 정리` in Settings and confirm the listed changes.

## Screenshots

- Screenshots use sample accounts and usage data. Available fields depend on the provider and plan.

### Menu bar and notch account display

- Choose a slot style: ring, number + horizontal bars, number + vertical bars, or stacked numbers

<img src="assets/screenshots/quota-cluster.png" alt="Codex and Claude slots showing remaining five-hour and weekly quotas in four styles" width="424">

### Account details

- Quotas by window, a 24-week token usage grid, session activity, and reset-time controls

<img src="assets/screenshots/account-detail.png" alt="Account details showing quota rings and the token usage contribution grid" width="640">

### Settings

<img src="assets/screenshots/settings.png" alt="Accounts settings tab for per-slot account folders, visibility, names, and order" width="560">

## Features

| Feature | Description |
|---|---|
| Quota monitoring | Remaining short-term, account-wide weekly, and per-model quotas, reset times, and countdowns |
| Account management | Set names, visibility, and order. Hidden accounts still receive quota checks and reset alerts. |
| Token usage | Weekly bar or line charts, or a 24-week contribution grid; lifetime and peak daily totals |
| Usage information | Click `(i)` beside the token usage heading for calculation rules and query status |
| Session activity | Recent CLI sessions and subagent activity from the connected account |
| Reset times and notifications | Check whether quota times are fixed; advance, scheduled reset, and schedule-change notifications |
| Reset credits | On supported Codex accounts, view remaining credits and expiration dates, then confirm before spending a credit |
| Service status and updates | View OpenAI and Claude service status; install updates and restart from the app |

### Token usage rules

- Dates use UTC, with missing data distinct from zero
- Shows the last 12 months by default; change it with the date range setting
- Codex
  - Earlier dates: server-provided history
  - Today: server value first; local records from the connected account folder when it is zero or unavailable
- Claude
  - Aggregated from the connected folder's Stats cache and session records
  - Excludes web usage, other devices, and account-wide server statistics
  - Switching accounts in the same folder may include the previous account's records

### Notes

- Reset-time checks may consume usage
- Notifications depend on macOS notification permissions and system settings

## Requirements

- macOS 14 or later
- Install and sign in to the CLI for each provider you connect: Codex CLI or Claude Code CLI (both are required for a mixed setup)
- Release ZIPs target Apple Silicon (arm64); Intel Macs require a source build

## Installation

1. Download `LLMQuotaChecker-<version>-macos-arm64.zip` from the [latest release](https://github.com/jh-shi-n/llm_quota_checker/releases/latest).
2. Extract it, move `CodexQuotaChecker.app` to `/Applications`, and launch it.
3. If macOS blocks the first launch, verify the source and allow it under **System Settings → Privacy & Security → Open Anyway**.
4. In the app's connection guide, select the signed-in Codex or Claude account folder and check the connection.

- Codex account folder: `CODEX_HOME`, or `~/.codex` when unset
- Claude account folder: `CLAUDE_CONFIG_DIR`, or `~/.claude` when unset
- Ad-hoc signed; Developer ID signing and notarization are not included. See [Apple's first-launch guide](https://support.apple.com/en-us/102445).
- For in-app updates, choose **App Settings → App Update → Check for Updates → Install Update and Restart** (buttons currently shown in Korean). The updater verifies the `.zip.sig` signature published alongside the ZIP. For manual-only releases, follow the installation instructions in the release notes.

- App display name: **LLM Quota Checker**. The `CodexQuotaChecker.app` filename and internal identifiers are retained for compatibility with existing in-app updates, settings, and usage data.
- Release ZIPs use `LLMQuotaChecker-<version>-macos-arm64.zip`; a `CodexQuotaChecker-...zip` compatibility copy is also provided for earlier clients.
- Apps from before the repository rename (0.6.4 and earlier) may fail update checks because they validate the previous repository URL. Version 0.6.5 supports both current and previous URLs.

### Build from source

- Requires a toolchain supporting Swift tools 6.0 and the macOS SDK
- The packaging script checks module dependencies, bundles the executable, icon, and resources, then applies an ad-hoc signature.

```bash
git clone https://github.com/jh-shi-n/llm_quota_checker.git
cd llm_quota_checker
scripts/package_app.sh --output "$PWD/dist" --configuration release
open "$PWD/dist/CodexQuotaChecker.app"
```

## Usage

- **Register local LLM service folders:** add Codex (`~/.codex`) and Claude (`~/.claude`) account folders in the connection guide or settings
- **View usage:** click a slot to see the connected service's quotas, token usage, and session activity
- The notch shows up to two remaining percentages. When a short-term quota is available, it appears alongside the lowest weekly percentage. Otherwise, the notch can show both the account-wide weekly quota and a model's weekly quota.
- The scheduled reset alert reports the refresh result, including whether the refresh failed or the provider has yet to report a new reset time.

## License

- [MIT](LICENSE)
