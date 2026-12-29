-- =====================================================================
-- QR 출석 + 위촉장 시스템 : 이미 쓰던 저장소 업데이트 SQL
-- 사용법: Supabase 대시보드 → SQL Editor → New query → 이 파일 전체를 붙여 넣기 → Run
-- 기존 행사·출석 기록은 그대로입니다. 여러 번 실행해도 됩니다. (행사 만들기 비밀번호는 이 버전부터 쓰지 않습니다.)
-- =====================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- ---------- 테이블 ----------
create table if not exists app_settings (
  key   text primary key,
  value text not null
);

create table if not exists events (
  id              uuid primary key default gen_random_uuid(),
  admin_hash      text not null,                 -- 관리 열쇠(토큰)의 해시. 토큰 원문은 저장하지 않음
  config          jsonb not null,                -- 행사 설정(문구·색·테마·위촉장 설정)
  roster          jsonb not null,                -- 명단 [{no, dept, rank, name}] (누구나 읽음. 전화번호는 아래 phones 칸에 따로)
  current_session uuid,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  expires_at      timestamptz not null default now() + interval '10 days'
);

create table if not exists sessions (            -- 회차(“새 회차 시작”마다 하나)
  id         uuid primary key default gen_random_uuid(),
  event_id   uuid not null references events(id) on delete cascade,
  label      text not null,
  started_at timestamptz not null default now()
);
create index if not exists sessions_event on sessions(event_id);

create table if not exists attendance (
  session_id uuid not null references sessions(id) on delete cascade,
  event_id   uuid not null references events(id) on delete cascade,
  person_no  int  not null,
  at         timestamptz not null default now(),
  primary key (session_id, person_no)            -- 한 회차에 한 사람 한 번
);
create index if not exists attendance_event on attendance(event_id);

-- 입실·퇴실과 연락처 (나중에 추가된 칸. 예전에 만든 저장소에도 이 SQL을 다시 실행하면 붙는다)
alter table events     add column if not exists phones jsonb not null default '{}'::jsonb;  -- {연번: 전화번호} 관리 열쇠로만 읽음
alter table sessions   add column if not exists mode text not null default 'in';             -- 'in' 입실 받는 중, 'out' 퇴실 받는 중
alter table attendance add column if not exists out_at timestamptz;                           -- 퇴실 시각
alter table attendance alter column at drop not null;                                         -- 입실 없이 퇴실만 한 경우 비어 있음

-- 명단 밖 출석(직접 입력)·휴대폰 출석표·바뀌는 QR (나중에 추가된 것. 다시 실행해도 된다)
create table if not exists extras (               -- 명단에 없이 온 사람. 번호는 1000001부터
  event_id   uuid not null references events(id) on delete cascade,
  no         int  not null,
  dept       text not null default '',
  name       text not null,
  created_at timestamptz not null default now(),
  primary key (event_id, no)
);
alter table extras     add column if not exists rank       text not null default '';   -- 직접 쓴 사람의 직위(직급, 선택)
alter table attendance add column if not exists device     text;   -- 입실한 휴대폰 표(해시). 한 휴대폰 한 사람·퇴실 짝 맞추기
alter table attendance add column if not exists out_device text;   -- 퇴실한 휴대폰 표(해시)
alter table attendance add column if not exists via        text;   -- 'admin' = 담당자가 대신 입실 처리
alter table attendance add column if not exists out_via    text;   -- 'admin' = 담당자가 대신 퇴실 처리
alter table events     add column if not exists qr_secret  text;   -- 바뀌는 QR을 만드는 비밀 값
-- 보관 기간 고르기 (나중에 추가된 칸)
alter table events     add column if not exists keep_days  int not null default 10;        -- 행사 기록 보관: 마지막으로 쓴 날부터 10·30·60·90일
alter table events     add column if not exists last_used  timestamptz not null default now(); -- 마지막으로 쓴 때(연락처는 여기서 10일 뒤 먼저 지움)
create index if not exists attendance_device on attendance(session_id, device);

-- 만족도 조사 응답 (나중에 추가된 표). 익명이면 이름(person_no)을 저장하지 않고, rkey도 출석 기록과 이어지지 않는 값
create table if not exists responses (
  id         bigserial primary key,
  event_id   uuid not null references events(id) on delete cascade,
  session_id uuid not null references sessions(id) on delete cascade,
  person_no  int,
  rkey       text not null,
  answers    jsonb not null,
  created_at timestamptz not null default now(),
  unique (session_id, rkey)
);
create index if not exists responses_event on responses(event_id);

create table if not exists assets (              -- 올린 이미지(로고·배경·직인 등). 브라우저에서 줄여 data URL로 저장
  event_id uuid not null references events(id) on delete cascade,
  key      text not null,
  data     text not null,
  primary key (event_id, key)
);

-- 테이블은 바깥에서 직접 못 읽고 못 쓰게 막는다. 모든 일은 아래 함수로만 한다.
alter table app_settings enable row level security;
alter table events       enable row level security;
alter table sessions     enable row level security;
alter table attendance   enable row level security;
alter table assets       enable row level security;
alter table extras       enable row level security;
alter table responses    enable row level security;
revoke all on app_settings, events, sessions, attendance, assets, extras, responses from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on app_settings, events, sessions, attendance, assets, extras, responses from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on app_settings, events, sessions, attendance, assets, extras, responses from authenticated';
  end if;
end $$;

-- ---------- 보관 기간 ----------
-- 행사(명단·출석 기록·이미지)는 마지막으로 쓴 날(만들기·출석·새 회차·설정 저장)부터 이 기간이 지나면 지워진다.
-- 기간을 바꾸려면 아래 '10 days'만 고쳐 다시 실행한다. (예: '14 days', '1 month')
create or replace function _keep() returns interval
language sql immutable as $$ select interval '10 days' $$;
alter table events alter column expires_at set default now() + interval '10 days';
-- 예전 설정(3개월)으로 만든 행사도 새 기간에 맞춘다
update events set expires_at = least(expires_at, greatest(updated_at, created_at) + _keep());

-- ---------- 내부 도우미 ----------
-- 행사마다 고른 보관 기간(10·30·60·90일). 그 밖의 값은 10일
create or replace function _keep_days(c jsonb) returns int
language sql immutable as $$
  select case when coalesce(c->>'keep_days', '') in ('30', '60', '90') then (c->>'keep_days')::int else 10 end;
$$;
create or replace function _purge() returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  -- 성과 기록표: 지우기 직전 행사와 최근에 쓴 행사의 숫자만 옮겨 적는다(명단·연락처는 옮기지 않음).
  -- 기록이 실패해도 출석·삭제는 그대로 돌게 한다.
  begin
    perform _stat_snap(array(select id from events where expires_at < now()), true);
    perform _stat_snap(array(select id from events where expires_at >= now() and last_used > now() - interval '3 hours'), false);
  exception when others then null;
  end;
  delete from events where expires_at < now();
  -- 연락처는 보관 기간과 상관없이 마지막으로 쓴 날부터 10일 뒤 먼저 지운다
  update events set phones = '{}'::jsonb where phones <> '{}'::jsonb and last_used < now() - interval '10 days';
end $$;
-- 행사를 쓸 때마다(출석·새 회차·퇴실 받기 등) 삭제일을 뒤로 민다. '보관 연장'으로 늘린 날짜는 줄이지 않는다
create or replace function _touch(p_id uuid) returns void
language sql security definer set search_path = public, extensions as $$
  update events set last_used = now(), expires_at = greatest(expires_at, now() + make_interval(days => keep_days)) where id = p_id;
$$;

create or replace function _admin(p_id uuid, p_token text) returns events
language plpgsql security definer set search_path = public, extensions as $$
declare e events;
begin
  select * into e from events where id = p_id;
  if e.id is null then raise exception '행사를 찾을 수 없습니다'; end if;
  if p_token is null or e.admin_hash <> encode(digest(p_token, 'sha256'), 'hex') then
    raise exception '관리 권한이 없습니다';
  end if;
  return e;
end $$;

create or replace function _clean_roster(p jsonb) returns jsonb
language sql immutable as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'no',   (x->>'no')::int,
           'dept', left(trim(coalesce(x->>'dept','')), 60),
           'rank', left(trim(coalesce(x->>'rank','')), 40),
           'name', left(trim(coalesce(x->>'name','')), 40)) order by (x->>'no')::int), '[]'::jsonb)
  from jsonb_array_elements(p) x
  where trim(coalesce(x->>'name','')) <> '';
$$;

-- 명단에서 전화번호만 뽑는다 {"연번": "010-…"}. 숫자·+·- 만 남기고 20자까지
create or replace function _phones(p jsonb) returns jsonb
language sql immutable as $$
  select coalesce(jsonb_object_agg((x->>'no'), left(regexp_replace(x->>'phone', '[^0-9+-]', '', 'g'), 20)), '{}'::jsonb)
  from jsonb_array_elements(p) x
  where trim(coalesce(x->>'name','')) <> '' and regexp_replace(coalesce(x->>'phone',''), '[^0-9]', '', 'g') <> '';
$$;

-- 출석 방식 설정(config.attend.*)이 켜져 있는지
create or replace function _opt(e events, k text) returns boolean
language sql immutable as $$ select coalesce((e.config->'attend'->>k) = 'true', false) $$;

-- 휴대폰 표를 해시로. 너무 짧거나 길면 없는 것으로 본다
create or replace function _dev(p text) returns text
language sql immutable set search_path = public, extensions as $$
  select case when p is null or length(p) < 16 or length(p) > 200 then null else encode(digest(p, 'sha256'), 'hex') end;
$$;

create or replace function _norm(t text) returns text
language sql immutable as $$ select lower(regexp_replace(coalesce(t, ''), '\s+', '', 'g')) $$;

-- 사람 찾기: 명단, 없으면 명단 밖에서 온 사람
create or replace function _person(e events, p_no int) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(
    (select x from jsonb_array_elements(e.roster) x where (x->>'no')::int = p_no limit 1),
    (select jsonb_build_object('no', x.no, 'dept', x.dept, 'rank', coalesce(x.rank, ''), 'name', x.name, 'extra', true)
       from extras x where x.event_id = e.id and x.no = p_no));
$$;

-- 출석 기록이 하나도 없는 '명단 밖 사람'은 지운다(취소했을 때)
create or replace function _tidy_extras(p_id uuid) returns void
language sql security definer set search_path = public, extensions as $$
  delete from extras x where x.event_id = p_id
     and not exists (select 1 from attendance a where a.event_id = x.event_id and a.person_no = x.no);
$$;

-- 명단 밖 사람 찾거나 새로 등록. 명단에 같은 부서·이름이 있으면 그 사람 번호
create or replace function _find_person(e events, p_dept text, p_name text) returns int
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(
    (select (x->>'no')::int from jsonb_array_elements(e.roster) x
      where _norm(x->>'name') = _norm(p_name) and _norm(x->>'dept') = _norm(p_dept) limit 1),
    (select x.no from extras x where x.event_id = e.id and _norm(x.name) = _norm(p_name) and _norm(x.dept) = _norm(p_dept) limit 1));
