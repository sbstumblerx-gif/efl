import os
import logging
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


client.run(TOKEN, log_handler=None)
