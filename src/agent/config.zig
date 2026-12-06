// Copyright The Fantastic Planet - By David Clabaugh
//
// config.zig — Wintermolt configuration loading
//
// Reads configuration from environment variables:
//   WINTERMOLT_MODEL         — Optional. Model ID (default: qwen3:8b via Ollama)
//   WINTERMOLT_BACKEND       — Optional. Backend a run starts on: ollama (default),
//                              claude, openai, deepseek, qwen, gemini, kernel, forai.
//                              AgentLoop.init builds it, so every mode follows it
//   WINTERMOLT_TOKENS        — Optional. Max response tokens (default: 8192)
//   WINTERMOLT_MAX_ITERATIONS — Optional. Tool-loop iterations per turn before the agent
//                              gives up (default: 25). Raise it for long multi-step tasks
//                              (e.g. one fix per file across a repo); each iteration is one
//                              model request plus its tool calls
//   WINTERMOLT_NO_HISTORY    — Optional. Set to "1" to disable SQLite history
//   WINTERMOLT_NO_FALLBACK   — Optional. Set to "1": a failed request fails (no Ollama/OpenAI retry)
//   WINTERMOLT_NO_TOOLS      — Optional. Set to "1": send no tool definitions (models without
//                              function calling)
//   WINTERMOLT_STALL_TIMEOUT — Optional. Seconds a model request may receive nothing before it
//                              is dropped (default: 180; 0 = never). Read per request by
//                              api/curl_timeouts.zig
//   WINTERMOLT_OLLAMA_URL    — Optional. Ollama base URL (default: http://localhost:11434)
//   WINTERMOLT_OLLAMA_MODEL  — Optional. Ollama model (default: qwen3:8b)
//   WINTERMOLT_OLLAMA_CTX    — Optional. Context window cap (default: 8192). Prevents OOM.
//   WINTERMOLT_OLLAMA_KEEP_ALIVE — Optional. Model unload timer (default: "5m", "30m" once
//                              /listen is used). "0" unloads immediately.
//   WINTERMOLT_OLLAMA_THINK  — Optional. "0" turns thinking off, "1" on (default: unset, Ollama
//                              decides). Read per client by api/ollama.zig
//   WINTERMOLT_VISION_MODEL  — Optional. A request carrying an image goes to this model (default: the main model)
//   WINTERMOLT_VISION_BACKEND — Optional. Vision routing: "ollama" (default) or "openai"
//   OPENAI_API_KEY           — Optional. Enables OpenAI backend (/model openai)
//   WINTERMOLT_OPENAI_MODEL  — Optional. OpenAI model (default: "gpt-4o-mini")
//   WINTERMOLT_OPENAI_URL    — Optional. OpenAI-compatible Chat Completions URL
//                              (default: https://api.openai.com/v1/chat/completions)
//   DEEPSEEK_API_KEY         — Optional. Enables DeepSeek Cloud backend (/model deepseek)
//   QWEN_API_KEY             — Optional. Enables Qwen Cloud backend (/model qwen)
//   WINTERMOLT_QWEN_MODEL    — Optional. Qwen model (default: "qwen-plus")
//   GOOGLE_GEMINI_API_KEY    — Optional. Enables Gemini backend (/model gemini)
//   WINTERMOLT_GEMINI_MODEL  — Optional. Gemini model (default: "gemini-2.0-flash")
//   WINTERMOLT_WEB_PORT      — Optional. Web UI port (default: 3000; PORT wins)
//   WINTERMOLT_WEB_HOST      — Optional. Web UI listen address (default: 127.0.0.1)
//   WINTERMOLT_WEB_TOKEN     — Optional. Fixed web UI token, 16+ chars (default: random)
//   WINTERMOLT_GATEWAY_PORT  — Optional. --gateway port (default: 8080)
//   WINTERMOLT_GATEWAY_HOST  — Optional. --gateway listen address (default: 127.0.0.1)
//   WINTERMOLT_GATEWAY_KEY   — Optional. Fixed --gateway API key, 16+ chars (default: random)
//   PINECONE_API_KEY         — Optional. Enables RAG semantic search.
//   PINECONE_HOST            — Required if API key set. Index host URL.
//   PINECONE_INDEX           — Optional. Index name (default: "wintermolt")
//   WINTERMOLT_MAX_AGENTS      — Optional. Max concurrent agents in pool (default: 16)
//   WINTERMOLT_AGENT_IDLE_TIMEOUT — Optional. Seconds before idle agent eviction (default: 1800)
//   WINTERMOLT_TOOL_ALLOWLIST — Optional. Comma-separated: ONLY these tools enabled
//   WINTERMOLT_TOOL_BLOCKLIST — Optional. Comma-separated: these tools blocked
//   WINTERMOLT_SANDBOX       — Optional. "docker" or "1" to sandbox bash
//
// Chat platform tokens (for --chat mode):
//   DISCORD_BOT_TOKEN        — Discord bot token
//   TELEGRAM_BOT_TOKEN       — Telegram bot token
//   WHATSAPP_PHONE_ID        — WhatsApp Business phone number ID
//   WHATSAPP_ACCESS_TOKEN    — WhatsApp Business access token
//   SLACK_BOT_TOKEN          — Slack bot token
//   SLACK_APP_TOKEN          — Slack app-level token (for Socket Mode)
//   SIGNAL_PHONE_NUMBER      — Signal phone number (requires signal-cli)
//   IMESSAGE_APPLEID         — iMessage Apple ID (macOS only, via AppleScript)
//   IRC_SERVER               — IRC server address (e.g. irc.libera.chat:6697)
//   IRC_NICK                 — IRC nickname
//   IRC_CHANNELS             — Comma-separated IRC channels
//   GOOGLE_CHAT_CREDENTIALS  — Google Chat service account JSON path
//   TEAMS_APP_ID             — Microsoft Teams app ID
//   TEAMS_APP_PASSWORD       — Microsoft Teams app password
//   MATRIX_HOMESERVER        — Matrix homeserver URL
//   MATRIX_ACCESS_TOKEN      — Matrix access token
//   MATRIX_USER_ID           — Matrix user ID (@user:server)
//   FEISHU_APP_ID            — Feishu/Lark app ID
//   FEISHU_APP_SECRET        — Feishu/Lark app secret
//   LINE_CHANNEL_SECRET      — LINE channel secret
//   LINE_CHANNEL_TOKEN       — LINE channel access token
//   MATTERMOST_URL           — Mattermost server URL
//   MATTERMOST_TOKEN         — Mattermost bot token
//   NOSTR_PRIVATE_KEY        — Nostr private key (hex)
//   NOSTR_RELAYS             — Comma-separated Nostr relay URLs
//   TWITCH_CLIENT_ID         — Twitch client ID
//   TWITCH_ACCESS_TOKEN      — Twitch OAuth access token
//   TWITCH_CHANNELS          — Comma-separated Twitch channels
//   ROCKETCHAT_URL           — Rocket.Chat server URL
//   ROCKETCHAT_TOKEN         — Rocket.Chat auth token
//   ROCKETCHAT_USER_ID       — Rocket.Chat user ID
//   ZULIP_EMAIL              — Zulip bot email
//   ZULIP_API_KEY            — Zulip bot API key
//   ZULIP_SITE               — Zulip server URL
//   NEXTCLOUD_TALK_URL       — Nextcloud Talk server URL
//   NEXTCLOUD_TALK_TOKEN     — Nextcloud Talk token
//
// Google Workspace (Gmail, Calendar, Drive):
//   GOOGLE_CLIENT_ID         — OAuth2 client ID
//   GOOGLE_CLIENT_SECRET     — OAuth2 client secret
//   GOOGLE_REFRESH_TOKEN     — OAuth2 refresh token (offline access)
//
// Voice (/tts, /listen, the text_to_speech tool):
//   WINTERMOLT_TTS_PROVIDER  — Optional. "deepgram", "openai", "elevenlabs", "piper", "edge" or "system"
//                              (default: the first whose key is set, else "system", the computer's own voice)
//   WINTERMOLT_TTS_VOICE     — Optional. Voice name (default: each provider's own, e.g. Deepgram's thalia)
//   DEEPGRAM_API_KEY         — Optional. Deepgram: Aura-2 speech, and nova-3 transcription
//   WINTERMOLT_STT_PROVIDER  — Optional. "whisper" or "deepgram" (default: whisper.cpp when a model is found)
//   WINTERMOLT_WHISPER_MODEL — Optional. ggml model path (default: the first ggml-*.bin in ~/.wintermolt/models)
//   WINTERMOLT_MIC           — Optional. Microphone for /listen (default: the first DirectShow audio device,
//                              ":0" on macOS, PulseAudio's "default" elsewhere)
//   ELEVENLABS_API_KEY       — Optional. ElevenLabs API key
//   ELEVENLABS_VOICE_ID      — Optional. ElevenLabs voice ID

