// Copyright The Fantastic Planet - By David Clabaugh
//
// protocol.zig — Anthropic Messages API wire types
//
// Defines the request/response structures for the Claude Messages API.
// These are used by client.zig to serialize requests and by the agentic
// loop to interpret responses.
//
// Wire format reference: https://docs.anthropic.com/en/api/messages

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

// ---------------------------------------------------------------------------
// Request types
// ---------------------------------------------------------------------------

pub const Role = enum {
    user,
    assistant,

    pub fn toString(self: Role) []const u8 {
        return switch (self) {
            .user => "user",
            .assistant => "assistant",
        };
    }
};

/// A single content block within a message.
pub const ContentBlock = union(enum) {
    text: []const u8,
    tool_use: ToolUse,
    tool_result: ToolResult,
    image: ImageSource,
    /// Claude's reasoning. Sent back unchanged in a tool loop, as Claude
    /// requires; kept in memory only, never stored or shown.
    thinking: Thinking,
    /// Reasoning Claude encrypted: the block's `data`, sent back as received.
    redacted_thinking: []const u8,
};

pub const Thinking = struct { thinking: []const u8, signature: []const u8 };

pub const ImageSource = struct {
    media_type: []const u8, // "image/jpeg", "image/png", "image/gif", "image/webp"
    data: []const u8, // base64-encoded image data
};

pub const ToolUse = struct {
    id: []const u8,
    name: []const u8,
    /// Raw JSON string of the input object
    input_json: []const u8,
};

pub const ToolResult = struct {
    tool_use_id: []const u8,
    content: []const u8,
    is_error: bool = false,
    /// When set, serialized as content block array instead of plain string.
    /// Used for rich results (e.g. camera_capture returning images).
    content_blocks: ?[]const ContentBlock = null,
};

pub const Message = struct {
    role: Role,
    content: ArrayList(ContentBlock) = .empty,

    pub fn initUser(alloc: Allocator, text: []const u8) !Message {
        var msg = Message{ .role = .user };
        try msg.content.append(alloc, .{ .text = text });
        return msg;
    }

    pub fn deinit(self: *Message, alloc: Allocator) void {
        self.content.deinit(alloc);
    }
};

/// A Claude thinking block anywhere in the request.
pub fn hasThinking(messages: []const Message) bool {
    for (messages) |msg| for (msg.content.items) |block| switch (block) {
        .thinking, .redacted_thinking => return true,
        else => {},
    };
    return false;
}

/// An image anywhere in the request: attached by the user, or returned by a tool.
pub fn hasImage(messages: []const Message) bool {
    for (messages) |msg| for (msg.content.items) |block| switch (block) {
        .image => return true,
        .tool_result => |tr| for (tr.content_blocks orelse continue) |cb| {
            if (cb == .image) return true;
        },
        else => {},
    };
    return false;
}

pub const ToolDefinition = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema string for input_schema
    input_schema_json: []const u8,
};

/// Stop reason returned by the API.
pub const StopReason = enum {
    end_turn,
    tool_use,
    max_tokens,
    stop_sequence,
    refusal,
    unknown,

    pub fn fromString(s: []const u8) StopReason {
        if (std.mem.eql(u8, s, "end_turn")) return .end_turn;
        if (std.mem.eql(u8, s, "tool_use")) return .tool_use;
        if (std.mem.eql(u8, s, "max_tokens")) return .max_tokens;
        if (std.mem.eql(u8, s, "stop_sequence")) return .stop_sequence;
        if (std.mem.eql(u8, s, "refusal")) return .refusal;
        return .unknown;
    }
};

// ---------------------------------------------------------------------------
// Response types (parsed from SSE stream)
// ---------------------------------------------------------------------------

/// The /think setting. Unset (null where it is held) means the backend's default.
pub const ThinkLevel = enum {
    off,
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn parse(s: []const u8) ?ThinkLevel {
        return std.meta.stringToEnum(ThinkLevel, s);
    }
};

/// How a Claude model takes a thinking setting.
pub const ClaudeThinkForm = enum { adaptive, budget, none };

