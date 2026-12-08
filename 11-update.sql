-- ============================================================
--  eFootball Cups — fixture locking + push notifications
--  Paste the whole file into Supabase -> SQL Editor -> Run.
--  Safe to run more than once.
-- ============================================================

-- ---------- 1. a match cannot be touched before its own day ----------
create or replace function go_live(p_team uuid, p_pin text, p_match text, p_url text,
                                   p_title text, p_platform text)
returns void language plpgsql security definer set search_path = public as $$
declare v_cup uuid; v_kick timestamptz;
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  if coalesce(p_url,'') <> '' and left(p_url, 8) <> 'https://'
    then raise exception 'The stream link must start with https://'; end if;
  select cup_id, kick into v_cup, v_kick from matches where id = p_match;
  if v_kick is not null and v_kick - interval '1 hour' > now()
    then raise exception 'That match has not kicked off yet'; end if;
  insert into lives (team_id, cup_id, match_id, url, title, platform, started_at, score_h, score_a)
  values (p_team, v_cup, p_match, coalesce(p_url,''), coalesce(p_title,''),
          coalesce(p_platform,'Stream'), now(), 0, 0)
  on conflict (team_id) do update set cup_id = excluded.cup_id, match_id = excluded.match_id,
    url = excluded.url, title = excluded.title, platform = excluded.platform,
    started_at = now(), score_h = 0, score_a = 0;
end $$;

-- ---------- 2. push plumbing ----------
create extension if not exists pg_net;

create table if not exists push_subs (
  endpoint   text primary key,
  team_id    uuid references teams(id) on delete cascade,
  cup_id     uuid references cups(id)  on delete cascade,
  created_at timestamptz not null default now()
);
alter table push_subs enable row level security;
create index if not exists push_subs_cup_idx  on push_subs (cup_id);
create index if not exists push_subs_team_idx on push_subs (team_id);

create table if not exists push_config (
  id     int primary key default 1,
  fn_url text not null default '',
  fn_key text not null default '',
  constraint push_one_row check (id = 1)
);
insert into push_config (id) values (1) on conflict (id) do nothing;
alter table push_config enable row level security;

create or replace function push_save(p_endpoint text, p_team uuid, p_pin text)
returns void language plpgsql security definer set search_path = public as $$
declare v_cup uuid;
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  select cup_id into v_cup from teams where id = p_team;
  insert into push_subs (endpoint, team_id, cup_id)
  values (p_endpoint, p_team, v_cup)
  on conflict (endpoint) do update set team_id = excluded.team_id, cup_id = excluded.cup_id,
                                       created_at = now();
end $$;

create or replace function push_forget(p_endpoint text)
returns void language sql security definer set search_path = public as $$
  delete from push_subs where endpoint = p_endpoint;
$$;

-- fire and forget: a push failure must never break reporting
create or replace function push_send(p_endpoints text[], p_body text)
returns void language plpgsql security definer set search_path = public, net, extensions as $$
declare u text; k text;
begin
  if coalesce(array_length(p_endpoints,1),0) = 0 then return; end if;
  select fn_url, fn_key into u, k from push_config where id = 1;
  if coalesce(u,'') = '' then return; end if;
  begin
    perform net.http_post(
      url     := u,
      headers := jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||k),
      body    := jsonb_build_object('endpoints', to_jsonb(p_endpoints), 'body', p_body));
  exception when others then null;
  end;
end $$;

create or replace function push_team(p_team uuid, p_body text)
returns void language plpgsql security definer set search_path = public as $$
declare eps text[];
begin
  select array_agg(endpoint) into eps from push_subs where team_id = p_team;
  perform push_send(eps, p_body);
end $$;

create or replace function push_cup(p_cup uuid, p_body text)
returns void language plpgsql security definer set search_path = public as $$
declare eps text[];
begin
  select array_agg(endpoint) into eps from push_subs where cup_id = p_cup;
  perform push_send(eps, p_body);
end $$;

-- ---------- 3. reporting, with the lock and the nudge ----------
create or replace function report_score(p_team uuid, p_pin text, p_match text,
                                        p_h int, p_a int, p_proof text,
                                        p_ph int default null, p_pa int default null)
returns text language plpgsql security definer set search_path = public as $$
declare v_m matches; v_other uuid; v_o reports; v_win uuid; v_ko boolean; v_name text;
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  select * into v_m from matches where id = p_match;
  if not found then raise exception 'That match does not exist'; end if;
  if p_team is distinct from v_m.home and p_team is distinct from v_m.away
    then raise exception 'You are not in that match'; end if;
  if v_m.status = 'final' then raise exception 'That match is already settled'; end if;
  if v_m.kick is not null and v_m.kick > now()
    then raise exception 'That match has not kicked off yet'; end if;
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

  if not found then
    select team into v_name from teams where id = p_team;
    perform push_team(v_other, coalesce(v_name,'Your opponent')
      || ' reported your match. Open the app and confirm the score.');
    return 'waiting';
  end if;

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

-- ---------- 4. tell everyone when a new round opens ----------
alter table cups add column if not exists last_round_pushed int not null default 0;

create or replace function auto_tick()
returns jsonb language plpgsql security definer set search_path = public as $$
declare c cups; n int; did int := 0; v_round int; v_name text;
begin
  for c in select * from cups where status = 'active' loop
    if c.is_open and c.reg_closes is not null and c.reg_closes < now() then
      update cups set is_open = false where id = c.id;
      c.is_open := false; did := did + 1;
    end if;

    if (not c.is_open) and c.auto_start
       and not exists (select 1 from matches where cup_id = c.id) then
      select count(*) into n from teams where cup_id = c.id and approved;
      if n >= 2 then perform build_schedule(c.id); did := did + 1; end if;
    end if;

    if c.format = 'groups'
       and exists (select 1 from matches where cup_id = c.id and stage = 'group')
       and not exists (select 1 from matches where cup_id = c.id and stage = 'group' and status = 'scheduled')
       and not exists (select 1 from matches where cup_id = c.id and stage = 'ko') then
      perform draw_knockout(c.id); did := did + 1;
    end if;

    -- a round has just opened: one push to the whole cup
    select max(round) into v_round from matches
      where cup_id = c.id and kick is not null and kick <= now();
    if v_round is not null and v_round > c.last_round_pushed then
      update cups set last_round_pushed = v_round where id = c.id;
      select name into v_name from cups where id = c.id;
      perform push_cup(c.id, 'Your next ' || coalesce(v_name,'cup')
        || ' fixture is open. Play it today and report the score.');
      did := did + 1;
    end if;
  end loop;

  select settle_overdue() into n;
  return jsonb_build_object('changed', did + coalesce(n,0));
end $$;

grant execute on function go_live(uuid,text,text,text,text,text)            to anon, authenticated;
grant execute on function report_score(uuid,text,text,int,int,text,int,int) to anon, authenticated;
grant execute on function push_save(text,uuid,text)                         to anon, authenticated;
grant execute on function push_forget(text)                                 to anon, authenticated;
grant execute on function auto_tick()                                       to anon, authenticated;

-- ---------- 5. after you deploy the Edge Function, run this once ----------
-- update push_config set
--   fn_url = 'https://YOUR-PROJECT-REF.supabase.co/functions/v1/push',
--   fn_key = 'YOUR_PUBLISHABLE_KEY'
-- where id = 1;
