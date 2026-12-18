# AEGIS SPARTAN Discord game tracker

This worker listens for shared Discord presence updates for ROS Origin. It records
time only for players who link their Discord account to an existing website
profile and have ROS ORIGIN selected. Discord activity indicates that the game
is open; it does not independently verify active gameplay.

## Database setup

Run `supabase/discord_game_tracking.sql` in the Supabase SQL Editor after the
existing player profile setup has been applied. The migration keeps session rows
private and exposes only aggregate ranking data. Manual timer and Discord
intervals are merged without double-counting overlap. Points, ranks, and
achievements are derived from recorded time: 1 point per hour; Recruit (0–9
hours), Spartan (10–24), Vanguard (25–49), Elite (50+); achievements at 1, 10,
50, and 100 hours.

## Discord setup

1. Enable the **Presence Intent** in the Discord Developer Portal.
2. Invite the bot to each server you want monitored, using the `bot` and
   `applications.commands` OAuth scopes. The worker needs no message permissions.
3. In Discord, enable Developer Mode under **User Settings → Advanced**.
   Right-click each server name and copy its ID.
4. Add the server IDs to `DISCORD_GUILD_IDS`, separated by commas.
5. In a monitored server, a player runs `/link` and enters the private one-time
   code in the signed-in website profile form. The code expires after 10 minutes.

Players must share their detected activity with others in Discord. The worker
deduplicates users who belong to both monitored servers. Unlinking stops future
automatic tracking; recorded history remains in the player's totals.

## Run locally

Install dependencies with `npm install`, copy `.env.example` to `.env`, and set
the required values. Never commit `.env` or share the bot token or Supabase
service-role key. Start the worker with `npm start`; run focused checks with
`npm test`.

## Render background worker

The repository root contains `render.yaml`. Create a Render Blueprint from this
repository and provide these private environment values when prompted:

- `DISCORD_BOT_TOKEN`: the bot token from the Developer Portal
- `DISCORD_GUILD_IDS`: comma-separated IDs for AEGIS SPARTAN and, if desired,
  Zero Eternal
- `SUPABASE_SERVICE_ROLE_KEY`: the Supabase service-role key

`SUPABASE_URL` is prefilled in the blueprint. Keep the bot token and
service-role key in Render's environment settings only. Do not put either in
the website, repository, or browser.