/// `budget`: the older ids that take budget_tokens (spec §5's list; the bare
/// `claude-sonnet-4-` prefix would take in Sonnet 4.6). `none`: other Claude 3.
pub fn claudeThinkForm(model: []const u8) ClaudeThinkForm {
    const budget_prefixes = [_][]const u8{ "claude-3-7-", "claude-sonnet-4-2025", "claude-sonnet-4-0", "claude-sonnet-4-5", "claude-opus-4-2025", "claude-opus-4-0", "claude-opus-4-1", "claude-opus-4-5", "claude-haiku-4-5" };
    for (budget_prefixes) |p| if (std.mem.startsWith(u8, model, p)) return .budget;
    if (std.mem.startsWith(u8, model, "claude-3")) return .none;
    return .adaptive;
}

/// What a Claude request says about thinking.
pub const ThinkingWire = struct {
    kind: enum { none, adaptive, budget, between_tools } = .none,
    effort: ?ThinkLevel = null,
    budget_tokens: u32 = 0,
};

/// The thinking fields for `model` at `level`. Unset with thinking already in
/// the history still sends adaptive, so block_binding can drop a block a
/// trimmed history invalidated (spec §6); `off` sends nothing (spec §5), but
/// for Sonnet 5.5, which thinks unless told between_tools.
pub fn claudeThinking(model: []const u8, level: ?ThinkLevel, history_has_thinking: bool) ThinkingWire {
    switch (claudeThinkForm(model)) {
        .none => return .{},
        .budget => return switch (level orelse return .{}) {
            .off => .{},
            .low => .{ .kind = .budget, .budget_tokens = 2048 },
            .medium => .{ .kind = .budget, .budget_tokens = 8192 },
            .high, .xhigh, .max => .{ .kind = .budget, .budget_tokens = 16000 },
        },
        .adaptive => {
            if (level) |l| return if (l != .off) .{ .kind = .adaptive, .effort = l } else if (takesBetweenTools(model)) .{ .kind = .between_tools } else .{};
            return if (history_has_thinking) .{ .kind = .adaptive } else .{};
        },
    }
}

/// The one model whose thinking is turned off with between_tools; every other
/// model answers it with a 400.
fn takesBetweenTools(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "claude-sonnet-5-5");
}

/// The level the Claude request uses. `off` turns into unset once the model
/// has produced thinking while off: it thinks regardless, unset is what off
/// already does on the wire for it, and unset keeps block_binding (spec §6).
/// Not on Sonnet 5.5: its thinking blocks while off are short progress notes.
pub fn claudeLevel(model: []const u8, level: ?ThinkLevel, thought_while_off: bool) ?ThinkLevel {
    const l = level orelse return null;
    return if (l == .off and thought_while_off and !takesBetweenTools(model)) null else l;
}

/// 64000 on 4.6 and later, /think set or not: they all allow 128K out, and the
/// newer ones think unasked, which counts against max_tokens. Budget + 8192 on
/// the budget form, at most 24192.
pub fn claudeMaxTokens(model: []const u8, base: u32, wire: ThinkingWire) u32 {
    if (claudeThinkForm(model) == .adaptive) return 64000;
    return if (wire.kind == .budget) wire.budget_tokens + 8192 else base;
}

/// Token counts a backend reported for one call.
pub const Usage = struct {
    input: u64 = 0, // billed as input; cache reads and writes are not in it
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    reported: bool = false, // false: the backend gave no numbers
};

/// Accumulated response from a single API call.
pub const Response = struct {
    stop_reason: StopReason = .unknown,
    content: ArrayList(ContentBlock) = .empty,
    alloc: Allocator,
    usage: Usage = .{},
    /// The backend and model that answered (borrowed, never freed). A fallback
    /// answer names the fallback, not the backend that was asked.
    backend: []const u8 = "",
    model: []const u8 = "",
    /// What to tell the user when stop_reason is refusal.
    refusal: []const u8 = "",

    pub fn init(alloc: Allocator) Response {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Response) void {
        self.content.deinit(self.alloc);
    }
};

// ---------------------------------------------------------------------------
// JSON serialization helpers
// ---------------------------------------------------------------------------