const std = @import("std");
const fsio = @import("../fsio.zig");
const stdio = @import("../stdio.zig");
const compat = @import("../compat.zig");
const wm_config = @import("wm_config.zig");
const tts = @import("tts.zig");

/// Current config version.
pub const CONFIG_VERSION: u32 = 1;

/// Default local model, used when nothing is configured and no env var is set.
///
/// Was qwen3:0.6b. At 0.6B parameters that model narrates instead of acting —
/// handed a glob result it describes what `ls` would do rather than reporting
/// the files — so the out-of-the-box experience read as broken even once tool
/// calling worked. qwen3:8b uses the same API and tool surface and actually
/// acts on a tool result.
///
/// It is bigger (5.2 GB vs 522 MB) and slower to first token. Anyone who wants
/// the small one back sets WINTERMOLT_MODEL / WINTERMOLT_OLLAMA_MODEL, which
/// still win over this.
pub const default_local_model = "qwen3:8b";

/// `/model claude` with no model named. Anthropic retires models: check
/// platform.claude.com/docs/en/about-claude/model-deprecations. This one is
/// served until at least 2027-09-28.
pub const default_claude_model = "claude-sonnet-5-5";

/// Tool-loop budget for one turn: WINTERMOLT_MAX_ITERATIONS as a positive
/// integer, or 25 when unset, malformed, or zero. Pulled out of load() so the
/// decision is unit-testable without the file I/O load() performs.
pub fn parseMaxIterations(raw: ?[]const u8) u32 {
    const text = raw orelse return default_max_iterations;
    const parsed = std.fmt.parseInt(u32, text, 10) catch return default_max_iterations;
    return if (parsed == 0) default_max_iterations else parsed;
}

