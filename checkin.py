import asyncio
import logging
import os
from datetime import datetime, timezone
from typing import Any

import aiohttp
import discord
from discord.ext import tasks

log = logging.getLogger("efl-checkin")
CHECKIN_CHANNEL_ID = 1579282239391404183
SUPABASE_URL = os.getenv('SUPABASE_URL', 'https://pxkbpbwyisdcxffmyzjr.supabase.co').rstrip('/')
SUPABASE_PUBLISHABLE_KEY = os.getenv('SUPABASE_PUBLISHABLE_KEY')
EFL_NOTIFICATION_TOKEN = os.getenv('EFL_NOTIFICATION_TOKEN')
_client: discord.Client | None = None


async def rpc(session: aiohttp.ClientSession, name: str, payload: dict[str, Any]) -> Any:
    if not SUPABASE_PUBLISHABLE_KEY or not EFL_NOTIFICATION_TOKEN:
        raise RuntimeError("Check-in Supabase credentials are not configured")
    headers = {"apikey": SUPABASE_PUBLISHABLE_KEY, "Content-Type": "application/json"}
    async with session.post(f"{SUPABASE_URL}/rest/v1/rpc/{name}", json={"p_token": EFL_NOTIFICATION_TOKEN, **payload}, headers=headers) as response:
        if response.status >= 400:
            raise RuntimeError(f"{name} returned HTTP {response.status}: {(await response.text())[:400]}")
        if response.content_length == 0:
            return None
        return await response.json()


def as_int(value: str) -> int:
    return int(datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc).timestamp())


class CheckInButton(discord.ui.Button):
    def __init__(self, session_id: str, choice: str, label: str, emoji: str, style: discord.ButtonStyle, row: int = 0):
        super().__init__(label=label, emoji=emoji, style=style, custom_id=f"eflcheckin:{session_id}:{choice}", row=row)
        self.session_id = session_id
        self.choice = choice

    async def callback(self, interaction: discord.Interaction) -> None:
        if interaction.guild_id != 1578832432428228771:
            await interaction.response.send_message("Check-in is available only in the EFL Discord server.", ephemeral=True)
            return
        await interaction.response.defer(ephemeral=True, thinking=True)
        try:
            timeout = aiohttp.ClientTimeout(total=15)
            async with aiohttp.ClientSession(timeout=timeout) as session:
                await rpc(session, "efl_checkin_set_vote", {
                    "p_session_id": self.session_id,
                    "p_discord_id": str(interaction.user.id),
                    "p_choice": self.choice,
                })
                snapshot = await rpc(session, "efl_checkin_snapshot", {"p_session_id": self.session_id})
            message = interaction.message
            if message:
                await message.edit(embed=render_embed(snapshot, message.embeds[0].title if message.embeds else "EFL Race Check-In"), view=self.view)
            await interaction.followup.send("Your check-in has been updated.", ephemeral=True)
        except Exception as exc:
            log.warning("Check-in vote failed for Discord user %s: %s", interaction.user.id, exc)
            await interaction.followup.send(str(exc)[:900], ephemeral=True)


class CheckInView(discord.ui.View):
    def __init__(self, session_id: str):
        super().__init__(timeout=None)
        self.add_item(CheckInButton(session_id, "available", "Available", "✅", discord.ButtonStyle.success))
        self.add_item(CheckInButton(session_id, "unavailable", "Unavailable", "❌", discord.ButtonStyle.danger))
        self.add_item(CheckInButton(session_id, "reserve", "Available as reserve", "☑️", discord.ButtonStyle.primary))
        self.add_item(CheckInButton(session_id, "unsure", "Unsure", "❓", discord.ButtonStyle.secondary))


def _driver_line(driver: dict[str, Any]) -> str:
    number = driver.get("number")
    prefix = f"**#{number}** " if number is not None else ""
    ping = f" <@{driver['discord_id']}>" if driver.get("discord_id") else ""
    return f"{prefix}{driver.get('name', 'Unknown')}{ping}"


def render_embed(data: dict[str, Any], title: str) -> discord.Embed:
    is_test = "TEST" in title.upper()
    description = (
        "🧪 **TEST CHECK-IN — NOT A REAL RACE**\n"
        "This is only a practice run. Your vote is non-binding and has no effect on your seat, team, availability, or participation. Try any option freely."
        if is_test else None
    )
    embed = discord.Embed(title=title, description=description, color=discord.Color.orange() if is_test else discord.Color.from_rgb(102, 55, 142))
    for team in data.get("teams", []):
        drivers = team.get("drivers") or []
        lines = [_driver_line(driver) for driver in drivers] or ["*no one yet*"]
        embed.add_field(name=f"{team.get('emoji') or '🏎️'} {team.get('name')} · {len(drivers)}/2", value="\n".join(lines), inline=True)
    reserve = data.get("reserve") or []
    embed.add_field(name=f"🔔 Reserve Drivers · {len(reserve)}", value="\n".join(_driver_line(d) for d in reserve) if reserve else "*no one yet*", inline=False)
    unsure = data.get("unsure") or []
    embed.add_field(name=f"❓ Unsure · {len(unsure)}", value="\n".join(_driver_line(d) for d in unsure) if unsure else "*none*", inline=False)
    unavailable = data.get("unavailable") or []
    embed.add_field(name=f"❌ Not Racing · {len(unavailable)}", value="\n".join(_driver_line(d) for d in unavailable) if unavailable else "*none*", inline=False)
    embed.add_field(name="🟨 Tentative", value=str(data.get("tentative", 0)), inline=True)
    embed.add_field(name="✅ Total Checked In", value=str(data.get("total_checked_in", 0)), inline=True)
    embed.add_field(name="❌ Total Not Racing", value=str(data.get("total_not_racing", 0)), inline=True)
    return embed


