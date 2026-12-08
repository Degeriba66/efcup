-- ============================================================
--  Group stage add-on
--  Groups first, then a knockout bracket built from whoever
--  qualifies. Paste into Supabase -> SQL Editor -> Run.
--  Safe to run more than once.
-- ============================================================

alter table teams       add column if not exists grp int;
alter table matches     add column if not exists stage text not null default 'ko';
alter table cup_config  add column if not exists group_size int not null default 4;
alter table cup_config  add column if not exists advance_n  int not null default 2;

-- who is in which group
create or replace function admin_set_groups(p_pin text, p_assign jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  update teams set grp = null where grp is not null;
  update teams t set grp = (a->>'grp')::int
  from jsonb_array_elements(p_assign) a
  where t.id = (a->>'team')::uuid;
end $$;

-- settings now carry the group size and how many advance
create or replace function admin_save_config(p_pin text, p_cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  update cup_config set
    name       = coalesce(p_cfg->>'name', name),
    fee        = coalesce((p_cfg->>'fee')::numeric, fee),
    currency   = coalesce(p_cfg->>'currency', currency),
    slots      = coalesce((p_cfg->>'slots')::int, slots),
    format     = coalesce(p_cfg->>'format', format),
    starts     = coalesce(nullif(p_cfg->>'starts','')::timestamptz, starts),
    gap        = coalesce((p_cfg->>'gap')::int, gap),
    match_len  = coalesce(p_cfg->>'match_len', match_len),
    squad_min  = coalesce((p_cfg->>'squad_min')::int, squad_min),
    group_size = coalesce((p_cfg->>'group_size')::int, group_size),
    advance_n  = coalesce((p_cfg->>'advance_n')::int, advance_n),
    is_open    = coalesce((p_cfg->>'is_open')::boolean, is_open),
    split      = coalesce(p_cfg->'split', split),
    pay        = coalesce(p_cfg->>'pay', pay),
    rules      = coalesce(p_cfg->>'rules', rules),
    admin_pin  = coalesce(nullif(p_cfg->>'new_admin_pin',''), admin_pin)
  where id = 1;
end $$;

-- saving fixtures now keeps the stage of each match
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
                       status, next_id, slot, kick)
  select m->>'id', (m->>'round')::int, m->>'round_name', coalesce(m->>'stage','ko'),
         nullif(m->>'home','')::uuid, nullif(m->>'away','')::uuid,
         coalesce((m->>'home_score')::int, 0), coalesce((m->>'away_score')::int, 0),
         coalesce(m->>'status', 'scheduled'), nullif(m->>'next_id', ''),
         nullif(m->>'slot', '')::int, nullif(m->>'kick', '')::timestamptz
  from jsonb_array_elements(p_matches) m;
end $$;

grant execute on function admin_set_groups(text, jsonb)              to anon, authenticated;
grant execute on function admin_save_config(text, jsonb)             to anon, authenticated;
grant execute on function admin_save_matches(text, jsonb, boolean)   to anon, authenticated;
