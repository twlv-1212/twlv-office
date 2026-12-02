-- =====================================================================
-- 합동 비서실 — Supabase 스키마 (비밀번호 잠금 / RLS + SECURITY DEFINER RPC)
-- 공개 저장소에 그대로 올려도 되는 DDL. 비서실 키는 여기에 없습니다.
-- =====================================================================

-- 1) 기존 공개 정책 제거 + 테이블 잠금 -------------------------------
drop policy if exists anon_all_agents   on public.agents;
drop policy if exists anon_all_messages on public.messages;
drop policy if exists anon_all_tasks    on public.tasks;

create table if not exists public.office_config (
  key text primary key,
  value text not null,
  updated_at timestamptz not null default now()
);

create table if not exists public.meeting_rooms (
  id text primary key,
  title text not null default '회의실',
  topic text,
  is_open boolean not null default true,
  updated_at timestamptz not null default now()
);

alter table public.messages add column if not exists room text not null default 'office';

alter table public.office_config  enable row level security;
alter table public.agents         enable row level security;
alter table public.messages       enable row level security;
alter table public.tasks          enable row level security;
alter table public.meeting_rooms  enable row level security;

-- 정책을 하나도 만들지 않습니다 → anon/authenticated 는 0건만 봅니다.
revoke all on public.office_config, public.agents, public.messages, public.tasks, public.meeting_rooms from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;

create index if not exists idx_messages_room_id on public.messages(room, id);
create index if not exists idx_messages_created on public.messages(created_at);
create index if not exists idx_tasks_place on public.tasks(place);

-- 2) 키 검증 (내부 전용) ---------------------------------------------
create or replace function public.office_check(p_key text)
returns boolean
language sql
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.office_config
    where key = 'office_key'
      and value = coalesce(p_key, '')
      and length(coalesce(p_key, '')) >= 8
  );
$$;

-- 3) 로그인 ----------------------------------------------------------
create or replace function public.office_login(p_key text)
returns boolean
language sql
security definer
set search_path = public, pg_temp
as $$ select public.office_check(p_key); $$;

-- 4) 전체 상태 -------------------------------------------------------
create or replace function public.office_state(p_key text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb;
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;

  select jsonb_build_object(
    'now', now(),
    'agents', coalesce((
      select jsonb_agg(to_jsonb(a) order by a.updated_at)
      from public.agents a), '[]'::jsonb),
    'messages', jsonb_build_object(
      'office', coalesce((
        select jsonb_agg(to_jsonb(m) order by m.id)
        from (select * from public.messages where room = 'office' order by id desc limit 100) m), '[]'::jsonb),
      'meeting', coalesce((
        select jsonb_agg(to_jsonb(m) order by m.id)
        from (select * from public.messages where room = 'meeting' order by id desc limit 100) m), '[]'::jsonb)
    ),
    'tasks', coalesce((
      select jsonb_agg(to_jsonb(t) order by t.id)
      from public.tasks t), '[]'::jsonb),
    'meeting', (select to_jsonb(mr) from public.meeting_rooms mr where mr.id = 'main')
  ) into r;

  return r;
end $$;

-- 5) 경량 상태 (0토큰 감시용) ---------------------------------------
create or replace function public.office_status(p_key text, p_since timestamptz default 'epoch')
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb;
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;

  select jsonb_build_object(
    'now', now(),
    'since', p_since,
    'office', (select jsonb_build_object('n', count(*), 'lastId', coalesce(max(id), 0), 'lastAt', max(created_at))
               from public.messages where room = 'office' and created_at > p_since),
    'meeting', (select jsonb_build_object('n', count(*), 'lastId', coalesce(max(id), 0), 'lastAt', max(created_at))
                from public.messages where room = 'meeting' and created_at > p_since),
    'agents', (select count(*) from public.agents),
    'tasks', (select count(*) from public.tasks)
  ) into r;

  return r;
end $$;

