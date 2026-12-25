-- 팀 채팅 (사장님 + 직원 + AI) 테이블
-- Supabase 대시보드 > SQL Editor 에서 실행하세요. 기존 waitlist / sample_requests 테이블은 건드리지 않습니다.
-- 실행 후 README.md 의 "구성원 등록"을 이어서 하세요.

create table public.chat_members (
  user_id uuid primary key references auth.users (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 30),
  role text not null default 'staff' check (role in ('owner', 'staff', 'ai'))
);

create table public.chat_rooms (
  id text primary key,
  name text not null,
  sort int not null default 0
);
insert into public.chat_rooms (id, name, sort) values ('all', '전체방', 1), ('ship', '출고방', 2);

create table public.chat_messages (
  id bigint generated always as identity primary key,
  room text not null references public.chat_rooms (id),
  user_id uuid not null default auth.uid() references public.chat_members (user_id),
  body text not null check (char_length(btrim(body)) between 1 and 8000),
  created_at timestamptz not null default now()
);
create index chat_messages_room_idx on public.chat_messages (room, id desc);

-- 상태 흐름:
--   queued(접수) → working(작업 중) → review(확인 대기) → print_requested → printing → done
--   출력할 것이 없으면 working → done, 오류는 failed
create table public.chat_tasks (
  id bigint generated always as identity primary key,
  message_id bigint not null unique references public.chat_messages (id) on delete cascade,
  room text not null references public.chat_rooms (id),
  requester uuid not null references public.chat_members (user_id),
  body text not null,
  status text not null default 'queued' check (status in
    ('queued', 'working', 'review', 'print_requested', 'printing', 'done', 'failed', 'cancelled')),
  files jsonb not null default '[]',
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index chat_tasks_room_idx on public.chat_tasks (room, id desc);

-- PC 프로그램이 켜져 있는지 표시용
create table public.chat_agent (
  id boolean primary key default true check (id),
  last_seen timestamptz not null default 'epoch'
);
insert into public.chat_agent default values;

-- ── 권한 확인 함수 ─────────────────────────────────────────────
create function public.chat_role() returns text
language sql stable security definer set search_path = '' as
$$ select role from public.chat_members where user_id = auth.uid() $$;

-- ── 행 단위 보안: 등록된 구성원만 읽기 가능 ─────────────────────
alter table public.chat_members enable row level security;
alter table public.chat_rooms enable row level security;
alter table public.chat_messages enable row level security;
alter table public.chat_tasks enable row level security;
alter table public.chat_agent enable row level security;

create policy "members read" on public.chat_members for select to authenticated using (public.chat_role() is not null);
create policy "members read" on public.chat_rooms for select to authenticated using (public.chat_role() is not null);
create policy "members read" on public.chat_messages for select to authenticated using (public.chat_role() is not null);
create policy "members read" on public.chat_tasks for select to authenticated using (public.chat_role() is not null);
create policy "members read" on public.chat_agent for select to authenticated using (public.chat_role() is not null);
create policy "members write as self" on public.chat_messages for insert to authenticated
  with check (user_id = auth.uid() and public.chat_role() is not null);

-- 작업 상태는 아래 함수로만 바꿀 수 있습니다. 메시지는 room/body 만 넣을 수 있습니다.
revoke all on public.chat_members, public.chat_rooms, public.chat_messages, public.chat_tasks, public.chat_agent
  from anon, authenticated;
grant select on public.chat_members, public.chat_rooms, public.chat_messages, public.chat_tasks, public.chat_agent
  to authenticated;
grant insert (room, body) on public.chat_messages to authenticated;

-- ── @AI 가 들어간 메시지만 작업으로 등록 ────────────────────────
create function public.chat_queue_task() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.body ~* '(^|\s)@ai(?![a-z0-9.])'
     and (select role from public.chat_members where user_id = new.user_id) <> 'ai' then
    insert into public.chat_tasks (message_id, room, requester, body)
    values (new.id, new.room, new.user_id, new.body);
  end if;
  return new;
end $$;
create trigger chat_queue_task after insert on public.chat_messages
  for each row execute function public.chat_queue_task();

-- ── 사람이 누르는 버튼: 출력 / 취소 / 다시 시도 (요청한 본인 또는 사장님만) ──
create function public.chat_task_action(p_id bigint, p_action text) returns void
language plpgsql security definer set search_path = '' as $$
declare t public.chat_tasks;
begin
  select * into t from public.chat_tasks where id = p_id for update;
  if public.chat_role() is null or public.chat_role() = 'ai' or t.id is null
     or not (t.requester = auth.uid() or public.chat_role() = 'owner') then
    raise exception '요청한 본인이나 사장님만 할 수 있습니다';
  end if;
  if p_action = 'print' and t.status in ('review', 'done')
     and exists (select 1 from jsonb_array_elements(t.files) f where (f ->> 'printable')::boolean) then
    update public.chat_tasks set status = 'print_requested', note = null, updated_at = now() where id = p_id;
  elsif p_action = 'cancel' and t.status in ('queued', 'review', 'print_requested') then
    update public.chat_tasks set status = 'cancelled', note = null, updated_at = now() where id = p_id;
  elsif p_action = 'retry' and t.status = 'failed' then
    update public.chat_tasks set status = 'queued', note = null, updated_at = now() where id = p_id;
  else
    raise exception '지금 상태에서는 할 수 없습니다';
  end if;
end $$;

-- ── PC 프로그램(AI 계정) 전용 함수 ──────────────────────────────
create function public.chat_agent_claim() returns setof public.chat_tasks
language plpgsql security definer set search_path = '' as $$
begin
  if public.chat_role() is distinct from 'ai' then raise exception 'AI 계정 전용입니다'; end if;
  return query
    update public.chat_tasks t
       set status = case t.status when 'queued' then 'working' else 'printing' end, updated_at = now()
     where t.id = (select c.id from public.chat_tasks c where c.status in ('queued', 'print_requested')
                   order by (c.status = 'print_requested') desc, c.id limit 1 for update skip locked)
    returning t.*;
end $$;

create function public.chat_agent_finish(p_id bigint, p_status text, p_reply text default null,
                                         p_files jsonb default null, p_note text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare t public.chat_tasks;
begin
  if public.chat_role() is distinct from 'ai' then raise exception 'AI 계정 전용입니다'; end if;
  select * into t from public.chat_tasks where id = p_id for update;
  if not coalesce((t.status = 'working' and p_status in ('review', 'done', 'failed'))
               or (t.status = 'printing' and p_status in ('review', 'done')), false) then
    raise exception '잘못된 상태 변경: % → %', t.status, p_status;
  end if;
  update public.chat_tasks set status = p_status, files = coalesce(p_files, files), note = p_note, updated_at = now()
   where id = p_id;
  if btrim(coalesce(p_reply, '')) <> '' then
    insert into public.chat_messages (room, user_id, body) values (t.room, auth.uid(), left(p_reply, 8000));
  end if;
end $$;

-- 시작할 때 호출: 초안 작업은 다시 하고, 출력 중이던 것은 중복 출력을 막기 위해 사람에게 되돌립니다.
create function public.chat_agent_recover() returns void
language plpgsql security definer set search_path = '' as $$
begin
  if public.chat_role() is distinct from 'ai' then raise exception 'AI 계정 전용입니다'; end if;
  update public.chat_tasks set status = 'queued', updated_at = now() where status = 'working';
  update public.chat_tasks set status = 'review', updated_at = now(),
         note = '출력 도중 PC 프로그램이 꺼졌습니다. 이미 출력됐는지 확인한 뒤 다시 눌러 주세요.'
   where status = 'printing';
end $$;

create function public.chat_agent_ping() returns void
language plpgsql security definer set search_path = '' as $$
begin
  if public.chat_role() is distinct from 'ai' then raise exception 'AI 계정 전용입니다'; end if;
  update public.chat_agent set last_seen = now();
end $$;

revoke execute on function public.chat_role(), public.chat_queue_task(), public.chat_task_action(bigint, text),
  public.chat_agent_claim(), public.chat_agent_finish(bigint, text, text, jsonb, text),
  public.chat_agent_recover(), public.chat_agent_ping() from public, anon;
grant execute on function public.chat_role(), public.chat_task_action(bigint, text),
  public.chat_agent_claim(), public.chat_agent_finish(bigint, text, text, jsonb, text),
  public.chat_agent_recover(), public.chat_agent_ping() to authenticated;

-- ── 실시간 전송 ─────────────────────────────────────────────────
alter publication supabase_realtime add table public.chat_messages, public.chat_tasks, public.chat_agent;

-- ── 만든 문서 보관함 (비공개) ───────────────────────────────────
insert into storage.buckets (id, name, public) values ('chat-files', 'chat-files', false);
create policy "chat members read files" on storage.objects for select to authenticated
  using (bucket_id = 'chat-files' and public.chat_role() is not null);
create policy "chat ai uploads files" on storage.objects for insert to authenticated
  with check (bucket_id = 'chat-files' and public.chat_role() = 'ai');
