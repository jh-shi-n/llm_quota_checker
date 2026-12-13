# LLM Quota Checker

> **[2026-10-31]** Codex의 "한 기기 내 유료계정 다중 사용 규정"에 따라, 해당 애플리케이션에 동일 서비스 여러 계정을 등록하는 것을 권장하지 않습니다.

**KOR** | [ENG](README.en.md)

- Codex·Claude 계정 합산 최대 4개 연결 지원 (제공자 구분 없이 조합 가능)
- macOS 메뉴 막대·노치에서 연결 계정의 할당량, 세션 실행 기록, 토큰 사용량 확인
- Codex/Claude로 제작한 비공식 독립 앱
- 앱 버전 **0.7.0** · 빌드 **42** · [최신 정식 릴리스](https://github.com/jh-shi-n/llm_quota_checker/releases/latest) · [모든 버전](https://github.com/jh-shi-n/llm_quota_checker/releases)

## 0.7.0에서 달라진 점

- **계정 연결** — C1~C4 슬롯마다 서비스와 폴더를 기억합니다. 폴더를 교체하면 이름과 캐시를 초기화합니다. CLI 설치나 로그인이 남아 있으면 폴더를 먼저 저장한 뒤 다음 조회에서 연결을 확인할 수 있습니다.
- **한도 표시** — 계정에서 제공하는 구간만 표시합니다. 모델별 주간 한도는 상세 화면에서 각각 확인할 수 있습니다.
- **초기화 알림** — 설정의 **할당량** 탭에서 조회 주기와 사전 알림을 설정합니다. 주기 조회를 꺼도 앱 시작, 잠자기 해제, 확인된 초기화 시각에 조회합니다. 여러 구간이 동시에 도달하면 계정별로 한 번 조회합니다.
- **Codex Ping** — 같은 탭에서 최신 Luna 모델을 자동으로 선택하거나 모델을 지정할 수 있습니다. 자동 Ping을 켜면 연결한 모든 Codex 계정에 적용되며 실제 사용량이 발생합니다.

기존 설정은 첫 실행 시 자동으로 이관합니다. 설정과 캐시는 `~/Library/Application Support/CodexQuotaMonitor/`의 `config.json`과 `app.sqlite`에 저장합니다. 기존 v2 설정 파일은 `config.v2.backup.json`으로 보관합니다. Claude의 이전 수집기 파일은 설정에서 **이전 버전 파일 정리**를 선택하고 대상을 확인한 뒤에만 정리합니다.

## 화면 미리보기

- 예시 계정과 사용량으로 캡처한 화면입니다. 표시 항목은 서비스와 요금제에 따라 달라집니다.

### 메뉴 막대·노치 계정 표시

- 링·숫자+가로막대·숫자+세로막대·숫자 2단 중 슬롯 스타일 선택

<img src="assets/screenshots/quota-cluster.png" alt="Codex·Claude 슬롯의 5시간·주간 잔여량을 네 가지 스타일로 표시한 예시" width="424">

### 계정 상세

- 구간별 할당량, 최근 24주 토큰 사용량, 세션 실행 기록 및 초기화 시간 설정

<img src="assets/screenshots/account-detail.png" alt="계정별 할당량과 토큰 사용량 잔디를 표시하는 상세 화면" width="640">

### 설정

<img src="assets/screenshots/settings.png" alt="슬롯별 계정 폴더 경로와 표시·이름·순서를 설정하는 계정 탭 화면" width="560">

## 주요 기능

| 기능 | 설명 |
|---|---|
| 할당량 확인 | 단기·계정 주간·모델별 한도의 잔여율, 초기화 시각과 남은 시간 표시 |
| 계정 관리 | 이름·표시 여부·순서 설정. 숨긴 계정도 할당량 조회와 초기화 알림 유지 |
| 토큰 사용량 | 주간 막대·선그래프 또는 최근 24주 잔디, 누적·일 최대 토큰 표시 |
| 집계 안내 | 토큰 사용량 제목 옆 `(i)`를 클릭해 집계 기준·조회 상태 확인 |
| 세션 실행 기록 | 연결 계정의 최근 CLI 세션과 하위 에이전트 활동 표시 |
| 초기화 시간·알림 | 할당량 시간 고정 여부 확인, 초기화 사전·도달 및 일정 변경 알림 |
| 리셋권 | 지원하는 Codex 계정에서 잔여 개수·소멸일 확인 및 승인 후 사용 |
| 서비스 상태·업데이트 | OpenAI·Claude 서비스 상태 확인, 앱 내 업데이트 설치·재실행 |

### 토큰 집계 기준

- 날짜는 UTC 기준이며, 미제공 날짜는 0과 구분
- 기본 최근 12개월 표시, 설정의 날짜 표시 범위로 변경 가능
- Codex
  - 이전 날짜: 서버 제공 내역 사용
  - 당일: 서버 값 우선, 0이거나 미제공이면 연결 계정 폴더의 당일 로컬 기록으로 보완
- Claude
  - 연결 폴더의 Stats 캐시·세션 기록 기준 집계
  - 웹·다른 기기 및 계정 전체 서버 통계 제외
  - 같은 폴더에서 계정 변경 시 이전 계정 기록 포함 가능

### 참고

- 초기화 시간 확인 요청은 실제 사용량이 발생할 수 있음
- 알림 표시는 macOS 알림 권한·시스템 설정에 따름

## 요구 사항

- macOS 14 이상
- 연결할 제공자의 CLI 설치 및 계정 로그인: Codex CLI 또는 Claude Code CLI (혼합 연결 시 둘 다 필요)
- 제공 릴리스: Apple Silicon(arm64)용 앱 ZIP; Intel Mac은 소스 빌드 필요

## 설치

1. [최신 릴리스](https://github.com/jh-shi-n/llm_quota_checker/releases/latest)에서 `LLMQuotaChecker-<버전>-macos-arm64.zip` 다운로드
2. 압축 해제 후 `CodexQuotaChecker.app`을 `/Applications`로 이동하고 실행
3. 첫 실행이 차단되면 출처 확인 후 **시스템 설정 → 개인정보 보호 및 보안 → 확인 없이 열기**에서 허용
4. 앱의 연결 가이드에서 로그인한 Codex 또는 Claude 계정 폴더 선택 후 연결 확인

- Codex 계정 폴더: `CODEX_HOME` 경로, 별도 설정이 없으면 `~/.codex`
- Claude 계정 폴더: `CLAUDE_CONFIG_DIR` 경로, 별도 설정이 없으면 `~/.claude`
- 임시 서명(ad-hoc) 적용, Developer ID 서명·공증 미적용; 첫 실행 허용은 [Apple 안내](https://support.apple.com/ko-kr/102445) 참고
- 앱 내 업데이트는 **앱 설정 → 앱 업데이트 → 업데이트 확인 → 업데이트 설치 후 재실행**에서 진행합니다. 앱은 ZIP과 함께 배포되는 `.zip.sig` 서명을 검증합니다. 수동 설치 전용 버전은 릴리스 안내를 따르세요.

- 앱 표시 이름: **LLM Quota Checker**. 기존 앱 내 업데이트·설정·사용량 데이터 호환성을 위해 앱 파일명 `CodexQuotaChecker.app`과 내부 식별자 유지
- 배포 ZIP은 `LLMQuotaChecker-<버전>-macos-arm64.zip` 사용, 이전 앱을 위한 `CodexQuotaChecker-...zip` 호환 사본 함께 제공
- 저장소 이름 변경 전 앱(0.6.4 이하)은 업데이트 주소 검증으로 확인에 실패할 수 있음; 0.6.5부터 새 주소·이전 주소 지원

### 소스 빌드

- Swift tools 6.0 지원 도구 체인과 macOS SDK 필요
- 패키징 스크립트는 모듈 의존성을 검사하고 실행 파일·아이콘·리소스를 묶어 임시 서명을 적용합니다.

```bash
git clone https://github.com/jh-shi-n/llm_quota_checker.git
cd llm_quota_checker
scripts/package_app.sh --output "$PWD/dist" --configuration release
open "$PWD/dist/CodexQuotaChecker.app"
```

## 사용 방법

- **LLM 서비스 로컬 폴더 등록:** 연결 가이드·설정에서 Codex(`~/.codex`)·Claude(`~/.claude`) 계정 폴더 등록
- **사용 현황 확인:** 슬롯 클릭 시 연결된 서비스의 할당량·토큰 사용량·활동 세션 기록 표시
- 노치에는 최대 두 구간의 잔여율을 표시합니다. 단기 한도가 있으면 단기 잔여율과 주간 한도 중 가장 낮은 잔여율을 함께 보여 줍니다. 단기 한도가 없으면 계정 주간 한도와 모델별 주간 한도를 볼 수 있습니다.
- 초기화 시각 도달 알림에서 재조회 결과를 확인하세요. 조회에 실패하거나 새 시각이 아직 반영되지 않은 경우도 구분해 안내합니다.

## 라이선스

- [MIT](LICENSE)