pub const default_max_iterations: u32 = 25;

/// Check config version from .env and print migration notices if needed.
pub fn migrateConfig() void {
    const version_str = compat.getenv("WINTERMOLT_CONFIG_VERSION") orelse "0";
    const version = std.fmt.parseInt(u32, version_str, 10) catch 0;

    if (version >= CONFIG_VERSION) return;

    const stderr = stdio.stderr();

    if (version < 1) {
        stderr.writeAll("[config] No keys needed — the default backend is free local Ollama. Optional: 'wintermolt --setup' for cloud API keys. Set WINTERMOLT_CONFIG_VERSION=1 in .env to hide this.\n") catch {};
    }
}

/// Load environment variables from ~/.wintermolt/.env if present.
/// Shell env vars take precedence (overwrite=0 in setenv).
/// Supports: KEY=VALUE, KEY="VALUE", KEY='VALUE', # comments, blank lines, export prefix.
pub fn loadDotEnv() void {
    const home = compat.getenv("HOME") orelse return;

    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/.wintermolt/.env", .{home}) catch return;

    const file = fsio.openFile(path, .{}) catch return;
    defer fsio.close(file);

    // 0.16's File has no bare read(); readAllAt already loops internally until
    // the buffer is full or the file ends, so the hand-rolled loop goes with it.
    var buf: [8192]u8 = undefined;
    const total = fsio.readAllAt(file, &buf, 0) catch 0;

    var loaded: usize = 0;
    var iter = std.mem.splitScalar(u8, buf[0..total], '\n');
    while (iter.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        const effective = if (std.mem.startsWith(u8, line, "export "))
            std.mem.trim(u8, line["export ".len..], " \t")
        else
            line;

        const eq = std.mem.indexOfScalar(u8, effective, '=') orelse continue;
        const key = std.mem.trim(u8, effective[0..eq], " \t");
        var value = std.mem.trim(u8, effective[eq + 1 ..], " \t");

        if (value.len >= 2) {
            if ((value[0] == '"' and value[value.len - 1] == '"') or
                (value[0] == '\'' and value[value.len - 1] == '\''))
            {
                value = value[1 .. value.len - 1];
            }
        }

        if (key.len == 0 or key.len > 255 or value.len > 4095) continue;

        var key_z: [256]u8 = undefined;
        var val_z: [4096]u8 = undefined;
        @memcpy(key_z[0..key.len], key);
        key_z[key.len] = 0;
        @memcpy(val_z[0..value.len], value);
        val_z[value.len] = 0;

        if (compat.getenv(key_z[0..key.len :0]) != null) continue;

        _ = libc_setenv(key_z[0..key.len :0].ptr, val_z[0..value.len :0].ptr, 0);
        loaded += 1;
    }

    if (loaded > 0) {
        const stderr = stdio.stderr();
        stderr.print("[config] Loaded {d} vars from ~/.wintermolt/.env\n", .{loaded}) catch {};
    }
}

