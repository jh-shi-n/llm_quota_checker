# LLM Quota Checker

Check **remaining quotas and reset times for Codex, Claude, and Gemini** in the macOS menu bar.<br>
Click an account to see token usage and recent CLI activity.

[Download the app](https://github.com/jh-shi-n/llm_quota_checker/releases/latest) · [한국어](README.md) · [MIT license](LICENSE)

<img src="assets/screenshots/quota-cluster.png" width="424" alt="Four notch styles with rings, horizontal bars, vertical bars, or stacked numbers">

This unofficial app has a Korean interface. The screenshots use sample accounts.

## Install the app

- **Operating system** — macOS 14 or later
- **Release ZIP** — Apple silicon Macs
- **Intel Macs** — [Build from source](#build-from-source)

1. Download `LLMQuotaChecker-<version>-macos-arm64.zip` from the [latest release](https://github.com/jh-shi-n/llm_quota_checker/releases/latest).
2. Unzip the file.
3. Move `CodexQuotaChecker.app` to **Applications** (`/Applications`).
4. Open **LLM Quota Checker** in Applications.

The app uses an ad hoc signature. It has no Developer ID signature or Apple notarization.<br>
If macOS blocks the app, verify the download source. See [Apple’s guide to opening apps](https://support.apple.com/en-us/102445).

## Connect accounts

### 1. Sign in to each service

Install the command-line tool (CLI) for each service you use.<br>
Sign in through each CLI. For Gemini, run `agy login` in Terminal.

| CLI installation guide | Account folder |
|---|---|
| [Codex CLI](https://developers.openai.com/codex/cli) | `~/.codex` or the folder set in `CODEX_HOME` |
| [Claude Code](https://code.claude.com/docs/en/quickstart) | `~/.claude` or the folder set in `CLAUDE_CONFIG_DIR` |
| [Antigravity CLI](https://antigravity.google/docs/getting-started/?app=antigravity&tab=cli) (Gemini) | `~/.gemini/antigravity-cli` |

- Connect up to **four accounts** across all services.
- Gemini supports one account at a time. It uses the current `agy` login.
- For Gemini, select the folder for the current login. Selecting another folder cannot switch accounts.
- Check the service terms before you use multiple paid accounts for one service.

### 2. Select and connect accounts

1. Click **Select accounts** (계정 선택하기) on the first screen.
2. Select one or more checkboxes.
3. Check the folder for each account.
4. If a path is incorrect, click **Choose folder** (폴더 선택) in that row.
5. Click **Connect selected accounts** (선택한 계정 연결).
6. Check for **Connected** (연결 완료) beside each account.
7. Click **Get started** (시작하기).

The app checks the selected accounts one at a time, from top to bottom.

<img src="assets/screenshots/account-selection.png" width="580" alt="Checkboxes and folder buttons for three services above the Connect selected accounts button">

<details>
<summary>First screen and CLI installation links</summary>

<img src="assets/screenshots/setup-guide.png" width="560" alt="Setup guide with supported services and the Select accounts button">

</details>

### 3. Resolve connection problems

| Situation | Action |
|---|---|
| You clicked **Later** (나중에) or closed the guide | Click the menu bar icon → **Connect accounts** (계정 연결). |
| A connection failed | Check the CLI login and folder. Click **Reconnect** (다시 연결) in the failed row. |
| Only some accounts connected | Retry the failed accounts or start with the connected accounts. |
| You need a second folder for a service | Click **Add account folder** (계정 폴더 추가) → Codex or Claude. |
| A folder needs confirmation | Select **Settings → Accounts → Confirm service** (설정 → 계정 → 서비스 확인). |
| All accounts are hidden | Click the menu bar icon → **Open settings → Accounts** (설정 열기 → 계정). Select the accounts to show. |

For Codex and Claude, click **Save folder only** (폴더만 저장) if available to defer the check.<br>
The app saves the folder and checks the quota on the next refresh.

## Check quotas and activity

- **Menu bar icon** — See accounts, automatic Ping status, and active tasks by service.
- **Account indicator** — Click it to see remaining quotas, reset times, and active sessions.
- **Refresh** (새로고침) — Check quotas and token usage again for that account.
- **Quota periods** — Check the five-hour and weekly limits separately. If the service reports only a weekly limit, only the weekly value appears.
- **Dash** (`—`) — The service did not supply a value or the app has yet to retrieve it.

<img src="assets/screenshots/service-menu.png" width="340" alt="Menu bar panel with accounts, activity, and automatic Ping status for Codex, Claude, and Gemini">

<details>
<summary>Account details and token counts</summary>

<img src="assets/screenshots/account-detail.png" width="640" alt="Codex account with five-hour and weekly quotas, 24 weeks of token usage, and an active session">

The app groups tokens by UTC date. Click the info button beside **Account token usage** (계정 토큰 사용량) to see the source.

| Service | Source |
|---|---|
| Codex | Server totals include zero. When today's value is missing, a separate folder total may include previous logins. It is excluded from account charts and totals. |
| Claude | Cached statistics and session records in the connected folder. |
| Gemini | Gemini model activity recorded by Antigravity CLI on this Mac. |

The app prioritizes daily account token counts when available. It never converts quota percentages into tokens.<br>
For Claude, save a folder without signing in. Completed days from the statistics cache take priority. Session records fill missing days.<br>
For Gemini, the app uses the full transcript only if the compact file is missing or empty. It never sums both copies.<br>
Local totals for Claude and Gemini exclude web activity and usage on other devices.<br>
For signed-in Claude and Gemini, the app estimates usage between checks that confirm the same login within 15 minutes.
It reports unclassified tokens separately, including records before the first check or between launches. Changes away from and back to a login between checks can go undetected.
For a UTC day spanning multiple logins, Claude uses session records and leaves any unexplained excess in the daily cache unclassified. Folder-only totals include all local users.

</details>

## Settings

Click the menu bar icon. Select **Open settings** (설정 열기).

| Tab | Controls |
|---|---|
| **General** (일반) | App updates, launch at login |
| **Accounts** (계정) | Setup guide, folders, visibility, names, display order |
| **Quota** (할당량) | Refresh interval, reset alerts, Ping settings and models by service |
| **Display** (표시) | Notch style, decimal places, token chart, linked CLIs |
| **Notifications** (알림) | Permissions, test notification, activity notification duration |

<details>
<summary>Manage folders and display options</summary>

**Settings → Accounts** (설정 → 계정)

- To add an account, click **Account setup guide** (계정 연결 가이드).
- Enter a name. Click **Apply names** (이름 적용).
- Drag the handle on the right to move an account.
- Hidden accounts still receive quota checks and reset alerts.
- After you select a folder, click **Apply paths** (경로 적용).

<img src="assets/screenshots/settings.png" width="520" alt="Accounts tab with folder paths, names, visibility checkboxes, and drag handles">

**Settings → Display** (설정 → 표시)

- Set the quota display to zero, one, or two decimal places for each account.
- To see child CLIs, turn on **Active sessions → Show linked CLIs** (활성 세션 → 연결된 CLI 표시).
- When you open account details, the app checks session IDs and process relationships.
- This feature does not collect command arguments or conversation content.

</details>

### Reset alerts and Ping

- Allow macOS notifications in **Settings → Notifications** (설정 → 알림).
- Click **Test notification** (테스트 알림) to check delivery.
- In **Quota → Advance reset alert** (할당량 → 초기화 사전 알림), select 3, 5, or 10 minutes before reset.
- For alerts only, leave **Automatic Ping after reset** (초기화 후 자동 Ping) off.

> **A Ping sends a model request.** Both manual and automatic requests use quota.<br>
> Selecting a model or refreshing the list does not send a Ping.

<details>
<summary>Choose a model and use Ping for each service</summary>

1. Go to **Settings → Quota → Reset time settings** (설정 → 할당량 → 초기화 시간 설정).
2. Choose a **Model** (모델) for Codex, Claude, or Gemini.
3. To send requests automatically, turn on **Automatic Ping after reset** (초기화 후 자동 Ping).

- **Codex** — The settings apply to all connected Codex accounts.
- **Claude** — The settings apply to all connected Claude accounts. Automatic Ping defaults to **Off**.
  - **Automatic** uses Haiku. You can also select Haiku, Sonnet, or Opus.
  - Claude sets the weekly reset time. A Ping cannot change it.
- **Gemini** — The settings apply to the current `agy` login.
- **Model list** — For Codex and Gemini, click the refresh button beside the model to read the list from the installed CLI.
- **Automatic Ping** — After a reset, the app checks usage and the next reset time again.
  - It skips the Ping if you already used that period or if the next reset time is confirmed.
  - It also skips the Ping if 10% or less of the weekly quota remains or if it cannot verify the required balance.
- **Account details** — The **Automatic send** (자동 전송) checkbox controls the same service setting.
- **Manual Ping** — Click **Set time** (시간 설정) in account details. The service determines the reset time.
- **Reset credits** — Only eligible Codex accounts support credits. You cannot undo a credit redemption.

<img src="assets/screenshots/quota-settings.png" width="520" alt="Quota tab with refresh interval, advance reset alerts, automatic Ping, and model selectors for Codex, Claude, and Gemini">

</details>

## Update the app

1. Go to **Settings → General → App update** (설정 → 일반 → 앱 업데이트).
2. Click **Check for updates** (업데이트 확인).
3. If an update is available, click **Install update and restart** (업데이트 설치 후 재실행).

While running, the app checks for updates once a day.<br>
Before installation, it verifies the ZIP against its detached signature (`.zip.sig`).

<details>
<summary>Data on this Mac</summary>

- Settings — `~/Library/Application Support/CodexQuotaMonitor/config.json`
- Usage and quota cache — `~/Library/Application Support/CodexQuotaMonitor/app.sqlite`
- Codex and Gemini model lists — One file per service in `~/Library/Caches/CodexQuotaMonitor/`
- List refresh — After 15 minutes, the app checks for models the next time you open the **Quota** tab.

The app restores cached Gemini quotas only when the current login matches the saved account.

</details>

## Build from source

Use a Swift 6.0-compatible toolchain, the macOS SDK, and Python 3.

```bash
git clone https://github.com/jh-shi-n/llm_quota_checker.git
cd llm_quota_checker
scripts/package_app.sh --output "$PWD/dist" --configuration release
open "$PWD/dist/CodexQuotaChecker.app"
```
