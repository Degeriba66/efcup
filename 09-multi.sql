-- ============================================================
--  MULTI-TOURNAMENT
--  Many cups on one app. Anyone can request one; the platform
--  owner approves after payment. Each cup has its own admin PIN,
--  its own teams, fixtures, results and history.
--  Paste into Supabase -> SQL Editor -> Run. Safe to re-run.
-- ============================================================

-- ---------- platform settings (you) ----------
create table if not exists platform (
  id           int primary key default 1,
  owner_name   text    not null default 'Raymond',
  owner_phone  text    not null default '0256379983',
  price        numeric not null default 50,
  currency     text    not null default 'GHS',
  platform_pin text    not null default '1234',
  notice       text    not null default '',
  constraint platform_one_row check (id = 1)
);
insert into platform (id) values (1) on conflict (id) do nothing;
alter table platform enable row level security;

-- ---------- one row per tournament ----------
create table if not exists cups (
  id           uuid primary key default gen_random_uuid(),
  code         text unique not null,
  name         text    not null,
  owner_name   text    not null default '',
  owner_phone  text    not null default '',
  admin_pin    text    not null,
  status       text    not null default 'pending',
  created_at   timestamptz not null default now(),
  fee          numeric not null default 20,
  currency     text    not null default 'GHS',
  slots        int     not null default 16,
  format       text    not null default 'league',
  starts       timestamptz,
  gap          int     not null default 45,
  match_len    text    not null default '6 min halves',
  squad_min    int     not null default 11,
  is_open      boolean not null default true,
  split        jsonb   not null default '[50,30,20]',
  pay          text    not null default '',
  rules        text    not null default 'Both players report the score right after full time. Matching reports are confirmed automatically.',
  group_size   int     not null default 4,
  advance_n    int     not null default 2,
  report_hours int     not null default 24,
  reg_closes   timestamptz,
  auto_start   boolean not null default true,
  round_hours  int     not null default 24,
  theme        text    not null default 'orange'
);
alter table cups enable row level security;

-- ---------- everything belongs to a cup ----------
alter table teams    add column if not exists cup_id uuid references cups(id) on delete cascade;
alter table matches  add column if not exists cup_id uuid references cups(id) on delete cascade;
alter table lives    add column if not exists cup_id uuid references cups(id) on delete cascade;
alter table reports  add column if not exists cup_id uuid references cups(id) on delete cascade;
alter table archives add column if not exists cup_id uuid;

-- team names unique inside a cup, not across the whole app
drop index if exists teams_name_key;
create unique index if not exists teams_cup_name_key on teams (cup_id, lower(team));

create index if not exists teams_cup_idx    on teams (cup_id);
create index if not exists matches_cup_idx  on matches (cup_id);
create index if not exists reports_cup_idx  on reports (cup_id);
create index if not exists archives_cup_idx on archives (cup_id);

-- ---------- move the cup you already run into the new world ----------
do $$
declare v_id uuid; c cup_config;
begin
  if exists (select 1 from teams where cup_id is null)
     or exists (select 1 from matches where cup_id is null)
     or not exists (select 1 from cups) then
    select * into c from cup_config where id = 1;
    if found then
      insert into cups (code, name, owner_name, owner_phone, admin_pin, status,
                        fee, currency, slots, format, starts, gap, match_len, squad_min,
                        is_open, split, pay, rules, group_size, advance_n, report_hours,
                        reg_closes, auto_start, round_hours, theme)
      values ('main', c.name, 'Raymond', '0256379983', c.admin_pin, 'active',
              c.fee, c.currency, c.slots, c.format, c.starts, c.gap, c.match_len, c.squad_min,
              c.is_open, c.split, c.pay, c.rules, c.group_size, c.advance_n, c.report_hours,
              c.reg_closes, c.auto_start, c.round_hours, c.theme)
      on conflict (code) do nothing
      returning id into v_id;
      if v_id is null then select id into v_id from cups where code = 'main'; end if;
      update teams    set cup_id = v_id where cup_id is null;
      update matches  set cup_id = v_id where cup_id is null;
      update lives    set cup_id = v_id where cup_id is null;
      update reports  set cup_id = v_id where cup_id is null;
      update archives set cup_id = v_id where cup_id is null;
    end if;
  end if;
