#!/usr/bin/env bash
# Installs the /giveaway package into Ballsdex. Run on the Pi: bash install_giveaway.sh
set -e
cd ~/BallsDex-DiscordBot

echo "Backing up the database..."
docker compose exec -T postgres-db pg_dump -U ballsdex ballsdex > ~/backup-before-giveaway-$(date +%F-%H%M).sql

P=extra/bdgiveaway
mkdir -p $P/bdgiveaway/giveaway $P/bdgiveaway/migrations

cat > $P/pyproject.toml <<'EOF'
[project]
name = "bdgiveaway"
version = "1.0.0"
description = "Giveaways for Ballsdex"
EOF

touch $P/bdgiveaway/__init__.py $P/bdgiveaway/migrations/__init__.py

cat > $P/bdgiveaway/apps.py <<'EOF'
from django.apps import AppConfig


class GiveawayConfig(AppConfig):
    name = "bdgiveaway"
    default_auto_field = "django.db.models.BigAutoField"
    dpy_package = "bdgiveaway.giveaway"
EOF

cat > $P/bdgiveaway/models.py <<'EOF'
from django.db import models


class Giveaway(models.Model):
    guild_id = models.BigIntegerField()
    channel_id = models.BigIntegerField()
    message_id = models.BigIntegerField(null=True)
    host_id = models.BigIntegerField()
    title = models.CharField(max_length=100)
    description = models.CharField(max_length=500, blank=True)
    ends_at = models.DateTimeField()
    winners = models.PositiveSmallIntegerField(default=1)
    role_ids = models.JSONField(default=list, blank=True)
    money_min = models.PositiveIntegerField(null=True)
    money_max = models.PositiveIntegerField(null=True)
    ball_id = models.IntegerField(null=True)
    special_id = models.IntegerField(null=True)
    ended = models.BooleanField(default=False)


class Entry(models.Model):
    giveaway = models.ForeignKey(Giveaway, on_delete=models.CASCADE, related_name="entries")
    user_id = models.BigIntegerField()

    class Meta:
        constraints = [models.UniqueConstraint(fields=["giveaway", "user_id"], name="one_entry_each")]
EOF

cat > $P/bdgiveaway/migrations/0001_initial.py <<'EOF'
from django.db import migrations, models


def pk():
    return models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name="ID")


class Migration(migrations.Migration):
    initial = True
    dependencies = []
    operations = [
        migrations.CreateModel(
            name="Giveaway",
            fields=[
                ("id", pk()),
                ("guild_id", models.BigIntegerField()),
                ("channel_id", models.BigIntegerField()),
                ("message_id", models.BigIntegerField(null=True)),
                ("host_id", models.BigIntegerField()),
                ("title", models.CharField(max_length=100)),
                ("description", models.CharField(blank=True, max_length=500)),
                ("ends_at", models.DateTimeField()),
                ("winners", models.PositiveSmallIntegerField(default=1)),
                ("role_ids", models.JSONField(blank=True, default=list)),
                ("money_min", models.PositiveIntegerField(null=True)),
                ("money_max", models.PositiveIntegerField(null=True)),
                ("ball_id", models.IntegerField(null=True)),
                ("special_id", models.IntegerField(null=True)),
                ("ended", models.BooleanField(default=False)),
            ],
        ),
        migrations.CreateModel(
            name="Entry",
            fields=[
                ("id", pk()),
                ("user_id", models.BigIntegerField()),
                (
                    "giveaway",
                    models.ForeignKey(
                        on_delete=models.deletion.CASCADE, related_name="entries", to="bdgiveaway.giveaway"
                    ),
                ),
            ],
        ),
        migrations.AddConstraint(
            model_name="entry",
            constraint=models.UniqueConstraint(fields=("giveaway", "user_id"), name="one_entry_each"),
        ),
    ]
EOF

cat > $P/bdgiveaway/giveaway/__init__.py <<'EOF'
from .cog import GiveawayCog


async def setup(bot):
    await bot.add_cog(GiveawayCog(bot))
EOF

cat > $P/bdgiveaway/giveaway/cog.py <<'EOF'
import logging
import random
import re
from datetime import timedelta

import discord
from discord import app_commands
from discord.ext import commands, tasks
from django.utils import timezone

from bd_models.models import Ball, BallInstance, BlacklistedID, Player, Special

from ..models import Entry, Giveaway

log = logging.getLogger("ballsdex.packages.giveaway")

CURRENCY = "coins"  # change this to your currency's name
UNITS = {"m": 60, "h": 3600, "d": 86400}


def allowed(member, role_ids):
    return not role_ids or any(role.id in role_ids for role in member.roles)