$$;
create or replace function _add_extra(p_id uuid, p_dept text, p_name text) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  loop
    begin
      insert into extras(event_id, no, dept, name)
        values (p_id, coalesce((select max(x.no) from extras x where x.event_id = p_id), 1000000) + 1, p_dept, p_name)
        returning no into n;
      return n;
    exception when unique_violation then null;   -- 동시에 들어오면 다음 번호로 다시
    end;
  end loop;
end $$;
create or replace function _clean_text(t text, n int) returns text
language sql immutable as $$ select left(trim(regexp_replace(coalesce(t, ''), '\s+', ' ', 'g')), n) $$;

-- 바뀌는 QR: 30초마다 달라지는 암호, 그리고 QR을 찍은 휴대폰에 주는 15분짜리 통과표
create or replace function _qr_secret(p_id uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare s text;
begin
  select qr_secret into s from events where id = p_id;
  if s is null then
    update events set qr_secret = encode(gen_random_bytes(16), 'hex') where id = p_id and qr_secret is null;
    select qr_secret into s from events where id = p_id;
  end if;
  return s;
end $$;
create or replace function _qr_code(p_secret text, p_w bigint) returns text
language sql immutable set search_path = public, extensions as $$
  select substr(encode(hmac(p_w::text, p_secret, 'sha256'), 'hex'), 1, 10);
$$;
create or replace function _pass_sig(p_secret text, p_dev text, p_exp bigint) returns text
language sql immutable set search_path = public, extensions as $$
  select substr(encode(hmac(p_dev || ':' || p_exp, p_secret, 'sha256'), 'hex'), 1, 32);
$$;
create or replace function _pass_ok(e events, p_dev text, p_pass text) returns boolean
language plpgsql stable security definer set search_path = public, extensions as $$
declare x bigint;
begin
  if not _opt(e, 'rotate_qr') then return true; end if;
  if p_dev is null or p_pass is null or e.qr_secret is null or p_pass !~ '^[0-9]{1,12}\.[0-9a-f]{32}$' then return false; end if;
  x := split_part(p_pass, '.', 1)::bigint;
  return x >= floor(extract(epoch from now())) and split_part(p_pass, '.', 2) = _pass_sig(e.qr_secret, p_dev, x);
end $$;

create or replace function _event_payload(e events) returns jsonb
language sql security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', e.id,
    'config', e.config,
    'roster', e.roster,
    'extras', coalesce((select jsonb_agg(jsonb_build_object('no', x.no, 'dept', x.dept, 'rank', coalesce(x.rank, ''), 'name', x.name) order by x.no)
                        from extras x where x.event_id = e.id), '[]'::jsonb),
    'session', (select jsonb_build_object('id', s.id, 'label', s.label, 'started_at', s.started_at, 'mode', s.mode)
                from sessions s where s.id = e.current_session),
    'assets', coalesce((select jsonb_agg(a.key) from assets a where a.event_id = e.id), '[]'::jsonb),
    'expires_at', e.expires_at, 'keep_days', e.keep_days);
$$;