end $$;

-- ---------- helpers ----------
create or replace function cup_admin_ok(p_cup uuid, p_pin text)
returns boolean language sql security definer set search_path = public as $$
  select exists (select 1 from cups where id = p_cup and admin_pin = p_pin);
$$;

create or replace function platform_ok(p_pin text)
returns boolean language sql security definer set search_path = public as $$
  select exists (select 1 from platform where id = 1 and platform_pin = p_pin);
$$;

create or replace function mid(p_cup uuid, p_rest text)
returns text language sql immutable as $$
  select left(replace(p_cup::text, '-', ''), 8) || '-' || p_rest;
$$;

-- ---------- public: the front page ----------
create or replace function platform_info()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object('owner_name', owner_name, 'owner_phone', owner_phone,
                            'price', price, 'currency', currency, 'notice', notice)
  from platform where id = 1;
$$;

create or replace function list_cups(p_q text default '')
returns jsonb language sql security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x->>'created_at' desc), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', c.id, 'code', c.code, 'name', c.name, 'format', c.format,
      'currency', c.currency, 'fee', c.fee, 'slots', c.slots, 'is_open', c.is_open,
      'owner_name', c.owner_name, 'created_at', c.created_at,
      'teams', (select count(*) from teams t where t.cup_id = c.id),
      'live',  (select count(*) from lives l where l.cup_id = c.id)
    ) as x
    from cups c
    where c.status = 'active'
      and (coalesce(p_q,'') = '' or c.name ilike '%'||p_q||'%' or c.code ilike '%'||p_q||'%')
  ) q;
$$;

create or replace function request_cup(p_name text, p_owner text, p_phone text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_code text; v_id uuid; v_base text; v_n int := 0;
begin
  if length(btrim(coalesce(p_name,''))) < 3 then raise exception 'Give the tournament a name'; end if;
  if length(coalesce(p_pin,'')) < 4        then raise exception 'Choose a PIN of at least 4 digits'; end if;
  if length(btrim(coalesce(p_phone,''))) < 9 then raise exception 'We need your phone number'; end if;

  v_base := regexp_replace(lower(btrim(p_name)), '[^a-z0-9]+', '-', 'g');
  v_base := btrim(v_base, '-');
  if v_base = '' then v_base := 'cup'; end if;
  v_code := v_base;
  while exists (select 1 from cups where code = v_code) loop
    v_n := v_n + 1; v_code := v_base || '-' || v_n;
  end loop;

  insert into cups (code, name, owner_name, owner_phone, admin_pin, status)
  values (v_code, btrim(p_name), btrim(coalesce(p_owner,'')), btrim(p_phone), p_pin, 'pending')
  returning id into v_id;

  return jsonb_build_object('id', v_id, 'code', v_code);
end $$;

-- ---------- platform owner ----------
create or replace function platform_pending(p_pin text)
returns jsonb language sql security definer set search_path = public as $$
  select case when platform_ok(p_pin) then
    coalesce((select jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name,
      'owner_name', owner_name, 'owner_phone', owner_phone, 'status', status,
      'created_at', created_at) order by created_at desc)
      from cups where status <> 'archived'), '[]'::jsonb)
  else '[]'::jsonb end;
$$;

