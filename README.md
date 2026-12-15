# EFL Discord Bot

Initial always-on Discord bot for EFL.

## Requirements

- Python 3.11+
- A Discord application and bot token
- A Render Background Worker connected to this repository

## Environment variables

Set `DISCORD_TOKEN` in Render Environment. Never commit the token to GitHub.

## Run locally

```bash
python -m pip install -r requirements.txt
python bot.py
```

## Initial commands

- `/ping` — checks bot connectivity and latency.
- `/botinfo` — displays basic bot status.

The bot uses Discord global application commands. Newly synced commands may take some time to appear in every server.
