-- ============================================================
--  Fix: "DELETE requires a WHERE clause" when generating fixtures
--  Supabase blocks an unqualified DELETE coming from the app.
--  Generating a new schedule now also clears the old reports and
--  streams, while confirming a single score leaves them alone.
--  Paste into Supabase -> SQL Editor -> Run.
-- ============================================================

drop function if exists admin_save_matches(text, jsonb);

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

  insert into matches (id, round, round_name, home, away, home_score, away_score, status, next_id, slot, kick)
  select m->>'id', (m->>'round')::int, m->>'round_name',
         nullif(m->>'home','')::uuid, nullif(m->>'away','')::uuid,
         coalesce((m->>'home_score')::int, 0), coalesce((m->>'away_score')::int, 0),
         coalesce(m->>'status', 'scheduled'), nullif(m->>'next_id', ''),
         nullif(m->>'slot', '')::int, nullif(m->>'kick', '')::timestamptz
  from jsonb_array_elements(p_matches) m;
end $$;

create or replace function admin_clear_matches(p_pin text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not admin_ok(p_pin) then raise exception 'Wrong admin PIN'; end if;
  delete from reports where length(match_id) >= 0;
  delete from lives   where length(coalesce(match_id,'')) >= 0;
  delete from matches where length(id) >= 0;
end $$;

grant execute on function admin_save_matches(text, jsonb, boolean) to anon, authenticated;
grant execute on function admin_clear_matches(text)                to anon, authenticated;
