# SideStore Source 배포 구조와 점검 (2026-12-24)

**상태: 공개 Release 없음. 전체 CI, Opus 검증, 사용자 승인 전에는 게시하지 않습니다.**

## 안정 버전 후보

- 1.2.0 (7), 커밋 `a9f63e1`, 로컬 태그 `stable-candidate-1.2.0-7`
- 실기기 확인한 IPA의 SHA-256: `f3e9f7ae8b7276b94ecca26cf7b5ce91e84a8d84a2b1bd5d13d082f5c384b19b`
- 게시 실행은 IPA를 새로 빌드합니다. 게시본은 위 파일과 다른 파일이므로 실기기에서 다시 확인합니다.

## 구조 (기존 구현 유지)

| 항목 | 내용 |
|---|---|
| 게시 경로 | `ios-verification.yml`의 release 작업 (`release=true`, `notes` 필수) |
| Release | 태그 `v<버전>`, 자산 `PhotoFlip-<버전>.ipa`, `.sha256`, `apps.json` |
| Source 주소 | `releases/latest/download/apps.json` |
| apps.json | `scripts/source.py`가 생성. 새 버전을 `versions` 맨 앞에 추가 |
| 비용 | 공개 저장소의 표준 러너와 Release. 0원 |

GitHub Pages나 별도 서버는 필요 없습니다.

## 형식 검토 (AltStore Source 문서 기준, SideStore는 같은 형식을 사용)

- 버전 항목의 `version`, `buildVersion`, `date`, `downloadURL`, `size`를 모두 만듭니다.
- 업데이트는 `versions[0]`과 설치된 버전을 비교합니다. 날짜는 보지 않습니다.
- `appPermissions.privacy`는 IPA의 `Info.plist`에서 가져옵니다. `entitlements`는 빈 배열입니다.
- `marketplaceID`는 넣지 않습니다. 넣으면 SideStore가 공증 Source로 판단합니다.
- `python3 scripts/source_test.py` 통과.
- 7버전 IPA로 `apps.json` 생성 시험 통과. 버전 항목의 키 이름이 SideStore `6032424a`의 `AppVersion.swift`와 일치합니다. 아이콘 주소는 `200`입니다.
- 사용 중인 SideStore는 Checksum 검사 ON(`sha256` 제공), Permission 검사 OFF(기본값)입니다.
- 설치 파일 사본: `C:\PhotoFlip-SideStore-local\sidestore-0.7.0-alpha\SideStore.ipa`.

## 업데이트 때 데이터 유지

| 데이터 | 위치 | 유지 조건 |
|---|---|---|
| 추억 사본 | `Application Support/Memories` | 삭제하지 않고 덮어 설치, 같은 Apple ID |
| 설정(자동 변환 등) | `UserDefaults` | 위와 같음 |
| 반전 편집 기록 | 사진 보관함 | 식별자가 코드에 고정(`com.photoflip.princess.horizontal-mirror`)이라 계정과 무관 |

## 개인정보

- CI가 저장소의 아이콘 외 이미지를 거부하고, IPA 안의 이미지도 검사합니다.
- 2026-12-24 확인: 전체 Git 이력에 사진·영상·인증서 파일 없음, 커밋 작성자 주소는 noreply와 가상 주소뿐.
- 릴리스 노트에 개인 정보를 쓰지 않습니다. 게시한 파일은 누구나 받을 수 있습니다.

## 게시 전에 남은 일

1. **전체 CI 통과.** 직전 Intel 실행은 UI 러너 초기화에 실패했고, arm64 무료 러너는 배정되지 않았습니다.
2. **Opus 독립 검증.** 운영자 grant가 필요합니다.
3. **새 iPhone 설치 확인.** `INSTALL.md`를 처음부터 따라 해 설치, 앱 설치, 업데이트, 7일 갱신을 확인합니다. 기존 iPhone에서는 SideStore Refresh All까지 확인했습니다.
4. **IPA 설치본에서 Source 설치본으로 넘어갈 때 데이터 유지.** 실기기에서 확인한 적이 없습니다. 시험용 추억 사진으로 먼저 확인합니다.
5. **게시 후 업데이트 버튼 확인.** `downloadURL` 리디렉션 처리는 공식 문서에 없습니다.

## 운영 규칙

- 같은 버전 번호는 다시 게시할 수 없습니다. 수정본은 1.2.1처럼 올립니다.
- 앱과 무관한 Release를 "latest"로 만들지 않습니다. Source 주소가 깨집니다.
- 게시한 Release의 IPA를 바꾸지 않습니다. `apps.json`의 해시와 달라집니다.

## 게시 순서 (각 단계는 승인 후)

1. `build/public`에서 전체 CI를 `release=false`로 실행해 통과시킵니다.
2. Opus 독립 검증을 받고 지적을 처리합니다.
3. `INSTALL.md`, `DISTRIBUTION.md`를 커밋하고 push합니다.
4. 같은 커밋으로 `release=true`와 `notes`를 넣어 실행합니다. 이 실행이 테스트를 다시 통과해야 게시됩니다.
5. iPhone에서 Source를 추가해 설치, 데이터 유지를 확인합니다.
