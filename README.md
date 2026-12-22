<div align="center">
  <img src="docs/images/icon.png" width="128" alt="VoiceInput 아이콘">
  <h1>VoiceInput</h1>
  <p><b>말하면, 다듬어서, 커서 위치에 넣어 주는 macOS 메뉴 막대 앱</b></p>
  <p>Claude · ChatGPT · OpenCode 지원 | macOS 26 · Swift</p>
</div>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/listening-dark.png">
  <img src="docs/images/listening-light.png" alt="말하는 동안 글자가 실시간으로 보이는 패널">
</picture>

**오른쪽 Control**을 누르고 말한 뒤 다시 누르면, 군말을 빼고 다듬은 글이 지금 쓰던 앱에 입력됩니다.

| 말한 내용 | 입력되는 글 |
| --- | --- |
| 음 그 약속은 월요일 아니 화요일로 바꾸자 | 약속은 화요일로 바꾸자. |
| 리액트 쿼리 캐시 문제 먼저 고치고 | React Query 캐시 문제 먼저 고치고 |
| 슬래시 사이드 | `/side` |

## 주요 기능

- **실시간 받아쓰기**: 한국어와 영어를 섞어 말해도 됩니다. 음성은 Mac 안에서만 처리합니다.
- **문장 다듬기**: 군말과 반복, 고쳐 말한 부분을 정리합니다. 이미 쓰고 있는 Claude나 ChatGPT 구독을 사용합니다.
- **단어장**: 자주 틀리는 이름과 기술 용어를 올바른 표기로 고칩니다.
- **말로 명령어 넣기**: "해시태그 123"은 `#123`으로 적습니다.
- **미디어 일시정지**: 녹음하는 동안 음악을 멈췄다가 다시 재생합니다.
- **컴퓨터 유즈 (실험적)**: 말로 시키면 앞에 있는 앱을 대신 조작합니다. 전송이나 삭제로 보이는 동작은 먼저 묻습니다.

## 지원하는 AI

이미 로그인해 둔 도구를 그대로 씁니다. 앱에 API 키를 따로 입력하지 않습니다.

| 서비스 | 연결 방법 | 문장 다듬기 | 컴퓨터 유즈 |
| --- | --- | :---: | :---: |
| **Claude** (기본) | Claude Code CLI 로그인 | ✅ | ✅ |
| **ChatGPT** | Codex CLI 로그인 | ✅ | ✅ |
| **OpenCode** | OpenCode에 연결한 OpenGateway 키 (DeepSeek) | — | ✅ |

모델은 설정의 **다듬기**와 **컴퓨터 유즈**에서 각각 고릅니다. Claude와 ChatGPT는 구독 사용량을 쓰고, OpenCode는 사용한 만큼 요금이 나갑니다.

## 시작하기

