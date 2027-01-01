# EFL Discord Bot

The official Euro Formula League bot. All information commands reply publicly and support both server installs and User Installs in servers, DMs, and group DMs.

## Requirements

- Python 3.11+
- A Discord application and bot token
- A Render Web Service connected to this repository
- The EFL Supabase project

## Environment variables

Set these in Render Environment. Never commit secrets to GitHub.

| Variable | Purpose |
| --- | --- |
| `DISCORD_TOKEN` | Discord bot token (secret) |
| `SUPABASE_URL` | EFL Supabase project URL |
| `SUPABASE_PUBLISHABLE_KEY` | Supabase publishable key used for public, RLS-protected reads |
| `GEMINI_API_KEY` | Google Gemini API key used by the Discord assistant (keep secret) |
| `GEMINI_MODEL` | Optional Gemini model override; defaults to `gemini-3.5-flash-lite` |

The bot only reads public league data through the Supabase publishable key. It does not need the Supabase service-role key.

The Gemini assistant answers when a user mentions the bot or replies to one of its messages. It uses the public Supabase snapshot and EFL Discord role memberships for current league context. Enable the **Message Content Intent** in the Discord Developer Portal (Bot → Privileged Gateway Intents) for mention/reply detection.

## Run locally

```bash
python -m pip install -r requirements.txt
python bot.py
```

## Slash commands

All commands below are public (not ephemeral) and can be used from a server, a direct message, or a group DM when the app is installed for the user.

- `/ping` — checks bot connectivity and latency.
- `/botinfo` — displays basic bot status.
- `/driver [user]` — displays an EFL driver's current-season profile. If user is omitted, the command checks the person who ran it.
- `/driv` — displays the current Drivers' Championship standings.
- `/const` — displays the current Constructors' Championship standings.
- `/race [race]` — displays the EFL race calendar or a selected race's full result.
- `/next` — displays the next upcoming race, its UTC start time, and a live Discord countdown.

Driver profile buttons (Race history and Career stats), race calendar pagination, and race-result pagination are only attached and usable in the EFL server. The same information commands remain available in DMs and group DMs without interactive controls; multi-page race information is sent as static pages there.

## Discord application settings

Enable **User Install** in the Discord Developer Portal's Installation settings. The commands declare both Guild Install and User Install support, and allow server, bot-DM, and private-channel contexts. The bot must still be installed in the EFL server for EFL-server-only buttons and pagers to work.

The bot uses Discord global application commands. Newly synced commands may take some time to appear in every context.
