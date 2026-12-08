-- ============================================================
--  eFootball Cup Manager — Supabase schema
--  Paste this whole file into Supabase → SQL Editor → Run.
--  Safe to run again later; it will not wipe your data.
-- ============================================================

create extension if not exists pgcrypto;

-- ---------- tables ----------
create table if not exists cup_config (
  id          int primary key default 1,
  name        text        not null default 'eFootball Cup',
  fee         numeric     not null default 20,
  currency    text        not null default 'GHS',
  slots       int         not null default 16,
  format      text        not null default 'league',      -- league | knockout
  starts      timestamptz,
  gap         int         not null default 45,            -- minutes between rounds
  match_len   text        not null default '6 min halves',
  squad_min   int         not null default 11,
  is_open     boolean     not null default true,
  split       jsonb       not null default '[50,30,20]',
  pay         text        not null default '',
  rules       text        not null default 'Online matches. Report your score right after full time. The admin confirms it.',
  admin_pin   text        not null default '1234',
  constraint one_row check (id = 1)
);
insert into cup_config (id) values (1) on conflict (id) do nothing;

create table if not exists teams (
  id         uuid primary key default gen_random_uuid(),
  team       text        not null,
  efid       text        not null default '',
  phone      text        not null default '',
  pin        text        not null,
  paid       boolean     not null default false,
  squad      jsonb       not null default '[]',
  created_at timestamptz not null default now()
);
create unique index if not exists teams_name_key on teams (lower(team));

create table if not exists matches (
  id          text primary key,
  round       int  not null,
  round_name  text,
  home        uuid references teams(id) on delete set null,
  away        uuid references teams(id) on delete set null,
  home_score  int  not null default 0,
  away_score  int  not null default 0,
  status      text not null default 'scheduled',          -- scheduled | final
  next_id     text,
  slot        int,
  kick        timestamptz
);

create table if not exists lives (
  team_id    uuid primary key references teams(id) on delete cascade,
  match_id   text,
  url        text not null default '',
  title      text not null default '',
  platform   text not null default 'Stream',
  started_at timestamptz not null default now()
);

create table if not exists reports (
  match_id   text not null,
  team_id    uuid not null references teams(id) on delete cascade,
  h          int  not null,
  a          int  not null,
  created_at timestamptz not null default now(),
  primary key (match_id, team_id)
);

-- ---------- lock the tables ----------
-- Nothing touches these directly. Every read and write goes through the
-- functions below, which check a PIN first.
alter table cup_config enable row level security;
alter table teams      enable row level security;
alter table matches    enable row level security;
alter table lives      enable row level security;
alter table reports    enable row level security;

-- ---------- read ----------
create or replace function cup_state()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'config',  (select to_jsonb(c) - 'admin_pin' from cup_config c where c.id = 1),
    'teams',   coalesce((select jsonb_agg(to_jsonb(t) - 'pin' order by t.created_at) from teams t), '[]'::jsonb),
    'matches', coalesce((select jsonb_agg(to_jsonb(m) order by m.round, m.id)        from matches m), '[]'::jsonb),
    'lives',   coalesce((select jsonb_agg(to_jsonb(l))                                from lives l),   '[]'::jsonb),
    'reports', coalesce((select jsonb_agg(to_jsonb(r))                                from reports r), '[]'::jsonb)
  );
$$;

