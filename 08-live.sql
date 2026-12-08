-- ============================================================
--  Live scores while a match is being played
--  Paste into Supabase -> SQL Editor -> Run. Safe to re-run.
-- ============================================================

alter table lives add column if not exists score_h int not null default 0;
alter table lives add column if not exists score_a int not null default 0;
alter table lives add column if not exists note    text not null default '';

create or replace function live_score(p_team uuid, p_pin text, p_h int, p_a int, p_note text default '')
returns void language plpgsql security definer set search_path = public as $$
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;
  if p_h < 0 or p_a < 0 or p_h > 99 or p_a > 99 then raise exception 'Check those numbers'; end if;
  update lives set score_h = p_h, score_a = p_a, note = coalesce(p_note, '')
  where team_id = p_team;
  if not found then raise exception 'You are not live right now'; end if;
end $$;

grant execute on function live_score(uuid, text, int, int, text) to anon, authenticated;