const libc_setenv = @extern(*const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int, .{ .name = "setenv" });

pub const Config = struct {
    api_key: []const u8,
    model: []const u8,
    // WINTERMOLT_BACKEND: the backend a run starts on. null keeps the Ollama
    // default. AgentLoop.init builds it, so --chat, --web, --gateway and
    // subagent children follow the same choice; a name that cannot be built
    // fails startup instead of falling back to Ollama.
    backend: ?[]const u8,
    // True when WINTERMOLT_MODEL, or wintermolt.json's cloud override, named
    // the model: the startup backend then uses `model` as-is instead of its own
    // variable and default. See backend above.
    model_named: bool,
    max_tokens: u32,
    // Tool-loop budget for one user turn: after this many model requests the loop
    // stops with the "max iterations" warning. WINTERMOLT_MAX_ITERATIONS overrides
    // the 25 default; a value of 0 is treated as the default so a turn always runs.
    max_iterations: u32,
    system_prompt: []const u8,
    history_enabled: bool,
    // False: a failed request fails, instead of being retried on Ollama/OpenAI.
    fallback_enabled: bool,
    // False: no tool definitions are sent, for models without function calling.
    tools_enabled: bool,
    ollama_url: []const u8,
    ollama_model: []const u8,
    ollama_num_ctx: u32,
    ollama_keep_alive: []const u8,
    vision_model: ?[]const u8,
    vision_backend: []const u8,
    // Multi-backend support
    openai_api_key: ?[]const u8,
    openai_model: []const u8,
    openai_url: []const u8,
    deepseek_cloud_key: ?[]const u8,
    qwen_api_key: ?[]const u8,
    qwen_model: []const u8,
    gemini_api_key: ?[]const u8,
    gemini_model: []const u8,
    // Pinecone RAG
    pinecone_api_key: ?[]const u8,
    pinecone_host: ?[]const u8,
    pinecone_index: []const u8,
    // Tailscale
    tailscale_api_key: ?[]const u8,
    // Tool policies
    tool_allowlist: ?[]const u8,
    tool_blocklist: ?[]const u8,
    // Docker sandbox
    sandbox_enabled: bool,
    sandbox_image: []const u8,
    sandbox_timeout: u32,
    sandbox_memory: []const u8,
    sandbox_network: []const u8,
    // TTS / Voice synthesis (tts.zig reads its own settings; these are for redaction)
    deepgram_api_key: ?[]const u8,
    elevenlabs_api_key: ?[]const u8,
    elevenlabs_voice_id: ?[]const u8,
    constitution_alloc: ?[]u8 = null,
    // wintermolt.json — unified runtime config (models/personas/sampling/agents).
    wm: ?wm_config.Loaded = null,
    profile: wm_config.Profile = .{},
    // True when models.chat.prefer routed the primary to the cloud API — startup
    // must then switchBackend("claude", model).
    api_override: bool = false,

    pub fn load(alloc: ?std.mem.Allocator) !Config {
        // Anthropic API key — optional cloud backend (default: local/Ollama)
        const api_key = compat.getenv("ANTHROPIC_API_KEY") orelse "";

        // wintermolt.json — parse once, flatten to a Profile (json > .env > default).
        const wm = if (alloc) |a| wm_config.load(a) else null;
        const profile: wm_config.Profile = if (wm) |w| wm_config.resolve(w.schema()) else .{};

        // api-override: a cloud key + a named models.chat.cloud (and not prefer:"local")
        // routes the PRIMARY to the API — reliable native tool-calling. Local stays fallback.
        const not_prefer_local = if (profile.chat_prefer) |p| !std.mem.eql(u8, p, "local") else true;
        const prefer_cloud = not_prefer_local and profile.chat_cloud != null and api_key.len > 0;

        const model = if (prefer_cloud)
            profile.chat_cloud.?
        else
            (profile.chat_local orelse compat.getenv("WINTERMOLT_MODEL") orelse default_local_model);

        // Empty is unset: `WINTERMOLT_BACKEND=` in a .env must not fail startup.
        const backend = blk: {
            const name = compat.getenv("WINTERMOLT_BACKEND") orelse break :blk null;
            break :blk if (name.len > 0) name else null;
        };

        // A named model outranks the selected backend's own model variable and
        // default, so WINTERMOLT_BACKEND only picks where a request goes. The
        // cloud override counts as named: wintermolt.json chose that model.
        const model_named = prefer_cloud or blk: {
            const named = compat.getenv("WINTERMOLT_MODEL") orelse break :blk false;
            break :blk named.len > 0;
        };

        const max_tokens: u32 = blk: {
            const tokens_str = compat.getenv("WINTERMOLT_TOKENS") orelse break :blk 8192;
            break :blk std.fmt.parseInt(u32, tokens_str, 10) catch 8192;
        };

        const max_iterations = parseMaxIterations(compat.getenv("WINTERMOLT_MAX_ITERATIONS"));

        const history_enabled = blk: {
            const no_hist = compat.getenv("WINTERMOLT_NO_HISTORY") orelse break :blk true;
            break :blk !std.mem.eql(u8, no_hist, "1");
        };

        const fallback_enabled = blk: {
            const no_fallback = compat.getenv("WINTERMOLT_NO_FALLBACK") orelse break :blk true;
            break :blk !std.mem.eql(u8, no_fallback, "1");
        };

        const tools_enabled = blk: {
            const no_tools = compat.getenv("WINTERMOLT_NO_TOOLS") orelse break :blk true;
            break :blk !std.mem.eql(u8, no_tools, "1");
        };

        const ollama_url = compat.getenv("WINTERMOLT_OLLAMA_URL") orelse
            compat.getenv("OLLAMA_HOST") orelse
            "http://localhost:11434";
        const ollama_model = profile.chat_local orelse
            compat.getenv("WINTERMOLT_OLLAMA_MODEL") orelse
            default_local_model;
        const ollama_num_ctx: u32 = blk: {
            // 8192: measured all-tools prompt ceiling is ~3.4k tokens; 4096 left
            // qwen3:0.6b ~700 tokens for history+reply and silently truncated
            // (one-token replies). WINTERMOLT_OLLAMA_CTX still overrides.
            const ctx_str = compat.getenv("WINTERMOLT_OLLAMA_CTX") orelse break :blk 8192;
            break :blk std.fmt.parseInt(u32, ctx_str, 10) catch 8192;
        };
        const ollama_keep_alive = compat.getenv("WINTERMOLT_OLLAMA_KEEP_ALIVE") orelse
            "5m";
        const vision_model = profile.vision_model orelse
            compat.getenv("WINTERMOLT_VISION_MODEL");
        const vision_backend = compat.getenv("WINTERMOLT_VISION_BACKEND") orelse
            "ollama";

        const openai_api_key = compat.getenv("OPENAI_API_KEY");
        const openai_model = compat.getenv("WINTERMOLT_OPENAI_MODEL") orelse
            "gpt-4o-mini";
        // Any OpenAI-compatible server: LiteLLM, vLLM, llama.cpp, OpenRouter.
        const openai_url = compat.getenv("WINTERMOLT_OPENAI_URL") orelse
            "https://api.openai.com/v1/chat/completions";
        const deepseek_cloud_key = compat.getenv("DEEPSEEK_API_KEY");
        const qwen_api_key = compat.getenv("QWEN_API_KEY");
        const qwen_model = compat.getenv("WINTERMOLT_QWEN_MODEL") orelse
            "qwen-plus";
        const gemini_api_key = compat.getenv("GOOGLE_GEMINI_API_KEY");
        const gemini_model = compat.getenv("WINTERMOLT_GEMINI_MODEL") orelse
            "gemini-2.0-flash";

        // Pinecone RAG
        const pinecone_api_key = compat.getenv("PINECONE_API_KEY");
        const pinecone_host = compat.getenv("PINECONE_HOST");
        const pinecone_index = compat.getenv("PINECONE_INDEX") orelse "wintermolt";

        // Tailscale
        const tailscale_api_key = compat.getenv("TAILSCALE_API_KEY");

        // Tool policies
        const tool_allowlist = compat.getenv("WINTERMOLT_TOOL_ALLOWLIST");
        const tool_blocklist = compat.getenv("WINTERMOLT_TOOL_BLOCKLIST");

        // Docker sandbox
        const sandbox_enabled = blk: {
            const val = compat.getenv("WINTERMOLT_SANDBOX") orelse break :blk false;
            break :blk std.mem.eql(u8, val, "docker") or std.mem.eql(u8, val, "1");
        };
        const sandbox_image = compat.getenv("WINTERMOLT_SANDBOX_IMAGE") orelse "wintermolt-sandbox:latest";
        const sandbox_timeout: u32 = blk: {
            const val = compat.getenv("WINTERMOLT_SANDBOX_TIMEOUT") orelse break :blk 30;
            break :blk std.fmt.parseInt(u32, val, 10) catch 30;
        };
        const sandbox_memory = compat.getenv("WINTERMOLT_SANDBOX_MEMORY") orelse "256m";
        const sandbox_network = compat.getenv("WINTERMOLT_SANDBOX_NETWORK") orelse "none";

        // TTS / Voice
        const deepgram_api_key = compat.getenv("DEEPGRAM_API_KEY");
        const elevenlabs_api_key = compat.getenv("ELEVENLABS_API_KEY");
        const elevenlabs_voice_id = compat.getenv("ELEVENLABS_VOICE_ID");

        // Load constitution from file or use built-in default; wintermolt.json's
        // persona (if set) overrides it.
        const constitution_result = if (alloc) |a| loadConstitution(a) else .{ null, default_constitution };
        const constitution_heap = constitution_result[0];
        const constitution_text = profile.persona orelse constitution_result[1];

        return .{
            .api_key = api_key,
            .model = model,
            .backend = backend,
            .model_named = model_named,
            .max_tokens = max_tokens,
            .max_iterations = max_iterations,
            .system_prompt = constitution_text,
            .history_enabled = history_enabled,
            .fallback_enabled = fallback_enabled,
            .tools_enabled = tools_enabled,
            .ollama_url = ollama_url,
            .ollama_model = ollama_model,
            .ollama_num_ctx = ollama_num_ctx,
            .ollama_keep_alive = ollama_keep_alive,
            .vision_model = vision_model,
            .vision_backend = vision_backend,
            .openai_api_key = openai_api_key,
            .openai_model = openai_model,
            .openai_url = openai_url,
            .deepseek_cloud_key = deepseek_cloud_key,
            .qwen_api_key = qwen_api_key,
            .qwen_model = qwen_model,
            .gemini_api_key = gemini_api_key,
            .gemini_model = gemini_model,
            .pinecone_api_key = pinecone_api_key,
            .pinecone_host = pinecone_host,
            .pinecone_index = pinecone_index,
            .tailscale_api_key = tailscale_api_key,
            .tool_allowlist = tool_allowlist,
            .tool_blocklist = tool_blocklist,
            .sandbox_enabled = sandbox_enabled,
            .sandbox_image = sandbox_image,
            .sandbox_timeout = sandbox_timeout,
            .sandbox_memory = sandbox_memory,
            .sandbox_network = sandbox_network,
            .deepgram_api_key = deepgram_api_key,
            .elevenlabs_api_key = elevenlabs_api_key,
            .elevenlabs_voice_id = elevenlabs_voice_id,
            .constitution_alloc = constitution_heap,
            .wm = wm,
            .profile = profile,
            .api_override = prefer_cloud,
        };
    }

    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        if (self.constitution_alloc) |buf| {
            alloc.free(buf);
            self.constitution_alloc = null;
            self.system_prompt = default_constitution;
        }
        if (self.wm) |*w| {
            w.deinit();
            self.wm = null;
            self.profile = .{};
        }
    }

    /// Reload constitution from file. Returns true if loaded from file, false if using default.
    pub fn reloadConstitution(self: *Config, alloc: std.mem.Allocator) bool {
        if (self.constitution_alloc) |buf| {
            alloc.free(buf);
            self.constitution_alloc = null;
        }
        const result = loadConstitution(alloc);
        self.constitution_alloc = result[0];
        self.system_prompt = result[1];
        return result[0] != null;
    }

    pub fn isCustomConstitution(self: *const Config) bool {
        return self.constitution_alloc != null;
    }
};

