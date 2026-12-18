import "dotenv/config";
import { randomBytes } from "node:crypto";
import {
  Client,
  Events,
  GatewayIntentBits,
  MessageFlags,
  REST,
  Routes,
  SlashCommandBuilder
} from "discord.js";
import { createClient } from "@supabase/supabase-js";
import { isRosOriginActivity } from "./tracking.js";

function requiredEnvironmentValue(name) {
  const value = process.env[name]?.trim();
  if (!value) {
    throw new Error(`Missing required environment variable: ${name}`);
  }
  return value;
}

const botToken = requiredEnvironmentValue("DISCORD_BOT_TOKEN");
const supabaseUrl = requiredEnvironmentValue("SUPABASE_URL");
const serviceRoleKey = requiredEnvironmentValue("SUPABASE_SERVICE_ROLE_KEY");
const trackedGuildIds = new Set(
  requiredEnvironmentValue("DISCORD_GUILD_IDS")
    .split(",")
    .map((id) => id.trim())
    .filter(Boolean)
);

for (const guildId of trackedGuildIds) {
  if (!/^\d{17,20}$/.test(guildId)) {
    throw new Error("DISCORD_GUILD_IDS must contain comma-separated Discord server IDs.");
  }
}

const supabase = createClient(supabaseUrl, serviceRoleKey, {
  auth: { autoRefreshToken: false, persistSession: false }
});
const client = new Client({
  intents: [GatewayIntentBits.Guilds, GatewayIntentBits.GuildPresences]
});
const linkCommand = new SlashCommandBuilder()
  .setName("link")
  .setDescription("Get a one-time code to link your Discord account to your player profile.");

let readyForPresence = false;
let shuttingDown = false;
const pendingPresenceUsers = new Set();
const userSyncs = new Map();

function logError(context, error) {
  console.error(`${context}: ${error instanceof Error ? error.message : String(error)}`);
}

function isPlayingInTrackedGuild(discordUserId) {
  for (const guildId of trackedGuildIds) {
    const guild = client.guilds.cache.get(guildId);
    const presence = guild?.presences.cache.get(discordUserId);
    if (presence && isRosOriginActivity(presence.activities)) return true;
  }
  return false;
}

async function callTrackingRpc(functionName, discordUserId) {
  const { error } = await supabase.rpc(functionName, {
    p_discord_user_id: discordUserId,
    p_game: "ROS ORIGIN"
  });
  if (error) throw new Error(error.message);
}

async function syncPresence(discordUserId) {
  const functionName = isPlayingInTrackedGuild(discordUserId)
    ? "start_discord_game_session"
    : "end_discord_game_session";
  await callTrackingRpc(functionName, discordUserId);
}

function schedulePresenceSync(discordUserId) {
  const previous = userSyncs.get(discordUserId) || Promise.resolve();
  const next = previous
    .then(() => syncPresence(discordUserId))
    .catch((error) => logError(`Could not sync presence for ${discordUserId}`, error))
    .finally(() => {
      if (userSyncs.get(discordUserId) === next) userSyncs.delete(discordUserId);
    });
  userSyncs.set(discordUserId, next);
}

async function createLinkCode(interaction) {
  if (!interaction.inGuild() || !trackedGuildIds.has(interaction.guildId)) {
    await interaction.reply({
      content: "Account linking is available only in a monitored AEGIS community server.",
      flags: MessageFlags.Ephemeral
    });
    return;
  }

  const code = randomBytes(24).toString("hex");
  const expiresAt = new Date(Date.now() + 10 * 60 * 1000).toISOString();
  const { error } = await supabase
    .from("discord_link_codes")
    .delete()
    .lte("expires_at", new Date().toISOString());
  if (error) throw new Error(error.message);

  const { error: insertError } = await supabase
    .from("discord_link_codes")
    .insert({
      code,
      discord_user_id: interaction.user.id,
      expires_at: expiresAt
    });
  if (insertError) throw new Error(insertError.message);

  await interaction.reply({
    content: `Your one-time link code is \`${code}\`. Enter it in your player profile within 10 minutes. Do not share it with anyone.`,
    flags: MessageFlags.Ephemeral
  });
}