-- 6) 글쓰기 ----------------------------------------------------------
create or replace function public.office_send(p_key text, p_room text, p_author text, p_color text, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb; v_room text; v_mentions text[];
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;
  if coalesce(trim(p_body), '') = '' or coalesce(trim(p_author), '') = '' then
    raise exception 'author and body required';
  end if;

  v_room := case when p_room in ('office', 'meeting') then p_room else 'office' end;
  v_mentions := coalesce(
    array(select (regexp_matches(p_body, '@([가-힣A-Za-z0-9_]{1,16})', 'g'))[1]),
    '{}'::text[]);

  insert into public.messages (room, author, author_id, color, body, mentions, created_at)
  values (v_room, left(trim(p_author), 40), left(trim(p_author), 40),
          left(coalesce(p_color, '#5ed6b3'), 20), left(p_body, 2000), v_mentions, now())
  returning to_jsonb(messages.*) into r;

  return r;
end $$;

-- 7) 멤버(캐릭터) 등록/이동 ------------------------------------------
create or replace function public.office_agent_upsert(
  p_key text, p_id text, p_name text, p_initial text, p_color text, p_room text, p_status text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb; v_id text; v_room text; v_status text;
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;
  if coalesce(trim(p_name), '') = '' then
    raise exception 'name required';
  end if;

  v_id := coalesce(nullif(trim(p_id), ''),
                   'u-' || lower(regexp_replace(trim(p_name), '[^가-힣A-Za-z0-9]+', '-', 'g')));
  v_room := case when p_room in ('lobby', 'meeting', 'work') then p_room else 'lobby' end;
  v_status := case when p_status in ('대기중', '회의중', '작업중') then p_status else '대기중' end;

  insert into public.agents (id, name, initial, color, room, status, updated_at)
  values (left(v_id, 60), left(trim(p_name), 40),
          left(coalesce(nullif(trim(p_initial), ''), left(trim(p_name), 1)), 2),
          left(coalesce(p_color, '#5ed6b3'), 20), v_room, v_status, now())
  on conflict (id) do update
    set name = excluded.name, initial = excluded.initial, color = excluded.color,
        room = excluded.room, status = excluded.status, updated_at = excluded.updated_at
  returning to_jsonb(agents.*) into r;

  return r;
end $$;

-- 8) 업무 보드 -------------------------------------------------------
create or replace function public.office_task_add(p_key text, p_title text, p_status text, p_place text, p_owner text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb; v_status text; v_place text;
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;
  if coalesce(trim(p_title), '') = '' then
    raise exception 'title required';
  end if;

  v_status := case when p_status in ('todo', 'doing', 'done') then p_status else 'todo' end;
  v_place := case when p_place in ('work', 'meeting') then p_place else 'work' end;

  insert into public.tasks (title, status, place, owner, created_at, updated_at)
  values (left(trim(p_title), 200), v_status, v_place, left(coalesce(p_owner, ''), 40), now(), now())
  returning to_jsonb(tasks.*) into r;

  return r;
end $$;

create or replace function public.office_task_status(p_key text, p_id bigint, p_status text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb; v_status text;
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;

  v_status := case when p_status in ('todo', 'doing', 'done') then p_status else null end;
  if v_status is null then
    raise exception 'status must be todo|doing|done';
  end if;

  update public.tasks set status = v_status, updated_at = now()
  where id = p_id
  returning to_jsonb(tasks.*) into r;

  if r is null then
    raise exception 'not found';
  end if;
  return r;
end $$;

create or replace function public.office_task_delete(p_key text, p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb;
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;

  delete from public.tasks where id = p_id returning to_jsonb(tasks.*) into r;
  if r is null then
    raise exception 'not found';
  end if;
  return r;
end $$;

-- 9) 회의실 주제 -----------------------------------------------------
create or replace function public.office_meeting_set(p_key text, p_topic text, p_is_open boolean)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare r jsonb;
begin
  if not public.office_check(p_key) then
    raise exception 'unauthorized';
  end if;

  insert into public.meeting_rooms (id, title, topic, is_open, updated_at)
  values ('main', '회의실', left(coalesce(p_topic, ''), 300), coalesce(p_is_open, true), now())
  on conflict (id) do update
    set topic = excluded.topic, is_open = excluded.is_open, updated_at = now()
  returning to_jsonb(meeting_rooms.*) into r;

  return r;
end $$;

-- 10) 권한: 내부 검증 함수는 아무도 실행 못 하게, 나머지는 anon 실행 허용
revoke all on function public.office_check(text) from public, anon, authenticated;

revoke all on function public.office_login(text) from public;
revoke all on function public.office_state(text) from public;
revoke all on function public.office_status(text, timestamptz) from public;
revoke all on function public.office_send(text, text, text, text, text) from public;
revoke all on function public.office_agent_upsert(text, text, text, text, text, text, text) from public;
revoke all on function public.office_task_add(text, text, text, text, text) from public;
revoke all on function public.office_task_status(text, bigint, text) from public;
revoke all on function public.office_task_delete(text, bigint) from public;
revoke all on function public.office_meeting_set(text, text, boolean) from public;

grant execute on function public.office_login(text) to anon;
grant execute on function public.office_state(text) to anon;
grant execute on function public.office_status(text, timestamptz) to anon;
grant execute on function public.office_send(text, text, text, text, text) to anon;
grant execute on function public.office_agent_upsert(text, text, text, text, text, text, text) to anon;
grant execute on function public.office_task_add(text, text, text, text, text) to anon;
grant execute on function public.office_task_status(text, bigint, text) to anon;
grant execute on function public.office_task_delete(text, bigint) to anon;
grant execute on function public.office_meeting_set(text, text, boolean) to anon;

notify pgrst, 'reload schema';
