-- ============================================================
--  Automatic cup: closing, starting, advancing
--  Paste into Supabase -> SQL Editor -> Run. Safe to re-run.
-- ============================================================

alter table cup_config add column if not exists reg_closes  timestamptz;
alter table cup_config add column if not exists auto_start  boolean not null default true;
alter table cup_config add column if not exists round_hours int     not null default 24;
alter table cup_config add column if not exists theme       text    not null default 'orange';

-- ---------- settings ----------
create or replace function admin_save_config(p_pin text, p_cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  update cup_config set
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
  where id = 1;
end $$;

-- ---------- one group's or one league's round robin ----------
create or replace function rr_matches(p_grp int, p_base timestamptz, p_gap int)
returns void language plpgsql security definer set search_path = public as $$
declare ids uuid[]; n int; r int; i int; x uuid; y uuid; tmp uuid; idx int; letter text; pre text;
begin
  select array_agg(id order by created_at) into ids from teams where grp is not distinct from p_grp;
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
        insert into matches (id, round, round_name, stage, home, away, kick)
        values (pre || '_' || (r + 1) || '_' || idx, r + 1,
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

-- ---------- a knockout bracket ----------
create or replace function ko_matches(p_ids uuid[], p_start int, p_base timestamptz, p_gap int)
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
      insert into matches (id, round, round_name, stage, home, away, next_id, slot, kick)
      values ('k' || r || '_' || i, r, nm, 'ko',
              case when r = p_start then list[2 * i + 1] else null end,
              case when r = p_start then list[2 * i + 2] else null end,
              case when cnt = 1 then null else 'k' || (r + 1) || '_' || (i / 2) end,
              case when cnt = 1 then null else i % 2 end,
              p_base + make_interval(hours => (r - p_start) * p_gap));
    end loop;
    cnt := cnt / 2; r := r + 1;
  end loop;

  -- byes walk through
  for m in select * from matches
           where stage = 'ko' and round = p_start and home is not null and away is null loop
    update matches set status = 'final', home_score = 3, away_score = 0 where id = m.id;
    if m.next_id is not null then
      if m.slot = 1 then update matches set away = m.home where id = m.next_id;
                    else update matches set home = m.home where id = m.next_id; end if;
    end if;
  end loop;
end $$;

-- ---------- a group's table, best first ----------
create or replace function group_table(p_grp int)
returns table(team_id uuid, pts int, gd int, gf int, nm text)
language sql security definer set search_path = public as $$
  with t as (select id, team from teams where grp = p_grp),
       m as (select * from matches where stage = 'group' and status = 'final'),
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

-- ---------- build the whole schedule ----------
create or replace function build_schedule()
returns void language plpgsql security definer set search_path = public as $$
declare c cup_config; ids uuid[]; n int; gcount int; gi int; i int; base timestamptz; gaph int; sz int;
begin
  select * into c from cup_config where id = 1;
  select array_agg(id order by created_at) into ids from teams;
  n := coalesce(array_length(ids,1), 0);
  if n < 2 then return; end if;

  base := coalesce(c.starts, now() + interval '1 hour');
  gaph := greatest(1, coalesce(c.round_hours, 24));

  delete from reports where length(match_id) >= 0;
  delete from lives   where length(coalesce(match_id,'')) >= 0;
  delete from matches where length(id) >= 0;
  update teams set grp = null where grp is not null;

  if c.format = 'groups' then
    sz := greatest(2, coalesce(c.group_size, 4));
    gcount := greatest(1, ceil(n::numeric / sz)::int);
    for i in 0 .. n - 1 loop
      gi := case when (i / gcount) % 2 = 0 then i % gcount else gcount - 1 - (i % gcount) end;
      update teams set grp = gi where id = ids[i + 1];
    end loop;
    for gi in 0 .. gcount - 1 loop perform rr_matches(gi, base, gaph); end loop;
  elsif c.format = 'knockout' then
    perform ko_matches(ids, 1, base, gaph);
  else
    perform rr_matches(null, base, gaph);
  end if;
end $$;

-- ---------- draw the knockout from finished groups ----------
create or replace function draw_knockout()
returns void language plpgsql security definer set search_path = public as $$
declare c cup_config; gcount int; adv int; seeds uuid[] := '{}'; a uuid[]; b uuid[];
        i int; pos int; startr int; gaph int; base timestamptz;
begin
  select * into c from cup_config where id = 1;
  select coalesce(max(grp), -1) + 1 into gcount from teams;
  if gcount < 1 then return; end if;
  adv  := greatest(1, coalesce(c.advance_n, 2));
  gaph := greatest(1, coalesce(c.round_hours, 24));
  select coalesce(max(round), 0) + 1 into startr from matches where stage = 'group';
  base := now() + make_interval(hours => gaph);

  if adv = 2 then
    i := 0;
    while i < gcount loop
      select array_agg(team_id) into a from (select team_id from group_table(i) limit 2) q;
      if i + 1 < gcount then
        select array_agg(team_id) into b from (select team_id from group_table(i + 1) limit 2) q;
      else b := a; end if;
      if a[1] is not null then seeds := seeds || a[1]; end if;
      if b[2] is not null and i + 1 < gcount then seeds := seeds || b[2]; end if;
      if i + 1 < gcount then
        if b[1] is not null then seeds := seeds || b[1]; end if;
        if a[2] is not null then seeds := seeds || a[2]; end if;
      elsif a[2] is not null then seeds := seeds || a[2]; end if;
      i := i + 2;
    end loop;
  else
    for pos in 1 .. adv loop
      for i in 0 .. gcount - 1 loop
        select array_agg(team_id) into a from (select team_id from group_table(i) limit adv) q;
        if a[pos] is not null then seeds := seeds || a[pos]; end if;
      end loop;
    end loop;
  end if;

  if coalesce(array_length(seeds,1), 0) < 2 then return; end if;
  perform ko_matches(seeds, startr, base, gaph);
end $$;

-- ---------- the heartbeat: anyone opening the app runs this ----------
create or replace function auto_tick()
returns jsonb language plpgsql security definer set search_path = public as $$
declare c cup_config; n int; did jsonb := '[]'::jsonb;
begin
  select * into c from cup_config where id = 1;

  if c.is_open and c.reg_closes is not null and c.reg_closes < now() then
    update cup_config set is_open = false where id = 1;
    c.is_open := false;
    did := did || to_jsonb('closed'::text);
  end if;

  if (not c.is_open) and c.auto_start and not exists (select 1 from matches) then
    select count(*) into n from teams;
    if n >= 2 then
      perform build_schedule();
      did := did || to_jsonb('started'::text);
    end if;
  end if;

  if c.format = 'groups'
     and exists (select 1 from matches where stage = 'group')
     and not exists (select 1 from matches where stage = 'group' and status = 'scheduled')
     and not exists (select 1 from matches where stage = 'ko') then
    perform draw_knockout();
    did := did || to_jsonb('knockout'::text);
  end if;

  select settle_overdue() into n;
  if coalesce(n,0) > 0 then did := did || to_jsonb(('settled ' || n)::text); end if;

  return jsonb_build_object('did', did);
end $$;

-- admin presses Start now
create or replace function admin_start_now(p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  update cup_config set is_open = false, auto_start = true,
         starts = coalesce(starts, now()), reg_closes = now()
  where id = 1;
  if not exists (select 1 from matches) then perform build_schedule(); end if;
  return auto_tick();
end $$;

grant execute on function admin_save_config(text,jsonb) to anon, authenticated;
grant execute on function auto_tick()                   to anon, authenticated;
grant execute on function admin_start_now(text)         to anon, authenticated;
