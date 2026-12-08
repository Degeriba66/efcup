-- ============================================================
--  Harmattan Cup add-on: screenshots + automatic confirmation
--  Paste the whole file into Supabase -> SQL Editor -> Run.
--  Safe to run more than once.
-- ============================================================

-- 1. remember each player's screenshot
alter table reports add column if not exists proof text not null default '';

-- 2. a public place to keep the screenshots
insert into storage.buckets (id, name, public)
values ('proof', 'proof', true)
on conflict (id) do update set public = true;

drop policy if exists "proof read"  on storage.objects;
drop policy if exists "proof write" on storage.objects;
create policy "proof read"  on storage.objects for select using      (bucket_id = 'proof');
create policy "proof write" on storage.objects for insert with check (bucket_id = 'proof');

-- 3. reporting a score, with auto-confirmation when both sides agree
drop function if exists report_score(uuid, text, text, int, int);

create or replace function report_score(p_team uuid, p_pin text, p_match text,
                                        p_h int, p_a int, p_proof text)
returns text language plpgsql security definer set search_path = public as $$
declare v_m matches; v_other uuid; v_o reports; v_fmt text; v_win uuid;
begin
  if not verify_pin(p_team, p_pin) then raise exception 'Wrong PIN for this team'; end if;

  select * into v_m from matches where id = p_match;
  if not found then raise exception 'That match does not exist'; end if;
  if p_team is distinct from v_m.home and p_team is distinct from v_m.away
    then raise exception 'You are not in that match'; end if;
  if v_m.status = 'final' then raise exception 'That match is already settled'; end if;
  if p_h < 0 or p_a < 0 or p_h > 99 or p_a > 99 then raise exception 'Check those numbers'; end if;

  insert into reports (match_id, team_id, h, a, proof)
  values (p_match, p_team, p_h, p_a, coalesce(p_proof, ''))
  on conflict (match_id, team_id) do update
    set h = excluded.h, a = excluded.a,
        proof = case when excluded.proof <> '' then excluded.proof else reports.proof end,
        created_at = now();

  v_other := case when p_team = v_m.home then v_m.away else v_m.home end;
  select * into v_o from reports where match_id = p_match and team_id = v_other;
  if not found then return 'waiting'; end if;

  if v_o.h <> p_h or v_o.a <> p_a then return 'mismatch'; end if;

  select c.format into v_fmt from cup_config c where c.id = 1;
  if v_fmt = 'knockout' and p_h = p_a then return 'draw'; end if;

  update matches set home_score = p_h, away_score = p_a, status = 'final' where id = p_match;
  delete from lives where match_id = p_match;

  if v_m.next_id is not null then
    v_win := case when p_h > p_a then v_m.home else v_m.away end;
    if v_m.slot = 1 then update matches set away = v_win where id = v_m.next_id;
                   else update matches set home = v_win where id = v_m.next_id; end if;
  end if;

  return 'confirmed';
end $$;

grant execute on function report_score(uuid, text, text, int, int, text) to anon, authenticated;