/// Serialize a complete Messages API request body to JSON.
/// Caller owns returned slice.
pub fn serializeRequest(
    alloc: Allocator,
    model: []const u8,
    system_prompt: []const u8,
    messages: []const Message,
    tools: []const ToolDefinition,
    max_tokens: u32,
    thinking: ThinkingWire,
) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    const w = &buf.writer;

    try w.writeAll("{\"model\":\"");
    try writeJsonString(w, model);
    try w.writeAll("\",\"max_tokens\":");
    try w.print("{d}", .{max_tokens});

    // System prompt. Long, it goes as one cacheable block: with the tools
    // before it, the whole stable prefix is read at the cache rate on the next
    // call. Short, it stays a string; it would be under the cache minimum.
    if (system_prompt.len > 2048) {
        try w.writeAll(",\"system\":[{\"type\":\"text\",\"text\":\"");
        try writeJsonString(w, system_prompt);
        try w.writeAll("\",\"cache_control\":{\"type\":\"ephemeral\"}}]");
    } else if (system_prompt.len > 0) {
        try w.writeAll(",\"system\":\"");
        try writeJsonString(w, system_prompt);
        try w.writeByte('"');
    }

    // Stream mode
    try w.writeAll(",\"stream\":true");
    switch (thinking.kind) {
        .none => {},
        .adaptive => {
            try w.writeAll(",\"thinking\":{\"type\":\"adaptive\",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}}");
            if (thinking.effort) |e| try w.print(",\"output_config\":{{\"effort\":\"{s}\"}}", .{@tagName(e)});
        },
        .between_tools => try w.writeAll(",\"thinking\":{\"type\":\"between_tools\"}"),
        .budget => try w.print(",\"thinking\":{{\"type\":\"enabled\",\"budget_tokens\":{d}}}", .{thinking.budget_tokens}),
    }

    // Messages array
    try w.writeAll(",\"messages\":[");
    for (messages, 0..) |msg, mi| {
        if (mi > 0) try w.writeByte(',');
        // between_tools refuses block_binding, and this history gets edited, so
        // past thinking is left out: Claude allows none of it, or all unedited.
        try serializeMessage(w, msg, mi == messages.len - 1, thinking.kind == .between_tools);
    }
    try w.writeByte(']');

    // Tools array
    if (tools.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (tools, 0..) |tool, ti| {
            if (ti > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":\"");
            try writeJsonString(w, tool.name);
            try w.writeAll("\",\"description\":\"");
            try writeJsonString(w, tool.description);
            try w.writeAll("\",\"input_schema\":");
            try w.writeAll(tool.input_schema_json);
            // The last tool caches the whole tool list.
            if (ti == tools.len - 1) try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}");
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }

    try w.writeByte('}');

    return buf.toOwnedSlice();
}

