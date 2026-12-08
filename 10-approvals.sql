-- ============================================================
--  Joining a tournament needs the organiser's approval
--  Paste into Supabase -> SQL Editor -> Run. Safe to re-run.
-- ============================================================

alter table teams add column if not exists approved boolean not null default false;
alter table cups  add column if not exists require_approval boolean not null default true;

-- everyone already registered stays in
update teams set approved = true where approved = false
  and cup_id in (select id from cups where created_at < now() - interval '1 minute');

create or replace function register_team(p_cup uuid, p_team text, p_efid text, p_phone text,
                                         p_pin text, p_squad jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; c cups; v_n int; v_p int;
begin
  select * into c from cups where id = p_cup;
  if not found or c.status <> 'active' then raise exception 'That tournament is not open'; end if;
  if not c.is_open then raise exception 'Registration is closed'; end if;
  select count(*) into v_n from teams where cup_id = p_cup and approved;
  if v_n >= c.slots then raise exception 'All % slots are taken', c.slots; end if;
  select count(*) into v_p from teams where cup_id = p_cup and not approved;
  if v_p >= greatest(20, c.slots * 2) then raise exception 'Too many requests waiting already'; end if;
  if length(btrim(coalesce(p_team,''))) < 2 then raise exception 'Your team needs a name'; end if;
  if length(coalesce(p_pin,'')) < 4 then raise exception 'Your PIN needs at least 4 digits'; end if;

  insert into teams (cup_id, team, efid, phone, pin, squad, approved)
  values (p_cup, btrim(p_team), coalesce(p_efid,''), coalesce(p_phone,''), p_pin,
          coalesce(p_squad,'[]'::jsonb), not c.require_approval)
  returning id into v_id;
  return v_id;
exception when unique_violation then
  raise exception 'That team name is taken in this tournament';
end $$;

create or replace function admin_approve_team(p_cup uuid, p_pin text, p_team uuid, p_ok boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_n int; c cups;
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  select * into c from cups where id = p_cup;
  if p_ok then
    select count(*) into v_n from teams where cup_id = p_cup and approved;
    if v_n >= c.slots then raise exception 'All % slots are already taken', c.slots; end if;
  end if;
  update teams set approved = p_ok where id = p_team and cup_id = p_cup;
end $$;

-- settings learn the new switch
create or replace function admin_save_config(p_cup uuid, p_pin text, p_cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not cup_admin_ok(p_cup, p_pin) then raise exception 'Wrong admin PIN'; end if;
  update cups set
    name             = coalesce(p_cfg->>'name', name),
    fee              = coalesce((p_cfg->>'fee')::numeric, fee),
    currency         = coalesce(p_cfg->>'currency', currency),
    slots            = coalesce((p_cfg->>'slots')::int, slots),
    format           = coalesce(p_cfg->>'format', format),
    starts           = coalesce(nullif(p_cfg->>'starts','')::timestamptz, starts),
    reg_closes       = case when p_cfg ? 'reg_closes'
                            then nullif(p_cfg->>'reg_closes','')::timestamptz else reg_closes end,
    auto_start       = coalesce((p_cfg->>'auto_start')::boolean, auto_start),
    require_approval = coalesce((p_cfg->>'require_approval')::boolean, require_approval),
    round_hours      = coalesce((p_cfg->>'round_hours')::int, round_hours),
    theme            = coalesce(p_cfg->>'theme', theme),
    gap              = coalesce((p_cfg->>'gap')::int, gap),
    match_len        = coalesce(p_cfg->>'match_len', match_len),
    squad_min        = coalesce((p_cfg->>'squad_min')::int, squad_min),
    group_size       = coalesce((p_cfg->>'group_size')::int, group_size),
    advance_n        = coalesce((p_cfg->>'advance_n')::int, advance_n),
    report_hours     = coalesce((p_cfg->>'report_hours')::int, report_hours),
    is_open          = coalesce((p_cfg->>'is_open')::boolean, is_open),
    split            = coalesce(p_cfg->'split', split),
    pay              = coalesce(p_cfg->>'pay', pay),
    rules            = coalesce(p_cfg->>'rules', rules),
    admin_pin        = coalesce(nullif(p_cfg->>'new_admin_pin',''), admin_pin)
  where id = p_cup;
end $$;

-- only approved teams get fixtures
create or replace function build_schedule(p_cup uuid)
returns void language plpgsql security definer set search_path = public as $$
declare c cups; ids uuid[]; n int; gcount int; gi int; i int; base timestamptz; gaph int; sz int;
begin
  select * into c from cups where id = p_cup;
  select array_agg(id order by created_at) into ids from teams where cup_id = p_cup and approved;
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

create or replace function rr_matches(p_cup uuid, p_grp int, p_base timestamptz, p_gap int)
returns void language plpgsql security definer set search_path = public as $$
declare ids uuid[]; n int; r int; i int; x uuid; y uuid; tmp uuid; idx int; letter text; pre text;
begin
  select array_agg(id order by created_at) into ids
    from teams where cup_id = p_cup and approved and grp is not distinct from p_grp;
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

-- the heartbeat waits for two approved teams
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
      select count(*) into n from teams where cup_id = c.id and approved;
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

-- the front page counts approved teams only
create or replace function list_cups(p_q text default '')
returns jsonb language sql security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x->>'created_at' desc), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', c.id, 'code', c.code, 'name', c.name, 'format', c.format,
      'currency', c.currency, 'fee', c.fee, 'slots', c.slots, 'is_open', c.is_open,
      'owner_name', c.owner_name, 'created_at', c.created_at,
      'teams', (select count(*) from teams t where t.cup_id = c.id and t.approved),
      'live',  (select count(*) from lives l where l.cup_id = c.id)
    ) as x
    from cups c
    where c.status = 'active'
      and (coalesce(p_q,'') = '' or c.name ilike '%'||p_q||'%' or c.code ilike '%'||p_q||'%')
  ) q;
$$;

grant execute on function register_team(uuid,text,text,text,text,jsonb)  to anon, authenticated;
grant execute on function admin_approve_team(uuid,text,uuid,boolean)     to anon, authenticated;
grant execute on function admin_save_config(uuid,text,jsonb)             to anon, authenticated;
grant execute on function list_cups(text)                                to anon, authenticated;
