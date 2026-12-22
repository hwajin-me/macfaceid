# Mugshot Mac 간 sudo 추가 승인

이 저장소는 `swiftc`와 패키징 스크립트로 빌드합니다. Xcode 프로젝트 파일은 없습니다. 프로파일 생성과 인증서 발급에는 Apple Developer 팀 권한이 필요합니다.

## 1. 인증서와 프로비저닝

빌드할 Mac에서 저장소 루트로 이동하고 아래 명령을 실행합니다.

```bash
xcodebuild -version
open -a Xcode
security find-identity -v | grep 'Developer ID'
open https://developer.apple.com/account/resources/identifiers/list
open https://developer.apple.com/account/resources/profiles/list
open https://icloud.developer.apple.com/dashboard/
```

1. Xcode의 Settings → Accounts에서 팀을 선택합니다. Manage Certificates 및 Apple Developer 포털에서 같은 팀의 **Developer ID Application**과 **Developer ID Installer**를 준비합니다. 두 인증서의 개인 키가 빌드 Mac에 있어야 합니다.
2. [Identifiers](https://developer.apple.com/account/resources/identifiers/list)에서 명시적 macOS App ID `us.myong.mugshot`을 등록합니다. iCloud → CloudKit을 활성화하고 `iCloud.us.myong.mugshot` 컨테이너를 연결합니다.
3. [CloudKit Console](https://icloud.developer.apple.com/dashboard/) 개발 환경에서 레코드 유형 `MugshotPeer`와 **Bytes** 필드 `signingKey`를 생성하고 스키마를 Production에 배포합니다. 기본 비공개 데이터베이스를 사용합니다. 공개 읽기나 쓰기 권한은 필요 없습니다.
4. [Profiles](https://developer.apple.com/account/resources/profiles/list)에서 Distribution → Developer ID를 선택하고 App ID와 Developer ID Application 인증서를 지정합니다. 다운로드한 파일을 `~/Downloads/Mugshot.provisionprofile`로 저장합니다. 인증서나 프로파일을 Git에 추가하지 마세요.

[Apple의 CloudKit 설정 안내](https://developer.apple.com/documentation/cloudkit/enabling-cloudkit-in-your-app)와 [macOS 지원 기능](https://developer.apple.com/help/account/reference/supported-capabilities-macos)을 참고하세요.

## 2. 빌드 및 공증

현재 작업 Mac의 준비된 가상 환경에서 실행합니다. 스크립트는 현재 작업 트리를 빌드하며 Git 커밋이나 게시를 하지 않습니다. 기존 앱의 모델 폴더를 사용할 수 있습니다. 빌드 중에는 같은 저장소에서 다른 빌드를 실행하지 마세요.

```bash
export MUGSHOT_PROFILE="$HOME/Downloads/Mugshot.provisionprofile"
bash scripts/peer-package.sh --check
bash scripts/peer-package.sh
```

Application 인증서가 여러 개라면 해당 인증서의 지문을 `LOCAL_SIGN_IDENTITY`로 지정합니다. 프로파일의 앱 ID, 만료일, 팀, 인증서 및 CloudKit 권한을 검사합니다. 앱 루트에만 CloudKit 권한을 추가하고 개발자 서명 및 패키지 서명을 검증합니다.

최초 한 번만 공증 자격 증명을 등록합니다. 앱 전용 암호는 대화형 프롬프트에 입력합니다.

```bash
xcrun notarytool store-credentials mugshot-notary
```

아래 명령은 서명된 PKG를 Apple에 제출하고 승인 후 티켓을 첨부합니다. [Apple 공증 안내](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

```bash
bash scripts/peer-notarize.sh
open dist/Mugshot-peer.pkg
```

동일한 공증 완료 PKG를 두 Mac에 설치합니다. 요청 Mac에서는 설치할 때 sudo 구성 요소를 선택합니다. 각 Mac에 필요한 권한을 다시 승인합니다. 이전 서명의 앱과 키체인 접근 권한은 자동으로 이전되지 않습니다.

## 3. 사용 범위

- 양쪽 Mac의 Preferences에서 **Allow sudo approval requests from my Macs**를 켭니다. 로컬 네트워크와 방화벽 권한을 요청하면 해당 앱에 허용합니다. 승인 Mac의 시스템 설정 → 네트워크 → 연결 세부사항에서 로컬 IPv4 주소를 확인합니다.
- 요청 Mac에서 **Require another Mac after local sudo verification**을 켜고 승인 Mac의 사설 IPv4 주소를 입력합니다. 역할을 바꾸려면 반대쪽에서도 설정합니다. 이 설정은 동기화하지 않습니다.
- 두 Mac에서 같은 iCloud 계정으로 로그인하고 같은 IPv4 서브넷의 Wi-Fi 또는 Ethernet에 연결합니다. Apple의 비공개 CloudKit 데이터베이스 확인에 인터넷이 필요합니다. 직접 연결은 TCP 47681을 사용합니다. 외부 포트 전달을 설정하지 마세요.
- 두 Mac 모두 화면이 켜져 있고 사용자 세션이 잠금 해제되어야 합니다. 요청 Mac에서 `sudo -k && sudo true`를 실행하고 로컬 인증을 통과하면 다른 Mac에 추가 승인 요청이 표시됩니다. 자신이 방금 요청한 경우에만 양쪽의 8자리 코드를 비교하고 승인 Mac에서 macOS 인증을 완료합니다. PAM 요청에는 실제 명령문이 표시되지 않습니다.
- 일회성 요청은 30초 후 만료합니다. 잠금, 화면 꺼짐, 잠자기, 계정 변경, 서명 오류, 경로 불일치 시 진행 중인 요청을 폐기합니다. 서명 키는 이 기기 전용 키체인 항목(첫 잠금 해제 후 접근)에 보관되고, iCloud 계정이 바뀌면 교체됩니다. CloudKit에는 그 공개 키 레코드 하나만 갱신됩니다. 승인 Mac의 공개 키는 설정의 "페어링"으로 루트 소유 봉인(`peerKey`)에 저장되며, 엔진은 이 봉인된 키로만 승인 서명을 검증합니다.
- 승인 범위는 Mugshot의 sudo 인증 경로입니다. 일반 sudo 비밀번호 대체 경로와 sudo 자체의 인증 캐시는 그대로입니다. 명령 원격 실행, 원격 세션 잠금 해제, Apple Pay 또는 키체인 권한 승인 기능은 없습니다. 내부망 대역 검사만으로 악의적인 트래픽 중계나 신뢰할 수 없는 장비를 물리적으로 판별할 수는 없습니다.


## 잠금 화면의 다른 Mac 승인 (기본 OFF)

잠금 화면 승인은 얼굴 인식을 대신하지 않고 그 뒤에 붙는 추가 단계입니다. 요청 Mac A의 봉인에
"다른 Mac 필요"(`peerRequired`)와 페어링된 키가 있을 때만 동작합니다. 엔진은 잠금 화면 검사(`VERIFY_LOCK`)
안에서 얼굴이 일치한 뒤 카메라를 끄고 HUD에 "다른 Mac에서 승인"을 표시하며, 최대 35초 동안 B의 승인을 기다립니다.
얼굴 인식이 실패하면 승인 요청 없이 macOS 암호 입력으로 넘어갑니다(두 번째 검사는 없습니다).

승인 Mac B에서는 "내 다른 Mac의 잠금 해제 승인" 스위치(`faceid.peerUnlock`)가 켜져 있어야 잠금 해제
요청에 응답합니다. 이 스위치는 B 자신의 잠금 해제에는 아무 영향이 없습니다.
B는 깨어 있고 잠금 해제된 동일 iCloud 계정의 사설 Wi-Fi/Ethernet 서브넷 Mac이어야 합니다.
B의 LocalAuthentication 창에는 서명된 A의 이름, 주소, 요청 코드와 화면 잠금 해제 목적이 표시됩니다.
이름은 표시용이며 기기 신뢰는 봉인된 공개키로 확인합니다.

프로토콜 v2는 sudo/unlock 목적 바이트, 32바이트 nonce, 수신/발신 공개키,
30초 이내 만료 시각 및 기기 이름을 요청 서명에 포함합니다. 승인 서명은 전체 요청에 바인딩됩니다.
발신 공개키가 A의 기기 ID이며, A는 목적·기기 ID·nonce·서명·만료 및 단일 사용을 검사합니다.
nonce는 SecRandomCopyBytes로 생성한 양측 난수를 SHA-256으로 결합합니다.
요청과 승인 서명은 서로 다른 v2 도메인을 사용합니다. v1과는 호환되지 않으므로 두 Mac을 함께 갱신하세요.
기존 sudo 기능은 v2에서 유지되며 unlock 승인을 sudo에 사용할 수 없습니다.

발신 요청 및 수신 승인 프롬프트는 각각 10초당 1회, 5분당 5회로 제한됩니다.
사용한 nonce는 메모리에서 유효기간 동안 보관하며 연결에는 단조 시계 30초 제한도 적용합니다.
재시작 후에는 새 난수의 진행 중 요청만 응답을 받을 수 있습니다.
A는 엔진이 승인을 확인한 뒤에도 잠금 세션, loginwindow 서명/대상 PID, 사용자 동의, 입력 변경 및 설정을 재확인한 뒤
기존 LockScreenPasswordDelivery 경로로 자체 키체인 암호만 입력합니다. 암호는 네트워크에 보내지 않습니다.

검증 범위: 독립 Swift 프로토콜 테스트 및 앱 소스 컴파일. 실제 두 Mac의 iCloud 프로비저닝,
잠금 화면의 키체인 접근, LocalAuthentication 표시와 암호 입력은 서명된 설치본에서 별도 확인해야 합니다.
LAN 전송은 암호화되지 않으므로 기기 이름/요청 코드는 같은 네트워크에서 관찰될 수 있습니다.
