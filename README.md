# EFL Discord Bot

The official Euro Formula League Discord bot.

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

The bot only reads public league data through the Supabase publishable key. It does not need the Supabase service-role key.

## Run locally

```bash
python -m pip install -r requirements.txt
python bot.py
```

## Slash commands

- `/ping` — checks bot connectivity and latency.
- `/botinfo` — displays basic bot status.
- `/driver [user]` — displays an EFL driver's current-season profile. If user is omitted, the command checks the person who ran it. The selected Discord ID must be linked to a driver record in the EFL database. Profile buttons open race history and career statistics.
- `/driv` — displays the current Drivers' Championship standings with linked team emojis.
- `/const` — displays the current Constructors' Championship standings with team emojis.
- `/next` — displays the next upcoming race, its UTC start time, and a live Discord countdown.

The bot uses Discord global application commands. Newly synced commands may take some time to appear in every server.