-- ---------- players ----------
create or replace function register_team(p_team text, p_efid text, p_phone text, p_pin text, p_squad jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_cfg cup_config; v_n int;
begin
  select * into v_cfg from cup_config where id = 1;
  if not v_cfg.is_open then raise exception 'Registration is closed'; end if;
  select count(*) into v_n from teams;
  if v_n >= v_cfg.slots then raise exception 'All % slots are taken', v_cfg.slots; end if;
  if length(btrim(coalesce(p_team,''))) < 2 then raise exception 'Your team needs a name'; end if;
  if length(coalesce(p_pin,'')) < 4 then raise exception 'Your PIN needs at least 4 digits'; end if;
  insert into teams (team, efid, phone, pin, squad)
  values (btrim(p_team), coalesce(p_efid,''), coalesce(p_phone,''), p_pin, coalesce(p_squad,'[]'::jsonb))
  returning id into v_id;
  return v_id;
exception when unique_violation then
  raise exception 'That team name is already taken';
end $$;

create or replace function verify_pin(p_team uuid, p_pin text)
returns boolean language sql security definer set search_path = public as $$
  select exists (select 1 from teams where id = p_team and pin = p_pin);
$$;

create or replace function update_team(p_team uuid, p_pin text, p_name text, p_efid text, p_phone text, p_squad jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  update teams set team = btrim(p_name), efid = coalesce(p_efid,''), phone = coalesce(p_phone,''),
                   squad = coalesce(p_squad,'[]'::jsonb)
  where id = p_team;
exception when unique_violation then
  raise exception 'That team name is already taken';
end $$;

create or replace function withdraw_team(p_team uuid, p_pin text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  delete from teams where id = p_team;
end $$;

create or replace function report_score(p_team uuid, p_pin text, p_match text, p_h int, p_a int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  if not exists (select 1 from matches where id = p_match and (home = p_team or away = p_team))
    then raise exception 'You are not in that match'; end if;
  insert into reports (match_id, team_id, h, a) values (p_match, p_team, p_h, p_a)
  on conflict (match_id, team_id) do update set h = excluded.h, a = excluded.a, created_at = now();
end $$;

create or replace function go_live(p_team uuid, p_pin text, p_match text, p_url text, p_title text, p_platform text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  if coalesce(p_url,'') <> '' and left(p_url, 8) <> 'https://'
    then raise exception 'The stream link must start with https://'; end if;
  insert into lives (team_id, match_id, url, title, platform, started_at)
  values (p_team, p_match, coalesce(p_url,''), coalesce(p_title,''), coalesce(p_platform,'Stream'), now())
  on conflict (team_id) do update set match_id = excluded.match_id, url = excluded.url,
       title = excluded.title, platform = excluded.platform, started_at = now();
end $$;

create or replace function end_live(p_team uuid, p_pin text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  delete from lives where team_id = p_team;
end $$;

-- ---------- admin ----------
create or replace function admin_ok(p_pin text)
returns boolean language sql security definer set search_path = public as $$
  select exists (select 1 from cup_config where id = 1 and admin_pin = p_pin);
$$;

create or replace function admin_save_config(p_pin text, p_cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  update cup_config set
    name      = coalesce(p_cfg->>'name', name),
    fee       = coalesce((p_cfg->>'fee')::numeric, fee),
    currency  = coalesce(p_cfg->>'currency', currency),
    slots     = coalesce((p_cfg->>'slots')::int, slots),
    format    = coalesce(p_cfg->>'format', format),
    starts    = coalesce(nullif(p_cfg->>'starts','')::timestamptz, starts),
    gap       = coalesce((p_cfg->>'gap')::int, gap),
    match_len = coalesce(p_cfg->>'match_len', match_len),
    squad_min = coalesce((p_cfg->>'squad_min')::int, squad_min),
    is_open   = coalesce((p_cfg->>'is_open')::boolean, is_open),
    split     = coalesce(p_cfg->'split', split),
    pay       = coalesce(p_cfg->>'pay', pay),
    rules     = coalesce(p_cfg->>'rules', rules),
    admin_pin = coalesce(nullif(p_cfg->>'new_admin_pin',''), admin_pin)
  where id = 1;
end $$;

create or replace function admin_set_paid(p_pin text, p_team uuid, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  update teams set paid = p_paid where id = p_team;
end $$;

create or replace function admin_remove_team(p_pin text, p_team uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  delete from teams where id = p_team;
end $$;

create or replace function admin_reset_team_pin(p_pin text, p_team uuid, p_new text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  if length(coalesce(p_new,'')) < 4 then raise exception 'The new PIN needs at least 4 digits'; end if;
  update teams set pin = p_new where id = p_team;
end $$;

create or replace function admin_save_matches(p_pin text, p_matches jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  delete from matches;
  insert into matches (id, round, round_name, home, away, home_score, away_score, status, next_id, slot, kick)
  select m->>'id', (m->>'round')::int, m->>'round_name',
         nullif(m->>'home','')::uuid, nullif(m->>'away','')::uuid,
         coalesce((m->>'home_score')::int,0), coalesce((m->>'away_score')::int,0),
         coalesce(m->>'status','scheduled'), nullif(m->>'next_id',''),
         nullif(m->>'slot','')::int, nullif(m->>'kick','')::timestamptz
  from jsonb_array_elements(p_matches) m;
end $$;

create or replace function admin_clear_matches(p_pin text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  delete from matches;
end $$;

-- ---------- let the app call them ----------
grant execute on function cup_state()                                              to anon, authenticated;
grant execute on function register_team(text,text,text,text,jsonb)                 to anon, authenticated;
grant execute on function verify_pin(uuid,text)                                    to anon, authenticated;
grant execute on function update_team(uuid,text,text,text,text,jsonb)              to anon, authenticated;
grant execute on function withdraw_team(uuid,text)                                 to anon, authenticated;
grant execute on function report_score(uuid,text,text,int,int)                     to anon, authenticated;
grant execute on function go_live(uuid,text,text,text,text,text)                   to anon, authenticated;
grant execute on function end_live(uuid,text)                                      to anon, authenticated;
grant execute on function admin_ok(text)                                           to anon, authenticated;
grant execute on function admin_save_config(text,jsonb)                            to anon, authenticated;
grant execute on function admin_set_paid(text,uuid,boolean)                        to anon, authenticated;
grant execute on function admin_remove_team(text,uuid)                             to anon, authenticated;
grant execute on function admin_reset_team_pin(text,uuid,text)                     to anon, authenticated;
grant execute on function admin_save_matches(text,jsonb)                           to anon, authenticated;
grant execute on function admin_clear_matches(text)                                to anon, authenticated;

-- ---------- last step: change your admin PIN ----------
-- update cup_config set admin_pin = '7391' where id = 1;
