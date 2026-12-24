# SideStore Source 배포 구조와 점검 (2026-12-24)

**상태: v1.2.0 (7) 게시됨(2026-12-24, 커밋 `4154df7`).** 다음 게시도 전체 CI, 검증, 사용자 승인 후에만 합니다.

- 전체 CI: run `51472420167`, 50개 통과, 실패 0
- 게시: run `51479964129` (`publish_run`, 재빌드 없음)
- 게시 IPA SHA-256: `ee77e35ab67dc134cbf12db9110f58c563b9fe769e2d29e6e4c03a67996c7cf7`

## 안정 버전 후보

- 1.2.0 (7), 커밋 `a9f63e1`, 로컬 태그 `stable-candidate-1.2.0-7`
- 실기기 확인한 IPA의 SHA-256: `f3e9f7ae8b7276b94ecca26cf7b5ce91e84a8d84a2b1bd5d13d082f5c384b19b`
- 게시할 IPA는 전체 테스트를 통과한 실행의 산출물입니다. 위 파일과는 다른 파일이므로 게시 전에 실기기에서 확인합니다.

## 구조

| 항목 | 내용 |
|---|---|
| 게시 경로 | `ios-verification.yml`의 release 작업 (`release=true`, `publish_run`, `notes`) |
| Release | 태그 `v<버전>`, 자산 `PhotoFlip-<버전>.ipa`, `.sha256`, `apps.json` |
| Source 주소 | `releases/latest/download/apps.json` |
| apps.json | `scripts/source.py`가 생성. 새 버전을 `versions` 맨 앞에 추가해 이전 버전을 보존 |
| 비용 | 공개 저장소의 표준 러너와 Release. 0원 |

GitHub Pages나 별도 서버는 필요 없습니다.

## 형식 검토 (AltStore Source 문서 기준, SideStore는 같은 형식을 사용)

- 버전 항목의 `version`, `buildVersion`, `date`, `downloadURL`, `size`, `sha256`을 모두 만듭니다.
- 업데이트는 `versions[0]`과 설치된 버전을 비교합니다. 날짜는 보지 않습니다.
- `appPermissions.privacy`는 IPA의 `Info.plist`에서 가져옵니다. `entitlements`는 빈 배열입니다.
- `marketplaceID`는 넣지 않습니다. 넣으면 SideStore가 공증 Source로 판단합니다.
- CI가 매 실행 `scripts/source_test.py`를 돌립니다.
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

- CI가 저장소의 아이콘 외 이미지를 거부하고, IPA 안의 이미지·영상도 검사합니다.
- 2026-12-24 확인: 전체 Git 이력에 사진·영상·인증서 파일 없음, 커밋 작성자 주소는 noreply와 가상 주소뿐.
- 릴리스 노트에 개인 정보를 쓰지 않습니다. 게시한 파일은 누구나 받을 수 있습니다.

## 게시 순서 (새 버전마다 같음)

1. `MARKETING_VERSION`(x.y.z, 게시된 것보다 커야 함)과 `CURRENT_PROJECT_VERSION`을 올리고 모든 커밋을 `build/public`에 push합니다.
2. 전체 CI를 `tests=true`, `release=false`로 실행해 통과시킵니다. 실행 ID를 적어 둡니다. 산출물은 30일 보관됩니다.
3. 산출물의 IPA를 iPhone에서 확인합니다.
4. 승인 후 `release=true`, `publish_run=<실행 ID>`, `notes=<변경 내역>`으로 실행합니다. 다시 빌드하지 않고 3에서 확인한 파일을 게시합니다.
5. iPhone의 Source에서 설치·업데이트와 데이터 유지를 확인합니다.

`publish_run`은 같은 커밋에서, 전체 테스트, 단독 실행 점검, 작은 화면 점검이 실제로 통과한 실행만 받습니다. IPA 전용(`tests=false`) 실행은 거부합니다.

## 게시 실패와 복구

| 상황 | 조치 |
|---|---|
| 게시 작업이 실패하고 Release가 없음 | 같은 `publish_run`으로 다시 실행 |
| 초안(Draft) Release가 남음 | GitHub의 Releases 화면에서 초안을 삭제하고 다시 실행 |
| 게시한 버전에 결함 | Releases 화면에서 이전 버전을 "latest"로 지정해 Source를 되돌리고, 수정본은 더 높은 버전으로 게시 |
| 첫 게시본에 결함 | Releases 화면에서 해당 Release를 초안으로 바꿔 Source를 내리고, 수정본을 게시하기 전에 그 초안을 삭제 |

이미 업데이트한 iPhone은 Source를 되돌려도 이전 버전으로 내려가지 않습니다. 위 복구 절차는 아직 해 본 적이 없습니다.

## CI 러너

- 무료 표준 러너만 씁니다: `macos-26`, `macos-15`, `macos-26-intel`, `macos-15-intel`.
- arm64 러너는 용량 부족으로 15분 뒤 취소될 수 있습니다([actions/runner-images#15291](https://github.com/actions/runner-images/issues/15291)). 코드 문제가 아니며 다른 러너로 다시 실행합니다.
- UI 테스트 실행기가 시작하지 못하면 새 시뮬레이터에서 1회만 재시도합니다. 테스트가 하나라도 실행된 뒤의 실패는 재시도하지 않습니다.
- 사진 권한은 UI 테스트의 `setUp`이 처리합니다. 테스트 이름과 실행 순서에 의존하지 않으며, CI가 권한이 필요한 테스트 하나를 새 시뮬레이터에서 단독 실행해 확인합니다.
- Intel 러너는 느립니다(2026-12-24 `macos-15-intel`: 앱 첫 실행 83초). 게시용 전체 실행은 arm64를 우선합니다.
- `tests=false`는 실기기 시험용 IPA만 만들며 게시할 수 없습니다.

## 미검증

1. iOS 26에서의 SideStore 설치와 앱 동작(실기기 확인은 iOS 18.7.7)
2. IPA 설치본에서 Source 설치본으로 넘어갈 때 데이터 유지
3. 게시본(CI 빌드) IPA의 실기기 설치, Source 설치, Update 버튼
4. 새 iPhone에서 `INSTALL.md` 처음부터 따라 하기, 7일 갱신
5. 게시 실패 복구 절차

## 운영 규칙

- 같은 버전 번호는 다시 게시할 수 없습니다. 수정본은 1.2.1처럼 올립니다.
- 앱과 무관한 Release를 "latest"로 만들지 않습니다. Source 주소가 깨집니다.
- 게시한 Release의 IPA를 바꾸지 않습니다. `apps.json`의 해시와 달라집니다.