async function registerGuildCommands(applicationId) {
  const rest = new REST({ version: "10" }).setToken(botToken);
  const missingGuildIds = [...trackedGuildIds].filter((guildId) => !client.guilds.cache.has(guildId));
  if (missingGuildIds.length) {
    throw new Error(`The bot is not in configured Discord server(s): ${missingGuildIds.join(", ")}.`);
  }

  for (const guildId of trackedGuildIds) {
    await rest.put(Routes.applicationGuildCommands(applicationId, guildId), {
      body: [linkCommand.toJSON()]
    });
  }
}

async function reconcilePresenceOnStartup(applicationId) {
  await registerGuildCommands(applicationId);

  const { error: resetError } = await supabase.rpc("reset_discord_game_sessions");
  if (resetError) throw new Error(resetError.message);

  const currentlyPlaying = new Set();
  for (const guildId of trackedGuildIds) {
    const guild = client.guilds.cache.get(guildId);
    if (!guild) continue;

    for (const presence of guild.presences.cache.values()) {
      if (!presence.user?.bot && isRosOriginActivity(presence.activities)) {
        currentlyPlaying.add(presence.userId);
      }
    }
  }

  for (const discordUserId of currentlyPlaying) {
    await callTrackingRpc("start_discord_game_session", discordUserId);
  }

  readyForPresence = true;
  for (const discordUserId of pendingPresenceUsers) {
    schedulePresenceSync(discordUserId);
  }
  pendingPresenceUsers.clear();
  console.log(`Presence tracking ready for ${currentlyPlaying.size} active ROS Origin player(s).`);
  setInterval(() => {
    void reconcileCachedPresence().catch((error) => {
      logError("Could not reconcile cached Discord presence", error);
    });
  }, 60_000);
}

async function reconcileCachedPresence() {
  const { data: activeSessions, error } = await supabase.rpc("get_active_discord_game_users");
  if (error) throw new Error(error.message);

  const discordUserIds = new Set((activeSessions || []).map((session) => session.discord_user_id));
  for (const guildId of trackedGuildIds) {
    const guild = client.guilds.cache.get(guildId);
    if (!guild) continue;
    for (const presence of guild.presences.cache.values()) {
      if (!presence.user?.bot && isRosOriginActivity(presence.activities)) {
        discordUserIds.add(presence.userId);
      }
    }
  }

  for (const discordUserId of discordUserIds) {
    schedulePresenceSync(discordUserId);
  }
}

client.on(Events.PresenceUpdate, (_oldPresence, presence) => {
  if (!presence || !trackedGuildIds.has(presence.guild?.id)) return;
  if (presence.user?.bot) return;

  if (!readyForPresence) {
    pendingPresenceUsers.add(presence.userId);
    return;
  }
  schedulePresenceSync(presence.userId);
});

client.on(Events.InteractionCreate, (interaction) => {
  if (!interaction.isChatInputCommand() || interaction.commandName !== "link") return;
  void createLinkCode(interaction).catch(async (error) => {
    logError("Could not create Discord link code", error);
    if (!interaction.replied && !interaction.deferred) {
      await interaction.reply({
        content: "Could not create a link code. Please try again later.",
        flags: MessageFlags.Ephemeral
      });
    }
  });
});

client.once(Events.ClientReady, (readyClient) => {
  void reconcilePresenceOnStartup(readyClient.application.id).catch((error) => {
    logError("Could not initialize Discord presence tracking", error);
    process.exitCode = 1;
    client.destroy();
  });
});

client.on(Events.Error, (error) => logError("Discord client error", error));

async function shutdown(signal) {
  if (shuttingDown) return;
  shuttingDown = true;
  console.log(`Received ${signal}; closing active tracked sessions.`);
  const { error } = await supabase.rpc("reset_discord_game_sessions");
  if (error) logError("Could not close active sessions during shutdown", error);
  client.destroy();
  process.exit(0);
}

process.once("SIGINT", () => void shutdown("SIGINT"));
process.once("SIGTERM", () => void shutdown("SIGTERM"));

client.login(botToken).catch((error) => {
  logError("Could not log in to Discord", error);
  process.exitCode = 1;
});
