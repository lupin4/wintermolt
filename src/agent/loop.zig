// Copyright The Fantastic Planet - By David Clabaugh
//
// loop.zig — Wintermolt agentic loop
//
// Core agent loop: user message → send to AI backend → execute tools → repeat.
// Supports multi-backend (Claude, Ollama, OpenAI-compatible) with automatic
// fallback when the primary backend fails.
//
// Stripped from Wintermolt: no router/triage, no cortex, no hippocampus,
// no RL, no council/debate, no compressor, no dreamer, no forKernels.

const std = @import("std");
const fsio = @import("../fsio.zig");
const stdio = @import("../stdio.zig");
const compat = @import("../compat.zig");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;

// Core imports (self-contained, no proprietary deps)
const client_mod = @import("../api/client.zig");
const protocol = @import("../api/protocol.zig");
const sse = @import("../api/sse.zig");
const ollama_mod = @import("../api/ollama.zig");
const deepseek_mod = @import("../api/deepseek.zig");
const kernel_mod = @import("../api/kernel.zig");
const forai_mod = @import("../api/forai.zig");
const history_mod = @import("history.zig");
const tools = @import("tools.zig");
const tool_status = @import("tool_status.zig");
const config_mod = @import("config.zig");
const storage_mod = @import("storage.zig");
const rag_mod = @import("rag.zig");
const skill_loader = @import("skill_loader.zig");
const redact = @import("redact.zig");
const scheduler_mod = @import("scheduler.zig");
const camera_tool = @import("../tools/camera.zig");
const workspace = @import("workspace.zig");
const skill_md = @import("skill_md.zig");
const control = @import("control.zig");
const usage = @import("usage.zig");
const prices = @import("../api/prices.zig");

// Output leak guard (redact.zig): per-reply redactor + inner callback at module
// scope (TextCallback carries no userdata). Replies are sequential per process.
var g_redactor: ?redact.Redactor = null;
var g_inner_cb: ?sse.TextCallback = null;

// processInputCapture's buffer, for captureText, at module scope for the same
// reason. Its allocator is the agent's, which every caller's buffer shares.
var g_capture: ?*ArrayList(u8) = null;
var g_capture_alloc: ?Allocator = null;

pub const Backend = union(enum) {
    claude: client_mod.Client,
    ollama: ollama_mod.OllamaClient,
    openai: deepseek_mod.DeepSeekClient,
    kernel: kernel_mod.KernelClient,
    forai: forai_mod.ForAIClient,

    /// The name its answers and usage rows carry: an OpenAI-compatible
    /// backend's label (deepseek, qwen, gemini), else the backend.
    pub fn stamp(self: Backend) []const u8 {
        return switch (self) {
            .openai => |o| o.label,
            else => @tagName(self),
        };
    }
};

