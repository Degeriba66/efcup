-- ============================================================
--  Deadlines, penalties and automatic settling
--  Paste into Supabase -> SQL Editor -> Run. Safe to re-run.
-- ============================================================

alter table cup_config add column if not exists report_hours int not null default 24;
alter table matches    add column if not exists pens_h int;
alter table matches    add column if not exists pens_a int;
alter table reports    add column if not exists pens_h int;
alter table reports    add column if not exists pens_a int;

-- settings carry the reporting window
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

-- fixtures keep their penalty scores
create or replace function admin_save_matches(p_pin text, p_matches jsonb,
                                              p_fresh boolean default false)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  if p_fresh then
    delete from reports where length(match_id) >= 0;
    delete from lives   where length(coalesce(match_id,'')) >= 0;
  end if;
  delete from matches where length(id) >= 0;
  insert into matches (id, round, round_name, stage, home, away, home_score, away_score,
                       pens_h, pens_a, status, next_id, slot, kick)
  select m->>'id', (m->>'round')::int, m->>'round_name', coalesce(m->>'stage','ko'),
         nullif(m->>'home','')::uuid, nullif(m->>'away','')::uuid,
         coalesce((m->>'home_score')::int, 0), coalesce((m->>'away_score')::int, 0),
         nullif(m->>'pens_h','')::int, nullif(m->>'pens_a','')::int,
         coalesce(m->>'status', 'scheduled'), nullif(m->>'next_id', ''),
         nullif(m->>'slot', '')::int, nullif(m->>'kick', '')::timestamptz
  from jsonb_array_elements(p_matches) m;
end $$;

-- reporting, now with penalties
drop function if exists report_score(uuid, text, text, int, int, text);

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

  insert into reports (match_id, team_id, h, a, proof, pens_h, pens_a)
  values (p_match, p_team, p_h, p_a, coalesce(p_proof,''), p_ph, p_pa)
  on conflict (match_id, team_id) do update
    set h = excluded.h, a = excluded.a, pens_h = excluded.pens_h, pens_a = excluded.pens_a,
        proof = case when excluded.proof <> '' then excluded.proof else reports.proof end,
        created_at = now();

  v_other := case when p_team = v_m.home then v_m.away else v_m.home end;
  select * into v_o from reports where match_id = p_match and team_id = v_other;
  if not found then return 'waiting'; end if;
  if v_o.h <> p_h or v_o.a <> p_a then return 'mismatch'; end if;

  v_ko := (v_m.next_id is not null) or (v_m.stage = 'ko');
  if p_h = p_a and v_ko then
    if p_ph is null or p_pa is null or v_o.pens_h is null or v_o.pens_a is null
       or v_o.pens_h <> p_ph or v_o.pens_a <> p_pa or p_ph = p_pa then
      return 'draw';
    end if;
  end if;

  update matches set home_score = p_h, away_score = p_a,
         pens_h = case when p_h = p_a then p_ph else null end,
         pens_a = case when p_h = p_a then p_pa else null end,
         status = 'final'
  where id = p_match;
  delete from lives where match_id = p_match;

  if v_m.next_id is not null then
    v_win := case when p_h > p_a then v_m.home
                  when p_a > p_h then v_m.away
                  when coalesce(p_ph,0) > coalesce(p_pa,0) then v_m.home
                  else v_m.away end;
    if v_m.slot = 1 then update matches set away = v_win where id = v_m.next_id;
                    else update matches set home = v_win where id = v_m.next_id; end if;
  end if;
  return 'confirmed';
end $$;

-- anybody opening the app settles whatever is overdue
create or replace function settle_overdue()
returns int language plpgsql security definer set search_path = public as $$
declare m record; r reports; cnt int := 0; v_hours int; v_n int; v_win uuid;
begin
  select report_hours into v_hours from cup_config where id = 1;
  if coalesce(v_hours, 0) <= 0 then return 0; end if;

  for m in select * from matches
           where status = 'scheduled' and kick is not null
             and home is not null and away is not null
             and kick + make_interval(hours => v_hours) < now()
  loop
    select count(*) into v_n from reports where match_id = m.id;

    if v_n = 1 then
      select * into r from reports where match_id = m.id;
      update matches set home_score = r.h, away_score = r.a,
             pens_h = case when r.h = r.a then r.pens_h else null end,
             pens_a = case when r.h = r.a then r.pens_a else null end,
             status = 'final'
      where id = m.id;
      delete from lives where match_id = m.id;
      if m.next_id is not null then
        v_win := case when r.h > r.a then m.home
                      when r.a > r.h then m.away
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

grant execute on function admin_save_config(text,jsonb)                      to anon, authenticated;
grant execute on function admin_save_matches(text,jsonb,boolean)             to anon, authenticated;
grant execute on function report_score(uuid,text,text,int,int,text,int,int)  to anon, authenticated;
grant execute on function settle_overdue()                                   to anon, authenticated;