create or replace function platform_set_status(p_pin text, p_cup uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not platform_ok(p_pin) then raise exception 'Wrong organiser PIN'; end if;
  if p_status not in ('pending','active','archived') then raise exception 'Unknown status'; end if;
  update cups set status = p_status where id = p_cup;
end $$;

create or replace function platform_delete(p_pin text, p_cup uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not platform_ok(p_pin) then raise exception 'Wrong organiser PIN'; end if;
  delete from cups where id = p_cup;
end $$;

create or replace function platform_save(p_pin text, p_cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not platform_ok(p_pin) then raise exception 'Wrong organiser PIN'; end if;
  update platform set
    owner_name   = coalesce(p_cfg->>'owner_name', owner_name),
    owner_phone  = coalesce(p_cfg->>'owner_phone', owner_phone),
    price        = coalesce((p_cfg->>'price')::numeric, price),
    currency     = coalesce(p_cfg->>'currency', currency),
    notice       = coalesce(p_cfg->>'notice', notice),
    platform_pin = coalesce(nullif(p_cfg->>'new_pin',''), platform_pin)
  where id = 1;
end $$;

grant execute on function platform_info()                        to anon, authenticated;
grant execute on function list_cups(text)                        to anon, authenticated;
grant execute on function request_cup(text,text,text,text)       to anon, authenticated;
grant execute on function platform_pending(text)                 to anon, authenticated;
grant execute on function platform_set_status(text,uuid,text)    to anon, authenticated;
grant execute on function platform_delete(text,uuid)             to anon, authenticated;
grant execute on function platform_save(text,jsonb)              to anon, authenticated;
grant execute on function cup_admin_ok(uuid,text)                to anon, authenticated;

-- ============================================================
--  Everything below is the old single-cup logic, now per cup
-- ============================================================

drop function if exists cup_state();
drop function if exists register_team(text,text,text,text,jsonb);
drop function if exists report_score(uuid,text,text,int,int,text,int,int);
drop function if exists go_live(uuid,text,text,text,text,text);
drop function if exists admin_ok(text);
drop function if exists admin_save_config(text,jsonb);
drop function if exists admin_set_paid(text,uuid,boolean);
drop function if exists admin_remove_team(text,uuid);
drop function if exists admin_reset_team_pin(text,uuid,text);
drop function if exists admin_save_matches(text,jsonb,boolean);
drop function if exists admin_clear_matches(text);
drop function if exists admin_archive_cup(text,text,text,text,text,numeric,int,jsonb,boolean);
drop function if exists admin_start_now(text);
drop function if exists build_schedule();
drop function if exists draw_knockout();
drop function if exists rr_matches(int,timestamptz,int);
drop function if exists ko_matches(uuid[],int,timestamptz,int);
drop function if exists group_table(int);
drop function if exists settle_overdue();
drop function if exists auto_tick();

-- ---------- read one cup ----------
create or replace function cup_state(p_cup uuid)
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'config',   (select to_jsonb(c) - 'admin_pin' from cups c where c.id = p_cup),
    'teams',    coalesce((select jsonb_agg(to_jsonb(t) - 'pin' order by t.created_at)
                          from teams t where t.cup_id = p_cup), '[]'::jsonb),
    'matches',  coalesce((select jsonb_agg(to_jsonb(m) order by m.round, m.id)
                          from matches m where m.cup_id = p_cup), '[]'::jsonb),
    'lives',    coalesce((select jsonb_agg(to_jsonb(l)) from lives l where l.cup_id = p_cup), '[]'::jsonb),
    'reports',  coalesce((select jsonb_agg(to_jsonb(r)) from reports r where r.cup_id = p_cup), '[]'::jsonb),
    'archives', coalesce((select jsonb_agg(to_jsonb(a) - 'snapshot' order by a.finished_at desc)
                          from archives a where a.cup_id = p_cup), '[]'::jsonb)
  );
$$;

-- ---------- players ----------
create or replace function register_team(p_cup uuid, p_team text, p_efid text, p_phone text,
                                         p_pin text, p_squad jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; c cups; v_n int;
begin
  select * into c from cups where id = p_cup;
  if not found or c.status <> 'active' then raise exception 'That tournament is not open'; end if;
  if not c.is_open then raise exception 'Registration is closed'; end if;
  select count(*) into v_n from teams where cup_id = p_cup;
  if v_n >= c.slots then raise exception 'All % slots are taken', c.slots; end if;
  if length(btrim(coalesce(p_team,''))) < 2 then raise exception 'Your team needs a name'; end if;
  if length(coalesce(p_pin,'')) < 4 then raise exception 'Your PIN needs at least 4 digits'; end if;

  insert into teams (cup_id, team, efid, phone, pin, squad)
  values (p_cup, btrim(p_team), coalesce(p_efid,''), coalesce(p_phone,''), p_pin, coalesce(p_squad,'[]'::jsonb))
  returning id into v_id;
  return v_id;
exception when unique_violation then
  raise exception 'That team name is taken in this tournament';
end $$;

create or replace function report_score(p_team uuid, p_pin text, p_match text,
                                        p_h int, p_a int, p_proof text,
                                        p_ph int default null, p_pa int default null)
returns text language plpgsql security definer set search_path = public as $$
declare v_m matches; v_other uuid; v_o reports; v_fmt text; v_win uuid; v_ko boolean;
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  select * into v_m from matches where id = p_match;
  if not found then raise exception 'That match does not exist'; end if;
  if p_team is distinct from v_m.home and p_team is distinct from v_m.away
    then raise exception 'You are not in that match'; end if;
  if v_m.status = 'final' then raise exception 'That match is already settled'; end if;
  if p_h < 0 or p_a < 0 or p_h > 99 or p_a > 99 then raise exception 'Check those numbers'; end if;

  insert into reports (cup_id, match_id, team_id, h, a, proof, pens_h, pens_a)
  values (v_m.cup_id, p_match, p_team, p_h, p_a, coalesce(p_proof,''), p_ph, p_pa)
  on conflict (match_id, team_id) do update
    set h = excluded.h, a = excluded.a, pens_h = excluded.pens_h, pens_a = excluded.pens_a,
        cup_id = excluded.cup_id,
        proof = case when excluded.proof <> '' then excluded.proof else reports.proof end,
        created_at = now();

  v_other := case when p_team = v_m.home then v_m.away else v_m.home end;
  select * into v_o from reports where match_id = p_match and team_id = v_other;
  if not found then return 'waiting'; end if;
  if v_o.h <> p_h or v_o.a <> p_a then return 'mismatch'; end if;

  v_ko := (v_m.next_id is not null) or (v_m.stage = 'ko');
  if p_h = p_a and v_ko then
    if p_ph is null or p_pa is null or v_o.pens_h is null or v_o.pens_a is null
       or v_o.pens_h <> p_ph or v_o.pens_a <> p_pa or p_ph = p_pa then return 'draw'; end if;
  end if;

  update matches set home_score = p_h, away_score = p_a,
         pens_h = case when p_h = p_a then p_ph else null end,
         pens_a = case when p_h = p_a then p_pa else null end,
         status = 'final'
  where id = p_match;
  delete from lives where match_id = p_match;

  if v_m.next_id is not null then
    v_win := case when p_h > p_a then v_m.home when p_a > p_h then v_m.away
                  when coalesce(p_ph,0) > coalesce(p_pa,0) then v_m.home else v_m.away end;
    if v_m.slot = 1 then update matches set away = v_win where id = v_m.next_id;
                    else update matches set home = v_win where id = v_m.next_id; end if;
  end if;
  return 'confirmed';
end $$;

create or replace function go_live(p_team uuid, p_pin text, p_match text, p_url text,
                                   p_title text, p_platform text)
returns void language plpgsql security definer set search_path = public as $$
declare v_cup uuid;
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  if coalesce(p_url,'') <> '' and left(p_url, 8) <> 'https://'
    then raise exception 'The stream link must start with https://'; end if;
  select cup_id into v_cup from matches where id = p_match;
  insert into lives (team_id, cup_id, match_id, url, title, platform, started_at, score_h, score_a)
  values (p_team, v_cup, p_match, coalesce(p_url,''), coalesce(p_title,''),
          coalesce(p_platform,'Stream'), now(), 0, 0)
  on conflict (team_id) do update set cup_id = excluded.cup_id, match_id = excluded.match_id,
    url = excluded.url, title = excluded.title, platform = excluded.platform,
    started_at = now(), score_h = 0, score_a = 0;
end $$;

-- ---------- fixtures ----------
create or replace function rr_matches(p_cup uuid, p_grp int, p_base timestamptz, p_gap int)
returns void language plpgsql security definer set search_path = public as $$
declare ids uuid[]; n int; r int; i int; x uuid; y uuid; tmp uuid; idx int; letter text; pre text;
begin
  select array_agg(id order by created_at) into ids
    from teams where cup_id = p_cup and grp is not distinct from p_grp;
  n := coalesce(array_length(ids,1), 0);
  if n < 2 then return; end if;
  if n % 2 = 1 then ids := ids || null::uuid; n := n + 1; end if;
  letter := case when p_grp is null then null else chr(65 + p_grp) end;
  pre    := case when p_grp is null then 'm' else 'g' || p_grp end;

  for r in 0 .. n - 2 loop
    idx := 0;
    for i in 1 .. n / 2 loop
      x := ids[i]; y := ids[n + 1 - i];
      if x is not null and y is not null then
        insert into matches (id, cup_id, round, round_name, stage, home, away, kick)
        values (mid(p_cup, pre || '_' || (r + 1) || '_' || idx), p_cup, r + 1,
                case when letter is null then 'Matchday ' || (r + 1)
                     else 'Group ' || letter || ' · Matchday ' || (r + 1) end,
                case when letter is null then 'league' else 'group' end,
                case when r % 2 = 0 then x else y end,
                case when r % 2 = 0 then y else x end,
                p_base + make_interval(hours => r * p_gap));
        idx := idx + 1;
      end if;
    end loop;
    tmp := ids[n];
    for i in reverse n .. 3 loop ids[i] := ids[i - 1]; end loop;
    ids[2] := tmp;
  end loop;
end $$;

create or replace function ko_matches(p_cup uuid, p_ids uuid[], p_start int,
                                      p_base timestamptz, p_gap int)
returns void language plpgsql security definer set search_path = public as $$
declare sz int := 1; n int; r int; cnt int; i int; nm text; list uuid[]; m record;
begin
  n := coalesce(array_length(p_ids,1), 0);
  if n < 2 then return; end if;
  while sz < n loop sz := sz * 2; end loop;
  list := p_ids;
  while coalesce(array_length(list,1), 0) < sz loop list := list || null::uuid; end loop;

  cnt := sz / 2; r := p_start;
  while cnt >= 1 loop
    nm := case when cnt * 2 = 2 then 'Final' when cnt * 2 = 4 then 'Semi-finals'
               when cnt * 2 = 8 then 'Quarter-finals' else 'Round of ' || (cnt * 2) end;
    for i in 0 .. cnt - 1 loop
      insert into matches (id, cup_id, round, round_name, stage, home, away, next_id, slot, kick)
      values (mid(p_cup, 'k' || r || '_' || i), p_cup, r, nm, 'ko',
              case when r = p_start then list[2 * i + 1] else null end,
              case when r = p_start then list[2 * i + 2] else null end,
              case when cnt = 1 then null else mid(p_cup, 'k' || (r + 1) || '_' || (i / 2)) end,
              case when cnt = 1 then null else i % 2 end,
              p_base + make_interval(hours => (r - p_start) * p_gap));
    end loop;
    cnt := cnt / 2; r := r + 1;
  end loop;

  for m in select * from matches
           where cup_id = p_cup and stage = 'ko' and round = p_start
             and home is not null and away is null loop
    update matches set status = 'final', home_score = 3, away_score = 0 where id = m.id;
    if m.next_id is not null then
      if m.slot = 1 then update matches set away = m.home where id = m.next_id;
                    else update matches set home = m.home where id = m.next_id; end if;
    end if;
  end loop;
end $$;

create or replace function group_table(p_cup uuid, p_grp int)
returns table(team_id uuid, pts int, gd int, gf int, nm text)
language sql security definer set search_path = public as $$
  with t as (select id, team from teams where cup_id = p_cup and grp = p_grp),
       m as (select * from matches where cup_id = p_cup and stage = 'group' and status = 'final'),
       s as (
         select t.id, t.team,
           coalesce(sum(case when m.home = t.id and m.home_score > m.away_score then 3
                             when m.away = t.id and m.away_score > m.home_score then 3
                             when (m.home = t.id or m.away = t.id)
                                  and m.home_score = m.away_score then 1 else 0 end), 0) as pts,
           coalesce(sum(case when m.home = t.id then m.home_score
                             when m.away = t.id then m.away_score else 0 end), 0) as gf,
           coalesce(sum(case when m.home = t.id then m.away_score
                             when m.away = t.id then m.home_score else 0 end), 0) as ga
         from t left join m on m.home = t.id or m.away = t.id
         group by t.id, t.team)
  select id, pts::int, (gf - ga)::int, gf::int, team from s
  order by pts desc, (gf - ga) desc, gf desc, team;
$$;

create or replace function build_schedule(p_cup uuid)
returns void language plpgsql security definer set search_path = public as $$
declare c cups; ids uuid[]; n int; gcount int; gi int; i int; base timestamptz; gaph int; sz int;
begin
  select * into c from cups where id = p_cup;
  select array_agg(id order by created_at) into ids from teams where cup_id = p_cup;
  n := coalesce(array_length(ids,1), 0);
  if n < 2 then return; end if;

  base := coalesce(c.starts, now() + interval '1 hour');
  gaph := greatest(1, coalesce(c.round_hours, 24));

  delete from reports where cup_id = p_cup;
  delete from lives   where cup_id = p_cup;
  delete from matches where cup_id = p_cup;
  update teams set grp = null where cup_id = p_cup and grp is not null;

  if c.format = 'groups' then
    sz := greatest(2, coalesce(c.group_size, 4));
    gcount := greatest(1, ceil(n::numeric / sz)::int);
    for i in 0 .. n - 1 loop
      gi := case when (i / gcount) % 2 = 0 then i % gcount else gcount - 1 - (i % gcount) end;
      update teams set grp = gi where id = ids[i + 1];
    end loop;
    for gi in 0 .. gcount - 1 loop perform rr_matches(p_cup, gi, base, gaph); end loop;
  elsif c.format = 'knockout' then
    perform ko_matches(p_cup, ids, 1, base, gaph);
  else
    perform rr_matches(p_cup, null, base, gaph);
  end if;
end $$;

create or replace function draw_knockout(p_cup uuid)
returns void language plpgsql security definer set search_path = public as $$
declare c cups; gcount int; adv int; seeds uuid[] := '{}'; a uuid[]; b uuid[];
        i int; pos int; startr int; gaph int; base timestamptz;
begin
  select * into c from cups where id = p_cup;
  select coalesce(max(grp), -1) + 1 into gcount from teams where cup_id = p_cup;
  if gcount < 1 then return; end if;
  adv  := greatest(1, coalesce(c.advance_n, 2));
  gaph := greatest(1, coalesce(c.round_hours, 24));
  select coalesce(max(round), 0) + 1 into startr from matches where cup_id = p_cup and stage = 'group';
  base := now() + make_interval(hours => gaph);

  if adv = 2 then
    i := 0;
    while i < gcount loop
      select array_agg(team_id) into a from (select team_id from group_table(p_cup, i) limit 2) q;
      if i + 1 < gcount then
        select array_agg(team_id) into b from (select team_id from group_table(p_cup, i + 1) limit 2) q;
      else b := a; end if;
      if a[1] is not null then seeds := seeds || a[1]; end if;
      if i + 1 < gcount then
        if b[2] is not null then seeds := seeds || b[2]; end if;
        if b[1] is not null then seeds := seeds || b[1]; end if;
        if a[2] is not null then seeds := seeds || a[2]; end if;
      elsif a[2] is not null then seeds := seeds || a[2]; end if;
      i := i + 2;
    end loop;
  else
    for pos in 1 .. adv loop
      for i in 0 .. gcount - 1 loop
        select array_agg(team_id) into a from (select team_id from group_table(p_cup, i) limit adv) q;
        if a[pos] is not null then seeds := seeds || a[pos]; end if;
      end loop;
    end loop;
  end if;

  if coalesce(array_length(seeds,1), 0) < 2 then return; end if;
  perform ko_matches(p_cup, seeds, startr, base, gaph);
end $$;

-- ---------- cup admin ----------
create or replace function admin_save_config(p_cup uuid, p_pin text, p_cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  update cups set
    name         = coalesce(p_cfg->>'name', name),
    fee          = coalesce((p_cfg->>'fee')::numeric, fee),
    currency     = coalesce(p_cfg->>'currency', currency),
    slots        = coalesce((p_cfg->>'slots')::int, slots),
    format       = coalesce(p_cfg->>'format', format),
    starts       = coalesce(nullif(p_cfg->>'starts','')::timestamptz, starts),
    reg_closes   = case when p_cfg ? 'reg_closes'
                        then nullif(p_cfg->>'reg_closes','')::timestamptz else reg_closes end,
    auto_start   = coalesce((p_cfg->>'auto_start')::boolean, auto_start),
    round_hours  = coalesce((p_cfg->>'round_hours')::int, round_hours),
    theme        = coalesce(p_cfg->>'theme', theme),
    gap          = coalesce((p_cfg->>'gap')::int, gap),
    match_len    = coalesce(p_cfg->>'match_len', match_len),
    squad_min    = coalesce((p_cfg->>'squad_min')::int, squad_min),
    group_size   = coalesce((p_cfg->>'group_size')::int, group_size),
    advance_n    = coalesce((p_cfg->>'advance_n')::int, advance_n),
    report_hours = coalesce((p_cfg->>'report_hours')::int, report_hours),
    is_open      = coalesce((p_cfg->>'is_open')::boolean, is_open),
    split        = coalesce(p_cfg->'split', split),
    pay          = coalesce(p_cfg->>'pay', pay),
    rules        = coalesce(p_cfg->>'rules', rules),
    admin_pin    = coalesce(nullif(p_cfg->>'new_admin_pin',''), admin_pin)
  where id = p_cup;
end $$;

create or replace function admin_set_paid(p_cup uuid, p_pin text, p_team uuid, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  update teams set paid = p_paid where id = p_team and cup_id = p_cup;
end $$;

create or replace function admin_remove_team(p_cup uuid, p_pin text, p_team uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  delete from teams where id = p_team and cup_id = p_cup;
end $$;

create or replace function admin_reset_team_pin(p_cup uuid, p_pin text, p_team uuid, p_new text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  if length(coalesce(p_new,'')) < 4 then raise exception 'The new PIN needs at least 4 digits'; end if;
  update teams set pin = p_new where id = p_team and cup_id = p_cup;
end $$;

create or replace function admin_save_matches(p_cup uuid, p_pin text, p_matches jsonb,
                                              p_fresh boolean default false)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  if p_fresh then
    delete from reports where cup_id = p_cup;
    delete from lives   where cup_id = p_cup;
  end if;
  delete from matches where cup_id = p_cup;
  insert into matches (id, cup_id, round, round_name, stage, home, away, home_score, away_score,
                       pens_h, pens_a, status, next_id, slot, kick)
  select m->>'id', p_cup, (m->>'round')::int, m->>'round_name', coalesce(m->>'stage','ko'),
         nullif(m->>'home','')::uuid, nullif(m->>'away','')::uuid,
         coalesce((m->>'home_score')::int, 0), coalesce((m->>'away_score')::int, 0),
         nullif(m->>'pens_h','')::int, nullif(m->>'pens_a','')::int,
         coalesce(m->>'status','scheduled'), nullif(m->>'next_id',''),
         nullif(m->>'slot','')::int, nullif(m->>'kick','')::timestamptz
  from jsonb_array_elements(p_matches) m;
end $$;

create or replace function admin_clear_matches(p_cup uuid, p_pin text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  delete from reports where cup_id = p_cup;
  delete from lives   where cup_id = p_cup;
  delete from matches where cup_id = p_cup;
end $$;

create or replace function admin_start_now(p_cup uuid, p_pin text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  update cups set is_open = false, auto_start = true,
         starts = coalesce(starts, now()), reg_closes = now()
  where id = p_cup;
  if not exists (select 1 from matches where cup_id = p_cup) then perform build_schedule(p_cup); end if;
end $$;

create or replace function admin_archive_cup(p_cup uuid, p_pin text, p_name text, p_champion text,
                                             p_runner text, p_third text, p_pot numeric, p_teams int,
                                             p_snapshot jsonb, p_reset boolean default true)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  insert into archives (cup_id, name, format, currency, fee, pot, team_count,
                        champion, runner_up, third, snapshot)
  select p_cup, coalesce(nullif(btrim(p_name), ''), c.name), c.format, c.currency, c.fee,
         coalesce(p_pot,0), coalesce(p_teams,0),
         coalesce(p_champion,''), coalesce(p_runner,''), coalesce(p_third,''), p_snapshot
  from cups c where c.id = p_cup
  returning id into v_id;

  if p_reset then
    delete from reports where cup_id = p_cup;
    delete from lives   where cup_id = p_cup;
    delete from matches where cup_id = p_cup;
    delete from teams   where cup_id = p_cup;
    update cups set is_open = true, reg_closes = null, starts = null where id = p_cup;
  end if;
  return v_id;
end $$;

-- ---------- the heartbeat, across every cup ----------
create or replace function settle_overdue()
returns int language plpgsql security definer set search_path = public as $$
declare m record; r reports; cnt int := 0; v_hours int; v_n int; v_win uuid;
begin
  for m in select mt.*, c.report_hours as rh from matches mt join cups c on c.id = mt.cup_id
           where mt.status = 'scheduled' and mt.kick is not null
             and mt.home is not null and mt.away is not null
             and c.report_hours > 0
             and mt.kick + make_interval(hours => c.report_hours) < now()
  loop
    select count(*) into v_n from reports where match_id = m.id;
    if v_n = 1 then
      select * into r from reports where match_id = m.id;
      update matches set home_score = r.h, away_score = r.a,
             pens_h = case when r.h = r.a then r.pens_h else null end,
             pens_a = case when r.h = r.a then r.pens_a else null end,
             status = 'final' where id = m.id;
      delete from lives where match_id = m.id;
      if m.next_id is not null then
        v_win := case when r.h > r.a then m.home when r.a > r.h then m.away
                      when coalesce(r.pens_h,0) > coalesce(r.pens_a,0) then m.home
                      when coalesce(r.pens_a,0) > coalesce(r.pens_h,0) then m.away
                      else null end;
        if v_win is not null then
          if m.slot = 1 then update matches set away = v_win where id = m.next_id;
                        else update matches set home = v_win where id = m.next_id; end if;
        end if;
      end if;
      cnt := cnt + 1;
    elsif v_n = 0 and m.stage <> 'ko' and m.next_id is null then
      update matches set status = 'void' where id = m.id;
      cnt := cnt + 1;
    end if;
  end loop;
  return cnt;
end $$;

create or replace function auto_tick()
returns jsonb language plpgsql security definer set search_path = public as $$
declare c cups; n int; did int := 0;
begin
  for c in select * from cups where status = 'active' loop
    if c.is_open and c.reg_closes is not null and c.reg_closes < now() then
      update cups set is_open = false where id = c.id;
      c.is_open := false; did := did + 1;
    end if;

    if (not c.is_open) and c.auto_start
       and not exists (select 1 from matches where cup_id = c.id) then
      select count(*) into n from teams where cup_id = c.id;
      if n >= 2 then perform build_schedule(c.id); did := did + 1; end if;
    end if;

    if c.format = 'groups'
       and exists (select 1 from matches where cup_id = c.id and stage = 'group')
       and not exists (select 1 from matches where cup_id = c.id and stage = 'group' and status = 'scheduled')
       and not exists (select 1 from matches where cup_id = c.id and stage = 'ko') then
      perform draw_knockout(c.id); did := did + 1;
    end if;
  end loop;

  select settle_overdue() into n;
  return jsonb_build_object('changed', did + coalesce(n,0));
end $$;

grant execute on function cup_state(uuid)                                     to anon, authenticated;
grant execute on function register_team(uuid,text,text,text,text,jsonb)       to anon, authenticated;
grant execute on function report_score(uuid,text,text,int,int,text,int,int)   to anon, authenticated;
grant execute on function go_live(uuid,text,text,text,text,text)              to anon, authenticated;
grant execute on function admin_save_config(uuid,text,jsonb)                  to anon, authenticated;
grant execute on function admin_set_paid(uuid,text,uuid,boolean)              to anon, authenticated;
grant execute on function admin_remove_team(uuid,text,uuid)                   to anon, authenticated;
grant execute on function admin_reset_team_pin(uuid,text,uuid,text)           to anon, authenticated;
grant execute on function admin_save_matches(uuid,text,jsonb,boolean)         to anon, authenticated;
grant execute on function admin_clear_matches(uuid,text)                      to anon, authenticated;
grant execute on function admin_start_now(uuid,text)                          to anon, authenticated;
grant execute on function admin_archive_cup(uuid,text,text,text,text,text,numeric,int,jsonb,boolean) to anon, authenticated;
grant execute on function settle_overdue()                                    to anon, authenticated;
grant execute on function auto_tick()                                         to anon, authenticated;