pub const AgentLoop = struct {
    alloc: Allocator,
    backend: Backend,
    history: history_mod.History,
    config: *config_mod.Config,
    storage: ?storage_mod.Storage,
    rag: ?rag_mod.RagClient,
    skill_registry: ?skill_loader.SkillRegistry,
    scheduler: ?scheduler_mod.Scheduler,
    system_prompt: []const u8,

    // Conversation tracking
    conversation_id: ?[]const u8,
    message_sequence: u32,
    tool_errors_this_turn: u32,
    last_message_ts: i64,
    /// The last processInput gave up without an answer: every backend failed,
    /// or the retry after compacting did. The error is already on stderr; `-e`
    /// turns this into its exit status, the only thing a script can check.
    turn_failed: bool = false,
    /// Why, when turn_failed: an error name, or Claude's refusal, for a caller
    /// with no stderr (--web).
    turn_error: []const u8 = "",

    /// The local CLI or the owner's main DM session: MEMORY.md is in its
    /// prompt. --chat clears it for groups and per-peer DM sessions.
    private: bool = true,

    // Subagent hierarchy
    depth: u8, // 0 = root agent, >0 = subagent
    subagent_manager: ?*anyopaque, // *subagent_mod.SubagentManager (opaque to avoid circular dep)

    // Streaming/bridge callbacks (for chat bridge and web UI)
    capture_buf: ?*ArrayList(u8),
    voice_callback: ?*const fn ([]const u8) void,
    voice_start_callback: ?*const fn () void,
    stream_callback: ?sse.TextCallback,
    tool_start_callback: ?*const fn ([]const u8, []const u8) void,
    tool_done_callback: ?*const fn ([]const u8, bool) void,
    perspective_callback: ?*const fn ([]const u8) void,
    web_message_id: ?[]const u8,

    /// The tools this conversation has been offered (tools.StickySet); it
    /// only grows, so the prompt cache survives from turn to turn.
    sticky_tools: tools.StickySet = .{},

    /// /think for this session; null leaves each backend to its default.
    think: ?protocol.ThinkLevel = null,
    /// The usage table's session key (sessionKey); owned.
    session_key_owned: ?[]u8 = null,
    /// A subagent's parent conversation (borrowed); rows use it in place of
    /// conversation_id.
    usage_conversation_id: ?[]const u8 = null,
    session_totals: usage.Totals = .{},
    last_call: usage.LastCall = .{},
    /// Where chat's reader thread reads /status and /context (chat only).
    usage_board: ?*usage.Board = null,
    /// Who answered the last call (borrowed: literals and config- or
    /// client-owned names, as Response stamps them).
    last_backend: []const u8 = "",
    last_model: []const u8 = "",

    /// A voice conversation pauses between turns, so keep a local model loaded
    /// 30 minutes rather than Ollama's 5 (unless WINTERMOLT_OLLAMA_KEEP_ALIVE
    /// says otherwise), and start loading it now so the reply never waits for
    /// the load. /listen calls this before recording.
    pub fn warmForVoice(self: *AgentLoop) void {
        if (compat.getenv("WINTERMOLT_OLLAMA_KEEP_ALIVE") == null) self.config.ollama_keep_alive = "30m";
        switch (self.backend) {
            .ollama => |*o| {
                o.keep_alive = self.config.ollama_keep_alive;
                o.preloadInBackground();
            },
            else => {},
        }
    }

    pub fn init(alloc: Allocator, config: *config_mod.Config) !AgentLoop {
        const stderr = stdio.stderr();

        // Initialize backend — Ollama is the default (no API key required)
        const backend: Backend = .{ .ollama = ollama_mod.OllamaClient.initWithOptions(
            alloc,
            config.ollama_url,
            config.model,
            config.ollama_num_ctx,
            config.ollama_keep_alive,
        ) };

        // Initialize history
        var history = history_mod.History.init(alloc);

        // Initialize SQLite storage
        var storage: ?storage_mod.Storage = null;
        if (config.history_enabled) {
            storage = storage_mod.Storage.init(alloc) catch |e| blk: {
                stderr.print("[storage] Init failed: {s}\n", .{@errorName(e)}) catch {};
                break :blk null;
            };
        }

        // Initialize Pinecone RAG client if configured
        var rag: ?rag_mod.RagClient = null;
        if (config.pinecone_api_key) |pk| {
            if (config.pinecone_host) |ph| {
                rag = rag_mod.RagClient.init(alloc, pk, ph);
                const log = stdio.stderr();
                log.writeAll("[rag] Pinecone RAG enabled\n") catch {};
            }
        }

        // Build system prompt with capabilities
        const capabilities = config_mod.buildCapabilities(
            config,
            alloc,
            tools.getDefinitions().len,
        ) catch "";

        var system_prompt_buf: ArrayList(u8) = .empty;
        system_prompt_buf.appendSlice(alloc, config.system_prompt) catch {};
        if (capabilities.len > 0) {
            system_prompt_buf.appendSlice(alloc, capabilities) catch {};
            alloc.free(capabilities);
        }
        // Tell history about overhead so it can manage context window
        history.setOverhead(system_prompt_buf.items.len, tools.getDefinitions().len * 200, config.max_tokens);

        // Initialize skill loader
        var skill_registry: ?skill_loader.SkillRegistry = null;
        skill_registry = skill_loader.SkillRegistry.init(alloc);
        skill_registry.?.loadFromDirectories();

        // Initialize scheduler (SQLite-persisted cron jobs)
        var scheduler: ?scheduler_mod.Scheduler = null;
        scheduler = scheduler_mod.Scheduler.init(alloc) catch |e| blk: {
            stderr.print("[scheduler] Init failed: {s}\n", .{@errorName(e)}) catch {};
            break :blk null;
        };

        // NOTE: do NOT pass pointers to the locals above into tools.set*()
        // here — init returns by value, so those pointers would dangle.
        // Callers must invoke bindTools() once the AgentLoop has its final
        // address; processInput() also re-binds on every call.

        // Set tool policies from config
        tools.setPolicy(config.tool_allowlist, config.tool_blocklist);

        var agent: AgentLoop = .{
            .alloc = alloc,
            .backend = backend,
            .history = history,
            .config = config,
            .storage = storage,
            .rag = rag,
            .skill_registry = skill_registry,
            .scheduler = scheduler,
            .system_prompt = system_prompt_buf.items,
            .conversation_id = null,
            .message_sequence = 0,
            .tool_errors_this_turn = 0,
            .last_message_ts = 0,
            .depth = 0,
            .subagent_manager = null,
            .capture_buf = null,
            .voice_callback = null,
            .voice_start_callback = null,
            .stream_callback = null,
            .tool_start_callback = null,
            .tool_done_callback = null,
            .perspective_callback = null,
            .web_message_id = null,
        };

        // WINTERMOLT_BACKEND: build the named backend here rather than in
        // main(), so every loop follows the choice. The --chat pool
        // (agent/pool.zig) and subagent children (spawnSubagent) call this init
        // too, and used to start on Ollama whatever the run had been asked for.
        // The variable is an explicit request, so a backend that cannot be
        // built fails the run instead of answering from Ollama: main() turns
        // the error into exit status 1 before the first request.
        if (config.backend) |backend_name| {
            agent.switchBackend(backend_name, if (config.model_named) config.model else null) catch {
                return error.BackendUnavailable;
            };
        }

        return agent;
    }

    pub fn deinit(self: *AgentLoop) void {
        // Drain backend resources before any global destructors run.
        // Critical for the kernel backend: llama.cpp asserts
        // [rsets->data count] == 0 in ggml-metal's static destructor.
        switch (self.backend) {
            .kernel => |*k| k.deinit(),
            .forai => |*f| f.deinit(),
            else => {},
        }
        if (self.scheduler) |*s| s.deinit();
        if (self.storage) |*s| s.deinit();
        if (self.session_key_owned) |k| self.alloc.free(k);
    }

    /// The chat session key, or "repl" for the terminal.
    pub fn sessionKey(self: *const AgentLoop) []const u8 {
        return self.session_key_owned orelse "repl";
    }

    pub fn setSessionKey(self: *AgentLoop, key: []const u8) !void {
        const owned = try self.alloc.dupe(u8, key);
        if (self.session_key_owned) |old| self.alloc.free(old);
        self.session_key_owned = owned;
    }

    /// What /status and /context show for this agent.
    pub fn snapshot(self: *const AgentLoop) usage.Snapshot {
        var s: usage.Snapshot = .{ .think = self.think, .totals = self.session_totals, .last = self.last_call };
        const info = self.getBackendInfo();
        // stamp, not info.name: a fallback is a name differing from what answers carry.
        s.setStrings(self.backend.stamp(), info.model, self.usage_conversation_id orelse self.conversation_id);
        s.setAnswered(self.last_backend, self.last_model);
        return s;
    }

    /// /think: store the level for this session and give it to the live backend.
    /// switchBackend re-applies it, so it follows /model.
    pub fn setThink(self: *AgentLoop, level: ?protocol.ThinkLevel) usage.ThinkReply {
        self.think = level;
        switch (self.backend) {
            .claude => |*c| {
                c.think = level;
                c.thought_while_off = false; // learned again under the new level
            },
            .openai => |*o| o.reasoning_effort = level,
            .ollama => |*o| o.think = if (level) |l| l != .off else ollama_mod.parseThink(compat.getenv("WINTERMOLT_OLLAMA_THINK")),
            .kernel, .forai => {},
        }
        if (self.usage_board) |b| b.publish(self.sessionKey(), self.snapshot());
        return self.thinkReply();
    }

    /// What the live backend does with the current /think level.
    pub fn thinkReply(self: *const AgentLoop) usage.ThinkReply {
        const off = if (self.think) |l| l == .off else false;
        return switch (self.backend) {
            .claude => |c| switch (protocol.claudeThinkForm(c.model)) {
                .none => .model_does_not_think,
                .adaptive => if (off and protocol.claudeThinking(c.model, .off, false).kind == .none) .applied_may_still_think else .applied,
                .budget => .applied,
            },
            .openai, .ollama => .applied,
            .kernel, .forai => .backend_takes_none,
        };
    }

    /// A new conversation starts its counts from zero.
    fn resetUsage(self: *AgentLoop) void {
        self.session_totals = .{};
        self.last_call = .{};
        self.last_backend = "";
        self.last_model = "";
        if (self.usage_board) |b| b.publish(self.sessionKey(), self.snapshot());
    }

    /// Re-bind the tools module's global pointers to this agent's state.
    /// Must be called after init() once the AgentLoop has its final address
    /// (init returns by value, so pointers taken during init would dangle).
    /// processInput() calls this on every turn, which also keeps the globals
    /// correct when multiple AgentLoops (pool/subagents) share the process.
    pub fn bindTools(self: *AgentLoop) void {
        tools.setSkillRegistry(if (self.skill_registry) |*reg| reg else null);
        tools.setScheduler(if (self.scheduler) |*s| s else null);
        tools.setStorage(if (self.storage) |*s| s else null);
        tools.setRag(if (self.rag) |*r| r else null);
    }

    /// Start a new conversation (creates ID for SQLite persistence).
    pub fn startConversation(self: *AgentLoop) void {
        if (self.storage) |*s| {
            self.conversation_id = s.createConversation("repl", null, null, self.config.model) catch null;
            self.message_sequence = 0;
        }
    }

    /// Tick the scheduler — called from REPL loop to execute due jobs.
    pub fn tickScheduler(self: *AgentLoop) ?[]u8 {
        if (self.scheduler) |*sched| {
            return sched.tick(self.alloc) catch null;
        }
        return null;
    }

    /// Replace the history with these turns, as if they had been said here.
    pub fn loadTurns(self: *AgentLoop, turns: []const storage_mod.Turn) !void {
        self.history.deinit();
        self.history = history_mod.History.init(self.alloc);
        for (turns) |t| {
            var m = protocol.Message{ .role = t.role };
            defer m.content.deinit(self.alloc);
            try m.content.append(self.alloc, .{ .text = t.text });
            try self.history.addMessage(m); // copies
        }
    }

    /// Continue a saved conversation: its text comes back into the history
    /// (storage.textTurns) and what follows is saved under the same id.
    pub fn resumeConversation(self: *AgentLoop, conv_id: []const u8) !void {
        const s = if (self.storage) |*s| s else return error.NoHistory;
        const saved = try s.loadConversation(conv_id);
        defer s.freeMessages(saved);
        if (saved.len == 0) return error.ConversationNotFound;
        const turns = try storage_mod.textTurns(self.alloc, saved);
        defer storage_mod.freeTurns(self.alloc, turns);
        try self.loadTurns(turns);
        self.sticky_tools.clear();
        self.conversation_id = try s.alloc.dupe(u8, conv_id);
        self.message_sequence = @intCast(saved[saved.len - 1].sequence_num + 1);
        self.resetUsage();
    }

    /// Archive current conversation and reset history.
    pub fn archiveAndReset(self: *AgentLoop) void {
        self.history.deinit();
        self.history = history_mod.History.init(self.alloc);
        self.sticky_tools.clear();
        self.startConversation();
        self.message_sequence = 0;
        self.resetUsage();
    }

    /// Process a user input message through the agentic loop.
    pub fn processInput(self: *AgentLoop, user_text: []const u8) !void {
        return self.processInputImage(user_text, null);
    }

    /// processInput with an image attached to the user turn (/image, /look, /screenshot).
    pub fn processInputImage(self: *AgentLoop, user_text: []const u8, image: ?protocol.ImageSource) !void {
        const stdout = stdio.stdout();
        const stderr = stdio.stderr();

        // Re-bind tools-module globals to THIS agent (pool/subagents share them)
        self.bindTools();

        // Add user message to history; addMessage copies the blocks it is given
        if (image) |img| {
            var msg = protocol.Message{ .role = .user };
            defer msg.deinit(self.alloc);
            try msg.content.append(self.alloc, .{ .image = img });
            try msg.content.append(self.alloc, .{ .text = user_text });
            try self.history.addMessage(msg);
        } else try self.history.addUserMessage(user_text);

        // Persist user message
        if (self.storage) |*s| {
            if (self.conversation_id) |conv_id| {
                s.saveMessage(conv_id, "user", self.message_sequence, &.{.{ .text = user_text }}) catch {};
                // Named by its first message (updateTitle never renames one), so History is not a list of "Untitled".
                if (self.message_sequence == 0) s.updateTitle(conv_id, user_text) catch {};
                self.message_sequence += 1;
            }
        }

        // RAG: index user message (fire-and-forget, never blocks)
        if (self.rag) |*rag| {
            if (self.conversation_id) |conv_id| {
                const ts = fsio.timestamp();
                rag.indexMessage(conv_id, "user", self.message_sequence -| 1, user_text, "repl", ts) catch {};
            }
        }

        self.last_message_ts = fsio.milliTimestamp();
        self.tool_errors_this_turn = 0;
        self.turn_failed = false;
        self.turn_error = "";

        // Wire subagent manager into tools module for spawn_agent tool
        if (self.subagent_manager) |mgr_opaque| {
            const subagent_mod = @import("subagent.zig");
            const mgr: *subagent_mod.SubagentManager = @ptrCast(@alignCast(mgr_opaque));
            tools.setSubagentManager(mgr, self.depth);
            mgr.parent = .{
                .conversation_id = self.usage_conversation_id orelse self.conversation_id,
                .session_key = self.sessionKey(),
                .think = self.think,
                .totals = &self.session_totals,
            };
        }
        defer tools.setSubagentManager(null, 0);

        // Get relevant tool definitions based on user message. None at all with
        // WINTERMOLT_NO_TOOLS=1: a model without function calling refuses any
        // request that declares tools, and every client omits the field when
        // the list is empty.
        const relevant_tools: []const protocol.ToolDefinition = if (self.config.tools_enabled)
            tools.getStickyDefinitions(&self.sticky_tools, user_text, image != null)
        else
            &.{};

        // The workspace files are read every turn, as OpenClaw does, so an
        // edit counts from the next one (workspace.zig).
        const scope: workspace.Scope = if (self.depth > 0) .subagent else if (self.private) .private else .shared;
        const project = workspace.load(self.alloc, scope) catch try self.alloc.dupe(u8, "");
        defer self.alloc.free(project);
        const skills_md = skill_md.load(self.alloc) catch try self.alloc.dupe(u8, "");
        defer self.alloc.free(skills_md);
        const system_prompt = try std.mem.concat(self.alloc, u8, &.{ self.system_prompt, project, skills_md });
        defer self.alloc.free(system_prompt);
        self.history.setOverhead(system_prompt.len, relevant_tools.len * 200, self.config.max_tokens);

        var iteration: usize = 0;
        var asked_again = false;
        const max_iterations: usize = @max(1, self.config.max_iterations);
        while (iteration < max_iterations) : (iteration += 1) {
            if (control.stopRequested()) return self.stopTurn();
            // Fire voice start callback on first iteration
            if (iteration == 0) {
                if (self.voice_start_callback) |cb| cb();
            }

            // Send to backend (streaming)
            const text_cb: ?sse.TextCallback = if (self.stream_callback) |cb| cb else if (self.capture_buf != null) &captureText else &printText;

            var response = self.sendToBackend(
                system_prompt,
                self.history.getMessages(),
                text_cb,
                relevant_tools,
            ) catch |e| {
                if (control.stopRequested()) return self.stopTurn();
                if (e == error.ContextOverflow) {
                    try stderr.writeAll("\n[Context pressure] Compacting history...\n");
                    self.history.emergencyCompact();
                    var retry_resp = self.sendToBackend(
                        system_prompt,
                        self.history.getMessages(),
                        text_cb,
                        relevant_tools,
                    ) catch |e2| {
                        self.turn_failed = true;
                        self.turn_error = @errorName(e2);
                        try stderr.print("\n[Error] Retry failed: {s}\n", .{@errorName(e2)});
                        return;
                    };
                    defer retry_resp.deinit();
                    try stdout.writeByte('\n');
                    if (retry_resp.stop_reason == .refusal) return self.refuseTurn(&retry_resp);
                    try self.history.addAssistantResponse(&retry_resp);
                    self.history.evictImages();
                    if (self.storage) |*s| {
                        if (self.conversation_id) |conv_id| {
                            s.saveMessage(conv_id, "assistant", self.message_sequence, retry_resp.content.items) catch {};
                            self.message_sequence += 1;
                        }
                    }
                    switch (retry_resp.stop_reason) {
                        .end_turn, .max_tokens, .stop_sequence => return,
                        .tool_use => {
                            try self.executeTools(&retry_resp, stdout);
                            continue;
                        },
                        .refusal, .unknown => return,
                    }
                }
                self.turn_failed = true;
                self.turn_error = @errorName(e);
                try stderr.print("\n[Error] API call failed: {s}\n", .{@errorName(e)});
                return;
            };
            defer response.deinit();

            try stdout.writeByte('\n');

            if (response.stop_reason == .refusal) return self.refuseTurn(&response);

            // A reply with no text and no tool call (qwen3 can spend its whole
            // turn thinking, e.g. over a skill it means to use) printed nothing
            // and exited 0. Ask once more; a second empty reply fails the turn.
            if (isEmptyReply(&response)) {
                if (!asked_again) {
                    asked_again = true;
                    try stderr.writeAll("[model] Empty reply; asking again\n");
                    continue;
                }
                self.turn_failed = true;
                self.turn_error = "EmptyReply";
                try stderr.writeAll("[Error] The model returned an empty reply twice\n");
                return;
            }

            // Add assistant response to history
            try self.history.addAssistantResponse(&response);

            // Evict base64 images from history — Claude has seen them,
            // no need to resend ~300KB per image on every subsequent turn.
            self.history.evictImages();

            // Persist
            if (self.storage) |*s| {
                if (self.conversation_id) |conv_id| {
                    s.saveMessage(conv_id, "assistant", self.message_sequence, response.content.items) catch {};
                    self.message_sequence += 1;
                }
            }

            // RAG: index assistant response (fire-and-forget)
            if (self.rag) |*rag| {
                if (self.conversation_id) |conv_id| {
                    for (response.content.items) |rblock| {
                        switch (rblock) {
                            .text => |text| {
                                if (text.len > 0) {
                                    const ts = fsio.timestamp();
                                    rag.indexMessage(conv_id, "assistant", self.message_sequence -| 1, text, "repl", ts) catch {};
                                }
                            },
                            else => {},
                        }
                    }
                }
            }

            // Check stop reason
            switch (response.stop_reason) {
                .end_turn, .max_tokens, .stop_sequence => {
                    // Done — notify voice callback. TTS is a secondary egress
                    // that re-reads response.content directly (not text_cb), so
                    // it must be redacted independently: speaking a key leaks it
                    // just as printing it does. (port of Wintermute leak-guard)
                    if (self.voice_callback) |cb| {
                        for (response.content.items) |block| {
                            switch (block) {
                                .text => |text| {
                                    if (text.len > 0) {
                                        if (redactOneShot(self.alloc, self.config, text)) |red| {
                                            defer self.alloc.free(red);
                                            if (red.len > 0) cb(red);
                                        } // null (OOM) = drop, never speak raw
                                    }
                                },
                                else => {},
                            }
                        }
                    }
                    return;
                },
                .tool_use => {
                    try self.executeTools(&response, stdout);
                },
                .refusal, .unknown => {
                    try stderr.writeAll("[Warning] Unknown stop reason from API\n");
                    return;
                },
            }
        }

        try stderr.print("[Warning] Hit max iterations ({d})\n", .{max_iterations});
    }

    /// The reply ends here, at the user's /stop. Not an answer, so -e exits 1
    /// and the web page says why.
    fn stopTurn(self: *AgentLoop) !void {
        self.turn_failed = true;
        self.turn_error = "Stopped";
        try stdio.stderr().writeAll("\n[Stopped]\n");
    }

    /// Claude declined. The turn leaves the history, or the next message would
    /// be declined with it. A captured reply (--chat, a subagent) becomes the
    /// refusal: Anthropic says to discard what came before it.
    fn refuseTurn(self: *AgentLoop, resp: *const protocol.Response) !void {
        self.turn_failed = true;
        self.turn_error = resp.refusal;
        self.history.dropLastTurn();
        if (self.capture_buf) |buf| {
            buf.clearRetainingCapacity();
            try buf.appendSlice(self.alloc, resp.refusal);
        }
        try stdio.stderr().print("[Error] {s}\nThat message is out of the conversation. Reword it, or switch with /model.\n", .{resp.refusal});
    }

    /// Process input with web UI context (message ID for events).
    pub fn processInputWeb(self: *AgentLoop, user_text: []const u8, message_id: []const u8) !void {
        self.web_message_id = message_id;
        defer self.web_message_id = null;
        try self.processInput(user_text);
    }

    /// Process input capturing output to buffer (for chat bridge).
    pub fn processInputCapture(self: *AgentLoop, user_text: []const u8, buf: *ArrayList(u8)) !void {
        self.capture_buf = buf;
        // Restored, not cleared: a spawn_agent subagent captures inside its
        // parent's capture, and the parent keeps writing after it returns.
        const outer_capture = g_capture;
        const outer_alloc = g_capture_alloc;
        g_capture = buf;
        g_capture_alloc = self.alloc;
        defer {
            self.capture_buf = null;
            g_capture = outer_capture;
            g_capture_alloc = outer_alloc;
        }
        try self.processInput(user_text);
    }

    /// The vision model on WINTERMOLT_VISION_BACKEND: "openai" (any
    /// OpenAI-compatible server), else Ollama.
    fn sendVision(
        self: *AgentLoop,
        model: []const u8,
        system_prompt: []const u8,
        messages: []const protocol.Message,
        tool_defs: []const protocol.ToolDefinition,
        cb: ?sse.TextCallback,
    ) !protocol.Response {
        if (std.mem.eql(u8, self.config.vision_backend, "openai")) {
            var client = deepseek_mod.DeepSeekClient.init(self.alloc, self.config.openai_api_key orelse return error.NoOpenAIKey, model);
            client.api_url = self.config.openai_url;
            return client.sendMessage(system_prompt, messages, tool_defs, cb);
        }
        var client = ollama_mod.OllamaClient.initWithOptions(self.alloc, self.config.ollama_url, model, self.config.ollama_num_ctx, self.config.ollama_keep_alive);
        return client.sendMessage(system_prompt, messages, tool_defs, cb);
    }

    /// Send a message via the active backend (Claude, Ollama, or
    /// OpenAI-compatible), and record the call (recordUsage).
    pub fn sendToBackend(
        self: *AgentLoop,
        system_prompt: []const u8,
        messages: []const protocol.Message,
        text_cb: ?sse.TextCallback,
        tool_defs: []const protocol.ToolDefinition,
    ) !protocol.Response {
        const resp = try self.sendToBackendRaw(system_prompt, messages, text_cb, tool_defs);
        self.recordUsage(&resp, system_prompt, tool_defs);
        return resp;
    }

    /// One usage row for the call just made, the session's totals, and /context's
    /// numbers. The row names the backend that answered, a fallback included.
    /// Without reported counts it estimates at 3 characters a token.
    fn recordUsage(self: *AgentLoop, resp: *const protocol.Response, system_prompt: []const u8, tool_defs: []const protocol.ToolDefinition) void {
        const info = self.getBackendInfo();
        const backend = if (resp.backend.len > 0) resp.backend else info.name;
        const model = if (resp.model.len > 0) resp.model else info.model;

        var tool_chars: usize = 0;
        for (tool_defs) |t| tool_chars += t.name.len + t.description.len + t.input_schema_json.len;

        var u = resp.usage;
        if (!u.reported) {
            u.input = system_prompt.len / 3 + tool_defs.len * 200 / 3 + self.history.approx_tokens;
            var out_chars: usize = 0;
            for (resp.content.items) |b| switch (b) {
                .text => |t| out_chars += t.len,
                .tool_use => |tu| out_chars += tu.input_json.len,
                else => {},
            };
            u.output = out_chars / 3;
        }

        self.last_backend = backend;
        self.last_model = model;
        // A Claude model that thinks under /think off thinks regardless; from
        // now on its requests keep block_binding (protocol.claudeLevel).
        if (self.think == .off and std.mem.eql(u8, backend, "claude")) switch (self.backend) {
            .claude => |*c| for (resp.content.items) |b| {
                if (b == .thinking or b == .redacted_thinking) c.thought_while_off = true;
            },
            else => {},
        };

        const row = usage.makeRow(fsio.timestamp(), self.usage_conversation_id orelse self.conversation_id, self.sessionKey(), backend, model, u);
        if (self.storage) |*s| s.saveUsage(row) catch {};
        self.session_totals.add(row);
        self.last_call = .{
            .made = true,
            .input_total = u.input + u.cache_read + u.cache_write,
            .reported = u.reported,
            .system_chars = system_prompt.len,
            .tool_chars = tool_chars,
            .history_chars = self.history.approx_tokens * 3, // the history's own estimate
            .window = self.contextWindow(backend, model),
        };
        if (self.usage_board) |b| b.publish(self.sessionKey(), self.snapshot());
    }

    /// The context window of the model that answered, when known.
    fn contextWindow(self: *const AgentLoop, backend: []const u8, model: []const u8) ?u64 {
        if (std.mem.eql(u8, backend, "ollama")) return self.config.ollama_num_ctx;
        if (std.mem.eql(u8, backend, "kernel")) switch (self.backend) {
            .kernel => |k| return k.ctx_size,
            else => return null,
        };
        return prices.window(model);
    }

    fn sendToBackendRaw(
        self: *AgentLoop,
        system_prompt: []const u8,
        messages: []const protocol.Message,
        text_cb: ?sse.TextCallback,
        tool_defs: []const protocol.ToolDefinition,
    ) !protocol.Response {
        const stderr = stdio.stderr();

        // --- Output leak guard: arm a per-reply redactor over text_cb -------
        // Secret set is rebuilt per reply from self.config, so /model and any
        // future key updates take effect on the next reply. Layer 2 (prompt
        // overlap) is passed null: wintermolt is local-first by design (no
        // cloud/exposed mode concept in Config), so only Layer 1 (exact secret
        // values + key-shape patterns) is armed. (port of Wintermute leak-guard)
        var secret_buf: [9]redact.NamedSecret = undefined;
        const secrets = buildSecretSet(self.config, &secret_buf);

        const effective_cb: ?sse.TextCallback = blk: {
            if (text_cb == null) break :blk null;
            g_redactor = redact.Redactor.init(self.alloc, secrets, null) catch null;
            if (g_redactor == null) break :blk text_cb; // init failed: pass through unwrapped
            g_inner_cb = text_cb;
            break :blk &redactingText;
        };
        // Flush exactly once on success, abort on every error path. `succeeded`
        // is flipped true only when a backend returns a Response.
        var succeeded = false;
        defer {
            if (g_redactor) |*r| {
                if (succeeded) {
                    const tail = r.flush() catch "";
                    if (tail.len > 0) if (g_inner_cb) |cb| cb(tail);
                } else {
                    r.abort();
                }
                r.deinit();
                g_redactor = null;
                g_inner_cb = null;
            }
        }

        // WINTERMOLT_VISION_MODEL: a request carrying an image goes to the model
        // that can see it; if that fails, the main model gets it as before.
        if (self.config.vision_model) |vm| if (protocol.hasImage(messages)) {
            if (self.sendVision(vm, system_prompt, messages, tool_defs, effective_cb)) |resp| {
                succeeded = true;
                return resp;
            } else |e| {
                if (control.stopRequested()) return error.Stopped;
                stderr.print("\n[vision] {s} failed ({s}), the main model answers\n", .{ vm, @errorName(e) }) catch {};
            }
        };

        // Try primary backend first
        const primary_result = switch (self.backend) {
            .claude => |*c| c.sendMessage(system_prompt, messages, tool_defs, effective_cb),
            .ollama => |*o| o.sendMessage(system_prompt, messages, tool_defs, effective_cb),
            .openai => |*o| o.sendMessage(system_prompt, messages, tool_defs, effective_cb),
            .kernel => |*k| k.sendMessage(system_prompt, messages, tool_defs, effective_cb),
            .forai => |*f| f.sendMessage(system_prompt, messages, tool_defs, effective_cb),
        };

        if (primary_result) |resp| {
            succeeded = true;
            return resp;
        } else |primary_err| {
            if (primary_err == error.ContextOverflow) return primary_err;
            // Stopped, not failed: asking Ollama instead would undo the stop.
            if (control.stopRequested()) return error.Stopped;

            const backend_name: []const u8 = switch (self.backend) {
                .claude => "Claude",
                .ollama => "Ollama",
                .openai => "OpenAI",
                .kernel => "Kernel",
                .forai => "forAI",
            };

            // WINTERMOLT_NO_FALLBACK=1: the backend that was asked is the only one
            // that may answer, so a harness sees its failure in the exit status
            // instead of an Ollama answer standing in for it.
            if (!self.config.fallback_enabled) {
                stderr.print("\n[fallback] off (WINTERMOLT_NO_FALLBACK=1): {s} failed ({s})\n", .{ backend_name, @errorName(primary_err) }) catch {};
                return primary_err;
            }

            stderr.print("\n[fallback] {s} failed ({s}), trying alternatives...\n", .{ backend_name, @errorName(primary_err) }) catch {};

            // Fallback: try Ollama (local, free)
            if (self.backend != .ollama) {
                stderr.print("[fallback] Trying Ollama ({s})...\n", .{self.config.ollama_model}) catch {};
                var ollama_client = ollama_mod.OllamaClient.initWithOptions(
                    self.alloc,
                    self.config.ollama_url,
                    self.config.ollama_model,
                    self.config.ollama_num_ctx,
                    self.config.ollama_keep_alive,
                );
                if (self.think) |l| ollama_client.think = l != .off;
                if (ollama_client.sendMessage(system_prompt, messages, tool_defs, effective_cb)) |resp| {
                    stderr.writeAll("[fallback] Ollama succeeded\n") catch {};
                    succeeded = true;
                    return resp;
                } else |_| {
                    stderr.writeAll("[fallback] Ollama failed\n") catch {};
                }
            }

            // Fallback: try OpenAI (if key available)
            if (self.backend != .openai) {
                if (self.config.openai_api_key) |api_key| {
                    stderr.writeAll("[fallback] Trying OpenAI...\n") catch {};
                    var openai_client = deepseek_mod.DeepSeekClient.init(
                        self.alloc,
                        api_key,
                        self.config.openai_model,
                    );
                    openai_client.api_url = self.config.openai_url;
                    openai_client.reasoning_effort = self.think;
                    if (openai_client.sendMessage(system_prompt, messages, tool_defs, effective_cb)) |resp| {
                        stderr.writeAll("[fallback] OpenAI succeeded\n") catch {};
                        succeeded = true;
                        return resp;
                    } else |_| {
                        stderr.writeAll("[fallback] OpenAI failed\n") catch {};
                    }
                }
            }

            // TELL THEM WHAT TO DO, not just that it failed.
            //
            // The default backend is local Ollama, so the overwhelmingly common
            // reason to reach this point on a fresh install is that Ollama is
            // not running or the default model was never pulled. "All backends
            // failed" is true and useless; a first-time user has no way to know
            // that two commands fix it.
            stderr.writeAll("[fallback] All backends failed\n") catch {};
            stderr.writeAll("\n") catch {};
            stderr.writeAll("  Nothing could answer. The default backend is local Ollama.\n") catch {};
            stderr.writeAll("  On a fresh machine that usually means one of:\n") catch {};
            stderr.writeAll("\n") catch {};
            stderr.writeAll("    1. Ollama is not running       ->  ollama serve\n") catch {};
            stderr.writeAll("    2. The model is not pulled     ->  ollama pull qwen3:8b\n") catch {};
            stderr.writeAll("    3. Ollama is not installed     ->  https://ollama.com/download\n") catch {};
            stderr.writeAll("\n") catch {};
            stderr.writeAll("  Or use a cloud backend you already have a key for:\n") catch {};
            stderr.writeAll("    /model claude      (ANTHROPIC_API_KEY)\n") catch {};
            stderr.writeAll("    /model openai      (OPENAI_API_KEY)\n") catch {};
            stderr.writeAll("    /keys              to add one interactively\n") catch {};
            stderr.writeAll("\n") catch {};
            return primary_err;
        }
    }

    /// Switch backend at runtime (/model command, the web /model endpoint, a
    /// subagent's backend override).
    ///
    /// A backend that cannot be built — an unknown name, a missing key, an
    /// engine this build does not carry — prints the reason on stderr and
    /// returns error.BackendUnavailable. AgentLoop.init treats that as a
    /// startup failure, so a WINTERMOLT_BACKEND that names such a backend ends
    /// the run at exit 1 instead of quietly answering from Ollama.
    pub fn switchBackend(self: *AgentLoop, backend_name: []const u8, model_name_arg: ?[]const u8) !void {
        const stderr = stdio.stderr();
        // Own the model name — callers pass a slice into a reused input
        // buffer (REPL line_buf), which the next read would overwrite,
        // leaving the backend with a garbage model string.
        const model_name: ?[]const u8 = if (model_name_arg) |m|
            (self.alloc.dupe(u8, m) catch null)
        else
            null;
        // Free previous backend if it owns heap state (kernel loads ~GBs of weights).
        switch (self.backend) {
            .kernel => |*k| k.deinit(),
            .forai => |*f| f.deinit(),
            else => {},
        }
        if (std.mem.eql(u8, backend_name, "ollama")) {
            self.backend = .{ .ollama = ollama_mod.OllamaClient.initWithOptions(
                self.alloc,
                self.config.ollama_url,
                model_name orelse self.config.ollama_model,
                self.config.ollama_num_ctx,
                self.config.ollama_keep_alive,
            ) };
            stderr.writeAll("[backend] Switched to Ollama\n") catch {};
        } else if (std.mem.eql(u8, backend_name, "openai")) {
            const api_key = self.config.openai_api_key orelse {
                stderr.writeAll("[backend] OPENAI_API_KEY not set. Free local instead: /model ollama (default, no key)\n") catch {};
                return error.BackendUnavailable;
            };
            var client = deepseek_mod.DeepSeekClient.init(
                self.alloc,
                api_key,
                model_name orelse self.config.openai_model,
            );
            client.api_url = self.config.openai_url;
            self.backend = .{ .openai = client };
            stderr.print("[backend] Switched to OpenAI ({s})\n", .{model_name orelse self.config.openai_model}) catch {};
        } else if (std.mem.eql(u8, backend_name, "deepseek")) {
            const api_key = self.config.deepseek_cloud_key orelse {
                stderr.writeAll("[backend] DEEPSEEK_API_KEY not set. Free local instead: /model ollama (default, no key)\n") catch {};
                return error.BackendUnavailable;
            };
            var client = deepseek_mod.DeepSeekClient.init(
                self.alloc,
                api_key,
                model_name orelse "deepseek-chat",
            );
            client.label = "deepseek";
            self.backend = .{ .openai = client };
            stderr.print("[backend] Switched to DeepSeek Cloud ({s})\n", .{model_name orelse "deepseek-chat"}) catch {};
        } else if (std.mem.eql(u8, backend_name, "qwen")) {
            const api_key = self.config.qwen_api_key orelse {
                // Common trap: "qwen" here is the Qwen Cloud API. The free
                // local qwen3 models run via Ollama/kernel with no key.
                stderr.writeAll("[backend] QWEN_API_KEY not set (qwen = Qwen Cloud API). The FREE local qwen3 needs no key: /model ollama qwen3:0.6b (default) or /model kernel qwen3:0.6b\n") catch {};
                return error.BackendUnavailable;
            };
            var client = deepseek_mod.DeepSeekClient.init(
                self.alloc,
                api_key,
                model_name orelse self.config.qwen_model,
            );
            client.label = "qwen";
            client.api_url = "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions";
            self.backend = .{ .openai = client };
            stderr.print("[backend] Switched to Qwen Cloud ({s})\n", .{model_name orelse self.config.qwen_model}) catch {};
        } else if (std.mem.eql(u8, backend_name, "gemini")) {
            const api_key = self.config.gemini_api_key orelse {
                stderr.writeAll("[backend] GOOGLE_GEMINI_API_KEY not set. Free local instead: /model ollama (default, no key)\n") catch {};
                return error.BackendUnavailable;
            };
            var client = deepseek_mod.DeepSeekClient.init(
                self.alloc,
                api_key,
                model_name orelse self.config.gemini_model,
            );
            client.label = "gemini";
            client.api_url = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions";
            self.backend = .{ .openai = client };
            stderr.print("[backend] Switched to Gemini ({s})\n", .{model_name orelse self.config.gemini_model}) catch {};
        } else if (std.mem.eql(u8, backend_name, "forai")) {
            // In-process forAI engine (forMetal on macOS, forCUDA on
            // Linux/Windows) — no external model loader. The old
            // OpenAI-compatible HTTP mode lives on via /model openai with
            // a custom URL.
            if (!forai_mod.is_supported) {
                stderr.writeAll("[backend] forAI engine not delivered yet (forAI rebuild in flight) — use /model kernel for local inference meanwhile\n") catch {};
                return error.BackendUnavailable;
            }
            const default_alias = compat.getenv("WINTERMOLT_FORAI_DEFAULT") orelse "qwen3:0.6b";
            const alias = model_name orelse default_alias;
            const model_dir = forai_mod.defaultModelDir(self.alloc) catch {
                stderr.writeAll("[backend] could not resolve WINTERMOLT_KERNEL_MODEL_DIR or $HOME\n") catch {};
                return error.BackendUnavailable;
            };
            const path = forai_mod.resolveModelPath(self.alloc, alias, model_dir) catch |err| {
                stderr.print("[backend] forai: could not resolve {s} ({s})\n", .{ alias, @errorName(err) }) catch {};
                return error.BackendUnavailable;
            };
            self.backend = .{ .forai = forai_mod.ForAIClient.init(self.alloc, path, alias) };
            stderr.print("[backend] Switched to forAI in-process ({s})\n", .{alias}) catch {};
        } else if (std.mem.eql(u8, backend_name, "kernel")) {
            if (!kernel_mod.is_supported) {
                stderr.writeAll("[backend] kernel backend is darwin-arm64 only on this build\n") catch {};
                return error.BackendUnavailable;
            }
            const default_alias = compat.getenv("WINTERMOLT_KERNEL_DEFAULT") orelse "qwen3:0.6b";
            const alias = model_name orelse default_alias;
            const model_dir = kernel_mod.defaultModelDir(self.alloc) catch {
                stderr.writeAll("[backend] could not resolve WINTERMOLT_KERNEL_MODEL_DIR or $HOME\n") catch {};
                return error.BackendUnavailable;
            };
            const gguf_path = kernel_mod.resolveModelPath(self.alloc, alias, model_dir) catch |err| {
                stderr.print("[backend] kernel: could not resolve {s} ({s})\n", .{ alias, @errorName(err) }) catch {};
                return error.BackendUnavailable;
            };
            self.backend = .{ .kernel = kernel_mod.KernelClient.init(self.alloc, gguf_path, alias) };
            stderr.print("[backend] Switched to kernel ({s} via Metal — {s})\n", .{ alias, gguf_path }) catch {};
        } else if (std.mem.eql(u8, backend_name, "claude")) {
            if (self.config.api_key.len == 0) {
                stderr.writeAll("[backend] ANTHROPIC_API_KEY not set. Use /keys to configure, or stay free/local: /model ollama (default, no key)\n") catch {};
                return error.BackendUnavailable;
            }
            self.backend = .{ .claude = client_mod.Client.init(
                self.alloc,
                self.config.api_key,
                model_name orelse config_mod.default_claude_model,
            ) };
            stderr.print("[backend] Switched to Claude ({s})\n", .{model_name orelse config_mod.default_claude_model}) catch {};
        } else {
            stderr.print("[backend] Unknown: {s}. Free local (no key): ollama (default), kernel, forai · Cloud (API key): claude, openai, deepseek, qwen, gemini\n", .{backend_name}) catch {};
            return error.BackendUnavailable;
        }
        _ = self.setThink(self.think); // /think follows /model
    }

    /// Get current backend name and model.
    pub fn getBackendInfo(self: *const AgentLoop) struct { name: []const u8, model: []const u8 } {
        return switch (self.backend) {
            .claude => |c| .{ .name = "claude", .model = c.model },
            .ollama => |o| .{ .name = "ollama", .model = o.model },
            .openai => |o| .{ .name = "openai", .model = o.model },
            .kernel => |k| .{ .name = "kernel", .model = k.model_alias },
            .forai => |f| .{ .name = "forai", .model = f.model_alias },
        };
    }

    /// Execute tool calls from the API response.
    pub fn executeTools(self: *AgentLoop, response: *const protocol.Response, stdout: anytype) !void {
        var results: std.ArrayList(protocol.ToolResult) = .empty;
        defer results.deinit(self.alloc);

        // Count tool_use blocks for adaptive truncation
        var tool_count: usize = 0;
        for (response.content.items) |block| {
            switch (block) {
                .tool_use => tool_count += 1,
                else => {},
            }
        }
        const remaining = if (self.history.max_tokens > self.history.approx_tokens)
            self.history.max_tokens - self.history.approx_tokens
        else
            10_000;
        const per_tool_budget = if (tool_count > 0)
            @min(@as(usize, 30_000), @max(@as(usize, 2_000), remaining * 3 / tool_count))
        else
            @as(usize, 30_000);

        for (response.content.items) |block| {
            switch (block) {
                .tool_use => |tu| {
                    try stdout.print("\x1b[90m[tool: {s}]\x1b[0m ", .{tu.name});

                    // Every tool call still gets a result, or the next request
                    // carries a tool call with none and the API refuses it.
                    if (control.stopRequested()) {
                        try results.append(self.alloc, .{
                            .tool_use_id = tu.id,
                            .content = "Not run: the user stopped this reply.",
                            .is_error = true,
                        });
                        if (self.tool_done_callback) |cb| cb(tu.id, false);
                        try stdout.print("\x1b[33m[stopped]\x1b[0m\n", .{});
                        continue;
                    }

                    // Notify web bridge of tool start
                    if (self.tool_start_callback) |cb| cb(tu.name, tu.id);

                    // Execute the tool
                    const result = tools.executeTool(self.alloc, tu.name, tu.input_json) catch |e| {
                        const err_msg = try std.fmt.allocPrint(self.alloc, "Tool execution error: {s}", .{@errorName(e)});
                        try results.append(self.alloc, .{
                            .tool_use_id = tu.id,
                            .content = err_msg,
                            .is_error = true,
                        });
                        self.tool_errors_this_turn += 1;
                        if (self.tool_done_callback) |cb| cb(tu.id, false);
                        // stdout, like [ok]: the status finishes the
                        // "[tool: name] " line, so the TUI sees one line.
                        try stdout.print("\x1b[31m[error]\x1b[0m\n", .{});
                        continue;
                    };

                    // Check for image result (camera_capture returns base64 images)
                    if (std.mem.startsWith(u8, result, camera_tool.IMAGE_RESULT_PREFIX)) {
                        const payload = result[camera_tool.IMAGE_RESULT_PREFIX.len..];
                        if (std.mem.indexOfScalar(u8, payload, ':')) |sep| {
                            const media_type = payload[0..sep];
                            const b64_data = payload[sep + 1 ..];

                            var img_blocks = try self.alloc.alloc(protocol.ContentBlock, 2);
                            img_blocks[0] = .{ .text = try self.alloc.dupe(u8, "The image:") };
                            img_blocks[1] = .{ .image = .{
                                .media_type = try self.alloc.dupe(u8, media_type),
                                .data = try self.alloc.dupe(u8, b64_data),
                            } };

                            try results.append(self.alloc, .{
                                .tool_use_id = tu.id,
                                .content = "Image attached.",
                                .is_error = false,
                                .content_blocks = img_blocks,
                            });

                            self.alloc.free(result);
                            if (self.tool_done_callback) |cb| cb(tu.id, true);
                            try stdout.print("\x1b[32m[captured]\x1b[0m\n", .{});
                            continue;
                        }
                    }

                    // Truncate result if needed
                    const truncated = if (result.len > per_tool_budget)
                        result[0..per_tool_budget]
                    else
                        result;

                    try results.append(self.alloc, .{
                        .tool_use_id = tu.id,
                        .content = truncated,
                        .is_error = false,
                    });

                    // Most tools report failure as a result string, not a Zig
                    // error, so [ok] has to be decided from the result.
                    if (tool_status.classify(tu.name, result) == .failed) {
                        if (self.tool_done_callback) |cb| cb(tu.id, false);
                        try stdout.print("\x1b[31m[error]\x1b[0m\n", .{});
                    } else {
                        if (self.tool_done_callback) |cb| cb(tu.id, true);
                        try stdout.print("\x1b[32m[ok]\x1b[0m\n", .{});
                    }
                },
                else => {},
            }
        }

        // Add tool results to history
        if (results.items.len > 0) {
            try self.history.addToolResults(results.items);
        }
    }

    // -----------------------------------------------------------------------
    // Text output callbacks
    // -----------------------------------------------------------------------

    fn printText(text: []const u8) void {
        const stdout = stdio.stdout();
        stdout.writeAll(text) catch {};
    }

    // --- Output leak guard (redact.zig) ------------------------------------
    // TextCallback carries no userdata, so the per-reply redactor and inner
    // callback live at module scope (same pattern as captureText's buffer).
    // Replies are sequential per process; one in-flight redactor suffices.
    fn redactingText(text: []const u8) void {
        if (g_redactor) |*r| {
            const safe = r.feed(text) catch return; // OOM: hold (never emit unscanned)
            if (g_inner_cb) |cb| if (safe.len > 0) cb(safe);
        } else if (g_inner_cb) |cb| cb(text);
    }

    /// Build the armed secret set from config into `buf`, returning the filled
    /// slice. Shared by the streaming choke (sendToBackend) and the one-shot
    /// helper below so the key fields stay in one place. Layer 2 (prompt
    /// overlap) is never armed: wintermolt is local-first (no cloud mode).
    fn buildSecretSet(cfg: *const config_mod.Config, buf: *[9]redact.NamedSecret) []const redact.NamedSecret {
        var n: usize = 0;
        if (cfg.api_key.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "ANTHROPIC_API_KEY", .value = cfg.api_key };
            n += 1;
        }
        if (cfg.openai_api_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "OPENAI_API_KEY", .value = v };
            n += 1;
        };
        if (cfg.deepseek_cloud_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "DEEPSEEK_API_KEY", .value = v };
            n += 1;
        };
        if (cfg.qwen_api_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "QWEN_API_KEY", .value = v };
            n += 1;
        };
        if (cfg.gemini_api_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "GOOGLE_GEMINI_API_KEY", .value = v };
            n += 1;
        };
        if (cfg.pinecone_api_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "PINECONE_API_KEY", .value = v };
            n += 1;
        };
        if (cfg.tailscale_api_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "TAILSCALE_API_KEY", .value = v };
            n += 1;
        };
        if (cfg.elevenlabs_api_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "ELEVENLABS_API_KEY", .value = v };
            n += 1;
        };
        if (cfg.deepgram_api_key) |v| if (v.len >= redact.MIN_SECRET_LEN) {
            buf[n] = .{ .name = "DEEPGRAM_API_KEY", .value = v };
            n += 1;
        };
        return buf[0..n];
    }

    /// Nothing to show and nothing to run: no text but whitespace, no tool call.
    fn isEmptyReply(resp: *const protocol.Response) bool {
        for (resp.content.items) |block| switch (block) {
            .text => |t| if (std.mem.trim(u8, t, " \t\r\n").len > 0) return false,
            .tool_use => return false,
            else => {},
        };
        return true;
    }

    /// One-shot redaction of a complete text block (non-streaming secondary
    /// egress: voice/TTS). Returns redacted bytes owned by `alloc` (caller
    /// frees), or null on OOM — callers must treat null as "drop/skip", never
    /// as "emit raw". Same Layer-1 discipline as the streaming choke.
    fn redactOneShot(alloc: Allocator, cfg: *const config_mod.Config, text: []const u8) ?[]u8 {
        var secret_buf: [9]redact.NamedSecret = undefined;
        const secrets = buildSecretSet(cfg, &secret_buf);
        var r = redact.Redactor.init(alloc, secrets, null) catch return null;
        defer r.deinit();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(alloc);
        const safe = r.feed(text) catch return null;
        out.appendSlice(alloc, safe) catch return null;
        const tail = r.flush() catch return null;
        out.appendSlice(alloc, tail) catch return null;
        return out.toOwnedSlice(alloc) catch null;
    }

    /// The reply text, into processInputCapture's buffer. This was a no-op,
    /// so --chat, the gateway and subagents all got an empty reply.
    fn captureText(text: []const u8) void {
        const buf = g_capture orelse return;
        const alloc = g_capture_alloc orelse return;
        buf.appendSlice(alloc, text) catch {};
    }
};

test "Backend.stamp: an OpenAI-compatible backend goes by its label, as its answers do" {
    const b: Backend = .{ .openai = .{ .alloc = std.testing.allocator, .api_key = "", .model = "deepseek-chat", .api_url = "", .max_tokens = 1, .label = "deepseek" } };
    try std.testing.expectEqualStrings("deepseek", b.stamp());
}

test "the default Claude model has a list price" {
    try std.testing.expect(prices.costMicros(config_mod.default_claude_model, .{ .input = 1_000_000 }) != null);
}
