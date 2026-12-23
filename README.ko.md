[English](README.md) · [한국어](README.ko.md) · [日本語](README.ja.md)

# Mugshot

Mac 카메라로 로컬 관리자 인증과 sudo를 수행하고, 이미 로그인한 macOS 세션의 잠금을 해제합니다. Apple silicon과 macOS 14 이상이 필요합니다.

## 설치 및 초기 설정

[GitHub Releases](../../releases)에서 `Mugshot.pkg`를 받아 설치하거나 `brew tap hwajin-me/macfaceid https://github.com/hwajin-me/macfaceid.git` 후 `brew install --cask hwajin-me/macfaceid/mugshot`을 실행하세요. 앱을 열고 카메라 권한을 허용한 뒤 **얼굴**에서 등록하고 **개요**에서 인식을 테스트합니다.

## 상세 설정

**일반**에서 로그인 시 실행, Dock·메뉴 막대 표시, 메뉴 막대 아이콘을 설정합니다. **업데이트**에서 수동 확인과 자동 확인·설치를 관리합니다.

| 설정 | 사용 방법 |
| --- | --- |
| 얼굴 및 카메라 | 기본·보조 카메라를 각각 선택합니다. 전원 연결 중 카메라 재사용을 켜면 인식 사이에도 카메라 세션을 유지합니다. |
| 얼굴 보안 | 고개 돌리기, 주시, 깜빡임, 시선을 설정합니다. 간편 재인식은 최근 성공 이후 정해진 시간 내에 새 일치 프레임 3장을 요구합니다. |
| 터미널 및 프롬프트 | 로컬 sudo 및 관리자 인증 순서를 설정합니다. 스마트카드를 페어링한 후, macOS가 지원 창에 카드를 표시하면 선택하고 PIN 안내를 따릅니다. |
| macOS 세션 | 잠금 해제 권한 체크리스트를 완료한 후 사용할 화면과 인식 트리거를 선택합니다. |
| iCloud 및 Mac | 암호화된 얼굴·프로필 백업을 만든 뒤 다른 Mac에서 같은 암호로 열고 복원을 승인합니다. 카메라와 화면 설정은 기기별로 관리됩니다. |

## 노치와 HUD

**노치 및 모션**에서 아이콘, 크기, 애니메이션 속도, 상황별 제목과 문구를 변경합니다. 테두리·광원 색상, 광원 강도와 밝기를 별도로 조절합니다. **터미널 및 프롬프트**에서 선택적으로 다른 곳을 클릭한 뒤 검증된 관리자 창으로 돌아가도록 설정할 수 있습니다. **미리보기**로 카메라 인증 없이 결과를 확인할 수 있습니다.

| 성공 | 조명 안내 | 인식 실패 |
| --- | --- | --- |
| ![성공 HUD](.github/assets/screenshots/notch-success.png) | ![조명 안내 HUD](.github/assets/screenshots/notch-warning.png) | ![실패 HUD](.github/assets/screenshots/notch-error.png) |

## 개인정보 및 제거

얼굴 인식은 Mac에서 처리합니다. 선택적으로 저장한 로그인 암호는 해당 Mac의 키체인에 보관합니다. 2D 카메라 인식에는 사진·영상 위조에 대한 한계가 있습니다. FileVault, 재시동 후 첫 로그인, SSH sudo, 타사 앱 암호 필드는 지원 범위 밖입니다.

앱에서 **Mugshot 제거…**를 선택하면 macOS 인증 설정을 복원합니다. 명령줄 옵션은 [영문 README](README.md#troubleshooting-and-removal)를 참고하세요.
