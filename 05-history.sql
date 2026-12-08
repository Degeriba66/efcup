-- ============================================================
--  Tournament history
--  Finishing a cup files the whole thing away — teams, fixtures,
--  results, screenshots and the podium — then clears the decks
--  for the next one. Paste into Supabase -> SQL Editor -> Run.
-- ============================================================

create table if not exists archives (
  id          uuid primary key default gen_random_uuid(),
  name        text        not null default 'Cup',
  format      text        not null default 'league',
  currency    text        not null default 'GHS',
  fee         numeric     not null default 0,
  pot         numeric     not null default 0,
  team_count  int         not null default 0,
  champion    text        not null default '',
  runner_up   text        not null default '',
  third       text        not null default '',
  finished_at timestamptz not null default now(),
  snapshot    jsonb       not null
);
alter table archives enable row level security;

-- the summary list travels with every refresh; the full record is fetched on tap
create or replace function cup_state()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'config',   (select to_jsonb(c) - 'admin_pin' from cup_config c where c.id = 1),
    'teams',    coalesce((select jsonb_agg(to_jsonb(t) - 'pin' order by t.created_at) from teams t), '[]'::jsonb),
    'matches',  coalesce((select jsonb_agg(to_jsonb(m) order by m.round, m.id)         from matches m), '[]'::jsonb),
    'lives',    coalesce((select jsonb_agg(to_jsonb(l))                                 from lives l),   '[]'::jsonb),
    'reports',  coalesce((select jsonb_agg(to_jsonb(r))                                 from reports r), '[]'::jsonb),
    'archives', coalesce((select jsonb_agg(to_jsonb(a) - 'snapshot' order by a.finished_at desc)
                          from archives a), '[]'::jsonb)
  );
$$;

create or replace function archive_get(p_id uuid)
returns jsonb language sql security definer set search_path = public as $$
  select snapshot from archives where id = p_id;
$$;

create or replace function admin_archive_cup(p_pin text, p_name text, p_champion text, p_runner text,
                                             p_third text, p_pot numeric, p_teams int,
                                             p_snapshot jsonb, p_reset boolean default true)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;

  insert into archives (name, format, currency, fee, pot, team_count, champion, runner_up, third, snapshot)
  select coalesce(nullif(btrim(p_name), ''), c.name), c.format, c.currency, c.fee,
         coalesce(p_pot, 0), coalesce(p_teams, 0),
         coalesce(p_champion, ''), coalesce(p_runner, ''), coalesce(p_third, ''), p_snapshot
  from cup_config c where c.id = 1
  returning id into v_id;

  if p_reset then
    delete from reports where length(match_id) >= 0;
    delete from lives   where length(coalesce(match_id,'')) >= 0;
    delete from matches where length(id) >= 0;
    delete from teams   where length(team) >= 0;
    update cup_config set is_open = true where id = 1;
  end if;

  return v_id;
end $$;

grant execute on function cup_state()                                                      to anon, authenticated;
grant execute on function archive_get(uuid)                                                to anon, authenticated;
grant execute on function admin_archive_cup(text,text,text,text,text,numeric,int,jsonb,boolean) to anon, authenticated;
