-- 매안초 3→4학년 반배정 공동 작업용 스키마 (Supabase / Postgres)
-- 학생 개인정보는 이 저장소(GitHub)가 아니라 Supabase DB에만 저장됩니다.
-- 테이블은 RLS로 막혀 있고, 모든 읽기·쓰기는 학년 비밀번호를 확인하는 함수(ma3_*)로만 가능합니다.

create table if not exists public.ma3_students (
  id         text primary key,            -- '3-2-1' (학년-반-번호)
  cls        int  not null,               -- 2026학년도 반
  num        int  not null,               -- 2026학년도 번호
  name       text not null,
  gender     text check (gender in ('남','여')),
  score      int  check (score between 1 and 5),
  star       int  not null default 0 check (star between 0 and 3),
  note       text not null default '',
  transfer   boolean not null default false,   -- 전학 예정
  new_cls    text check (new_cls in ('A','B','C','D','E','F','G','H')),
  locked     boolean not null default false,   -- 자동배정 때 현재 반 고정
  deleted    boolean not null default false,   -- 전학 간 학생 (복원 가능)
  updated_at timestamptz not null default now(),
  updated_by text
);

create table if not exists public.ma3_conflicts (
  a text not null references public.ma3_students(id) on delete cascade,
  b text not null references public.ma3_students(id) on delete cascade,
  memo text not null default '',
  created_by text,
  created_at timestamptz not null default now(),
  primary key (a, b),
  check (a < b)
);

create table if not exists public.ma3_settings (
  key text primary key,
  value jsonb not null
);

create table if not exists public.ma3_meta (
  id int primary key default 1 check (id = 1),
  rev bigint not null default 0,
  pass_hash text not null
);

create table if not exists public.ma3_log (
  id bigserial primary key,
  at timestamptz not null default now(),
  who text,
  msg text
);

alter table public.ma3_students  enable row level security;
alter table public.ma3_conflicts enable row level security;
alter table public.ma3_settings  enable row level security;
alter table public.ma3_meta      enable row level security;
alter table public.ma3_log       enable row level security;
revoke all on public.ma3_students, public.ma3_conflicts, public.ma3_settings, public.ma3_meta, public.ma3_log from anon, authenticated;

-- 내부 함수 ---------------------------------------------------------------
create or replace function public.ma3_check(p_code text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from ma3_meta where id = 1
                 and pass_hash = encode(extensions.digest(coalesce(p_code,''), 'sha256'), 'hex')) then
    perform pg_sleep(0.7);
    raise exception 'BAD_CODE' using errcode = '28000';
  end if;
end $$;

create or replace function public.ma3_bump(p_who text, p_msg text) returns bigint
language plpgsql security definer set search_path = public as $$
declare r bigint;
begin
  update ma3_meta set rev = rev + 1 where id = 1 returning rev into r;
  if p_msg is not null then
    insert into ma3_log(who, msg) values (left(p_who, 40), left(p_msg, 300));
  end if;
  return r;
end $$;

-- 공개 함수 ---------------------------------------------------------------
create or replace function public.ma3_rev(p_code text) returns bigint
language plpgsql security definer set search_path = public as $$
begin
  perform ma3_check(p_code);
  return (select rev from ma3_meta where id = 1);
end $$;

