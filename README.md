# eF Cup — eFootball Tournament Manager

A tournament platform for eFootball mobile communities in Ghana. Players
register their team and every player card they own, the app draws the
fixtures by itself, gives everyone one match per day, and the players
report their own scores with screenshots. Two matching reports confirm a
result instantly — nobody waits for an organiser.

**Live: https://efcup.netlify.app**

Built entirely in conversation with Claude, from a phone, by a marketing
student rather than a developer.

## What it does

- **Open registration by link.** No accounts, no app store. A player opens
  the cup link, enters their team name, eFootball ID, WhatsApp number and
  chooses a 4-digit PIN. That PIN is their login on any phone.
- **Full squad registration.** Every player card: name, card type, position,
  overall rating, release date and club — so disputes are settled against
  what was actually declared.
- **Entry fees and prize pool.** The organiser sets the fee and slot count,
  marks who has paid, and the pot is computed and split automatically.
- **Automatic fixtures.** When registration closes, the app draws a round
  robin (circle method) or a knockout bracket in PL/pgSQL. The group stage
  feeds the knockout automatically once every group match is settled.
- **One fixture per day.** Future matches are hard-locked — no message box,
  no report form, no going live — until their day arrives.
- **Self-settling results.** Both players report a score with a screenshot.
  Matching reports confirm instantly and the table updates itself. One-sided
  reports stand once the deadline passes. Disagreements go to the organiser
  with both screenshots side by side.
- **Web push notifications.** The opponent's phone buzzes when a score is
  reported and when a new round opens.
- **Live matches.** Players screen-broadcast to YouTube, Twitch or Kick and
  paste the link; everyone else watches from the Live tab with a running score.
- **Multi-tenant.** Anyone can request their own tournament. Once approved
  they get their own link, their own admin PIN and their own approval queue.
- **Tournament history.** Finished cups are archived with final standings.
- **Installable PWA** with offline shell, add-to-home-screen and share cards.

## Stack

| Layer | What |
|---|---|
| Front end | One self-contained HTML file. No framework, no build step. ~120 KB. |
| Database | Supabase Postgres. Row Level Security on every table. |
| Access control | All reads and writes go through `security definer` RPC functions that check a PIN. No user accounts anywhere. |
| Storage | Supabase Storage bucket for result screenshots. |
| Scheduling | No cron on the free tier. `auto_tick()` advances rounds and closes registration whenever anyone opens the app, and every two minutes while it stays open. |
| Push | Supabase Edge Function (Deno) signing ES256 VAPID JWTs with WebCrypto, fired from Postgres with `pg_net`. Tickle-only, no payload encryption. |
| Hosting | Netlify static. |

Everything runs on free tiers.

## Files

| File | What it is |
|---|---|
| `index.html` | The entire front end |
| `sw.js`, `manifest.webmanifest`, `icon-*.png` | PWA shell |
| `config.example.js` | Copy to `config.js` and fill in your Supabase values |
| `01-` … `11-*.sql` | Database migrations, run in numbered order |
| `push.ts` | The Deno Edge Function that sends web push |

## Running your own copy

1. Create a Supabase project.
2. Run the SQL files in the SQL editor **in numbered order, 01 to 11**.
   Order matters — a later file rewrites functions an earlier one defined.
3. Create a public Storage bucket named `proof`.
4. Copy `config.example.js` to `config.js` and paste in your project URL and
   anon key. Both are safe to publish; every write is PIN-checked inside the
   database.
5. Deploy to any static host.

### Push notifications (optional)

6. Generate a VAPID key pair.
7. Deploy `push.ts` as an Edge Function named `push`. Turn **off** "Verify JWT
   with legacy secret".
8. Add three Edge Function secrets: `VAPID_PUBLIC`, `VAPID_PRIVATE`,
   `VAPID_SUBJECT`.
9. Put your own public key into the `VAPID_PUBLIC` constant in `index.html`,
   and point `push_config` at your function URL.

**Never commit `VAPID_PRIVATE`.** It is the only real secret in the project.

## Notes

The hard part was never the code. It was the rules. What happens when only
one player reports. What happens when both report different scores. What
happens when nobody reports at all. Those answers are the app.

## Licence

MIT
