# KolorGram 4.0

KolorGram is a mobile-first messaging web app built with a single `index.html`, Supabase Auth/Database/Realtime/Storage, and a Vercel serverless endpoint for Kolor AI.

## Current server-backed features

- Supabase email registration and login.
- Shared user profiles, private chats, groups, channels, and text messages.
- Realtime message delivery, typing indicators, read receipts, and reactions.
- Private chat attachments and profile avatar/cover uploads.
- Support tickets and replies.
- Gift catalog, coin-based gift sending, private/public gift visibility, and profile gift collections (requires `SUPABASE_GIFTS.sql`).
- Group member lists, admin assignment, invitations, kick and mute controls.
- Public channel discovery and subscriptions.
- Audio calls using WebRTC and Supabase signaling (network-dependent; a TURN server may be required for some mobile networks).
- Server-side roles, account flags, moderation warnings, and Kolor AI request throttling.
- Kolor AI text and image requests through the Vercel API.

## Supabase setup

Back up the project before changing the database. Do not delete or reset existing tables.

Run these SQL files in Supabase Dashboard → SQL Editor, in this order. Existing additive migrations may be re-run:

1. `SUPABASE_PROFILE_WALL.sql`
2. `SUPABASE_PROFILE_MEDIA.sql`
3. `SUPABASE_GROUPS.sql`
4. `SUPABASE_SUPPORT.sql`
5. `SUPABASE_HARDENING.sql`
6. `SUPABASE_COINS_AND_SUPPORT_CLOSE.sql`
7. `SUPABASE_KOLORGRAM_SHOP.sql`
8. `SUPABASE_GIFTS.sql`
9. `SUPABASE_MEDIA_SYSTEM_V2.sql`

The coins/support-close migration requires `SUPABASE_SUPPORT.sql` and the base profile/support tables. The shop migration requires `SUPABASE_COINS_AND_SUPPORT_CLOSE.sql`. The gifts migration also requires the coin balances and ledger tables from `SUPABASE_COINS_AND_SUPPORT_CLOSE.sql`. The hardening migration expects the existing base tables used by the app: `profiles`, `chats`, `chat_members`, `messages`, `message_reads`, `message_reactions`, `calls`, `call_signals`, `support_tickets`, and `support_replies`. It creates the message read-receipt and reaction tables if missing, adds public/official-channel flags, configures the private attachments bucket, installs RLS policies, server-side role/moderation functions, an AI rate-limit table, and Realtime publication entries. It does not drop application tables or message data.

If a migration fails, stop and inspect the exact SQL error before continuing. Do not disable RLS or expose a Supabase service-role/secret key in the browser.

## Creator account

The first creator role must be assigned manually by the trusted project owner in SQL Editor after checking the correct profile UUID:

```sql
select id, username, role from public.profiles order by created_at;
update public.profiles set role = 'creator' where id = 'YOUR_VERIFIED_USER_UUID';
```

Only the project owner should run that update. Do not share account passwords, access tokens, or secret keys.

The creator account creates the shared official channel if it does not already exist. Other users can then discover and subscribe to that public channel.

## Vercel environment variables

The `api/kolor-bot.js` endpoint requires these Vercel Project → Settings → Environment Variables entries:

- `GROQ_API_KEY` — Groq API key.
- `SUPABASE_URL` — project URL.
- `SUPABASE_ANON_KEY` — the project's publishable/anon key (never the service-role key).

Redeploy after changing environment variables. The browser-side publishable key in `index.html` is public by design; access must be protected by RLS.

## Deploy and smoke test

Vercel should deploy automatically after commits to the connected production branch. Confirm the deployment succeeded before testing.

Test with two separate accounts on two devices:

1. Register and sign in on both devices.
2. Open a private chat and exchange messages.
3. Send a photo, a small document, and a voice message.
4. Check read receipts and reactions.
5. Create a group; invite the second account; test admin, mute, and kick permissions.
6. Create a public channel and subscribe to it from the second account.
7. Open Support and exchange a ticket reply.
8. Test an audio call with microphone permissions enabled.
9. Test Kolor AI text and image input.
10. Test profile edits, avatar, cover, moderation warnings, role changes, and account blocking.

## Features that are still device-local or incomplete

- Story items and chat pin/mute preferences are stored in the current browser, not shared between devices.
- The local audit log and local-data backup are not a server-wide audit/backup system.
- Global maintenance mode is not connected to the server.
- WebRTC calls use public STUN servers only; some mobile networks require a properly configured TURN service.
- Audio call behavior, Realtime delivery, RLS policies, and actual Vercel deployment still require live two-device testing.

Never put `service_role`, database passwords, or other server secrets into `index.html` or any browser-delivered file.