**필요한 것:** macOS 26, Command Line Tools, 로그인된 [Claude Code](https://code.claude.com/docs) 또는 [Codex](https://developers.openai.com/codex) CLI

```sh
git clone https://github.com/gilbert09031/open_voice.git
cd open_voice
scripts/build-app.sh
scripts/install.sh
open ~/Applications/VoiceInput.app
```

처음 켜면 **마이크**와 **손쉬운 사용** 권한을 요청합니다. 손쉬운 사용을 허용하지 않으면 글을 입력하지 않고 복사만 합니다.

처음에는 Claude로 설정되어 있습니다. ChatGPT만 쓴다면 메뉴 막대 아이콘 → **설정… → 다듬기**에서 **Codex**를 고르세요.

## 사용법

| 키 | 동작 |
| --- | --- |
| 오른쪽 Control | 받아쓰기 시작 / 끝내기 |
| 오른쪽 Control + 오른쪽 Shift | 컴퓨터 유즈 시작 / 끝내기 |
| Esc | 취소 |

단축키, 단어장, 명령어, 기록은 메뉴 막대 아이콘 → **설정…**에서 바꿉니다. Enter는 누르지 않으므로 받아쓴 메시지가 저절로 전송되지 않습니다.

## 개인정보

| 데이터 | 처리하는 곳 |
| --- | --- |
| 음성 | 이 Mac. 저장하지 않습니다 |
| 받아쓴 글과 관련 용어 | 다듬을 때 Anthropic(Claude) 또는 OpenAI(Codex)로 전송 |
| 컴퓨터 유즈 명령과 앞에 있는 앱의 글자 | 고른 모델의 서비스로 전송 |
| 받아쓰기와 컴퓨터 유즈 기록 | 이 Mac의 `~/Library/Application Support/VoiceInput`에 각각 최근 50개. 끄거나 지울 수 있습니다 |

- 엔진을 **원문 그대로**로 바꾸면 받아쓴 글을 보내지 않습니다.
- 틀리는 표기 없이 추가한 용어는 한글 발음을 만들기 위해 Claude로 한 번 전송됩니다. 엔진 설정과 관계없습니다.
- 비밀번호 입력란에는 붙여 넣지 않습니다.
- 붙여 넣을 때 쓴 클립보드는 잠시 뒤 원래 내용으로 되돌립니다. 원래 내용이 너무 크면 되돌리지 못합니다.

## 자세히

<details>
<summary><b>컴퓨터 유즈의 동작과 안전 규칙</b></summary>

- 화면을 사진으로 찍지 않고, 손쉬운 사용으로 버튼과 글자 목록을 읽습니다. 이름이 없는 그림이나 캔버스 속 내용은 알아보지 못합니다.
- 전송·삭제·결제로 보이는 버튼, Return 키, 이름 없는 버튼, 기존 글 덮어쓰기는 실행 전에 묻습니다. 검색창과 주소창의 Return은 묻지 않습니다. **이름으로 판단하므로 놓칠 수 있습니다.**
- 암호 관리 앱, 터미널, 시스템 설정은 항상 제외합니다. 메신저도 처음에는 제외되어 있으며 설정에서 풀 수 있습니다.
- 도중에 다른 앱으로 옮기면 멈춥니다. 한 번에 최대 25단계까지 실행합니다.

</details>

<details>
<summary><b>동작 방식과 자원 사용</b></summary>

```text
마이크 → Apple 음성 인식 → 명령어 변환 → 관련 용어 선택 → Claude 또는 Codex로 다듬기 → 커서 위치에 붙여넣기
```

- 음성 인식은 macOS에 내장된 `SpeechTranscriber`를 씁니다. 첫 실행 때 인식 모델을 내려받을 수 있습니다.
- Claude나 Codex는 13자 이상 말했을 때 미리 켜고, 답을 받으면 종료합니다. 짧고 군말 없는 말은 AI 없이 바로 입력합니다. Codex는 답하는 동안 메모리를 약 680MB까지 쓴 적이 있습니다.
- 대기 중에는 타이머, 녹음, 자식 프로세스가 없습니다. 실행 직후 대기 메모리는 약 13MB였습니다.
- 8~10초 분량의 테스트 음성은 말이 끝난 뒤 2~4초 만에 최종 글이 나왔습니다(Claude 기준). 응답 속도에 따라 달라집니다.

</details>

<details>
<summary><b>알려진 한계</b></summary>

- 전혀 다른 말로 잘못 들린 단어는 고쳐지지 않을 수 있습니다. **설정 → 기록**에서 틀린 단어를 등록하면 다음부터 찾기 쉬워집니다.
- 12자 이하의 짧은 말은 다듬지 않을 수 있어, 용어도 그대로 남습니다.
- 기호 이름 뒤가 숫자나 영어면 항상 붙입니다. "골뱅이 2인분"은 `@2인분`이 됩니다.
- 한 번에 최대 5분까지 받아씁니다.
- 미디어 제어는 macOS의 비공개 기능을 씁니다. 업데이트로 막히면 음악이 멈추지 않지만, 받아쓰기는 그대로 됩니다.
- 끝내기 전에 다른 앱으로 옮기면 그 앱에 입력됩니다. 다듬는 동안 옮기면 복사만 합니다.

</details>

<details>
<summary><b>개발과 제거</b></summary>

검사는 모듈별 실행 파일입니다. Xcode 없이 돌릴 수 있습니다.

```sh
swift run -c release VoicePolishChecks
```

`Speech`, `Polish`, `Agent`, `Media`, `Insert`, `UI`, `Storage`, `Flow`가 있습니다.

음성 파일로 전체 흐름을 시험할 수도 있습니다. 붙여넣기와 기록 저장은 하지 않지만, 설정에서 고른 AI는 실제로 호출합니다.

```sh
say -v Yuna -o /tmp/test.aiff "리액트 쿼리 캐시 문제를 먼저 고치고 배포는 내일 하자"
dist/VoiceInput.app/Contents/MacOS/VoiceInput --simulate /tmp/test.aiff
```

서명 인증서가 없으면 새로 빌드해 설치할 때마다 손쉬운 사용 권한을 다시 켜야 할 수 있습니다. 가진 인증서는 `VOICEINPUT_SIGN_IDENTITY`로 지정합니다.

제거하려면 `scripts/uninstall.sh`를 실행합니다. 남는 데이터의 위치도 알려 줍니다.

</details>

---

개인이 만든 비공식 앱이며 Anthropic, OpenAI, Apple, OpenCode와 관련이 없습니다. 각 AI 서비스는 각자 자기 계정과 해당 서비스의 약관에 따라 사용해야 합니다.