/// `cache_tail` puts the history's prompt-cache breakpoint on the message's
/// last block: the next request reads everything up to it at the cache rate.
/// Each block below leaves its object open; the loop closes it.
fn serializeMessage(w: anytype, msg: Message, cache_tail: bool, omit_thinking: bool) !void {
    try w.writeAll("{\"role\":\"");
    try w.writeAll(msg.role.toString());
    try w.writeAll("\",\"content\":[");

    var first = true;
    for (msg.content.items, 0..) |block, bi| {
        const is_thinking = block == .thinking or block == .redacted_thinking;
        if (is_thinking and omit_thinking) continue;
        if (!first) try w.writeByte(',');
        first = false;
        switch (block) {
            .text => |text| {
                try w.writeAll("{\"type\":\"text\",\"text\":\"");
                try writeJsonString(w, text);
                try w.writeByte('"');
            },
            .tool_use => |tu| {
                try w.writeAll("{\"type\":\"tool_use\",\"id\":\"");
                try writeJsonString(w, tu.id);
                try w.writeAll("\",\"name\":\"");
                try writeJsonString(w, tu.name);
                try w.writeAll("\",\"input\":");
                try w.writeAll(tu.input_json);
            },
            .tool_result => |tr| {
                try w.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":\"");
                try writeJsonString(w, tr.tool_use_id);
                if (tr.content_blocks) |blocks| {
                    // Rich content: array of content blocks (text + images)
                    try w.writeAll("\",\"content\":[");
                    for (blocks, 0..) |cb, ci| {
                        if (ci > 0) try w.writeByte(',');
                        switch (cb) {
                            .text => |text| {
                                try w.writeAll("{\"type\":\"text\",\"text\":\"");
                                try writeJsonString(w, text);
                                try w.writeAll("\"}");
                            },
                            .image => |img| {
                                try w.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"");
                                try writeJsonString(w, img.media_type);
                                try w.writeAll("\",\"data\":\"");
                                try w.writeAll(img.data); // base64 is JSON-safe
                                try w.writeAll("\"}}");
                            },
                            else => {
                                try w.writeAll("{\"type\":\"text\",\"text\":\"[unsupported block]\"}");
                            },
                        }
                    }
                    try w.writeByte(']');
                } else {
                    // Plain string content
                    try w.writeAll("\",\"content\":\"");
                    try writeJsonString(w, tr.content);
                    try w.writeByte('"');
                }
                if (tr.is_error) {
                    try w.writeAll(",\"is_error\":true");
                }
            },
            .image => |img| {
                try w.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"");
                try writeJsonString(w, img.media_type);
                try w.writeAll("\",\"data\":\"");
                try w.writeAll(img.data); // base64 is JSON-safe
                try w.writeAll("\"}");
            },
            // Exactly as received: Claude checks that past thinking is unedited.
            .thinking => |t| {
                try w.writeAll("{\"type\":\"thinking\",\"thinking\":\"");
                try writeJsonString(w, t.thinking);
                try w.writeAll("\",\"signature\":\"");
                try writeJsonString(w, t.signature);
                try w.writeByte('"');
            },
            .redacted_thinking => |data| {
                try w.writeAll("{\"type\":\"redacted_thinking\",\"data\":\"");
                try writeJsonString(w, data);
                try w.writeByte('"');
            },
        }
        // A thinking block cannot carry cache_control.
        if (cache_tail and !is_thinking and bi == msg.content.items.len - 1) {
            try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}");
        }
        try w.writeByte('}');
    }

    try w.writeAll("]}");
}

/// A refused request is a full context only when the provider says so. Any
/// other 400 (a field the model does not take, say) is an ordinary failure that
/// the fallback chain handles; compacting and resending it changes nothing.
pub fn isContextOverflow(http_code: c_long, body: []const u8) bool {
    if (http_code == 413) return true;
    if (http_code != 400) return false;
    const signs = [_][]const u8{
        "prompt is too long", "context_length_exceeded", "maximum context length",
        "exceed context limit", // Anthropic: input plus max_tokens over the window
        "context size", // llama.cpp server
        "Range of input length", // Qwen
    };
    for (signs) |sign| if (std.mem.indexOf(u8, body, sign) != null) return true;
    return false;
}

/// Write a JSON-escaped string (without surrounding quotes).
fn writeJsonString(w: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0C => try w.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
}

test "isContextOverflow: 413, or a 400 that says the prompt is too long" {
    try std.testing.expect(isContextOverflow(413, ""));
    try std.testing.expect(isContextOverflow(400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 210000 tokens > 200000 maximum\"}}"));
    try std.testing.expect(isContextOverflow(400, "{\"error\":{\"code\":\"context_length_exceeded\"}}"));
    try std.testing.expect(isContextOverflow(400, "This model's maximum context length is 65536 tokens"));
    try std.testing.expect(!isContextOverflow(400, "{\"error\":{\"message\":\"Unrecognized request argument supplied: reasoning_effort\"}}"));
    try std.testing.expect(!isContextOverflow(400, ""));
    try std.testing.expect(!isContextOverflow(500, "prompt is too long"));
}

