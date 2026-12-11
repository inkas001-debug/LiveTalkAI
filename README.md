# LiveTalk AI

아이폰용 **동시통역 + AI 대화** 앱 (SwiftUI, iOS 18 이상 / iOS 26에서 AirPods 고음질 마이크 지원)

## 기능

**통역 탭**
- 상대 말 → 내 언어로 실시간 번역, 화면 자막 + 이어폰 음성
- AirPods 연결 시 AirPods 마이크, 버즈 등 일반 블루투스 이어폰이면 아이폰 마이크 자동 선택
- '내가 말하기': 내 말을 상대 언어로 번역해 큰 글씨 + 스피커로 들려줌
- 사진 번역: 메뉴판·표지판을 찍거나 앨범에서 골라 글자 번역

**AI 대화 탭**
- 글 또는 음성으로 질문, 답변 음성 읽기
- 사진 찍기 / 앨범 / 파일 사진 첨부 (전송 전 크기 축소 + 위치정보 제거)

**설정 탭**
- 번역 엔진: 애플 내장(무료·오프라인) / OpenAI / Gemini / Claude / DeepSeek
- AI 대화 엔진: OpenAI / Gemini / Claude / DeepSeek
- API 키(아이폰 키체인에 저장), 모델 이름, 언어, 마이크, 읽기 속도 등

## API 키 발급

| 엔진 | 링크 | 비고 |
|---|---|---|
| OpenAI | https://platform.openai.com/api-keys | 유료 (크레딧 충전) |
| Gemini | https://aistudio.google.com/apikey | 무료 사용량 있음 |
| Claude | https://console.anthropic.com/settings/keys | 유료 |
| DeepSeek | https://platform.deepseek.com/api_keys | 유료 (저렴) |

키는 GitHub에 올리지 말고, 앱의 **설정 → API 키**에 붙여넣으세요.

## 빌드 & 설치 (Mac 없이)

1. 코드를 `main`에 push 하면 GitHub Actions가 자동으로 빌드합니다.
2. https://github.com/inkas001-debug/LiveTalkAI/actions 에서 최신 실행(초록 체크) → 아래 **Artifacts**의 `LiveTalkAI-ipa` 다운로드 → 압축 풀기 → `LiveTalkAI.ipa`
3. Windows PC에서 **Sideloadly** 실행 → 아이폰 USB 연결 → IPA 끌어 넣기 → Apple ID 입력 → Start
4. 아이폰: 설정 → 일반 → VPN 및 기기 관리 → 내 Apple ID 신뢰
5. 아이폰: 설정 → 개인정보 보호 및 보안 → 개발자 모드 켜기 (처음 한 번)

무료 Apple ID는 7일마다 Sideloadly로 다시 설치해야 합니다. (설정과 API 키는 유지됨)

## 처음 실행할 때

- 마이크, 음성인식, 카메라 권한을 허용하세요.
- 애플 번역은 처음 쓰는 언어 쌍에서 언어 다운로드 창이 뜹니다. 받아 두면 오프라인에서도 됩니다.