class JoinView(discord.ui.View):
    def __init__(self):
        super().__init__(timeout=None)

    @discord.ui.button(label="Join Giveaway", emoji="🎉", style=discord.ButtonStyle.success, custom_id="bdgiveaway:join")
    async def join(self, interaction: discord.Interaction, button: discord.ui.Button):
        await interaction.response.defer(ephemeral=True)

        async def reply(text):
            await interaction.followup.send(text, ephemeral=True)

        giveaway = await Giveaway.objects.filter(message_id=interaction.message.id, ended=False).afirst()
        if not giveaway or giveaway.ends_at <= timezone.now():
            return await reply("This giveaway has ended.")
        if await BlacklistedID.objects.filter(discord_id=interaction.user.id).aexists():
            return await reply("You can't join giveaways.")
        if not allowed(interaction.user, giveaway.role_ids):
            roles = " or ".join(f"<@&{r}>" for r in giveaway.role_ids)
            return await reply(f"You need {roles} to join.")
        entry, created = await Entry.objects.aget_or_create(giveaway=giveaway, user_id=interaction.user.id)
        if created:
            return await reply("You're in! Press the button again to leave.")
        await entry.adelete()
        await reply("You left the giveaway.")


class GiveawayCog(commands.Cog):
    def __init__(self, bot):
        self.bot = bot

    async def cog_load(self):
        self.bot.add_view(JoinView())
        self.check_ended.start()

    async def cog_unload(self):
        self.check_ended.cancel()

    @app_commands.command(name="giveaway", description="Start a giveaway")
    @app_commands.guild_only()
    @app_commands.default_permissions(manage_guild=True)
    @app_commands.checks.has_permissions(manage_guild=True)
    @app_commands.describe(
        title="Heading, e.g. Random countryball",
        duration="e.g. 30m, 2h or 3d",
        description="Extra message",
        winners="How many winners",
        countryball="Leave empty for a random one",
        special="Special to apply to the countryball",
        money_min="Give currency instead: lowest amount",
        money_max="Highest amount (empty = same as lowest)",
        required_role="Only this role can join",
        required_role_2="Or this role",
        required_role_3="Or this role",
        ping_role="Role to ping",
    )
    async def giveaway(
        self,
        interaction: discord.Interaction,
        title: app_commands.Range[str, 1, 100],
        duration: str,
        description: app_commands.Range[str, 0, 500] = "",
        winners: app_commands.Range[int, 1, 25] = 1,
        countryball: str | None = None,
        special: str | None = None,
        money_min: app_commands.Range[int, 1, 1_000_000] | None = None,
        money_max: app_commands.Range[int, 1, 1_000_000] | None = None,
        required_role: discord.Role | None = None,
        required_role_2: discord.Role | None = None,
        required_role_3: discord.Role | None = None,
        ping_role: discord.Role | None = None,
    ):
        async def fail(text):
            await interaction.response.send_message(text, ephemeral=True)

        match = re.fullmatch(r"(\d{1,4})([mhd])", duration.strip().lower())
        seconds = int(match[1]) * UNITS[match[2]] if match else 0
        if not 60 <= seconds <= 30 * 86400:
            return await fail("Use a duration from 1m to 30d, such as 30m, 2h or 3d.")
        if money_max and not money_min:
            return await fail("Set money_min as well.")
        if money_min and (countryball or special):
            return await fail("Choose currency or a countryball, not both.")
        if money_min and (money_max or money_min) < money_min:
            return await fail("money_max must be at least money_min.")
        ball_id = special_id = None
        if countryball:
            if not countryball.isdigit() or not await Ball.objects.filter(pk=int(countryball)).aexists():
                return await fail("Pick a countryball from the list.")
            ball_id = int(countryball)
        if special:
            if not special.isdigit() or not await Special.objects.filter(pk=int(special)).aexists():
                return await fail("Pick a special from the list.")
            special_id = int(special)

        roles = [r.id for r in (required_role, required_role_2, required_role_3) if r]
        ends_at = timezone.now() + timedelta(seconds=seconds)
        lines = [description, "", "Click the button below to enter", ""] if description else ["Click the button below to enter", ""]
        lines += [f"**Hosted by:** {interaction.user.mention}", f"**Winners:** {winners}"]
        if roles:
            lines.append("**Required:** " + " or ".join(f"<@&{r}>" for r in roles))
        lines += ["", f"Ends: {discord.utils.format_dt(ends_at, 'R')}"]

        content = "🎉 Giveaway 🎉"
        if ping_role:
            content += "\n@everyone" if ping_role.is_default() else f"\n{ping_role.mention}"
        pings = discord.AllowedMentions(
            everyone=bool(ping_role and ping_role.is_default() and interaction.user.guild_permissions.mention_everyone),
            roles=[ping_role] if ping_role else False,
            users=False,
        )
        await interaction.response.defer(ephemeral=True)
        giveaway = await Giveaway.objects.acreate(
            guild_id=interaction.guild_id, channel_id=interaction.channel_id, host_id=interaction.user.id,
            title=title, description=description, ends_at=ends_at, winners=winners, role_ids=roles,
            money_min=money_min, money_max=money_max or money_min, ball_id=ball_id, special_id=special_id,
        )
        try:
            message = await interaction.channel.send(
                content,
                embed=discord.Embed(title=title, description="\n".join(lines), color=discord.Color.green()),
                view=JoinView(),
                allowed_mentions=pings,
            )
        except discord.HTTPException:
            await giveaway.adelete()
            return await interaction.followup.send("I can't post in this channel.", ephemeral=True)
        giveaway.message_id = message.id
        await giveaway.asave(update_fields=["message_id"])
        await interaction.followup.send("Giveaway started.", ephemeral=True)

    @giveaway.autocomplete("countryball")
    async def ball_choices(self, interaction: discord.Interaction, current: str):
        query = Ball.enabled_objects.filter(country__icontains=current).order_by("country")[:25]
        return [app_commands.Choice(name=b.country, value=str(b.pk)) async for b in query]

    @giveaway.autocomplete("special")
    async def special_choices(self, interaction: discord.Interaction, current: str):
        query = Special.objects.filter(name__icontains=current).order_by("name")[:25]
        return [app_commands.Choice(name=s.name, value=str(s.pk)) async for s in query]

    @tasks.loop(seconds=20)
    async def check_ended(self):
        async for giveaway in Giveaway.objects.filter(ended=False, ends_at__lte=timezone.now()):
            # mark first so a giveaway can never pay out twice
            if not await Giveaway.objects.filter(pk=giveaway.pk, ended=False).aupdate(ended=True):
                continue
            try:
                await self.finish(giveaway)
            except Exception:
                log.exception("Giveaway %s failed", giveaway.pk)

    @check_ended.before_loop
    async def before_check(self):
        await self.bot.wait_until_ready()

    async def award(self, giveaway, user_id):
        player, _ = await Player.objects.aget_or_create(discord_id=user_id)
        if giveaway.money_min:
            amount = random.randint(giveaway.money_min, giveaway.money_max)
            await player.add_money(amount)
            return f"{amount:,} {CURRENCY}"
        if giveaway.ball_id:
            ball = await Ball.objects.aget(pk=giveaway.ball_id)
        else:
            balls = [b async for b in Ball.enabled_objects.filter(rarity__gt=0)]
            ball = random.choices(balls, weights=[b.rarity for b in balls])[0]
        special = await Special.objects.aget(pk=giveaway.special_id) if giveaway.special_id else None
        instance = await BallInstance.objects.acreate(
            ball=ball, player=player, special=special, server_id=giveaway.guild_id,
            attack_bonus=random.randint(-20, 20), health_bonus=random.randint(-20, 20),
        )
        name = f"{special.name} {ball.country}" if special else ball.country
        return f"{name} (`#{instance.pk:0X}`)"

    async def finish(self, giveaway):
        guild = self.bot.get_guild(giveaway.guild_id) or await self.bot.fetch_guild(giveaway.guild_id)
        entrants = [e.user_id async for e in Entry.objects.filter(giveaway=giveaway)]
        random.shuffle(entrants)
        results, winner_ids = [], []
        for user_id in entrants:
            if len(winner_ids) >= giveaway.winners:
                break
            try:
                member = await guild.fetch_member(user_id)
            except discord.HTTPException:
                continue
            if not allowed(member, giveaway.role_ids):
                continue
            prize = await self.award(giveaway, user_id)
            winner_ids.append(user_id)
            results.append(f"<@{user_id}>: {prize}")

        if results:
            text = f"Congratulations to the winners of **{giveaway.title}**.\n" + "\n".join(results)
        else:
            text = f"Nobody eligible entered **{giveaway.title}**."
        embed = discord.Embed(title="Giveaway Ended", description=text, color=discord.Color.red())
        channel = self.bot.get_channel(giveaway.channel_id) or await self.bot.fetch_channel(giveaway.channel_id)
        message = await channel.fetch_message(giveaway.message_id)
        await message.edit(embed=embed, view=None)
        if winner_ids:
            mentions = " ".join(f"<@{u}>" for u in winner_ids)
            await message.reply(f"🎉 {mentions} you won **{giveaway.title}**!")
EOF

if ! grep -q 'path = "bdgiveaway"' config/extra.toml 2>/dev/null; then
cat >> config/extra.toml <<'EOF'

[[ballsdex.packages]]
location = "/code/extra/bdgiveaway"
path = "bdgiveaway"
enabled = true
editable = true
EOF
fi

echo "Building (this takes a few minutes)..."
docker compose build
docker compose up -d
docker compose restart proxy
docker compose ps