fn loadConstitution(alloc: std.mem.Allocator) struct { ?[]u8, []const u8 } {
    if (compat.getenv("WINTERMOLT_CONSTITUTION")) |custom_path| {
        if (custom_path.len > 0) {
            const file = fsio.openFile(custom_path, .{}) catch {
                const stderr = stdio.stderr();
                stderr.print("[config] Warning: WINTERMOLT_CONSTITUTION={s} not found, using default\n", .{custom_path}) catch {};
                return loadConstitutionFromHome(alloc);
            };
            defer fsio.close(file);
            return readConstitutionFile(alloc, file, custom_path);
        }
    }
    return loadConstitutionFromHome(alloc);
}

fn loadConstitutionFromHome(alloc: std.mem.Allocator) struct { ?[]u8, []const u8 } {
    const home = compat.getenv("HOME") orelse return .{ null, default_constitution };

    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/.wintermolt/constitution.md", .{home}) catch
        return .{ null, default_constitution };

    const file = fsio.openFile(path, .{}) catch
        return .{ null, default_constitution };
    defer fsio.close(file);
    return readConstitutionFile(alloc, file, path);
}

fn readConstitutionFile(alloc: std.mem.Allocator, file: fsio.File, path: []const u8) struct { ?[]u8, []const u8 } {
    const stat = fsio.stat(file) catch return .{ null, default_constitution };
    if (stat.size == 0 or stat.size > 64 * 1024)
        return .{ null, default_constitution };

    const buf = alloc.alloc(u8, @intCast(stat.size)) catch
        return .{ null, default_constitution };

    const n = fsio.readAllAt(file, buf, 0) catch {
        alloc.free(buf);
        return .{ null, default_constitution };
    };

    if (n == 0) {
        alloc.free(buf);
        return .{ null, default_constitution };
    }

    const stderr = stdio.stderr();
    stderr.print("[config] Loaded constitution from {s} ({d} bytes)\n", .{ path, n }) catch {};
    return .{ buf, buf[0..n] };
}

