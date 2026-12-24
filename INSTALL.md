# 뽀또포토 처음 설치하기 (Windows PC + iPhone)

2026-12-24에 정상 작동 중인 iPhone에서 확인한 구성(iLoader + SideStore + WireGuard)을 그대로 따릅니다. 처음 한 번만 PC가 필요합니다.
새 iPhone마다 따로 만드는 것은 **Apple ID 로그인, 페어링 파일, WireGuard 설정**입니다. 다른 기기의 파일을 복사하지 마세요.
현재 배포판: **뽀또포토 1.2.0 (7)** · [GitHub Release](https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/tag/v1.2.0) · 2026-12-24 게시

**확인하지 않은 것:** iOS 26에서의 설치(확인한 구성은 iOS 18.7.7뿐), Source를 통한 실기기 설치, IPA로 설치한 앱을 Source 설치로 바꿀 때의 데이터 유지.

## 준비물

- Windows 8 이상 PC (32비트와 Windows 10 on Arm은 지원하지 않습니다)
- 암호가 설정된 iPhone, **iOS 17 이상** (뽀또포토 기준)
- USB 케이블, Wi-Fi (모바일 데이터로는 되지 않습니다)
- 본인의 Apple ID (무료 계정 가능)
- 비용 0원 (유료 개발자 계정, 유료 인증서, 서버 없음)

## 확인한 구성

