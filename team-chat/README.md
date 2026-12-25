# 팀 채팅

사장님, 직원, AI가 함께 쓰는 비공개 채팅방입니다. `@AI`를 붙여 요청하면 PC의 프로그램이 바로 반응해 라벨, 명세서, 송장 엑셀, 서류의 초안을 만듭니다. 사람이 확인하고 **출력**을 눌러야 인쇄됩니다.

## 설치 (한 번만)

### 1. 데이터베이스
Supabase 대시보드 > SQL Editor 에서 `setup.sql` 전체를 붙여 넣고 실행합니다.

### 2. 구성원 등록
1. Authentication > Users > Add user 로 계정 4개(사장님, 직원 2명, AI)를 만듭니다. "Auto Confirm User"를 켭니다.
2. SQL Editor 에서 이메일과 이름을 바꿔 실행합니다.

```sql
insert into public.chat_members (user_id, name, role)
select u.id, v.name, v.role
from (values
  ('사장님이메일', '사장님', 'owner'),
  ('직원1이메일', '직원1', 'staff'),
  ('직원2이메일', '직원2', 'staff'),
  ('AI이메일', 'AI', 'ai')
) as v (email, name, role)
join auth.users u on u.email = v.email;
```

`4 rows`가 나와야 합니다. 직원이 그만두면 Authentication > Users 에서 계정을 차단(Ban)하세요.

### 3. 업무용 PC (윈도우)
1. [Node.js](https://nodejs.org) LTS(22.12 이상)와 [SumatraPDF](https://www.sumatrapdfreader.org)를 설치합니다.
2. 이 저장소를 내려받습니다. `team-chat/agent` 폴더만 따로 옮기면 동작하지 않습니다.
3. `agent` 폴더에서 명령 프롬프트를 열고 `npm install`을 실행합니다.
4. `.env.example`을 `.env`로 복사해 AI 계정, [Claude API](https://platform.claude.com) 키, 프린터 이름을 적습니다.
5. `data` 폴더에 거래처, 품목, 회사 정보를 넣습니다. (`data/README.md` 참고)
6. `start.bat`을 실행합니다. 창을 닫으면 AI가 멈춥니다. PC를 켤 때 자동으로 시작하려면 `start.bat`의 바로 가기를 시작프로그램 폴더(`Win+R` > `shell:startup`)에 넣습니다.

프로그램은 한 대의 PC에서만 실행하세요.

### 4. 접속
사이트 주소 뒤에 `/team-chat/`을 붙여 열고, 휴대폰에서는 "홈 화면에 추가"를 누릅니다.

## 알아 둘 점
- 택배 접수는 하지 않습니다. 송장 엑셀을 내려받아 택배사 프로그램에 올려야 합니다.
- 출력과 취소는 요청한 본인과 사장님만 할 수 있습니다.
- 휴대폰 푸시 알림과 사진 첨부는 아직 없습니다.
- `data` 폴더 내용, 최근 대화, 최근 문서가 요청할 때마다 Claude API로 전송됩니다. 사용하는 모델(Claude Opus 5.6)은 데이터를 30일간 보관하는 조건으로 제공됩니다.
- 이 저장소는 공개되어 있습니다. 거래처 자료, 비밀번호, API 키를 올리지 마세요.