test "prompt caching: the last block of the last message carries the history breakpoint" {
    const alloc = std.testing.allocator;
    var first = try Message.initUser(alloc, "first");
    defer first.deinit(alloc);
    var reply = Message{ .role = .assistant };
    defer reply.deinit(alloc);
    try reply.content.append(alloc, .{ .tool_use = .{ .id = "t1", .name = "ls", .input_json = "{}" } });
    var result = Message{ .role = .user };
    defer result.deinit(alloc);
    try result.content.append(alloc, .{ .text = "note" });
    try result.content.append(alloc, .{ .tool_result = .{ .tool_use_id = "t1", .content = "a b" } });

    const body = try serializeRequest(alloc, "m", "", &.{ first, reply, result }, &.{}, 64, .{});
    defer alloc.free(body);
    // Short system prompt and no tools: the history breakpoint is the only one.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "cache_control"));
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":\"a b\",\"cache_control\":{\"type\":\"ephemeral\"}}]}]") != null);
}

test "prompt caching: a text or image block at the end takes the breakpoint too" {
    const alloc = std.testing.allocator;
    var text = try Message.initUser(alloc, "hi");
    defer text.deinit(alloc);
    const t_body = try serializeRequest(alloc, "m", "", &.{text}, &.{}, 64, .{});
    defer alloc.free(t_body);
    try std.testing.expect(std.mem.endsWith(u8, t_body, "{\"type\":\"text\",\"text\":\"hi\",\"cache_control\":{\"type\":\"ephemeral\"}}]}]}"));

    var img = Message{ .role = .user };
    defer img.deinit(alloc);
    try img.content.append(alloc, .{ .image = .{ .media_type = "image/png", .data = "iVBO" } });
    const i_body = try serializeRequest(alloc, "m", "", &.{img}, &.{}, 64, .{});
    defer alloc.free(i_body);
    try std.testing.expect(std.mem.indexOf(u8, i_body, "\"data\":\"iVBO\"},\"cache_control\":{\"type\":\"ephemeral\"}}]}]") != null);
}

test "prompt caching: a long system prompt and the last tool each carry a breakpoint" {
    const alloc = std.testing.allocator;
    var msg = try Message.initUser(alloc, "hi");
    defer msg.deinit(alloc);
    const long = "s" ** 2049;
    const tools = [_]ToolDefinition{ .{ .name = "a", .description = "", .input_schema_json = "{}" }, .{ .name = "b", .description = "", .input_schema_json = "{}" } };
    const body = try serializeRequest(alloc, "m", long, &.{msg}, &tools, 64, .{});
    defer alloc.free(body);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, body, "cache_control"));
    try std.testing.expect(std.mem.indexOf(u8, body, "\"system\":[{\"type\":\"text\",\"text\":\"" ++ long ++ "\",\"cache_control\":{\"type\":\"ephemeral\"}}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"name\":\"b\",\"description\":\"\",\"input_schema\":{},\"cache_control\":{\"type\":\"ephemeral\"}}]") != null);
}

test "prompt caching: a short system prompt stays a plain string" {
    const alloc = std.testing.allocator;
    var msg = try Message.initUser(alloc, "hi");
    defer msg.deinit(alloc);
    const body = try serializeRequest(alloc, "m", "be brief", &.{msg}, &.{}, 64, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, ",\"system\":\"be brief\"") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "cache_control"));
}

test "claude request: a user image goes as a base64 image block before the text" {
    const alloc = std.testing.allocator;
    var msg = Message{ .role = .user };
    defer msg.deinit(alloc);
    try msg.content.append(alloc, .{ .image = .{ .media_type = "image/png", .data = "iVBORw0KGgo=" } });
    try msg.content.append(alloc, .{ .text = "what is this?" });

    const body = try serializeRequest(alloc, "m", "", &.{msg}, &.{}, 64, .{});
    defer alloc.free(body);
    const want = "[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}},{\"type\":\"text\",\"text\":\"what is this?\",\"cache_control\":{\"type\":\"ephemeral\"}}]";
    try std.testing.expect(std.mem.indexOf(u8, body, want) != null);
}