-- ---------- 공개 함수 (누구나) ----------
create or replace function create_event(p_password text, p_config jsonb, p_roster jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pw text; tok text; new_id uuid; sid uuid; r jsonb;
begin
  perform _purge();
  -- 행사 만들기 비밀번호는 없앴다(p_password는 예전 화면과 맞추려고 남겨 둠, 쓰지 않음).
  -- 대신 함부로 많이 만들지 못하게: 한 시간에 행사 30개까지.
  if (select count(*) from events where created_at > now() - interval '1 hour') >= 30 then
    raise exception '지금은 행사를 너무 많이 만들고 있어요. 잠시 뒤 다시 해 주세요';
  end if;
  r := _clean_roster(coalesce(p_roster, '[]'::jsonb));
  if jsonb_array_length(r) = 0 and coalesce(p_config->'attend'->>'walkin', '') <> 'true' then raise exception '명단이 비어 있습니다'; end if;
  if jsonb_array_length(r) > 2000 then raise exception '명단은 2000명까지입니다'; end if;
  tok := encode(gen_random_bytes(18), 'hex');
  insert into events(admin_hash, config, roster, phones, keep_days, expires_at)
    values (encode(digest(tok, 'sha256'), 'hex'), p_config, r, _phones(p_roster), _keep_days(p_config),
            now() + make_interval(days => _keep_days(p_config))) returning id into new_id;
  insert into sessions(event_id, label)
    values (new_id, coalesce(nullif(trim(p_config->>'first_session'), ''), '1회차')) returning id into sid;
  update events set current_session = sid where id = new_id;
  return jsonb_build_object('id', new_id, 'token', tok);
end $$;

create or replace function get_event(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events;
begin
  perform _purge();
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return null; end if;
  return _event_payload(e);
end $$;

create or replace function get_asset(p_id uuid, p_key text) returns text
language sql security definer set search_path = public, extensions as $$
  select data from assets where event_id = p_id and key = p_key;
$$;

-- 휴대폰이 QR을 찍고 들어올 때: 이 휴대폰이 이미 출석했는지, (바뀌는 QR이면) 통과표
create or replace function join_enter(p_id uuid, p_device text, p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; s sessions; d text; a attendance; me jsonb; w bigint; sec text; code_ok boolean := true; pass text; x bigint;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return null; end if;
  d := _dev(p_device);
  select * into s from sessions where id = e.current_session;
  if d is not null then
    select * into a from attendance where session_id = s.id and (device = d or out_device = d) order by at nulls last limit 1;
    if a.session_id is not null then
      me := coalesce(_person(e, a.person_no), jsonb_build_object('no', a.person_no, 'dept', '', 'name', ''))
            || jsonb_build_object('at', a.at, 'out_at', a.out_at, 'session', s.label);
    end if;
  end if;
  if _opt(e, 'rotate_qr') then
    sec := _qr_secret(e.id); w := floor(extract(epoch from now()) / 30)::bigint;
    code_ok := p_code is not null and d is not null and p_code in (_qr_code(sec, w), _qr_code(sec, w - 1));
    if code_ok then x := floor(extract(epoch from now()))::bigint + 900; pass := x || '.' || _pass_sig(sec, d, x); end if;
  end if;
  return jsonb_build_object('me', me, 'pass', pass, 'code_ok', code_ok, 'mode', s.mode,
                            'answered', p_device is not null and exists (select 1 from responses r where r.session_id = s.id
                                          and r.rkey = encode(digest(p_device || '|svy|' || s.id::text, 'sha256'), 'hex')),
                            'strict', _opt(e, 'one_phone'), 'rotate', _opt(e, 'rotate_qr'));
end $$;

-- 출석(입실)·퇴실 제출. p_no = 명단에서 고른 번호, 없으면 p_dept·p_name(직접 쓴 것)
create or replace function submit_attendance2(p_id uuid, p_no int, p_dept text, p_name text, p_device text, p_pass text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; s sessions; p jsonb; prev attendance; oth attendance; d text; n int; nm text; dp text;
        onep boolean; dupblock boolean; t timestamptz;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return jsonb_build_object('status', 'error', 'message', '행사를 찾을 수 없습니다'); end if;
  d := _dev(p_device); onep := _opt(e, 'one_phone');
  if d is null and (onep or _opt(e, 'rotate_qr')) then
    return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요');
  end if;
  if not _pass_ok(e, d, p_pass) then
    return jsonb_build_object('status', 'error', 'code', 'qr', 'message', 'QR이 바뀌었어요. 강의실 화면의 QR을 다시 찍어 주세요');
  end if;
  select * into s from sessions where id = e.current_session;

  -- 누구인지
  if p_no is not null then
    n := p_no;
  else
    if not (_opt(e, 'walkin') or jsonb_array_length(e.roster) = 0) then
      return jsonb_build_object('status', 'error', 'message', '명단에 있는 사람만 출석할 수 있어요. 담당자에게 말씀해 주세요');
    end if;
    nm := _clean_text(p_name, 40); dp := _clean_text(p_dept, 60);
    if nm = '' then return jsonb_build_object('status', 'error', 'message', '이름을 써 주세요'); end if;
    n := _find_person(e, dp, nm);
  end if;

  -- 한 휴대폰은 한 사람만
  if onep then
    if s.mode = 'out' then
      select * into oth from attendance where session_id = s.id and (device = d or out_device = d) and (n is null or person_no <> n) limit 1;
    else
      select * into oth from attendance where session_id = s.id and device = d and (n is null or person_no <> n) limit 1;
    end if;
    if oth.session_id is not null then
      return jsonb_build_object('status', 'error', 'code', 'other', 'message',
        '이 휴대폰으로는 이미 ' || coalesce(nullif(_person(e, oth.person_no)->>'name', ''), '다른 사람') || ' 님이 했어요. 한 휴대폰은 한 사람만 할 수 있어요');
    end if;
  end if;

  -- 명단 밖 새 사람
  if n is null then
    if (select count(*) from extras where event_id = e.id and created_at > now() - interval '1 minute') >= 400 then   -- 큰 행사(1,000명, QR 여러 곳)도 입장 때 막히지 않게
      return jsonb_build_object('status', 'error', 'message', '지금 제출이 몰리고 있어요. 잠시 뒤 다시 해 주세요');
    end if;
    if (select count(*) from extras where event_id = e.id) >= 3000 then
      return jsonb_build_object('status', 'error', 'message', '더 받을 수 없어요. 담당자에게 말씀해 주세요');
    end if;
    n := _add_extra(e.id, dp, nm);
  end if;
  p := _person(e, n);
  if p is null then return jsonb_build_object('status', 'error', 'message', '명단에 없는 이름입니다'); end if;

  select * into prev from attendance where session_id = s.id and person_no = n;
  dupblock := coalesce((e.config->>'block_duplicate')::boolean, true);
  perform _touch(e.id);   -- 출석한 날도 쓴 날로 친다
  if s.mode = 'out' then
    -- 퇴실 받는 중
    -- 입실 때와 다른 휴대폰·앱(카카오톡으로 입실 → 카메라로 퇴실 등)이어도 막지 않고 받는다.
    -- 엑셀 비고에 '입실과 다른 휴대폰·앱으로 퇴실'로 남고, 한 휴대폰으로 여러 사람 퇴실은 위에서 막는다
    if prev.out_at is not null then
      return p || jsonb_build_object('status', case when dupblock then 'dup' else 'ok' end, 'kind', 'out',
                                     'session', s.label, 'at', prev.out_at, 'in_at', prev.at);
    end if;
    insert into attendance(session_id, event_id, person_no, at, out_at, out_device) values (s.id, e.id, n, null, now(), d)
      on conflict (session_id, person_no) do update set out_at = coalesce(attendance.out_at, excluded.out_at),
                                                        out_device = coalesce(attendance.out_device, excluded.out_device)
      returning out_at into t;
    return p || jsonb_build_object('status', 'ok', 'kind', 'out', 'session', s.label, 'at', t, 'in_at', prev.at);
  end if;
  -- 입실 받는 중
  if prev.at is not null then
    if onep and prev.device is not null and prev.device <> d then
      return jsonb_build_object('status', 'error', 'code', 'taken', 'message',
        coalesce(p->>'name', '') || ' 님은 이미 다른 휴대폰으로 출석했어요. 본인이 맞다면 담당자에게 말씀해 주세요');
    end if;
    if prev.device is null and d is not null then   -- 담당자가 대신 처리한 사람: 이 휴대폰을 그 사람 것으로 묶는다
      update attendance set device = d where session_id = s.id and person_no = n and device is null;
    end if;
    return p || jsonb_build_object('status', case when dupblock then 'dup' else 'ok' end, 'kind', 'in', 'session', s.label, 'at', prev.at);
  end if;
  insert into attendance(session_id, event_id, person_no, at, device) values (s.id, e.id, n, now(), d)
    on conflict (session_id, person_no) do update set at = coalesce(attendance.at, excluded.at),
                                                      device = coalesce(attendance.device, excluded.device)
    returning at into t;
  return p || jsonb_build_object('status', 'ok', 'kind', 'in', 'session', s.label, 'at', t);
end $$;

-- 직접 쓰기에 직위(직급, 선택)까지 받는 출석. 출석은 submit_attendance2가 하고, 새로 등록된 사람이면 직위를 적는다
create or replace function submit_attendance3(p_id uuid, p_no int, p_dept text, p_name text, p_rank text, p_device text, p_pass text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb; rk text; n int;
begin
  r := submit_attendance2(p_id, p_no, p_dept, p_name, p_device, p_pass);
  rk := _clean_text(p_rank, 30);
  if p_no is null and rk <> '' and coalesce((r->>'extra')::boolean, false) and r->>'no' is not null then
    n := (r->>'no')::int;
    update extras set rank = rk where event_id = p_id and no = n and rank = '';
    r := r || jsonb_build_object('rank', (select x.rank from extras x where x.event_id = p_id and x.no = n));
  end if;
  return r;
end $$;

-- 예전 화면(새로고침 전 휴대폰)이 부르는 함수. 새 함수로 넘긴다
create or replace function submit_attendance(p_id uuid, p_no int) returns jsonb
language sql security definer set search_path = public, extensions as $$
  select submit_attendance2(p_id, p_no, null, null, null, null);
$$;

-- "내 이름이 아니에요": 이 휴대폰으로 낸 이번 회차 출석(퇴실 받는 중이면 퇴실)을 본인이 되돌린다
create or replace function undo_my_attendance(p_id uuid, p_device text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; s sessions; d text;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return jsonb_build_object('status', 'error', 'message', '행사를 찾을 수 없습니다'); end if;
  d := _dev(p_device);
  if d is null then return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요'); end if;
  select * into s from sessions where id = e.current_session;
  if s.mode = 'out' then
    update attendance set out_at = null, out_device = null, out_via = null where session_id = s.id and out_device = d;
    delete from attendance where session_id = s.id and at is null and out_at is null;
  else
    delete from attendance where session_id = s.id and device = d and out_at is null;
  end if;
  perform _tidy_extras(e.id);
  return jsonb_build_object('status', 'ok');
end $$;

create or replace function get_board(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; s sessions;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return null; end if;
  select * into s from sessions where id = e.current_session;
  return jsonb_build_object(
    'session', jsonb_build_object('id', s.id, 'label', s.label, 'started_at', s.started_at, 'mode', s.mode, 'poll_id', s.poll_id),
    'updated_at', e.updated_at,
    'list', coalesce((select jsonb_agg(jsonb_build_object('no', a.person_no, 'at', a.at)
                        || coalesce((select jsonb_build_object('dept', x.dept, 'rank', coalesce(x.rank, ''), 'name', x.name) from extras x
                                      where x.event_id = a.event_id and x.no = a.person_no), '{}'::jsonb) order by a.at)
                      from attendance a where a.session_id = s.id and a.at is not null), '[]'::jsonb),
    'outs', coalesce((select jsonb_agg(jsonb_build_object('no', a.person_no, 'at', a.out_at) order by a.out_at)
                      from attendance a where a.session_id = s.id and a.out_at is not null), '[]'::jsonb),
    'survey_n', (select count(*) from responses r where r.session_id = s.id));
end $$;

-- 위촉장 "출석한 사람만"일 때: 이 행사의 어느 회차든 출석했는지
-- "입실·퇴실 모두 한 사람만"(only_attendees = 'inout')이면 한 회차에서 입실과 퇴실을 모두 했는지
create or replace function check_attended(p_id uuid, p_no int) returns boolean
language sql security definer set search_path = public, extensions as $$
  select case when (select config->'cert'->>'only_attendees' from events where id = p_id) = 'pass' then   -- 이수 기준을 채운 사람만
      (select count(distinct a.session_id) from attendance a where a.event_id = p_id and a.person_no = p_no and a.at is not null) * 100.0
        / greatest(1, (select count(*) from sessions where event_id = p_id))
        >= coalesce(nullif((select config->'pass'->>'min_pct' from events where id = p_id), '')::numeric, 80)
    when (select config->'cert'->>'only_attendees' from events where id = p_id) = 'inout'
    then exists(select 1 from attendance where event_id = p_id and person_no = p_no and at is not null and out_at is not null)
    else exists(select 1 from attendance where event_id = p_id and person_no = p_no and at is not null) end;
$$;

-- ---------- 관리 함수 (관리 열쇠가 있어야 함) ----------
create or replace function check_admin(p_id uuid, p_token text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  return true;
exception when others then
  return false;
end $$;

create or replace function update_event(p_id uuid, p_token text, p_config jsonb, p_roster jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; r jsonb; ph jsonb;
begin
  e := _admin(p_id, p_token);
  r := case when p_roster is null then e.roster else _clean_roster(p_roster) end;
  if jsonb_array_length(r) = 0 and coalesce(coalesce(p_config, e.config)->'attend'->>'walkin', '') <> 'true' then raise exception '명단이 비어 있습니다'; end if;
  -- 새 명단에 전화번호가 하나도 없으면 예전 번호를 그대로 둔다
  ph := case when p_roster is null or _phones(p_roster) = '{}'::jsonb then e.phones else _phones(p_roster) end;
  update events set config = coalesce(p_config, config), roster = r, phones = ph, updated_at = now(), last_used = now(),
         keep_days = _keep_days(coalesce(p_config, config)),
         expires_at = now() + make_interval(days => _keep_days(coalesce(p_config, config)))
   where id = p_id returning * into e;
  return _event_payload(e);
end $$;

create or replace function set_asset(p_id uuid, p_token text, p_key text, p_data text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  if p_key !~ '^[a-z_]{1,30}$' then raise exception '잘못된 이미지 이름'; end if;
  if p_data is null or p_data = '' then
    delete from assets where event_id = p_id and key = p_key;
    return true;
  end if;
  if p_data !~ '^data:image/(png|jpeg|webp);base64,' then raise exception '이미지 형식이 아닙니다'; end if;
  if length(p_data) > 3000000 then raise exception '이미지가 너무 큽니다'; end if;
  insert into assets(event_id, key, data) values (p_id, p_key, p_data)
    on conflict (event_id, key) do update set data = excluded.data;
  update events set updated_at = now() where id = p_id;
  return true;
end $$;

create or replace function new_session(p_id uuid, p_token text, p_label text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid; n int;
begin
  perform _admin(p_id, p_token);
  perform _purge();
  select count(*) + 1 into n from sessions where event_id = p_id;
  insert into sessions(event_id, label) values (p_id, coalesce(nullif(trim(p_label), ''), n || '회차'))
    returning id into sid;
  update events set current_session = sid, updated_at = now() where id = p_id;
  perform _touch(p_id);
  return get_board(p_id);
end $$;

create or replace function rename_session(p_id uuid, p_token text, p_label text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  update sessions set label = left(trim(p_label), 40)
   where id = (select current_session from events where id = p_id) and trim(p_label) <> '';
  update events set updated_at = now() where id = p_id;
  return get_board(p_id);
end $$;

create or replace function cancel_attendance(p_id uuid, p_token text, p_no int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  if (select s.mode from sessions s join events e on e.current_session = s.id where e.id = p_id) = 'out' then
    update attendance set out_at = null
     where session_id = (select current_session from events where id = p_id) and person_no = p_no;
    delete from attendance where session_id = (select current_session from events where id = p_id) and person_no = p_no and at is null and out_at is null;
  else
    delete from attendance where session_id = (select current_session from events where id = p_id) and person_no = p_no;
  end if;
  perform _tidy_extras(p_id);
  return get_board(p_id);
end $$;

create or replace function export_all(p_id uuid, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  return jsonb_build_object(
    'sessions', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'label', label, 'started_at', started_at) order by started_at)
                          from sessions where event_id = p_id), '[]'::jsonb),
    'current', (select current_session from events where id = p_id),
    'extras', coalesce((select jsonb_agg(jsonb_build_object('no', x.no, 'dept', x.dept, 'rank', coalesce(x.rank, ''), 'name', x.name) order by x.no)
                        from extras x where x.event_id = p_id), '[]'::jsonb),
    'attendance', coalesce((select jsonb_agg(jsonb_build_object('session_id', session_id, 'no', person_no, 'at', at, 'out_at', out_at,
                              'via', via, 'out_via', out_via, 'dev', left(device, 8), 'out_dev', left(out_device, 8)) order by coalesce(at, out_at))
                            from attendance where event_id = p_id), '[]'::jsonb),
    'responses', coalesce((select jsonb_agg(jsonb_build_object('session_id', session_id, 'no', person_no, 'answers', answers) order by rkey)
                           from responses where event_id = p_id), '[]'::jsonb));
end $$;

-- 입실/퇴실 받기 바꾸기
create or replace function set_mode(p_id uuid, p_token text, p_mode text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  if p_mode not in ('in', 'out', 'survey', 'qna', 'poll') then raise exception '잘못된 값'; end if;
  update sessions set mode = p_mode where id = (select current_session from events where id = p_id);
  perform _touch(p_id);
  return get_board(p_id);
end $$;

-- 담당자가 대신 출석(입실)·퇴실 처리 (휴대폰이 없거나 꺼진 사람)
create or replace function admin_mark(p_id uuid, p_token text, p_no int, p_kind text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events;
begin
  e := _admin(p_id, p_token);
  if _person(e, p_no) is null then raise exception '명단에 없는 사람입니다'; end if;
  if p_kind = 'out' then
    insert into attendance(session_id, event_id, person_no, at, out_at, out_via) values (e.current_session, p_id, p_no, null, now(), 'admin')
      on conflict (session_id, person_no) do update set
        out_via = case when attendance.out_at is null then 'admin' else attendance.out_via end,
        out_at = coalesce(attendance.out_at, excluded.out_at);
  else
    insert into attendance(session_id, event_id, person_no, at, via) values (e.current_session, p_id, p_no, now(), 'admin')
      on conflict (session_id, person_no) do update set
        via = case when attendance.at is null then 'admin' else attendance.via end,
        at = coalesce(attendance.at, excluded.at);
  end if;
  perform _touch(p_id);
  return get_board(p_id);
end $$;

-- 담당자가 명단에 없는 사람을 직접 넣고 출석 처리
create or replace function admin_add(p_id uuid, p_token text, p_dept text, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; n int; nm text; dp text;
begin
  e := _admin(p_id, p_token);
  nm := _clean_text(p_name, 40); dp := _clean_text(p_dept, 60);
  if nm = '' then raise exception '이름을 써 주세요'; end if;
  n := _find_person(e, dp, nm);
  if n is null then n := _add_extra(p_id, dp, nm); end if;
  return admin_mark(p_id, p_token, n, 'in');
end $$;

-- 바뀌는 QR에 넣을 지금 암호 (담당자용 강의실 화면만)
create or replace function get_qr(p_id uuid, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sec text; ep numeric; w bigint;
begin
  perform _admin(p_id, p_token);
  sec := _qr_secret(p_id); ep := extract(epoch from clock_timestamp()); w := floor(ep / 30)::bigint;
  return jsonb_build_object('code', _qr_code(sec, w), 'ttl_ms', round(((w + 1) * 30 - ep) * 1000));
end $$;

-- 전화번호 (관리 열쇠가 있어야만 읽힘)
create or replace function get_phones(p_id uuid, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events;
begin
  e := _admin(p_id, p_token);
  return e.phones;
end $$;

-- 만족도 조사 답 내기: 이번 회차에 이 휴대폰으로 출석(또는 퇴실)한 사람만, 한 번만
create or replace function submit_survey(p_id uuid, p_device text, p_answers jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; s sessions; d text; a attendance; k text; anon boolean; q jsonb; v jsonb; t text; qid text; clean jsonb := '{}'::jsonb; opts jsonb; n int := 0;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return jsonb_build_object('status', 'error', 'message', '행사를 찾을 수 없습니다'); end if;
  if coalesce(e.config->'survey'->>'on', '') <> 'true' then return jsonb_build_object('status', 'error', 'message', '만족도 조사를 받지 않는 행사예요'); end if;
  d := _dev(p_device);
  if d is null then return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요'); end if;
  select * into s from sessions where id = e.current_session;
  select * into a from attendance where session_id = s.id and (device = d or out_device = d) limit 1;
  if a.session_id is null then return jsonb_build_object('status', 'error', 'code', 'notin', 'message', '이번 회차에 이 휴대폰으로 출석한 사람만 답할 수 있어요'); end if;
  k := encode(digest(p_device || '|svy|' || s.id::text, 'sha256'), 'hex');
  if exists (select 1 from responses where session_id = s.id and rkey = k) then return jsonb_build_object('status', 'dup'); end if;
  anon := coalesce(e.config->'survey'->>'anon', 'true') <> 'false';
  for q in select * from jsonb_array_elements(coalesce(e.config->'survey'->'questions', '[]'::jsonb)) loop
    n := n + 1; exit when n > 20;
    qid := left(coalesce(q->>'id', ''), 20); t := q->>'type'; v := p_answers->qid; opts := coalesce(q->'options', '[]'::jsonb);
    if qid = '' then continue; end if;
    if t = 'star' then
      if jsonb_typeof(v) = 'number' and (v::text)::numeric between 1 and 5 then clean := clean || jsonb_build_object(qid, round((v::text)::numeric)); else v := null; end if;
    elsif t = 'one' then
      if jsonb_typeof(v) = 'string' and opts ? (v #>> '{}') then clean := clean || jsonb_build_object(qid, v); else v := null; end if;
    elsif t = 'multi' then
      if jsonb_typeof(v) = 'array' then
        v := (select coalesce(jsonb_agg(x), '[]'::jsonb) from jsonb_array_elements(v) x where jsonb_typeof(x) = 'string' and opts ? (x #>> '{}'));
        if jsonb_array_length(v) > 0 then clean := clean || jsonb_build_object(qid, v); else v := null; end if;
      else v := null; end if;
    else
      if jsonb_typeof(v) = 'string' and trim(v #>> '{}') <> '' then clean := clean || jsonb_build_object(qid, left(trim(v #>> '{}'), 500)); else v := null; end if;
    end if;
    if v is null and coalesce(q->>'req', '') = 'true' then return jsonb_build_object('status', 'error', 'code', 'req', 'message', '꼭 답해야 하는 문항이 있어요'); end if;
  end loop;
  insert into responses(event_id, session_id, person_no, rkey, answers)
    values (e.id, s.id, case when anon then null else a.person_no end, k, clean)
    on conflict (session_id, rkey) do nothing;
  return jsonb_build_object('status', 'ok');
end $$;

-- 강의실 화면이 몇 초마다 묻는 함수. 지난번과 같으면 '같음'만 짧게 돌려줘 전송량을 줄인다
create or replace function get_board2(p_id uuid, p_ver text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; s sessions; v text; b jsonb;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return null; end if;
  select * into s from sessions where id = e.current_session;
  select md5(concat_ws('|', s.id, s.label, s.mode, s.poll_id, e.updated_at, count(a.at), max(a.at), count(a.out_at), max(a.out_at),
                       (select count(*) from responses r where r.session_id = s.id)))
    into v from attendance a where a.session_id = s.id;
  if p_ver is not null and p_ver = v then return jsonb_build_object('same', true, 'v', v); end if;
  b := get_board(p_id);
  return b || jsonb_build_object('v', v);
end $$;

-- 보관 연장: 지금 삭제일에서 30일 더 (오늘부터 최대 120일)
create or replace function extend_keep(p_id uuid, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events;
begin
  perform _admin(p_id, p_token);
  update events set expires_at = least(greatest(expires_at, now()) + interval '30 days', now() + interval '120 days')
   where id = p_id returning * into e;
  return jsonb_build_object('expires_at', e.expires_at);
end $$;

-- 지난 출석부 엑셀로 이어 붙이기: 받아 둔 '전체 출석부'의 지난 회차를 되살린다
-- p_sessions = [{label, started_at, rows: [{dept, name, at, out_at}]}]  · 같은 이름·같은 날 회차가 이미 있으면 건너뜀
create or replace function import_history(p_id uuid, p_token text, p_sessions jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; x jsonb; r jsonb; sid uuid; n int; ns int := 0; nr int := 0; lb text; st timestamptz; nm text; dp text;
begin
  e := _admin(p_id, p_token);
  if jsonb_typeof(p_sessions) <> 'array' or jsonb_array_length(p_sessions) > 100 then raise exception '회차는 100개까지 올릴 수 있어요'; end if;
  for x in select * from jsonb_array_elements(p_sessions) loop
    lb := _clean_text(x->>'label', 40); st := (x->>'started_at')::timestamptz;
    if lb = '' or st is null then continue; end if;
    if exists (select 1 from sessions ss where ss.event_id = p_id and ss.label = lb
                 and (ss.started_at at time zone 'Asia/Seoul')::date = (st at time zone 'Asia/Seoul')::date
                 and exists (select 1 from attendance a where a.session_id = ss.id)) then continue; end if;   -- 출석이 든 같은 회차만 건너뜀
    if jsonb_array_length(coalesce(x->'rows', '[]'::jsonb)) > 5000 then raise exception '한 회차는 5000명까지예요'; end if;
    insert into sessions(event_id, label, started_at) values (p_id, lb, st) returning id into sid;
    ns := ns + 1;
    for r in select * from jsonb_array_elements(coalesce(x->'rows', '[]'::jsonb)) loop
      nm := _clean_text(r->>'name', 40); dp := _clean_text(r->>'dept', 60);
      if nm = '' or (r->>'at' is null and r->>'out_at' is null) then continue; end if;
      n := _find_person(e, dp, nm);
      if n is null then
        if (select count(*) from extras where event_id = p_id) >= 3000 then continue; end if;
        n := _add_extra(p_id, dp, nm);
      end if;
      insert into attendance(session_id, event_id, person_no, at, out_at, via)
        values (sid, p_id, n, (r->>'at')::timestamptz, (r->>'out_at')::timestamptz, 'import')
        on conflict (session_id, person_no) do nothing;
      nr := nr + 1;
    end loop;
  end loop;
  update events set updated_at = now() where id = p_id;
  perform _touch(p_id);
  return jsonb_build_object('sessions', ns, 'rows', nr);
end $$;

create or replace function delete_event(p_id uuid, p_token text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  begin perform _stat_snap(array[p_id], true); exception when others then null; end;   -- 성과 기록표에 숫자만 남기고 지운다
  delete from events where id = p_id;
  return true;
end $$;

-- ---------- 시간마다 자동 삭제 ----------
-- Supabase에서는 pg_cron으로 한 시간마다 기간이 지난 행사를 지운다.
-- pg_cron을 켤 수 없는 환경이면 건너뛰고, 행사를 열거나 만들 때마다 정리한다.
do $$
begin
  begin
    create extension if not exists pg_cron with schema pg_catalog;
  exception when others then
    raise notice 'pg_cron을 켜지 못해 자동 삭제 예약은 건너뜁니다: %', sqlerrm;
  end;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    execute $c$select cron.schedule('edu-attendance-purge', '17 * * * *', 'select public._purge()')$c$;
  end if;
exception when others then
  raise notice '자동 삭제 예약 실패(앱은 정상 동작): %', sqlerrm;
end $$;

-- =====================================================================
-- 질문 받기(참석자 → 강사) · 질문 던지기(강사 → 참석자, 워드클라우드)  (나중에 추가된 것. 다시 실행해도 된다)
-- 설정: config.qna = {on, anon, moderate}, config.poll = {on, anon, max, questions:[..]}
-- 익명이면 이름(person_no)을 저장하지 않고, rkey는 출석 기록(device)과 이어지지 않는 값이다.
-- =====================================================================
create table if not exists questions (
  id         bigserial primary key,
  event_id   uuid not null references events(id) on delete cascade,
  session_id uuid not null references sessions(id) on delete cascade,
  person_no  int,
  rkey       text not null,
  body       text not null,
  likes      int  not null default 0,
  status     text not null default 'show',        -- wait 띄우기 전 / show 화면에 / done 답변 완료 / hide 숨김
  created_at timestamptz not null default now()
);
create index if not exists questions_session on questions(session_id);
create index if not exists questions_event on questions(event_id);
create table if not exists question_likes (
  question_id bigint not null references questions(id) on delete cascade,
  rkey        text   not null,
  primary key (question_id, rkey)
);
create table if not exists polls (
  id         bigserial primary key,
  event_id   uuid not null references events(id) on delete cascade,
  session_id uuid not null references sessions(id) on delete cascade,
  q          text not null,
  is_open    boolean not null default true,
  anon       boolean not null default true,
  max_words  int not null default 3,
  hidden     jsonb not null default '[]'::jsonb,   -- 담당자가 숨긴 낱말
  created_at timestamptz not null default now()
);
create index if not exists polls_event on polls(event_id);
create table if not exists poll_answers (
  id         bigserial primary key,
  poll_id    bigint not null references polls(id) on delete cascade,
  event_id   uuid not null references events(id) on delete cascade,
  person_no  int,
  rkey       text not null,
  words      jsonb not null,
  created_at timestamptz not null default now(),
  unique (poll_id, rkey)
);
create index if not exists poll_answers_poll on poll_answers(poll_id);
alter table sessions add column if not exists poll_id bigint;   -- 지금 강의실 화면에 띄운 질문(워드클라우드)

alter table questions      enable row level security;
alter table question_likes enable row level security;
alter table polls          enable row level security;
alter table poll_answers   enable row level security;
revoke all on questions, question_likes, polls, poll_answers from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on questions, question_likes, polls, poll_answers from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on questions, question_likes, polls, poll_answers from authenticated';
  end if;
end $$;

-- 화면에 띄우기 곤란한 말(욕설 등)이 들어 있는지
create or replace function _bad(t text) returns boolean
language sql immutable as $$
  select regexp_replace(lower(coalesce(t, '')), '[^가-힣a-z0-9]', '', 'g')
         ~ '(씨발|시발|ㅅㅂ|씨바|시바알|병신|ㅂㅅ|븅신|개새|개색|좆|존나|졸라|지랄|ㅈㄹ|꺼져|닥쳐|미친놈|미친년|니미|느금|썅|엿먹|fuck|shit)';
$$;
-- 글 속 전화번호·주민번호 같은 숫자는 가린다
create or replace function _mask_nums(t text) returns text
language sql immutable as $$
  select regexp_replace(regexp_replace(coalesce(t, ''),
           '\d{6}\s*-\s*[1-4]\d{6}', '******-*******', 'g'),
           '(01[016789]|0\d{1,2})[\s.-]?\d{3,4}[\s.-]?\d{4}', '***-****-****', 'g');
$$;
-- 워드클라우드 낱말 다듬기: 공백·문장부호 정리, 영어는 소문자, 3글자 이상이면 끝의 '은·는·을·를'만 뗀다
create or replace function _word(t text) returns text
language sql immutable as $$
  with a as (select upper(trim(regexp_replace(regexp_replace(coalesce(t, ''), '[^가-힣ㄱ-ㅎa-zA-Z0-9 ·+#&-]', '', 'g'), '\s+', ' ', 'g'))) as w)
  select case when char_length(w) >= 3 and w ~ '[가-힣](은|는|을|를)$' then left(w, char_length(w) - 1) else w end from a;
$$;
-- 이 휴대폰의 이번 행사용 익명 표 (출석 기록의 device 해시와 이어지지 않는다)
create or replace function _qkey(p_device text, p_kind text, p_id uuid) returns text
language sql immutable set search_path = public, extensions as $$
  select case when p_device is null or length(p_device) < 16 or length(p_device) > 200 then null
              else encode(digest(p_device || '|' || p_kind || '|' || p_id::text, 'sha256'), 'hex') end;
$$;
-- 이번 회차에 이 휴대폰으로 출석한 사람 번호(없으면 null)
create or replace function _my_no(e events, p_device text) returns int
language sql stable security definer set search_path = public, extensions as $$
  select a.person_no from attendance a
   where a.session_id = e.current_session and (a.device = _dev(p_device) or a.out_device = _dev(p_device))
   order by a.at nulls last limit 1;
$$;

-- ---------- 질문 받기 ----------
create or replace function ask_question(p_id uuid, p_device text, p_body text, p_named boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; k text; b text; me int; named boolean; st text;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return jsonb_build_object('status', 'error', 'message', '행사를 찾을 수 없습니다'); end if;
  if coalesce(e.config->'qna'->>'on', '') <> 'true' then return jsonb_build_object('status', 'error', 'message', '질문을 받지 않는 행사예요'); end if;
  k := _qkey(p_device, 'qna', e.id);
  if k is null then return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요'); end if;
  b := _clean_text(p_body, 200);
  if char_length(b) < 2 then return jsonb_build_object('status', 'error', 'message', '질문을 두 글자 이상 써 주세요'); end if;
  if (select count(*) from questions where event_id = e.id and rkey = k and created_at > now() - interval '1 minute') >= 3 then
    return jsonb_build_object('status', 'error', 'message', '잠시 뒤에 다시 보내 주세요(1분에 3개까지)');
  end if;
  if (select count(*) from questions where session_id = e.current_session) >= 300 then
    return jsonb_build_object('status', 'error', 'message', '이번 회차 질문이 너무 많아요. 담당자에게 말씀해 주세요');
  end if;
  -- 익명 허용이 꺼져 있으면 언제나 실명, 켜져 있으면 고른 대로(p_named)
  named := coalesce(e.config->'qna'->>'anon', 'true') = 'false' or coalesce(p_named, false);
  if named then
    me := _my_no(e, p_device);
    if me is null then return jsonb_build_object('status', 'error', 'code', 'notin', 'message', '이름이 함께 나가는 질문이라, 이 휴대폰으로 먼저 출석해 주세요'); end if;
  end if;
  st := case when _bad(b) then 'hide' when coalesce(e.config->'qna'->>'moderate', '') = 'true' then 'wait' else 'show' end;
  insert into questions(event_id, session_id, person_no, rkey, body, status)
    values (e.id, e.current_session, case when named then me else null end, k, _mask_nums(b), st);
  perform _touch(e.id);
  return jsonb_build_object('status', 'ok', 'wait', st <> 'show');
end $$;

create or replace function like_question(p_id uuid, p_device text, p_qid bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare k text; n int;
begin
  k := _qkey(p_device, 'qna', p_id);
  if k is null then return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요'); end if;
  if not exists (select 1 from questions q join events e on e.id = q.event_id
                  where q.id = p_qid and q.event_id = p_id and q.session_id = e.current_session and q.status in ('show', 'done')) then
    return jsonb_build_object('status', 'error', 'message', '없는 질문이에요');
  end if;
  insert into question_likes(question_id, rkey) values (p_qid, k) on conflict do nothing;
  get diagnostics n = row_count;
  if n > 0 then update questions set likes = likes + 1 where id = p_qid; end if;
  return jsonb_build_object('status', case when n > 0 then 'ok' else 'dup' end);
end $$;

-- 질문 목록: 누구나(휴대폰·강의실 화면)는 띄운 질문만, 관리 열쇠가 있으면 모두
create or replace function get_questions(p_id uuid, p_device text, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; adm boolean := false; k text;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return null; end if;
  if p_token is not null then adm := check_admin(p_id, p_token); end if;
  k := _qkey(p_device, 'qna', e.id);
  return jsonb_build_object(
    'on', coalesce(e.config->'qna'->>'on', '') = 'true',
    'mode', (select mode from sessions where id = e.current_session),
    'list', coalesce((select jsonb_agg(jsonb_build_object(
              'id', q.id, 'body', q.body, 'likes', q.likes, 'status', q.status, 'at', q.created_at,
              'who', case when q.person_no is null then null
                          else (select jsonb_build_object('dept', p->>'dept', 'name', p->>'name') from _person(e, q.person_no) p) end,
              'mine', k is not null and q.rkey = k,
              'liked', k is not null and exists (select 1 from question_likes l where l.question_id = q.id and l.rkey = k))
              order by (q.status = 'done'), q.likes desc, q.created_at)
            from questions q
           where q.session_id = e.current_session
             and (adm or q.status in ('show', 'done') or (k is not null and q.rkey = k and q.status = 'wait'))), '[]'::jsonb));
end $$;

create or replace function set_question(p_id uuid, p_token text, p_qid bigint, p_status text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_id, p_token);
  if p_status not in ('wait', 'show', 'done', 'hide') then raise exception '잘못된 값'; end if;
  update questions set status = p_status where id = p_qid and event_id = p_id;
  return get_questions(p_id, null, p_token);
end $$;

-- ---------- 질문 던지기(워드클라우드) ----------
create or replace function _poll_json(p polls, p_hidden boolean) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('id', p.id, 'q', p.q, 'open', p.is_open, 'anon', p.anon, 'max', p.max_words, 'hidden', p.hidden,
    'n', (select count(*) from poll_answers a where a.poll_id = p.id),
    'words', coalesce((select jsonb_agg(jsonb_build_array(w, c) order by c desc, w) from (
        select x #>> '{}' as w, count(*) as c from poll_answers a, jsonb_array_elements(a.words) x
         where a.poll_id = p.id and (p_hidden or not (p.hidden ? (x #>> '{}')))
         group by 1 order by 2 desc, 1 limit 200) t), '[]'::jsonb));
$$;

create or replace function start_poll(p_id uuid, p_token text, p_q text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; q text; pid bigint; mx int;
begin
  e := _admin(p_id, p_token);
  q := _clean_text(p_q, 120);
  if q = '' then raise exception '질문을 써 주세요'; end if;
  mx := greatest(1, least(5, coalesce(nullif(e.config->'poll'->>'max', '')::int, 3)));
  update polls set is_open = false where session_id = e.current_session and is_open;
  insert into polls(event_id, session_id, q, anon, max_words)
    values (p_id, e.current_session, q, coalesce(e.config->'poll'->>'anon', 'true') <> 'false', mx) returning id into pid;
  update sessions set poll_id = pid, mode = 'poll' where id = e.current_session;
  perform _touch(p_id);
  return get_board(p_id);
end $$;

-- p_open: true 다시 받기 / false 그만 받기 (워드클라우드는 그대로 보인다)
create or replace function open_poll(p_id uuid, p_token text, p_poll bigint, p_open boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare p polls;
begin
  perform _admin(p_id, p_token);
  update polls set is_open = p_open where id = p_poll and event_id = p_id returning * into p;
  if p.id is null then raise exception '없는 질문이에요'; end if;
  return _poll_json(p, true);
end $$;

create or replace function hide_word(p_id uuid, p_token text, p_poll bigint, p_word text, p_hide boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare p polls;
begin
  perform _admin(p_id, p_token);
  update polls set hidden = case when p_hide then (select coalesce(jsonb_agg(distinct x), '[]'::jsonb) from jsonb_array_elements(hidden || to_jsonb(p_word)) x)
                                 else (select coalesce(jsonb_agg(x), '[]'::jsonb) from jsonb_array_elements(hidden) x where x #>> '{}' <> p_word) end
   where id = p_poll and event_id = p_id returning * into p;
  if p.id is null then raise exception '없는 질문이에요'; end if;
  return _poll_json(p, true);
end $$;

-- 강의실 화면·휴대폰이 몇 초마다 묻는다. p_poll이 없으면 지금 띄운 질문
create or replace function get_poll(p_id uuid, p_poll bigint, p_device text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; p polls; k text;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return null; end if;
  select * into p from polls where event_id = p_id
     and id = coalesce(p_poll, (select poll_id from sessions where id = e.current_session));
  if p.id is null then return jsonb_build_object('mode', (select mode from sessions where id = e.current_session), 'poll', null); end if;
  k := _qkey(p_device, 'poll', e.id);
  return jsonb_build_object('mode', (select mode from sessions where id = e.current_session), 'poll', _poll_json(p, false),
                            'answered', k is not null and exists (select 1 from poll_answers a where a.poll_id = p.id and a.rkey = k));
end $$;

create or replace function answer_poll(p_id uuid, p_device text, p_poll bigint, p_words jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; p polls; k text; ws jsonb; me int;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return jsonb_build_object('status', 'error', 'message', '행사를 찾을 수 없습니다'); end if;
  select * into p from polls where id = p_poll and event_id = p_id;
  if p.id is null then return jsonb_build_object('status', 'error', 'message', '없는 질문이에요'); end if;
  if not p.is_open then return jsonb_build_object('status', 'error', 'code', 'closed', 'message', '답을 그만 받았어요'); end if;
  k := _qkey(p_device, 'poll', e.id);
  if k is null then return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요'); end if;
  if exists (select 1 from poll_answers where poll_id = p.id and rkey = k) then return jsonb_build_object('status', 'dup'); end if;
  if (select count(*) from poll_answers where poll_id = p.id) >= 1000 then return jsonb_build_object('status', 'error', 'message', '답이 너무 많아요(1,000명까지)'); end if;
  if jsonb_typeof(p_words) <> 'array' then return jsonb_build_object('status', 'error', 'message', '낱말을 써 주세요'); end if;
  select coalesce(jsonb_agg(distinct w), '[]'::jsonb) into ws from (
    select left(_word(x #>> '{}'), 15) as w from jsonb_array_elements(p_words) x
     where jsonb_typeof(x) = 'string' limit p.max_words) t
   where w <> '' and not _bad(w);
  if jsonb_array_length(ws) = 0 then return jsonb_build_object('status', 'error', 'message', '낱말을 써 주세요'); end if;
  if not p.anon then
    me := _my_no(e, p_device);
    if me is null then return jsonb_build_object('status', 'error', 'code', 'notin', 'message', '이번 회차에 이 휴대폰으로 출석한 사람만 답할 수 있어요'); end if;
  end if;
  insert into poll_answers(poll_id, event_id, person_no, rkey, words) values (p.id, e.id, me, k, ws) on conflict do nothing;
  perform _touch(e.id);
  return jsonb_build_object('status', 'ok');
end $$;

-- 엑셀용: 이 행사의 질문·던진 질문과 답 모두 (관리 열쇠)
create or replace function export_talk(p_id uuid, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events;
begin
  e := _admin(p_id, p_token);
  return jsonb_build_object(
    'questions', coalesce((select jsonb_agg(jsonb_build_object('session_id', q.session_id, 'no', q.person_no, 'body', q.body,
                    'likes', q.likes, 'status', q.status, 'at', q.created_at) order by q.created_at)
                  from questions q where q.event_id = p_id), '[]'::jsonb),
    'polls', coalesce((select jsonb_agg(jsonb_build_object('session_id', p.session_id, 'q', p.q, 'at', p.created_at, 'anon', p.anon,
                    'summary', _poll_json(p, true),
                    'answers', coalesce((select jsonb_agg(jsonb_build_object('no', a.person_no, 'words', a.words, 'at', a.created_at) order by a.created_at)
                                         from poll_answers a where a.poll_id = p.id), '[]'::jsonb)) order by p.created_at)
              from polls p where p.event_id = p_id), '[]'::jsonb));
end $$;


-- 이름 없이 받는 행사(config.attend.anon): QR만 찍으면 '참석자 n'으로 출석. 같은 휴대폰은 회차가 바뀌어도 같은 번호
create or replace function join_anon(p_id uuid, p_device text, p_pass text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; s sessions; d text; n int; k int; a attendance;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return jsonb_build_object('status', 'error', 'message', '행사를 찾을 수 없습니다'); end if;
  if not _opt(e, 'anon') then return jsonb_build_object('status', 'error', 'message', '이름을 골라 출석하는 행사예요. 새로고침해 주세요'); end if;
  d := _dev(p_device);
  if d is null then return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요'); end if;
  select * into s from sessions where id = e.current_session;
  select * into a from attendance where session_id = s.id and device = d limit 1;
  if a.session_id is null then
    if not _pass_ok(e, d, p_pass) then
      return jsonb_build_object('status', 'error', 'code', 'qr', 'message', 'QR이 바뀌었어요. 강의실 화면의 QR을 다시 찍어 주세요');
    end if;
    select person_no into n from attendance where event_id = e.id and device = d order by at desc nulls last limit 1;
    if n is null then
      if (select count(*) from extras where event_id = e.id) >= 3000 then
        return jsonb_build_object('status', 'error', 'message', '참석자가 너무 많아요(3,000명까지)');
      end if;
      k := coalesce((select max(no) from extras where event_id = e.id), 1000000) + 1 - 1000000;
      n := _add_extra(e.id, '', '참석자 ' || k);
    end if;
    insert into attendance(session_id, event_id, person_no, at, device) values (s.id, e.id, n, now(), d)
      on conflict (session_id, person_no) do nothing;
    select * into a from attendance where session_id = s.id and person_no = n;
    perform _touch(e.id);
    return jsonb_build_object('status', 'ok', 'kind', 'in', 'no', n, 'session', s.label, 'at', a.at,
      'name', (select name from extras where event_id = e.id and no = n),
      'nth', (select count(*) from attendance where session_id = s.id and at is not null and at <= a.at));
  end if;
  return jsonb_build_object('status', 'dup', 'kind', 'in', 'no', a.person_no, 'session', s.label, 'at', a.at,
    'name', (select name from extras where event_id = e.id and no = a.person_no),
    'nth', (select count(*) from attendance where session_id = s.id and at is not null and at <= a.at));
end $$;

-- ---------- 함수 실행 권한 ----------
revoke execute on all functions in schema public from public;
-- =====================================================================
-- 질문 던지기 답 방식(낱말·보기 고르기·한 줄 답) · 퀴즈 정답 · 조 편성  (나중에 추가된 것. 다시 실행해도 된다)
--   polls.kind   : word 낱말(워드클라우드) / choice 보기 고르기(막대그래프) / text 한 줄 답(카드)
--   polls.choices: 보기 목록, polls.answer: 정답 보기 번호(0부터, 없으면 null), polls.reveal: 정답 공개
--   sessions.groups: {n, names:[..], map:{"사람 번호": 조 번호(0부터)}}
-- =====================================================================
alter table polls add column if not exists kind    text    not null default 'word';
alter table polls add column if not exists choices jsonb   not null default '[]'::jsonb;
alter table polls add column if not exists answer  int;
alter table polls add column if not exists reveal  boolean not null default false;
alter table sessions add column if not exists groups jsonb;

-- p_hidden: 담당자용(숨긴 낱말·정답까지 모두)
create or replace function _poll_json(p polls, p_hidden boolean) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('id', p.id, 'q', p.q, 'open', p.is_open, 'anon', p.anon, 'max', p.max_words, 'hidden', p.hidden,
    'kind', p.kind, 'choices', p.choices, 'reveal', p.reveal, 'quiz', p.answer is not null,
    'answer', case when p_hidden or p.reveal then p.answer end,
    'n', (select count(*) from poll_answers a where a.poll_id = p.id),
    'counts', case when p.kind = 'choice' then (
        select coalesce(jsonb_agg((select count(*) from poll_answers a where a.poll_id = p.id and a.words->>0 = (i - 1)::text) order by i), '[]'::jsonb)
          from generate_series(1, jsonb_array_length(p.choices)) i) end,
    'texts', case when p.kind = 'text' then coalesce((
        select jsonb_agg(t order by at desc) from (
          select a.words->>0 as t, a.created_at as at from poll_answers a
           where a.poll_id = p.id and (p_hidden or not (p.hidden ? (a.words->>0)))
           order by a.created_at desc limit 150) x), '[]'::jsonb) end,
    'words', case
      when p.kind = 'choice' then coalesce((
        select jsonb_agg(jsonb_build_array(p.choices->>(i - 1), c) order by c desc) from (
          select i, (select count(*) from poll_answers a where a.poll_id = p.id and a.words->>0 = (i - 1)::text) as c
            from generate_series(1, jsonb_array_length(p.choices)) i) t where c > 0), '[]'::jsonb)
      when p.kind = 'text' then '[]'::jsonb
      else coalesce((select jsonb_agg(jsonb_build_array(w, c) order by c desc, w) from (
        select x #>> '{}' as w, count(*) as c from poll_answers a, jsonb_array_elements(a.words) x
         where a.poll_id = p.id and (p_hidden or not (p.hidden ? (x #>> '{}')))
         group by 1 order by 2 desc, 1 limit 200) t), '[]'::jsonb) end);
$$;

-- 답 방식을 골라 던지기. 예전 start_poll(낱말)도 그대로 쓸 수 있다
create or replace function start_poll2(p_id uuid, p_token text, p_q text, p_kind text, p_choices jsonb, p_answer int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; q text; pid bigint; mx int; ch jsonb := '[]'::jsonb; k text;
begin
  e := _admin(p_id, p_token);
  q := _clean_text(p_q, 120);
  if q = '' then raise exception '질문을 써 주세요'; end if;
  k := coalesce(nullif(p_kind, ''), 'word');
  if k not in ('word', 'choice', 'text') then raise exception '잘못된 값'; end if;
  if k = 'choice' then
    if jsonb_typeof(p_choices) <> 'array' then raise exception '보기를 써 주세요'; end if;
    select coalesce(jsonb_agg(c order by o), '[]'::jsonb) into ch from (
      select _clean_text(x #>> '{}', 40) as c, o from jsonb_array_elements(p_choices) with ordinality t(x, o)
       where jsonb_typeof(x) = 'string' limit 8) s where c <> '';
    if jsonb_array_length(ch) < 2 then raise exception '보기를 두 개 이상 써 주세요'; end if;
    if p_answer is not null and (p_answer < 0 or p_answer >= jsonb_array_length(ch)) then raise exception '정답 보기를 다시 골라 주세요'; end if;
  end if;
  mx := greatest(1, least(5, coalesce(nullif(e.config->'poll'->>'max', '')::int, 3)));
  update polls set is_open = false where session_id = e.current_session and is_open;
  insert into polls(event_id, session_id, q, anon, max_words, kind, choices, answer)
    values (p_id, e.current_session, q, coalesce(e.config->'poll'->>'anon', 'true') <> 'false', mx, k, ch,
            case when k = 'choice' then p_answer end) returning id into pid;
  update sessions set poll_id = pid, mode = 'poll' where id = e.current_session;
  perform _touch(p_id);
  return get_board(p_id);
end $$;

-- 퀴즈 정답 공개/가리기
create or replace function reveal_poll(p_id uuid, p_token text, p_poll bigint, p_reveal boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare p polls;
begin
  perform _admin(p_id, p_token);
  update polls set reveal = coalesce(p_reveal, false) where id = p_poll and event_id = p_id returning * into p;
  if p.id is null then raise exception '없는 질문이에요'; end if;
  return _poll_json(p, true);
end $$;

-- 휴대폰·강의실 화면이 몇 초마다 묻는다. 내 답(mine)과 내 조(group)도 함께
create or replace function get_poll(p_id uuid, p_poll bigint, p_device text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; p polls; k text; s sessions; g jsonb := null; me int; mine jsonb := null;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return null; end if;
  select * into s from sessions where id = e.current_session;
  if s.groups is not null and p_device is not null then
    me := _my_no(e, p_device);
    if me is not null and s.groups->'map' ? me::text then
      g := jsonb_build_object('i', (s.groups->'map'->>me::text)::int, 'n', s.groups->'n',
                              'name', s.groups->'names'->>((s.groups->'map'->>me::text)::int), 'at', s.groups->'at');
    end if;
  end if;
  select * into p from polls where event_id = p_id and id = coalesce(p_poll, s.poll_id);
  if p.id is null then return jsonb_build_object('mode', s.mode, 'poll', null, 'group', g); end if;
  k := _qkey(p_device, 'poll', e.id);
  if k is not null then select a.words into mine from poll_answers a where a.poll_id = p.id and a.rkey = k; end if;
  return jsonb_build_object('mode', s.mode, 'poll', _poll_json(p, false), 'answered', mine is not null, 'mine', mine, 'group', g);
end $$;

create or replace function answer_poll(p_id uuid, p_device text, p_poll bigint, p_words jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; p polls; k text; ws jsonb; me int; t text; ci int;
begin
  select * into e from events where id = p_id and expires_at >= now();
  if e.id is null then return jsonb_build_object('status', 'error', 'message', '행사를 찾을 수 없습니다'); end if;
  select * into p from polls where id = p_poll and event_id = p_id;
  if p.id is null then return jsonb_build_object('status', 'error', 'message', '없는 질문이에요'); end if;
  if not p.is_open then return jsonb_build_object('status', 'error', 'code', 'closed', 'message', '답을 그만 받았어요'); end if;
  k := _qkey(p_device, 'poll', e.id);
  if k is null then return jsonb_build_object('status', 'error', 'message', '화면을 새로고침한 뒤 다시 해 주세요'); end if;
  if exists (select 1 from poll_answers where poll_id = p.id and rkey = k) then return jsonb_build_object('status', 'dup'); end if;
  if (select count(*) from poll_answers where poll_id = p.id) >= 1000 then return jsonb_build_object('status', 'error', 'message', '답이 너무 많아요(1,000명까지)'); end if;
  if jsonb_typeof(p_words) <> 'array' then return jsonb_build_object('status', 'error', 'message', '답을 써 주세요'); end if;
  if p.kind = 'choice' then
    begin ci := (p_words->>0)::int; exception when others then ci := null; end;
    if ci is null or ci < 0 or ci >= jsonb_array_length(p.choices) then return jsonb_build_object('status', 'error', 'message', '보기를 하나 골라 주세요'); end if;
    ws := jsonb_build_array(ci::text);
  elsif p.kind = 'text' then
    t := _clean_text(p_words->>0, 80);
    if char_length(t) < 1 then return jsonb_build_object('status', 'error', 'message', '답을 써 주세요'); end if;
    if _bad(t) then return jsonb_build_object('status', 'error', 'message', '화면에 띄우기 어려운 말이 있어요. 고쳐서 보내 주세요'); end if;
    ws := jsonb_build_array(_mask_nums(t));
  else
    select coalesce(jsonb_agg(distinct w), '[]'::jsonb) into ws from (
      select left(_word(x #>> '{}'), 15) as w from jsonb_array_elements(p_words) x
       where jsonb_typeof(x) = 'string' limit p.max_words) t
     where w <> '' and not _bad(w);
    if jsonb_array_length(ws) = 0 then return jsonb_build_object('status', 'error', 'message', '낱말을 써 주세요'); end if;
  end if;
  if not p.anon then
    me := _my_no(e, p_device);
    if me is null then return jsonb_build_object('status', 'error', 'code', 'notin', 'message', '이번 회차에 이 휴대폰으로 출석한 사람만 답할 수 있어요'); end if;
  end if;
  insert into poll_answers(poll_id, event_id, person_no, rkey, words) values (p.id, e.id, me, k, ws) on conflict do nothing;
  perform _touch(e.id);
  return jsonb_build_object('status', 'ok');
end $$;

-- 조 편성 저장(강의실 화면에서 섞은 결과). p_groups가 null이면 지운다
create or replace function set_groups(p_id uuid, p_token text, p_groups jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events; n int;
begin
  e := _admin(p_id, p_token);
  if p_groups is null then update sessions set groups = null where id = e.current_session; return jsonb_build_object('status', 'ok'); end if;
  if jsonb_typeof(p_groups->'map') <> 'object' or jsonb_typeof(p_groups->'names') <> 'array' or length(p_groups::text) > 200000 then raise exception '잘못된 값'; end if;
  n := jsonb_array_length(p_groups->'names');
  if n < 1 or n > 60 then raise exception '조는 1~60개까지예요'; end if;
  update sessions set groups = jsonb_build_object('n', n, 'names', p_groups->'names', 'map', p_groups->'map', 'at', now())
   where id = e.current_session;
  perform _touch(p_id);
  return jsonb_build_object('status', 'ok');
end $$;

-- 강의실 화면을 다시 열었을 때 이번 회차 조 편성 불러오기
create or replace function get_groups(p_id uuid, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare e events;
begin
  e := _admin(p_id, p_token);
  return (select groups from sessions where id = e.current_session);
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'create_event(text,jsonb,jsonb)', 'get_event(uuid)', 'get_asset(uuid,text)', 'submit_attendance(uuid,int)',
    'get_board(uuid)', 'check_attended(uuid,int)', 'check_admin(uuid,text)', 'update_event(uuid,text,jsonb,jsonb)',
    'set_asset(uuid,text,text,text)', 'new_session(uuid,text,text)', 'rename_session(uuid,text,text)',
    'cancel_attendance(uuid,text,int)', 'export_all(uuid,text)', 'delete_event(uuid,text)',
    'set_mode(uuid,text,text)', 'get_phones(uuid,text)',
    'join_enter(uuid,text,text)', 'submit_attendance2(uuid,int,text,text,text,text)', 'submit_attendance3(uuid,int,text,text,text,text,text)', 'undo_my_attendance(uuid,text)',
    'admin_mark(uuid,text,int,text)', 'admin_add(uuid,text,text,text)', 'get_qr(uuid,text)',
    'get_board2(uuid,text)', 'extend_keep(uuid,text)', 'import_history(uuid,text,jsonb)', 'submit_survey(uuid,text,jsonb)',
    'ask_question(uuid,text,text,boolean)', 'like_question(uuid,text,bigint)', 'get_questions(uuid,text,text)',
    'set_question(uuid,text,bigint,text)', 'start_poll(uuid,text,text)', 'open_poll(uuid,text,bigint,boolean)',
    'hide_word(uuid,text,bigint,text,boolean)', 'get_poll(uuid,bigint,text)', 'answer_poll(uuid,text,bigint,jsonb)',
    'export_talk(uuid,text)', 'join_anon(uuid,text,text)',
    'start_poll2(uuid,text,text,text,jsonb,int)', 'reveal_poll(uuid,text,bigint,boolean)', 'set_groups(uuid,text,jsonb)', 'get_groups(uuid,text)']
  loop
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('grant execute on function %s to anon', f);
    end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then
      execute format('grant execute on function %s to authenticated', f);
    end if;
  end loop;
end $$;

-- =====================================================================
-- 성과 기록표 (2026. 12. 추가. 다시 실행해도 된다)
--  행사가 지워져도(10일 뒤 자동 삭제·담당자 삭제) 숫자만 남긴다. 명단·이름·연락처는 남기지 않는다.
--  확인: SQL Editor에서  select * from event_stats order by created_at desc;   /  select get_public_stats();
-- =====================================================================
create table if not exists event_stats (
  event_id    uuid primary key,
  title       text not null default '',          -- 행사 이름(담당자가 겹치는 행사를 가려낼 때만 씀. 공개 함수로는 내보내지 않음)
  org         text not null default '',          -- 주관 부서
  created_at  timestamptz not null,              -- 행사를 만든 때
  last_used   timestamptz,                       -- 마지막으로 쓴 때
  recorded_at timestamptz not null default now(),-- 이 줄을 마지막으로 고쳐 적은 때
  deleted_at  timestamptz,                       -- 행사가 지워진 때(아직 있으면 비어 있음)
  sessions    int not null default 0,            -- 회차 수
  roster      int not null default 0,            -- 명단 인원
  attend      int not null default 0,            -- 출석 기록 수(회차마다 따로 셈 = 연인원)
  attend_out  int not null default 0,            -- 그중 퇴실까지 한 수
  people      int not null default 0,            -- 한 번이라도 출석한 사람 수
  walkins     int not null default 0,            -- 명단 밖에서 직접 쓰고 온 사람 수
  admin_marks int not null default 0,            -- 담당자가 대신 출석 처리한 수
  anon        boolean not null default false,    -- 이름 없이 받기
  survey      int not null default 0,            -- 만족도 응답 수
  questions   int not null default 0,            -- 받은 질문 수
  polls       int not null default 0,            -- 던진 질문(워드클라우드·투표·한 줄 답) 수
  quiz        int not null default 0,            -- 그중 정답이 있는 퀴즈 수
  groups      int not null default 0,            -- 조 편성한 회차 수
  cert        boolean not null default false     -- 위촉장·수료증 켬
);
alter table event_stats add column if not exists source text not null default 'auto';
alter table event_stats add column if not exists team text not null default '';
alter table event_stats add column if not exists source text not null default 'auto';   -- auto 자동 집계 / manual 담당자가 직접 넣은 지난 행사
alter table event_stats enable row level security;
revoke all on event_stats from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke all on event_stats from anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'revoke all on event_stats from authenticated'; end if;
end $$;
insert into app_settings(key, value) values ('stats_since', to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD'))
  on conflict (key) do nothing;

create or replace function _stat_snap(p_ids uuid[], p_gone boolean default false) returns void
language sql security definer set search_path = public, extensions as $$
  insert into event_stats as s (event_id, title, org, created_at, last_used, recorded_at, deleted_at, sessions, roster, attend, attend_out,
                                people, walkins, admin_marks, anon, survey, questions, polls, quiz, groups, cert)
  select e.id,
         left(coalesce(e.config->>'title', ''), 200), left(coalesce(e.config->>'org', ''), 100),
         e.created_at, e.last_used, now(), case when p_gone then now() end,
         (select count(*) from sessions x where x.event_id = e.id),
         case when jsonb_typeof(e.roster) = 'array' then jsonb_array_length(e.roster) else 0 end,
         (select count(*) from attendance a where a.event_id = e.id),
         (select count(*) from attendance a where a.event_id = e.id and a.out_at is not null),
         (select count(distinct a.person_no) from attendance a where a.event_id = e.id),
         (select count(*) from extras x where x.event_id = e.id),
         (select count(*) from attendance a where a.event_id = e.id and (a.via = 'admin' or a.out_via = 'admin')),
         coalesce(e.config->'attend'->>'anon', '') = 'true',
         (select count(*) from responses r where r.event_id = e.id),
         (select count(*) from questions q where q.event_id = e.id),
         (select count(*) from polls p where p.event_id = e.id),
         (select count(*) from polls p where p.event_id = e.id and p.answer is not null),
         (select count(*) from sessions x where x.event_id = e.id and x.groups is not null),
         coalesce(e.config->'cert'->>'enabled', '') = 'true'
  from events e
  where e.id = any(p_ids)
  on conflict (event_id) do update set
    title = excluded.title, org = excluded.org, last_used = excluded.last_used, recorded_at = excluded.recorded_at,
    deleted_at = coalesce(excluded.deleted_at, s.deleted_at),
    -- 숫자는 줄어들지 않게(지우기 직전에 일부가 먼저 지워져도 최댓값을 남김)
    sessions = greatest(s.sessions, excluded.sessions), roster = greatest(s.roster, excluded.roster),
    attend = greatest(s.attend, excluded.attend), attend_out = greatest(s.attend_out, excluded.attend_out),
    people = greatest(s.people, excluded.people), walkins = greatest(s.walkins, excluded.walkins),
    admin_marks = greatest(s.admin_marks, excluded.admin_marks), anon = excluded.anon,
    survey = greatest(s.survey, excluded.survey), questions = greatest(s.questions, excluded.questions),
    polls = greatest(s.polls, excluded.polls), quiz = greatest(s.quiz, excluded.quiz),
    groups = greatest(s.groups, excluded.groups), cert = excluded.cert;
$$;

-- 공개용 합계(랜딩페이지에서 부름). 행사 이름·부서 이름·명단은 내보내지 않는다.
-- '실제 운영'은 한 번이라도 출석한 사람이 5명 이상인 행사(시험으로 만든 행사를 뺌).
create or replace function get_public_stats() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with r as (select * from event_stats where people >= 5),
       m as (select to_char(created_at at time zone 'Asia/Seoul', 'YYYY-MM') ym, count(*) n, sum(attend) p from r group by 1)
  select jsonb_build_object(
    'since',    (select value from app_settings where key = 'stats_since'),
    'updated',  (select max(recorded_at) from event_stats),
    'events',   (select count(*) from r),
    'attend',   (select coalesce(sum(attend), 0) from r),
    'people',   (select coalesce(sum(people), 0) from r),
    'sessions', (select coalesce(sum(sessions), 0) from r),
    'orgs',     (select count(distinct nullif(org, '')) from r),
    'monthly',  coalesce((select jsonb_object_agg(ym, jsonb_build_object('events', n, 'attend', p) order by ym) from m), '{}'::jsonb),
    'features', jsonb_build_object(
       'checkout',  (select count(*) from r where attend_out > 0),
       'walkin',    (select count(*) from r where walkins > 0),
       'anon',      (select count(*) from r where anon),
       'survey',    (select count(*) from r where survey > 0),
       'questions', (select count(*) from r where questions > 0),
       'polls',     (select count(*) from r where polls > 0),
       'quiz',      (select count(*) from r where quiz > 0),
       'groups',    (select count(*) from r where groups > 0),
       'cert',      (select count(*) from r where cert)),
    'all_events', (select count(*) from event_stats)
  );
$$;

-- 지금 있는 행사는 바로 옮겨 적는다(지난 행사는 이미 지워져 되살릴 수 없음)
select _stat_snap(array(select id from events), false);
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'grant execute on function get_public_stats() to anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'grant execute on function get_public_stats() to authenticated'; end if;
end $$;

-- 성과 화면의 '행사별 기록'은 성과 열쇠가 있어야 본다(행사 이름·부서가 나오므로). 열쇠 확인:  select value from app_settings where key = 'stats_key';
insert into app_settings(key, value) values ('stats_key', encode(extensions.gen_random_bytes(12), 'hex'))
  on conflict (key) do nothing;
create or replace function get_stats_detail(p_key text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if p_key is null or p_key <> (select value from app_settings where key = 'stats_key') then
    raise exception '성과 열쇠가 맞지 않아요';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'title', title, 'org', org, 'team', team, 'created', created_at, 'last_used', last_used, 'deleted', deleted_at,
      'sessions', sessions, 'roster', roster, 'attend', attend, 'out', attend_out, 'people', people, 'walkins', walkins,
      'admin', admin_marks, 'anon', anon, 'survey', survey, 'questions', questions, 'polls', polls, 'quiz', quiz,
      'groups', groups, 'cert', cert, 'real', people >= 5) order by created_at desc) from event_stats), '[]'::jsonb);
end $$;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'grant execute on function get_stats_detail(text) to anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'grant execute on function get_stats_detail(text) to authenticated'; end if;
end $$;

-- 공개 행사 목록(성과 화면). 행사 이름·주관 부서·날짜·인원·쓴 기능만. 명단·이름·연락처는 없다.
create or replace function get_public_events() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'title', title, 'org', org, 'team', team, 'created', created_at, 'last_used', last_used, 'deleted', deleted_at,
      'sessions', sessions, 'roster', roster, 'attend', attend, 'out', attend_out, 'people', people, 'walkins', walkins,
      'anon', anon, 'survey', survey, 'questions', questions, 'polls', polls, 'quiz', quiz,
      'groups', groups, 'cert', cert, 'real', people >= 5, 'manual', source = 'manual') order by created_at desc), '[]'::jsonb)
  from event_stats;
$$;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'grant execute on function get_public_events() to anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'grant execute on function get_public_events() to authenticated'; end if;
end $$;

-- ── 사이트 방문 수 (모아주임) ──────────────────────────────────
-- 날짜·화면별로 '그날 처음 연 브라우저 수'만 센다. IP·기기·이름 등은 저장하지 않는다.
create table if not exists site_visits (
  day date not null,
  page text not null,
  n integer not null default 0,
  primary key (day, page)
);
alter table site_visits enable row level security;

create or replace function log_visit(p_page text, p_site boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare d date := (now() at time zone 'Asia/Seoul')::date;
begin
  if p_page not in ('home','admin','screen','join','cert','stats') then return; end if;
  insert into site_visits(day, page, n) values (d, p_page, 1)
    on conflict (day, page) do update set n = site_visits.n + 1;
  if p_site then
    insert into site_visits(day, page, n) values (d, '_site', 1)
      on conflict (day, page) do update set n = site_visits.n + 1;
  end if;
end $$;

create or replace function get_site_visits() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'since', (select min(day) from site_visits),
    'total', coalesce((select sum(n) from site_visits where page = '_site'), 0),
    'today', coalesce((select sum(n) from site_visits where page = '_site' and day = (now() at time zone 'Asia/Seoul')::date), 0),
    'pages', coalesce((select jsonb_object_agg(page, s) from (select page, sum(n) s from site_visits where page <> '_site' group by page) x), '{}'::jsonb),
    'daily', coalesce((select jsonb_object_agg(day::text, s) from (select day, sum(n) s from site_visits where page = '_site' and day > (now() at time zone 'Asia/Seoul')::date - 60 group by day) x), '{}'::jsonb),
    'monthly', coalesce((select jsonb_object_agg(m, s) from (select to_char(day,'YYYY-MM') m, sum(n) s from site_visits where page = '_site' group by 1) x), '{}'::jsonb)
  );
$$;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'grant execute on function log_visit(text, boolean) to anon';
    execute 'grant execute on function get_site_visits() to anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function log_visit(text, boolean) to authenticated';
    execute 'grant execute on function get_site_visits() to authenticated';
  end if;
end $$;

-- ── 주관 부서·주관 팀 나누기 (성과 기록표에서 부서 이름을 통일) ─────────
alter table event_stats add column if not exists team text not null default '';

-- '기획예산과 중랑AI혁신팀'처럼 한 칸에 쓴 것을 부서·팀으로 나눈다
create or replace function _split_org(p_org text, p_team text default '') returns text[]
language plpgsql immutable as $$
declare o text := btrim(coalesce(p_org, '')); t text := btrim(coalesce(p_team, '')); m text[];
begin
  if t <> '' then return array[o, t]; end if;
  m := regexp_match(o, '^(\S+?(과|담당관|실|국|단|소|센터|동))\s+(\S.*)$');
  if m is not null then return array[m[1], m[3]]; end if;
  if o ~ '팀$' then return array['', o]; end if;
  return array[o, ''];
end $$;

-- 이미 쌓인 기록 정리: 나누고, 팀 이름만 있는 것은 같은 팀의 부서를 찾아 채운다
update event_stats set org = (_split_org(org))[1], team = (_split_org(org))[2] where team = '' and org <> '';
update event_stats s set org = x.org
  from (select distinct on (team) team, org from event_stats where org <> '' and team <> '' order by team, recorded_at desc) x
  where s.org = '' and s.team <> '' and s.team = x.team;

create or replace function _stat_snap(p_ids uuid[], p_gone boolean default false) returns void
language sql security definer set search_path = public, extensions as $$
  insert into event_stats as s (event_id, title, org, team, created_at, last_used, recorded_at, deleted_at, sessions, roster, attend, attend_out,
                                people, walkins, admin_marks, anon, survey, questions, polls, quiz, groups, cert)
  select e.id,
         left(coalesce(e.config->>'title', ''), 200),
         left((_split_org(e.config->>'org', e.config->>'team'))[1], 100),
         left((_split_org(e.config->>'org', e.config->>'team'))[2], 100),
         e.created_at, e.last_used, now(), case when p_gone then now() end,
         (select count(*) from sessions x where x.event_id = e.id),
         case when jsonb_typeof(e.roster) = 'array' then jsonb_array_length(e.roster) else 0 end,
         (select count(*) from attendance a where a.event_id = e.id),
         (select count(*) from attendance a where a.event_id = e.id and a.out_at is not null),
         (select count(distinct a.person_no) from attendance a where a.event_id = e.id),
         (select count(*) from extras x where x.event_id = e.id),
         (select count(*) from attendance a where a.event_id = e.id and (a.via = 'admin' or a.out_via = 'admin')),
         coalesce(e.config->'attend'->>'anon', '') = 'true',
         (select count(*) from responses r where r.event_id = e.id),
         (select count(*) from questions q where q.event_id = e.id),
         (select count(*) from polls p where p.event_id = e.id),
         (select count(*) from polls p where p.event_id = e.id and p.answer is not null),
         (select count(*) from sessions x where x.event_id = e.id and x.groups is not null),
         coalesce(e.config->'cert'->>'enabled', '') = 'true'
  from events e
  where e.id = any(p_ids)
  on conflict (event_id) do update set
    title = excluded.title,
    -- 부서 칸이 비면(팀 이름만 쓴 예전 행사) 정리해 둔 부서를 지킨다
    org = case when excluded.org = '' then s.org else excluded.org end,
    team = case when excluded.team = '' then s.team else excluded.team end,
    last_used = excluded.last_used, recorded_at = excluded.recorded_at,
    deleted_at = coalesce(excluded.deleted_at, s.deleted_at),
    -- 숫자는 줄어들지 않게(지우기 직전에 일부가 먼저 지워져도 최댓값을 남김)
    sessions = greatest(s.sessions, excluded.sessions), roster = greatest(s.roster, excluded.roster),
    attend = greatest(s.attend, excluded.attend), attend_out = greatest(s.attend_out, excluded.attend_out),
    people = greatest(s.people, excluded.people), walkins = greatest(s.walkins, excluded.walkins),
    admin_marks = greatest(s.admin_marks, excluded.admin_marks), anon = excluded.anon,
    survey = greatest(s.survey, excluded.survey), questions = greatest(s.questions, excluded.questions),
    polls = greatest(s.polls, excluded.polls), quiz = greatest(s.quiz, excluded.quiz),
    groups = greatest(s.groups, excluded.groups), cert = excluded.cert;
$$;

-- 새로 만든 함수를 바로 쓸 수 있게 API에 알린다
notify pgrst, 'reload schema';