| 항목 | 버전 | 받는 곳 |
|---|---|---|
| iPhone | iOS 18.7.7 (22H340) | |
| iLoader (Windows) | 2.4.3 | [iloader-windows-x64.msi](https://github.com/nab138/iloader/releases/download/v2.4.3/iloader-windows-x64.msi) |
| SideStore | 0.7.0-20260911.328+6032424a | [0.7.0-alpha의 SideStore.ipa](https://github.com/SideStore/SideStore/releases/download/0.7.0-alpha/SideStore.ipa) |
| WireGuard | 1.0.16 (27) | [App Store](https://apps.apple.com/app/wireguard/id1441195209) |

`SideStore.ipa` SHA-256: `e334f86e6ceeab2e0d886c07611246533f474bb18838cf13ebc09ed1f0d622b5`

다른 iOS 버전(특히 26.4 이상)에서 이 구성이 되는지는 확인하지 않았습니다.

## 1. PC 설정

1. iTunes를 설치합니다. 공식 문서는 Apple 사이트에서 받은 iTunes를 권장합니다.
2. [iLoader 2.4.3](https://github.com/nab138/iloader/releases/download/v2.4.3/iloader-windows-x64.msi)을 설치합니다. 이미 설치한 PC라면 그대로 씁니다. 공식 배포처는 `github.com/nab138/iloader`와 `iloader.app`뿐입니다.

## 2. iPhone 준비

App Store에서 **WireGuard**를 설치합니다.

LocalDevVPN은 App Store에서 삭제돼 쓰지 않습니다. WireGuard 방식은 SideStore 공식 문서의 [대체 방법](https://docs.sidestore.io/docs/advanced/alternative)입니다.

## 3. SideStore 설치

1. iPhone을 USB로 연결하고 "이 컴퓨터를 신뢰"를 누른 뒤 암호를 입력합니다.
2. iLoader를 열고 본인의 Apple ID로 로그인합니다. 대소문자를 구분합니다.
3. iPhone을 선택하고 **Install SideStore (Stable)**을 누릅니다. 페어링 파일은 iLoader가 자동으로 넣습니다.

**Stable은 누를 때의 최신 버전을 받습니다.** 설치 후 SideStore의 Settings 맨 아래 버전이 위 표와 다르고 문제가 생기면, 표의 `SideStore.ipa`를 내려받아 iLoader의 IPA 가져오기로 설치한 뒤 아래 "페어링 파일 다시 넣기"의 4번(Place)을 합니다. 이 대체 방법은 새 기기에서 해 보지 않았습니다.

## 4. iPhone에서 신뢰 설정

1. 설정 → 일반 → VPN 및 기기 관리 → 개발자 앱에서 본인 Apple ID를 선택하고 **신뢰**합니다. iOS 18 이상은 **허용 및 재시동**입니다.
2. 설정 → 개인정보 보호 및 보안 → 맨 아래 **개발자 모드**를 켭니다. iPhone이 다시 시작됩니다.

## 5. WireGuard 연결과 첫 갱신

1. SideStore → **Settings → User Customizations → Export WireGuard Config**를 눌러 `SideStore.conf`를 WireGuard로 보냅니다.
2. WireGuard에서 VPN 구성 추가를 **허용**합니다.
3. SideStore의 같은 화면에서 **EMProxy (WireGuard) Server**를 켭니다. 처음에는 꺼져 있습니다.
4. SideStore를 완전히 종료한 뒤 다시 엽니다.
5. WireGuard에서 SideStore 터널을 켭니다.
6. SideStore에 3단계와 **같은 Apple ID**로 로그인합니다.
7. My Apps에서 **7 DAYS** 표시를 눌러 한 번 갱신합니다.

설치, 업데이트, 갱신할 때마다 WireGuard 터널을 켜야 합니다.

### 나머지 설정

바꾸지 말고 기본값을 확인만 합니다.

| User Customizations 항목 | 값 |
|---|---|
| Minimuxer Backend | idevice |
| Bundle Identifier / iOS Version / App Version / Checksum (SHA-256) Check | ON |
| App File Size Check, Permission Checks | OFF |

## 6. 뽀또포토 설치 (Source)

WireGuard 터널을 켠 뒤 iPhone Safari에서 아래 주소를 열면 SideStore에 Source가 추가됩니다. SideStore를 먼저 설치해야 합니다.

```
sidestore://source?url=https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/latest/download/apps.json
```

주소가 열리지 않으면 SideStore의 Sources에서 아래 주소를 직접 추가합니다.

```
https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/latest/download/apps.json
```

추가된 Source에서 뽀또포토의 **Install**을 누릅니다. 처음 실행하면 **전체 사진 접근**을 허용합니다.

### 대체 방법: IPA 파일로 직접 설치

Source 설치가 안 될 때 씁니다.

1. iPhone Safari에서 [PhotoFlip-1.2.0.ipa](https://github.com/kimkangmin0826/PhotoFlip-public-build/releases/download/v1.2.0/PhotoFlip-1.2.0.ipa)를 내려받습니다. 파일 앱에 저장됩니다.
2. WireGuard 터널을 켭니다.
3. SideStore → **My Apps → +** 에서 그 파일을 고릅니다.

`PhotoFlip-1.2.0.ipa` SHA-256: `ee77e35ab67dc134cbf12db9110f58c563b9fe769e2d29e6e4c03a67996c7cf7`

IPA로 설치한 앱은 Source와 연결되지 않아 Update 버튼이 나오지 않습니다. 나중에 Source 화면에서 **Install**을 누르면 같은 Apple ID일 때 기존 앱 위에 설치될 것으로 코드상 판단하지만, **실기기에서 확인한 적이 없습니다.** 앱을 삭제하지 말고, 중요한 추억 사진이 있으면 시험용 사진으로 먼저 확인하세요.

## 업데이트

SideStore에서 뽀또포토의 Update를 누릅니다. 앱 데이터와 추억 사진을 지키려면 다음을 지켜 주세요.

- **업데이트 전에 앱을 삭제하지 마세요.** 삭제하면 앱에 저장한 추억 사본이 함께 지워집니다.
- **항상 같은 Apple ID를 쓰세요.** SideStore는 계정마다 다른 앱 식별자를 붙입니다. 계정을 바꾸면 새 앱으로 설치되고 추억이 넘어가지 않습니다.
- 사진 보관함의 사진은 앱을 지워도 남습니다.

## 7일마다 갱신

무료 계정으로 설치한 앱은 7일 뒤에 열리지 않습니다. 그 전에 Wi-Fi에서 WireGuard 터널을 켜고 SideStore의 My Apps에서 갱신합니다. 자동 갱신만 믿지 말고 남은 날짜를 확인하세요. 만료만 된 상태라면 앱을 삭제하지 말고 다시 갱신합니다.

무료 계정 제한: SideStore를 포함해 앱 3개까지, 일주일에 App ID 10개까지입니다.

## 갱신이 안 될 때

"VPN tunnel iface is up but tunnel peer IP is not yet reachable" 같은 오류가 나면 SideStore를 **완전히 종료하고 다시 연 뒤** 갱신합니다. SideStore의 [알려진 문제](https://github.com/SideStore/SideStore/issues/1839)입니다.

### 페어링 파일 다시 넣기

iOS 업데이트나 초기화 후, 또는 이유 없이 만료될 수 있습니다.

1. iPhone을 USB로 연결하고 iLoader를 엽니다.
2. **Delete Stored Pairing**을 누릅니다.
3. 기기 목록에서 iPhone을 선택하고, iPhone에서 **신뢰**를 누릅니다.
4. **Manage Pairing File** → SideStore 옆의 **Place**를 누릅니다.

## 주의

- Apple ID 암호는 본인 기기에만 입력합니다. 다른 사람에게 알려 주거나 대신 로그인하게 하지 마세요.
- 페어링 파일과 인증서는 누구에게도 보내지 말고 GitHub에 올리지 마세요.

공식 문서: [준비물](https://docs.sidestore.io/docs/installation/prerequisites) · [WireGuard 대체 방법](https://docs.sidestore.io/docs/advanced/alternative) · [설치](https://docs.sidestore.io/docs/installation/install) · [페어링 파일](https://docs.sidestore.io/docs/advanced/pairing-file) · [FAQ](https://docs.sidestore.io/docs/faq)