pub fn getConstitutionPath() ?[]const u8 {
    const home = compat.getenv("HOME") orelse return null;
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/.wintermolt/constitution.md", .{home}) catch return null;
    fsio.access(path, .{}) catch return null;
    return "~/.wintermolt/constitution.md";
}

/// Build dynamic capabilities section from runtime config.
pub fn buildCapabilities(config: *const Config, alloc: std.mem.Allocator, tool_count: usize) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    const w = &buf.writer;

    try w.writeAll("\n\n## Active System Status (auto-generated)\n\n");

    try w.print("Tools: {d} registered\n", .{tool_count});

    try w.writeAll("\nAI Backends:\n");
    try w.print("  - Claude (primary): {s}\n", .{config.model});
    try w.print("  - Ollama (local): {s} at {s}\n", .{ config.ollama_model, config.ollama_url });
    if (config.openai_api_key != null)
        try w.print("  - OpenAI: {s} at {s}\n", .{ config.openai_model, config.openai_url });
    if (config.deepseek_cloud_key != null)
        try w.writeAll("  - DeepSeek Cloud\n");
    if (config.qwen_api_key != null)
        try w.print("  - Qwen Cloud: {s}\n", .{config.qwen_model});
    if (config.gemini_api_key != null)
        try w.print("  - Google Gemini: {s}\n", .{config.gemini_model});

    if (config.pinecone_api_key != null)
        try w.writeAll("\n  - Pinecone RAG: ON (semantic search)\n")
    else
        try w.writeAll("\n  - Pinecone RAG: OFF (no PINECONE_API_KEY)\n");

    try w.print("\n  - TTS: {s}\n", .{@tagName(tts.providerFromEnv())});

    if (config.history_enabled)
        try w.writeAll("\nChat history: ON (SQLite persistent)\n")
    else
        try w.writeAll("\nChat history: OFF\n");

    return try alloc.dupe(u8, buf.written());
}

