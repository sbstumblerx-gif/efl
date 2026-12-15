import json
import logging
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import discord
from discord import app_commands

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
)
log = logging.getLogger("efl-bot")

TOKEN = os.getenv("DISCORD_TOKEN")
if not TOKEN:
    raise RuntimeError("Missing required environment variable: DISCORD_TOKEN")

PORT = int(os.getenv("PORT", "10000"))


class HealthHandler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path not in ("/", "/health"):
            self.send_error(404)
            return

        body = json.dumps({
            "service": "EFL Discord Bot",
            "status": "ok",
        }).encode("utf-8")

        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        log.info("HTTP %s - %s", self.address_string(), format % args)


def start_health_server() -> None:
    server = ThreadingHTTPServer(("0.0.0.0", PORT), HealthHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    log.info("Health server listening on 0.0.0.0:%s", PORT)


intents = discord.Intents.default()
client = discord.Client(intents=intents)
tree = app_commands.CommandTree(client)


@tree.command(name="ping", description="Check whether the EFL bot is online.")
async def ping(interaction: discord.Interaction) -> None:
    await interaction.response.send_message(
        f"🏁 EFL Bot is online! Latency: {round(client.latency * 1000)} ms",
        ephemeral=True,
    )


@tree.command(name="botinfo", description="Show basic information about the EFL bot.")
async def botinfo(interaction: discord.Interaction) -> None:
    embed = discord.Embed(
        title="EFL Discord Bot",
        description="The official EFL Discord bot is running.",
        color=discord.Color.dark_blue(),
    )
    embed.add_field(name="Status", value="🟢 Online", inline=True)
    embed.add_field(name="Latency", value=f"{round(client.latency * 1000)} ms", inline=True)
    await interaction.response.send_message(embed=embed, ephemeral=True)


@client.event
async def on_ready() -> None:
    log.info("Logged in as %s (ID: %s)", client.user, client.user.id if client.user else "unknown")
    try:
        synced = await tree.sync()
        log.info("Synced %s global application command(s)", len(synced))
    except Exception:
        log.exception("Failed to sync application commands")


@client.event
async def on_disconnect() -> None:
    log.warning("Disconnected from Discord")


if __name__ == "__main__":
    start_health_server()
    client.run(TOKEN, log_handler=None)
