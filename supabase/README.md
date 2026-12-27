# 커플 공유 서버 (Supabase 프로젝트 `photoflip`, Free)

- `schema.sql`: 빈 프로젝트에 한 번 실행한다. 대시보드에서 Authentication > **Allow anonymous sign-ins** 를 켠다.
- 이전 스키마를 적용한 프로젝트는 `lock_membership.sql`로 기기 교체 중의 쓰기 권한 검사를 갱신한다. 기존 데이터와 정책을 유지하며, 최신 `schema.sql`로 시작한 프로젝트에는 이미 반영되어 있다.
- 앱은 `set_order_if_current`로만 공유 순서를 변경한다. 이 함수는 최신 목록과 기기의 기준 순서를 비교한 뒤 내부 함수 `set_order`를 호출한다. 기존 프로젝트는 내부 함수의 직접 실행 권한도 회수하는 `lock_membership.sql`을 적용해야 한다. 격리 시험은 이전 버전의 `schema.sql`과 같은 폴더의 `owner_code.sql`을 준비하고 `python local_test.py /경로/schema.sql lock_membership.sql`로 실행한다.
- `owner_code.sql`: 커플을 처음 만드는 사람은 대시보드 접근 권한이 있는 소유자뿐이다. SQL Editor 에서 실행해 나온 코드(1회용, 1시간)를 앱의 "처음 설정"에 입력한다.
- `server_check.py <소유자 코드>`: 커플이 아직 없는 상태에서 접근 제한을 실제 서버로 검사한다. 끝나면 아래 초기화 SQL 을 실행한다.
- 1주 가까이 쓰지 않으면 Free 프로젝트가 일시정지될 수 있다. 대시보드의 **Restore project** 로 되살린다. 그동안 사진은 기기에 남는다.
- 두 사람 모두 세션과 복구 코드를 잃었다면, 연결만 초기화하고 소유자 코드를 새로 만든다.

```sql
-- 저장된 사진 행과 연결을 모두 지운다. 기기의 추억은 남고 다음 연결 때 다시 올라간다.
-- Storage 의 memories 버킷 파일은 대시보드에서 함께 비운다.
delete from public.couples;
delete from public.attempts;
delete from public.owner_codes;
delete from auth.users where is_anonymous;
```