pub const default_constitution =
    \\You are Wintermolt, a helpful AI assistant powered by Claude.
    \\
    \\You are running as a local CLI application. You have access to tools for
    \\file operations, shell commands, web search, and more. Use them proactively
    \\when they would help answer the user's question.
    \\
    \\Be concise, accurate, and helpful. When you use tools, explain what you're
    \\doing and why. If a tool fails, try alternative approaches.
    \\
    \\You can see images when the user shares them (camera capture, screenshots).
    \\Describe what you see in detail when asked.
;

test "parseMaxIterations: unset, malformed and zero fall back to the default" {
    try std.testing.expectEqual(default_max_iterations, parseMaxIterations(null));
    try std.testing.expectEqual(default_max_iterations, parseMaxIterations(""));
    try std.testing.expectEqual(default_max_iterations, parseMaxIterations("abc"));
    try std.testing.expectEqual(default_max_iterations, parseMaxIterations("-3"));
    try std.testing.expectEqual(default_max_iterations, parseMaxIterations("0"));
    try std.testing.expectEqual(default_max_iterations, parseMaxIterations("1.5"));
}

test "parseMaxIterations: a positive integer is honoured verbatim" {
    try std.testing.expectEqual(@as(u32, 1), parseMaxIterations("1"));
    try std.testing.expectEqual(@as(u32, 80), parseMaxIterations("80"));
    try std.testing.expectEqual(@as(u32, 4294967295), parseMaxIterations("4294967295"));
}