create or replace function public.ma3_load(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform ma3_check(p_code);
  return jsonb_build_object(
    'rev', (select rev from ma3_meta where id = 1),
    'students', coalesce((select jsonb_agg(to_jsonb(s) order by s.cls, s.num) from ma3_students s), '[]'::jsonb),
    'conflicts', coalesce((select jsonb_agg(to_jsonb(c)) from ma3_conflicts c), '[]'::jsonb),
    'settings', coalesce((select jsonb_object_agg(key, value) from ma3_settings), '{}'::jsonb),
    'log', coalesce((select jsonb_agg(to_jsonb(l) order by l.id desc)
                     from (select * from ma3_log order by id desc limit 60) l), '[]'::jsonb)
  );
end $$;

-- 학생 여러 명의 일부 필드만 수정: p_rows = [{"id":"3-1-1","gender":"남","new_cls":"A"}, ...]
create or replace function public.ma3_patch(p_code text, p_rows jsonb, p_who text, p_msg text) returns bigint
language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  perform ma3_check(p_code);
  for r in select * from jsonb_array_elements(p_rows) loop
    update ma3_students set
      gender   = case when r ? 'gender'   then nullif(r->>'gender','')          else gender   end,
      score    = case when r ? 'score'    then (r->>'score')::int               else score    end,
      star     = case when r ? 'star'     then coalesce((r->>'star')::int, 0)   else star     end,
      note     = case when r ? 'note'     then left(coalesce(r->>'note',''),200) else note    end,
      transfer = case when r ? 'transfer' then (r->>'transfer')::boolean        else transfer end,
      new_cls  = case when r ? 'new_cls'  then nullif(r->>'new_cls','')         else new_cls  end,
      locked   = case when r ? 'locked'   then (r->>'locked')::boolean          else locked   end,
      deleted  = case when r ? 'deleted'  then (r->>'deleted')::boolean         else deleted  end,
      name     = case when r ? 'name'     then left(r->>'name', 20)             else name     end,
      updated_at = now(), updated_by = left(p_who, 40)
    where id = r->>'id';
  end loop;
  return ma3_bump(p_who, p_msg);
end $$;

-- 학생 추가(명단 불러오기). 이미 있는 학생은 이름·성별만 갱신
create or replace function public.ma3_import(p_code text, p_rows jsonb, p_who text) returns bigint
language plpgsql security definer set search_path = public as $$
declare r jsonb; n int := 0;
begin
  perform ma3_check(p_code);
  for r in select * from jsonb_array_elements(p_rows) loop
    insert into ma3_students(id, cls, num, name, gender, updated_by)
    values (r->>'id', (r->>'cls')::int, (r->>'num')::int, r->>'name', nullif(r->>'gender',''), left(p_who,40))
    on conflict (id) do update set name = excluded.name,
      gender = coalesce(excluded.gender, ma3_students.gender), deleted = false, updated_at = now();
    n := n + 1;
  end loop;
  return ma3_bump(p_who, '명단 불러오기 ' || n || '명');
end $$;

create or replace function public.ma3_conflict(p_code text, p_a text, p_b text, p_on boolean, p_memo text, p_who text) returns bigint
language plpgsql security definer set search_path = public as $$
declare x text := least(p_a, p_b); y text := greatest(p_a, p_b);
begin
  perform ma3_check(p_code);
  if x = y then raise exception 'SAME'; end if;
  if p_on then
    insert into ma3_conflicts(a, b, memo, created_by) values (x, y, coalesce(p_memo,''), left(p_who,40))
    on conflict (a, b) do update set memo = excluded.memo;
  else
    delete from ma3_conflicts where a = x and b = y;
  end if;
  return ma3_bump(p_who, case when p_on then '분리 지정: ' else '분리 해제: ' end ||
    (select name from ma3_students where id = x) || ' ↔ ' || (select name from ma3_students where id = y));
end $$;

create or replace function public.ma3_setting(p_code text, p_key text, p_value jsonb, p_who text) returns bigint
language plpgsql security definer set search_path = public as $$
begin
  perform ma3_check(p_code);
  insert into ma3_settings(key, value) values (p_key, p_value)
  on conflict (key) do update set value = excluded.value;
  return ma3_bump(p_who, '설정 변경: ' || p_key);
end $$;

create or replace function public.ma3_set_pass(p_code text, p_new text, p_who text) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform ma3_check(p_code);
  if length(coalesce(p_new,'')) < 6 then raise exception 'SHORT'; end if;
  update ma3_meta set pass_hash = encode(extensions.digest(p_new, 'sha256'), 'hex') where id = 1;
  return ma3_bump(p_who, '비밀번호 변경');
end $$;

-- 완전 삭제(삭제된 학생 비우기)
create or replace function public.ma3_purge(p_code text, p_id text, p_who text) returns bigint
language plpgsql security definer set search_path = public as $$
declare nm text;
begin
  perform ma3_check(p_code);
  delete from ma3_students where id = p_id and deleted returning name into nm;
  return ma3_bump(p_who, '완전 삭제: ' || coalesce(nm, p_id));
end $$;

revoke all on function public.ma3_check(text), public.ma3_bump(text, text) from public, anon, authenticated;
grant execute on function
  public.ma3_rev(text), public.ma3_load(text), public.ma3_patch(text, jsonb, text, text),
  public.ma3_import(text, jsonb, text), public.ma3_conflict(text, text, text, boolean, text, text),
  public.ma3_setting(text, text, jsonb, text), public.ma3_set_pass(text, text, text),
  public.ma3_purge(text, text, text)
to anon, authenticated;

-- 첫 비밀번호는 별도로 설정합니다 (이 파일에 넣지 않음):
-- insert into ma3_meta(id, rev, pass_hash) values (1, 0, encode(extensions.digest('여기에비밀번호','sha256'),'hex'));

-- 2026-12-18 추가: 같은 반 묶기(쌍둥이 등) ----------------------------------
alter table public.ma3_conflicts add column if not exists kind text not null default 'sep' check (kind in ('sep','together'));
-- ma3_conflict: kind='sep'으로 저장 / ma3_together: kind='together'로 저장 (같은 구조, Supabase에 적용됨)

-- 2026-12-18 추가: 한글(HWPX) 양식 파일 공유 ---------------------------------
-- settings의 'file:' 키에 {name, by, at, size, found, b64} 저장.
-- ma3_load는 file: 키의 b64를 빼고 돌려주고, 파일 본문은 ma3_get_file(p_code, p_key)로 받음.
-- ma3_del_setting(p_code, p_key, p_who)는 file: 키만 지움.