test "hasImage: an image the user attached or a tool returned, not text alone" {
    const alloc = std.testing.allocator;
    var text = try Message.initUser(alloc, "hi");
    defer text.deinit(alloc);
    try std.testing.expect(!hasImage(&.{text}));

    var user_img = Message{ .role = .user };
    defer user_img.deinit(alloc);
    try user_img.content.append(alloc, .{ .image = .{ .media_type = "image/png", .data = "iVBO" } });
    try std.testing.expect(hasImage(&.{ text, user_img }));

    const blocks = [_]ContentBlock{.{ .image = .{ .media_type = "image/jpeg", .data = "/9j/" } }};
    var tool_img = Message{ .role = .user };
    defer tool_img.deinit(alloc);
    try tool_img.content.append(alloc, .{ .tool_result = .{ .tool_use_id = "t1", .content = "Image attached.", .content_blocks = &blocks } });
    try std.testing.expect(hasImage(&.{ text, tool_img }));
}

test "thinking: serialized back as received, before the tool call" {
    const alloc = std.testing.allocator;
    var reply = Message{ .role = .assistant };
    defer reply.content.deinit(alloc);
    try reply.content.append(alloc, .{ .thinking = .{ .thinking = "a \"q\"", .signature = "sig" } });
    try reply.content.append(alloc, .{ .redacted_thinking = "ZZ" });
    try reply.content.append(alloc, .{ .tool_use = .{ .id = "t1", .name = "ls", .input_json = "{}" } });
    const body = try serializeRequest(alloc, "m", "", &.{reply}, &.{}, 64, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"type\":\"thinking\",\"thinking\":\"a \\\"q\\\"\",\"signature\":\"sig\"},{\"type\":\"redacted_thinking\",\"data\":\"ZZ\"},{\"type\":\"tool_use\"") != null);
    try std.testing.expect(hasThinking(&.{reply}));
    var plain = try Message.initUser(alloc, "hi");
    defer plain.deinit(alloc);
    try std.testing.expect(!hasThinking(&.{plain}));
}

test "claudeThinkForm: budget only for the listed older ids" {
    try std.testing.expectEqual(ClaudeThinkForm.budget, claudeThinkForm("claude-sonnet-4-20250514"));
    try std.testing.expectEqual(ClaudeThinkForm.budget, claudeThinkForm("claude-haiku-4-5-20251001"));
    try std.testing.expectEqual(ClaudeThinkForm.adaptive, claudeThinkForm("claude-sonnet-4-6"));
    try std.testing.expectEqual(ClaudeThinkForm.adaptive, claudeThinkForm("claude-opus-5-5"));
    try std.testing.expectEqual(ClaudeThinkForm.none, claudeThinkForm("claude-3-5-haiku-20241022"));
}

