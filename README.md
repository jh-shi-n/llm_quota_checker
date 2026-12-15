# LLM Quota Checker

macOS 메뉴 막대와 노치에서 **Codex·Claude·Gemini의 남은 한도와 초기화 시각**을 확인하는 비공식 앱입니다. 계정을 클릭하면 구간별 한도, 토큰 사용량, 최근 CLI 세션을 볼 수 있습니다.

[최신 릴리스 다운로드](https://github.com/jh-shi-n/llm_quota_checker/releases/latest) · [English](README.en.md) · [MIT 라이선스](LICENSE)

<img src="assets/screenshots/quota-cluster.png" alt="노치 표시 방식 네 가지. 링, 숫자와 가로막대, 숫자와 세로막대, 숫자 2단" width="424">

## 설치

**macOS 14 이상**이 필요합니다. 배포용 ZIP은 Apple Silicon용입니다. Intel Mac에서는 [소스 빌드](#소스-빌드)를 이용하세요.

1. [최신 릴리스](https://github.com/jh-shi-n/llm_quota_checker/releases/latest)에서 `LLMQuotaChecker-<버전>-macos-arm64.zip`을 다운로드합니다.
2. 압축을 풀고 `CodexQuotaChecker.app`을 `/Applications`로 옮겨 실행합니다. 앱에 표시되는 이름은 **LLM Quota Checker**입니다.
3. 사용할 서비스의 CLI에 로그인한 뒤 앱에서 계정을 연결합니다.

배포 앱은 임시 서명(ad hoc)을 사용하며 Developer ID 서명과 Apple 공증을 받지 않았습니다. 첫 실행이 차단되면 다운로드 출처를 확인한 후 [Apple의 앱 열기 안내](https://support.apple.com/ko-kr/102445)를 참고하세요.

## 계정 연결

첫 실행 화면이나 **설정 → 계정 → 계정 연결 가이드**에서 연결할 계정을 선택합니다. 세 서비스를 합쳐 최대 4개까지 연결할 수 있습니다.

| 서비스 | 준비할 CLI | 연결 방법 |
|---|---|---|
| Codex | Codex CLI | `CODEX_HOME` 폴더를 선택합니다. 기본 경로는 `~/.codex`입니다. |
| Claude | Claude Code | `CLAUDE_CONFIG_DIR` 폴더를 선택합니다. 기본 경로는 `~/.claude`입니다. |
| Gemini | Antigravity CLI | `agy login`으로 로그인한 뒤 **Gemini · 현재 agy 로그인 연결**을 선택합니다. 현재 로그인한 계정 1개만 지원합니다. |

Codex와 Claude는 폴더를 선택한 뒤 **연결 확인**을 누릅니다. Gemini는 계정을 선택하면 자동으로 확인합니다. 로그인 상태와 한도가 표시되면 **이 계정 연결**을 누르세요.

> 한 기기에서 같은 서비스의 유료 계정을 여러 개 연결하는 것은 권장하지 않습니다. 각 서비스의 이용 규정을 확인하세요.

<details>
<summary>계정 이름과 표시 순서 설정 화면</summary>

**설정 → 계정**에서 이름과 표시 여부를 바꾸고 손잡이를 드래그해 순서를 정합니다. 이름은 **이름 적용**을 누르거나 Enter를 눌러 저장합니다. 계정을 숨겨도 한도 조회와 초기화 알림은 유지됩니다.

<img src="assets/screenshots/settings.png" alt="계정별 폴더, 이름, 표시 여부와 순서를 설정하는 계정 탭" width="560">

</details>

## 한도와 세션 확인

메뉴 막대나 노치에서 계정을 클릭하면 상세 화면이 열립니다. 오른쪽 위 **새로고침**을 누르면 해당 계정의 한도와 토큰 사용량을 다시 조회합니다.

- **한도 구간** — 상세 화면에서 5시간 한도는 왼쪽, 주간 한도는 오른쪽에 표시합니다. 제공되지 않은 값은 `—`로 표시합니다. 모델별 주간 한도는 아래에서 따로 확인할 수 있습니다.
- **노치 표시** — **설정 → 표시**에서 표시 방식과 슬롯별 소수점 자릿수(정수·1자리·2자리)를 선택합니다. 반올림은 화면에만 적용되며 초기화 판정에는 영향을 주지 않습니다.
- **연결된 CLI** — **설정 → 표시 → 활성 세션 → 연결된 CLI 표시**를 켜면 상세 화면을 연 동안 부모 세션 아래에 실행 중인 하위 CLI가 표시됩니다. 이 기능은 세션 식별자와 프로세스 관계를 확인하며 명령 인자와 대화 내용은 수집하지 않습니다.

<details>
<summary>계정 상세 화면 예시</summary>

<img src="assets/screenshots/account-detail.png" alt="계정의 구간별 한도와 최근 24주 토큰 사용량을 보여 주는 상세 화면" width="640">

</details>

### 초기화 알림과 Ping

**설정 → 할당량**에서 조회 주기와 초기화 사전 알림을 설정합니다. 주기 조회를 꺼도 앱을 시작할 때, Mac이 잠자기에서 깨어날 때, 확인된 초기화 시각에 다시 조회합니다. 알림을 받으려면 macOS에서 앱 알림을 허용하세요.

- **시간 설정**과 **초기화 후 자동 Ping**은 실제 모델 요청을 보내므로 사용량이 발생합니다. 초기화 시각은 서비스가 결정합니다. Gemini의 일반 한도 조회는 `agy usage --json`을 사용하며 모델을 호출하지 않습니다.
- Codex 자동 Ping은 연결된 모든 Codex 계정에 적용됩니다. Gemini는 현재 로그인한 계정의 경량 모델을 사용합니다. 주간 잔여율이 10% 이하이거나 확인되지 않으면 자동 Ping을 건너뜁니다.
- 리셋권을 지원하는 Codex 계정에서는 잔여 개수와 소멸일을 확인할 수 있습니다. 사용 전 승인이 필요하며 사용한 리셋권은 되돌릴 수 없습니다.

### 토큰 집계 기준

토큰 사용량은 UTC 날짜를 기준으로 집계합니다. 주간 그래프나 최근 24주 잔디로 확인할 수 있습니다. 토큰 사용량 옆의 정보 버튼을 누르면 집계 기준과 조회 상태가 표시됩니다.

| 서비스 | 집계 범위 |
|---|---|
| Codex | 서버 기록을 우선합니다. 오늘의 서버 값이 0이거나 없으면 연결 폴더의 당일 기록으로 보완합니다. |
| Claude | 연결한 Claude 폴더의 통계 캐시와 세션 기록을 합산합니다. |
| Gemini | 이 Mac의 Antigravity CLI에 저장된 Gemini 모델 기록만 합산합니다. Claude·GPT 모델 사용량은 제외합니다. |

Claude와 Gemini의 로컬 집계에는 웹과 다른 기기의 사용량이 포함되지 않습니다. 같은 폴더에서 로그인 계정을 바꾸면 이전 계정의 기록이 포함될 수 있습니다.

## 설정 저장과 앱 업데이트

- **저장 위치** — `~/Library/Application Support/CodexQuotaMonitor/`의 `config.json`에 설정을, `app.sqlite`에 캐시를 저장합니다.
- **Gemini 한도 복원** — 앱을 다시 열면 현재 `agy` 로그인이 일치할 때만 저장된 한도를 복원합니다. 오프라인으로 시작하면 로그인 확인까지 표시를 보류합니다.
- **앱 업데이트** — **설정 → 일반 → 앱 업데이트 → 업데이트 확인**에서 새 릴리스를 확인합니다. **업데이트 설치 후 재실행**을 누르면 앱이 ZIP과 독립 서명(`.zip.sig`)을 검증한 뒤 설치하고 다시 실행됩니다.

## 소스 빌드

Swift 6.0을 지원하는 도구 체인, macOS SDK, Python 3이 필요합니다. 패키징 스크립트는 모듈 의존성과 필수 테스트를 확인한 뒤 실행 파일, 아이콘, 리소스를 앱에 묶고 임시 서명을 적용합니다.

```bash
git clone https://github.com/jh-shi-n/llm_quota_checker.git
cd llm_quota_checker
scripts/package_app.sh --output "$PWD/dist" --configuration release
open "$PWD/dist/CodexQuotaChecker.app"
```
