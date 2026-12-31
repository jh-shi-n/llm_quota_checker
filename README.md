# LLM Quota Checker

Mac 상단바에서 **Codex, Claude, Gemini의 남은 한도와 초기화 시각**을 확인하세요.<br>
계정 표시를 누르면 토큰 사용량과 최근 CLI 작업을 볼 수 있습니다.

[앱 다운로드](https://github.com/jh-shi-n/llm_quota_checker/releases/latest) · [English](README.en.md) · [MIT 라이선스](LICENSE)

<img src="assets/screenshots/quota-cluster.png" width="424" alt="노치에 표시할 수 있는 링, 가로막대, 세로막대, 2단 숫자">

비공식 macOS 앱입니다. 화면에 나온 계정과 사용량은 예시입니다.

## 설치

- **운영체제** — macOS 14 이상
- **배포용 ZIP** — Apple Silicon Mac용
- **Intel Mac** — [소스 빌드](#소스-빌드) 참조

1. [최신 릴리스](https://github.com/jh-shi-n/llm_quota_checker/releases/latest)에서 `LLMQuotaChecker-<버전>-macos-arm64.zip`을 받으세요.
2. ZIP의 압축을 푸세요.
3. `CodexQuotaChecker.app`을 **응용 프로그램**(`/Applications`)으로 옮기세요.
4. 응용 프로그램에서 **LLM Quota Checker**를 여세요.

배포 앱은 임시 서명(ad hoc)을 사용합니다. Developer ID 서명과 Apple 공증은 없습니다.<br>
macOS가 실행을 차단하면 다운로드 출처를 확인하세요. [Apple의 앱 열기 안내](https://support.apple.com/ko-kr/102445)를 참고하세요.

## 계정 연결

### 1. 사용할 서비스에 로그인

사용할 서비스의 명령줄 도구(CLI)를 설치하세요.<br>
각 CLI에서 로그인하세요. Gemini는 터미널에서 `agy login`을 실행하세요.

| CLI 설치 안내 | 계정 폴더 |
|---|---|
| [Codex CLI](https://developers.openai.com/codex/cli) | `~/.codex` 또는 `CODEX_HOME`이 지정한 폴더 |
| [Claude Code](https://code.claude.com/docs/en/quickstart) | `~/.claude` 또는 `CLAUDE_CONFIG_DIR`이 지정한 폴더 |
| [Antigravity CLI](https://antigravity.google/docs/getting-started/?app=antigravity&tab=cli) (Gemini) | `~/.gemini/antigravity-cli` |

- 세 서비스를 합쳐 계정 **최대 4개**를 연결할 수 있습니다.
- Gemini는 현재 `agy`에 로그인한 계정 한 개만 지원합니다.
- Gemini는 현재 로그인에 쓰는 폴더를 선택하세요. 폴더 선택으로 계정을 전환할 수 없습니다.
- 같은 서비스의 유료 계정을 여러 개 사용하려면 해당 서비스의 이용 규정을 확인하세요.

### 2. 계정 선택과 연결

1. 첫 화면에서 **계정 선택하기**를 누르세요.
2. 연결할 계정을 한 개 이상 체크하세요.
3. 각 계정의 폴더를 확인하세요.
4. 경로가 다르면 해당 행에서 **폴더 선택**을 누르세요.
5. **선택한 계정 연결**을 누르세요.
6. 각 계정에 **연결 완료**가 표시되는지 확인하세요.
7. **시작하기**를 누르세요.

앱은 선택한 계정을 위에서부터 차례로 확인합니다.

<img src="assets/screenshots/account-selection.png" width="580" alt="세 서비스의 계정 체크박스, 폴더 선택과 선택한 계정 연결 버튼">

<details>
<summary>첫 화면과 설치 안내 보기</summary>

<img src="assets/screenshots/setup-guide.png" width="560" alt="연결 가능한 서비스와 계정 선택하기 버튼이 있는 초기 가이드">

</details>

### 3. 연결 문제 해결

| 상황 | 할 일 |
|---|---|
| **나중에**를 누르거나 창을 닫음 | 상단바 앱 아이콘 → **계정 연결** |
| 연결 실패 | CLI 로그인과 폴더 확인 → 실패한 계정의 **다시 연결** |
| 일부 계정만 연결됨 | 실패한 계정만 재시도하거나 연결한 계정으로 먼저 시작 |
| 같은 서비스에 다른 폴더 추가 | **계정 폴더 추가** → Codex 또는 Claude 선택 |
| 서비스 확인 필요 | **설정 → 계정 → 서비스 확인** |
| 모든 계정을 숨김 | 상단바 앱 아이콘 → **설정 열기 → 계정** → 표시할 계정 선택 |

Codex와 Claude에서 **폴더만 저장**이 보이면 연결 확인을 미룰 수 있습니다.<br>
앱은 폴더를 저장한 뒤 다음 새로고침에서 한도를 확인합니다.

## 한도와 작업 확인

- **상단바 앱 아이콘** — 서비스별 연결 계정, 자동 Ping 상태, 진행 중인 작업을 봅니다.
- **상단바의 계정 표시** — 누르면 남은 한도와 초기화 시각, 활성 세션이 표시됩니다.
- **새로고침** — 해당 계정의 한도와 토큰 사용량을 다시 조회합니다.
- **한도 구간** — 서비스가 제공하는 5시간 한도와 주간 한도를 각각 확인하세요. 주간 한도만 있는 계정은 주간 값만 표시합니다.
- **값이 `—`인 항목** — 서비스가 값을 제공하지 않았거나 앱이 아직 확인하지 못한 항목입니다.

<img src="assets/screenshots/service-menu.png" width="340" alt="Codex, Claude, Gemini별 계정과 작업 및 자동 Ping 상태를 표시한 상단바 메뉴">

<details>
<summary>계정 상세와 토큰 집계 기준 보기</summary>

<img src="assets/screenshots/account-detail.png" width="640" alt="Codex의 5시간·주간 한도, 최근 24주 토큰 사용량과 활성 세션">

토큰 사용량은 UTC 날짜를 기준으로 집계합니다. **계정 토큰 사용량** 옆의 정보 버튼에서 출처를 확인하세요.

| 서비스 | 집계 기준 |
|---|---|
| Codex | 서버의 일별 값과 0을 그대로 표시합니다. 오늘 값이 없으면 이전 계정 기록이 섞일 수 있는 폴더 합계를 따로 표시합니다. 계정 차트와 합계에서는 제외합니다. |
| Claude | 연결한 폴더의 통계 캐시와 세션 기록을 사용합니다. |
| Gemini | 이 Mac의 Antigravity CLI에 저장된 Gemini 모델 기록만 사용합니다. |

계정별 일일 토큰을 제공하는 서비스는 서버 값을 우선합니다. 한도 비율은 토큰 수로 환산하지 않습니다.<br>
Claude는 로그인하지 않아도 **폴더만 저장**으로 등록한 폴더의 통계를 볼 수 있습니다. 완료된 날짜는 통계 캐시를 우선하고 비어 있는 날짜만 세션 기록으로 채웁니다.<br>
Gemini는 세션별 축약 기록이 없거나 파일이 비어 있으면 전체 기록을 사용합니다. 두 파일을 더하지 않습니다.<br>
Claude와 Gemini의 로컬 집계에는 웹과 다른 기기의 기록이 없습니다.<br>
로그인한 Claude와 Gemini는 15분 이내에 같은 로그인을 두 번 확인한 구간의 사용량을 추정합니다.
최초 확인 전이나 앱을 다시 실행한 사이의 기록은 미분류로 따로 표시합니다. 확인 사이에 계정이 바뀌었다 돌아오면 구분하지 못할 수 있습니다.
Claude의 UTC 날짜가 여러 로그인에 걸치면 세션별 기록을 사용하고, 일별 통계에서 출처를 확인할 수 없는 차액은 미분류로 남깁니다. 폴더만 등록하면 이전 사용자의 기록도 포함한 전체 로컬 합계를 표시합니다.

</details>

## 설정

상단바 앱 아이콘을 누르세요. **설정 열기**를 선택하세요.

| 탭 | 설정할 항목 |
|---|---|
| **일반** | 앱 업데이트, 로그인 시 자동 실행 |
| **계정** | 계정 연결 가이드, 폴더, 표시 여부, 이름, 표시 순서 |
| **할당량** | 조회 주기, 초기화 사전 알림, 서비스별 Ping과 모델 |
| **표시** | 노치 표시 방식, 한도 소수점 자릿수, 토큰 차트, 연결된 CLI 표시 |
| **알림** | 알림 권한, 테스트 알림, 활동 알림 표시 시간 |

<details>
<summary>계정 폴더와 표시 방식 설정</summary>

**설정 → 계정**

- 계정을 추가하려면 **계정 연결 가이드**를 누르세요.
- 이름을 입력한 뒤 **이름 적용**을 누르세요.
- 순서를 바꾸려면 계정 오른쪽의 손잡이를 드래그하세요.
- 계정을 숨겨도 한도 조회와 초기화 알림은 유지됩니다.
- 폴더를 바꾼 뒤에는 **경로 적용**을 누르세요.

<img src="assets/screenshots/settings.png" width="520" alt="계정 탭의 폴더 경로, 계정 이름, 표시 체크박스와 순서 조절 손잡이">

**설정 → 표시**

- 계정별로 한도를 정수, 소수점 아래 1자리 또는 2자리로 표시할 수 있습니다.
- 하위 CLI를 보려면 **활성 세션 → 연결된 CLI 표시**를 켜세요.
- 계정 상세를 열면 앱이 세션 ID와 프로세스 관계를 확인합니다.
- 이 기능은 명령 인자와 대화 내용을 수집하지 않습니다.

</details>

### 초기화 알림과 Ping

- **설정 → 알림**에서 macOS 알림을 허용하세요.
- **테스트 알림**으로 수신 여부를 확인하세요.
- **할당량 → 초기화 사전 알림**에서 3분 전, 5분 전 또는 10분 전을 선택하세요.
- 알림만 받으려면 **초기화 후 자동 Ping**을 꺼 두세요.

> **Ping은 실제 모델 요청입니다.** 수동 실행과 자동 전송 모두 한도를 사용합니다.<br>
> 모델 선택과 목록 새로고침만으로는 Ping을 보내지 않습니다.

<details>
<summary>서비스별 모델 선택과 Ping 사용 방법</summary>

1. **설정 → 할당량 → 초기화 시간 설정**으로 이동하세요.
2. Codex, Claude 또는 Gemini에서 **모델**을 선택하세요.
3. 자동으로 요청을 보내려면 **초기화 후 자동 Ping**을 켜세요.

- **Codex** — 연결한 모든 Codex 계정에 적용됩니다.
- **Claude** — 연결한 모든 Claude 계정에 적용됩니다. 기본값은 **Off**입니다.
  - **자동**은 Haiku를 사용합니다. Haiku, Sonnet 또는 Opus를 직접 선택할 수 있습니다.
  - 주간 초기화 시각은 Claude가 정합니다. Ping으로 바꿀 수 없습니다.
- **Gemini** — 현재 `agy` 로그인에 적용됩니다.
- **목록 갱신** — Codex와 Gemini에서 모델 옆의 새로고침 버튼을 누르세요. 설치된 CLI의 모델 목록을 다시 읽습니다.
- **전송 조건** — 초기화를 확인한 뒤 사용량과 다음 초기화 시각을 다시 조회합니다.
  - 해당 구간을 이미 사용했거나 다음 초기화 시각이 확정되면 전송하지 않습니다.
  - 주간 잔량이 10% 이하이거나 필요한 잔량을 확인할 수 없으면 전송하지 않습니다.
- **계정 상세** — **자동 전송**을 선택하면 같은 서비스의 설정도 바뀝니다.
- **수동 실행** — 계정 상세에서 **시간 설정**을 누르세요. 초기화 시각은 서비스가 결정합니다.
- **리셋권** — 지원하는 Codex 계정에서만 사용할 수 있습니다. 사용 후에는 취소할 수 없습니다.

<img src="assets/screenshots/quota-settings.png" width="520" alt="할당량 탭의 조회 간격, 초기화 사전 알림과 Codex·Claude·Gemini 자동 Ping 및 모델 선택">

</details>

## 앱 업데이트

1. **설정 → 일반 → 앱 업데이트**를 여세요.
2. **업데이트 확인**을 누르세요.
3. 새 버전이 있으면 **업데이트 설치 후 재실행**을 누르세요.

앱 실행 중에는 하루에 한 번 새 버전을 확인합니다.<br>
설치 전에 별도 서명 파일(`.zip.sig`)로 ZIP을 검증합니다.

<details>
<summary>이 Mac에 저장하는 데이터</summary>

- 설정 — `~/Library/Application Support/CodexQuotaMonitor/config.json`
- 사용량과 한도 캐시 — `~/Library/Application Support/CodexQuotaMonitor/app.sqlite`
- Codex·Gemini 모델 목록 — `~/Library/Caches/CodexQuotaMonitor/`에 서비스별로 저장
- 목록 갱신 — 저장 후 15분이 지나면 다음에 **할당량** 탭을 열 때 다시 조회

Gemini는 현재 로그인과 저장된 계정이 일치할 때만 한도를 복원합니다.

</details>

## 소스 빌드

준비물은 Swift 6.0 지원 도구 체인, macOS SDK, Python 3입니다.

```bash
git clone https://github.com/jh-shi-n/llm_quota_checker.git
cd llm_quota_checker
scripts/package_app.sh --output "$PWD/dist" --configuration release
open "$PWD/dist/CodexQuotaChecker.app"
```