fn thinkBody(model: []const u8, wire: ThinkingWire) ![]u8 {
    var msg = try Message.initUser(std.testing.allocator, "hi");
    defer msg.deinit(std.testing.allocator);
    return serializeRequest(std.testing.allocator, model, "", &.{msg}, &.{}, claudeMaxTokens(model, 8192, wire), wire);
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "/think wire: adaptive carries effort, block_binding and 64000; budget never carries block_binding" {
    const a = claudeThinking("claude-sonnet-4-6", .high, false);
    try std.testing.expectEqual(@as(u32, 64000), claudeMaxTokens("claude-sonnet-4-6", 8192, a));
    const a_body = try thinkBody("claude-sonnet-4-6", a);
    defer std.testing.allocator.free(a_body);
    try std.testing.expect(contains(a_body, ",\"thinking\":{\"type\":\"adaptive\",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}}"));
    try std.testing.expect(contains(a_body, ",\"output_config\":{\"effort\":\"high\"}"));
    try std.testing.expect(contains(a_body, "\"max_tokens\":64000"));

    const b = claudeThinking("claude-sonnet-4-20250514", .medium, false);
    try std.testing.expectEqual(@as(u32, 16384), claudeMaxTokens("claude-sonnet-4-20250514", 8192, b));
    const b_body = try thinkBody("claude-sonnet-4-20250514", b);
    defer std.testing.allocator.free(b_body);
    try std.testing.expect(contains(b_body, ",\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":8192}"));
    try std.testing.expect(!contains(b_body, "block_binding") and !contains(b_body, "output_config"));

    const m = claudeThinking("claude-opus-4-1", .max, false);
    try std.testing.expectEqual(@as(u32, 16000), m.budget_tokens);
    try std.testing.expectEqual(@as(u32, 24192), claudeMaxTokens("claude-opus-4-1", 8192, m));
}

test "/think wire: unset with thinking in history still sends adaptive and block_binding" {
    const w = claudeThinking("claude-opus-5-5", null, true);
    try std.testing.expect(w.kind == .adaptive and w.effort == null);
    const body = try thinkBody("claude-opus-5-5", w);
    defer std.testing.allocator.free(body);
    try std.testing.expect(contains(body, "block_binding") and !contains(body, "output_config"));

    const none = claudeThinking("claude-opus-5-5", null, false);
    try std.testing.expect(none.kind == .none);
    const none_body = try thinkBody("claude-opus-5-5", none);
    defer std.testing.allocator.free(none_body);
    try std.testing.expect(!contains(none_body, "\"thinking\""));
    // These models think unasked, so both bodies leave room for it.
    try std.testing.expect(contains(body, "\"max_tokens\":64000"));
    try std.testing.expect(contains(none_body, "\"max_tokens\":64000"));
    // off is off, history or not (spec §5).
    try std.testing.expect(claudeThinking("claude-opus-5-5", .off, true).kind == .none);
}

test "ThinkLevel.parse takes the tag names only" {
    try std.testing.expectEqual(@as(?ThinkLevel, .xhigh), ThinkLevel.parse("xhigh"));
    try std.testing.expectEqual(@as(?ThinkLevel, null), ThinkLevel.parse("bogus"));
}

test "isContextOverflow: Anthropic's max_tokens wording, llama.cpp and Qwen" {
    try std.testing.expect(isContextOverflow(400, "{\"error\":{\"message\":\"input length and `max_tokens` exceed context limit: 190000 + 24192 > 200000\"}}"));
    try std.testing.expect(isContextOverflow(400, "{\"error\":{\"message\":\"the request exceeds the available context size, try increasing it\"}}"));
    try std.testing.expect(isContextOverflow(400, "{\"error\":{\"message\":\"Range of input length should be [1, 30720]\"}}"));
}

test "claudeLevel: off becomes unset once the model has thought while off" {
    const opus = "claude-opus-5-5";
    try std.testing.expectEqual(@as(?ThinkLevel, null), claudeLevel(opus, .off, true));
    try std.testing.expectEqual(@as(?ThinkLevel, .off), claudeLevel(opus, .off, false));
    try std.testing.expectEqual(@as(?ThinkLevel, .high), claudeLevel(opus, .high, true));
    // Then a history with thinking gets block_binding, as unset does.
    try std.testing.expect(claudeThinking(opus, claudeLevel(opus, .off, true), true).kind == .adaptive);
    // Sonnet 5.5's notes between tool calls arrive as thinking; off stays off.
    try std.testing.expectEqual(@as(?ThinkLevel, .off), claudeLevel("claude-sonnet-5-5", .off, true));
}

test "/think off on Sonnet 5.5: between_tools on its own, and past thinking is left out" {
    const alloc = std.testing.allocator;
    const model = "claude-sonnet-5-5";
    const wire = claudeThinking(model, .off, true);
    var reply = Message{ .role = .assistant };
    defer reply.content.deinit(alloc);
    try reply.content.append(alloc, .{ .thinking = .{ .thinking = "note", .signature = "sig" } });
    try reply.content.append(alloc, .{ .text = "a" });
    try reply.content.append(alloc, .{ .redacted_thinking = "ZZ" });
    try reply.content.append(alloc, .{ .text = "b" });
    const body = try serializeRequest(alloc, model, "", &.{reply}, &.{}, claudeMaxTokens(model, 8192, wire), wire);
    defer alloc.free(body);
    try std.testing.expect(contains(body, ",\"thinking\":{\"type\":\"between_tools\"},\"messages\""));
    try std.testing.expect(contains(body, "\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\""));
    // Any other level keeps it; only Sonnet 5.5 takes between_tools.
    try std.testing.expect(claudeThinking(model, .low, true).kind == .adaptive);
    try std.testing.expect(claudeThinking("claude-sonnet-5", .off, true).kind == .none);
}