async def fetch_channel(client: discord.Client, channel_id: int) -> discord.abc.Messageable | None:
    channel = client.get_channel(channel_id)
    if channel is None:
        try:
            channel = await client.fetch_channel(channel_id)
        except (discord.HTTPException, discord.Forbidden):
            log.exception("Cannot access check-in channel %s", channel_id)
            return None
    return channel if hasattr(channel, "send") else None


async def refresh_open_sessions(client: discord.Client, http: aiohttp.ClientSession) -> None:
    rows = await rpc(http, "efl_checkin_open_sessions", {})
    for row in rows or []:
        if not row.get("message_id"):
            continue
        view = CheckInView(row["session_id"])
        client.add_view(view)
        try:
            channel = await fetch_channel(client, int(row["channel_id"]))
            if channel is None:
                continue
            message = await channel.fetch_message(int(row["message_id"]))
            snapshot = await rpc(http, "efl_checkin_snapshot", {"p_session_id": row["session_id"]})
            title = (
                f"🧪 TEST CHECK-IN · {row['race_name']} · <t:{as_int(row['starts_at'])}:F>"
                if "TEST" in row["race_name"].upper()
                else f"🏁 Round {row['round_number']}: {row['race_name']} {row.get('flag_emoji') or '🏁'} · <t:{as_int(row['starts_at'])}:F>"
            )
            await message.edit(embed=render_embed(snapshot, title), view=view)
        except (discord.NotFound, discord.Forbidden, discord.HTTPException):
            log.exception("Could not restore check-in message for race %s", row["race_id"])


@tasks.loop(seconds=20)
async def checkin_scheduler() -> None:
    client = _client
    if client is None or not client.is_ready() or not EFL_NOTIFICATION_TOKEN:
        return
    timeout = aiohttp.ClientTimeout(total=20)
    async with aiohttp.ClientSession(timeout=timeout) as http:
        try:
            created = await rpc(http, "efl_checkin_create_due", {"p_channel_id": str(CHECKIN_CHANNEL_ID)})
            for row in created or []:
                channel = await fetch_channel(client, int(row.get("channel_id") or CHECKIN_CHANNEL_ID))
                if channel is None:
                    continue
                title = (
                    f"🧪 TEST CHECK-IN · {row['race_name']} · <t:{as_int(row['starts_at'])}:F>"
                    if "TEST" in row["race_name"].upper()
                    else f"🏁 Round {row['round_number']}: {row['race_name']} {row.get('flag_emoji') or '🏁'} · <t:{as_int(row['starts_at'])}:F>"
                )
                session_id = row["session_id"]
                snapshot = await rpc(http, "efl_checkin_snapshot", {"p_session_id": session_id})
                view = CheckInView(session_id)
                message = await channel.send(embed=render_embed(snapshot, title), view=view)
                await rpc(http, "efl_checkin_set_message", {"p_session_id": session_id, "p_message_id": str(message.id)})
                client.add_view(view)
                log.info("Created check-in for race %s", row["race_id"])
            await dispatch_reminders(client, http)
        except Exception:
            log.exception("Check-in scheduler pass failed")


async def dispatch_reminders(client: discord.Client, http: aiohttp.ClientSession) -> None:
    rows = await rpc(http, "efl_checkin_claim_reminders", {})
    for row in rows or []:
        channel = await fetch_channel(client, int(row["channel_id"]))
        if channel is None:
            await rpc(http, "efl_checkin_release_reminder", {"p_session_id": row["session_id"]})
            continue
        old_id = row.get("old_message_id")
        if old_id:
            try:
                old = await channel.fetch_message(int(old_id))
                await old.delete()
            except discord.NotFound:
                pass
            except (discord.Forbidden, discord.HTTPException):
                log.exception("Could not remove previous check-in reminder")
                await rpc(http, "efl_checkin_release_reminder", {"p_session_id": row["session_id"]})
                continue
        ids = row.get("discord_ids") or []
        if not ids:
            continue
        ping_list = " ".join(f"<@{discord_id}>" for discord_id in ids)
        timestamp = as_int(row["starts_at"])
        is_test = "TEST" in row.get("race_name", "").upper()
        content = (
            (f"🧪 **TEST CHECK-IN REMINDER — NOT A REAL RACE:** {ping_list}\n"
             "This is only a practice run. Your vote is non-binding and has no effect on your seat, team, availability, or participation. Try any option freely.\n"
             if is_test else f"**Check-In Reminder:** {ping_list}\n")
            + f"Please check-in within <t:{timestamp}:R> (weekend start: <t:{timestamp}:F>). "
            + "Will you be available for racing or not?"
        )
        try:
            message = await channel.send(content, allowed_mentions=discord.AllowedMentions(users=True, roles=False, everyone=False))
            await rpc(http, "efl_checkin_complete_reminder", {
                "p_session_id": row["session_id"], "p_message_id": str(message.id),
            })
        except Exception:
            log.exception("Could not send check-in reminder for race %s", row["race_id"])
            await rpc(http, "efl_checkin_release_reminder", {"p_session_id": row["session_id"]})


@checkin_scheduler.before_loop
async def before_checkin_scheduler() -> None:
    client = _client
    if client is None:
        return
    await client.wait_until_ready()
    timeout = aiohttp.ClientTimeout(total=20)
    async with aiohttp.ClientSession(timeout=timeout) as http:
        try:
            await refresh_open_sessions(client, http)
        except Exception:
            log.exception("Could not restore persistent check-in views")


def start_checkin_scheduler(client: discord.Client) -> None:
    global _client
    _client = client
    if not checkin_scheduler.is_running():
        checkin_scheduler.start()
