// Copyright The Fantastic Planet - By David Clabaugh
//
// deepseek.zig — DeepSeek API client (OpenAI-compatible)
//
// DeepSeek V3: $0.14/$0.28 per MTok — 35x cheaper than Opus.
// Uses OpenAI chat completions format with tool_use support.
// Endpoint: https://api.deepseek.com/chat/completions
//
// This client reuses the same libcurl extern declarations from client.zig
// and the OpenAI SSE parser from openai_sse.zig.

const std = @import("std");
const curl_tls = @import("../curl_tls.zig");
const curl_timeouts = @import("curl_timeouts.zig");
const fsio = @import("../fsio.zig");
const stdio = @import("../stdio.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const protocol = @import("protocol.zig");
const openai_sse = @import("openai_sse.zig");
const sse = @import("sse.zig");

// ---------------------------------------------------------------------------
// libcurl extern declarations (same as client.zig)
// ---------------------------------------------------------------------------

const CURL = opaque {};
const CurlSlist = opaque {};

extern fn curl_easy_init() ?*CURL;
extern fn curl_easy_cleanup(handle: *CURL) void;
extern fn curl_easy_perform(handle: *CURL) CurlCode;
extern fn curl_easy_getinfo(handle: *CURL, info: c_int, ...) CurlCode;
extern fn curl_easy_setopt(handle: *CURL, option: c_int, ...) CurlCode;
extern fn curl_slist_append(list: ?*CurlSlist, string: [*:0]const u8) ?*CurlSlist;
extern fn curl_slist_free_all(list: *CurlSlist) void;
extern fn curl_easy_strerror(code: CurlCode) [*:0]const u8;

const CurlCode = enum(c_int) { ok = 0, aborted_by_callback = 42, _ };

const CURLOPT_URL: c_int = 10002;
const CURLOPT_HTTPHEADER: c_int = 10023;
const CURLOPT_POSTFIELDS: c_int = 10015;
const CURLOPT_POSTFIELDSIZE: c_int = 60;
const CURLOPT_WRITEFUNCTION: c_int = 20011;
const CURLOPT_WRITEDATA: c_int = 10001;
const CURLOPT_POST: c_int = 47;
const CURLINFO_RESPONSE_CODE: c_int = 0x200002;

// ---------------------------------------------------------------------------
// DeepSeek Client
// ---------------------------------------------------------------------------

pub const DeepSeekClient = struct {
    alloc: Allocator,
    api_key: []const u8,
    model: []const u8,
    api_url: []const u8,
    max_tokens: u32,
    /// Provider this client talks to, for the stderr lines. One client serves
    /// openai, deepseek, qwen and gemini, so a failure has to name the one that
    /// was asked rather than reading as DeepSeek for all of them.
    label: []const u8 = "openai",
    /// /think: low, medium or high (xhigh and max send high); off and null send nothing.
    reasoning_effort: ?protocol.ThinkLevel = null,

    pub fn init(
        alloc: Allocator,
        api_key: []const u8,
        model: []const u8,
    ) DeepSeekClient {
        return .{
            .alloc = alloc,
            .api_key = api_key,
            .model = model,
            .api_url = "https://api.deepseek.com/chat/completions",
            .max_tokens = 8192,
        };
    }

    /// Send a streaming chat completion request. Asks for usage in the stream;
    /// a server that refuses the field gets the request once more without it,
    /// and never again in this process.
    pub fn sendMessage(
        self: *const DeepSeekClient,
        system_prompt: []const u8,
        messages: []const protocol.Message,
        tools_defs: []const protocol.ToolDefinition,
        text_cb: ?sse.TextCallback,
    ) !protocol.Response {
        return self.sendOnce(system_prompt, messages, tools_defs, text_cb, stream_options_ok) catch |e| {
            if (e != error.StreamOptionsRejected) return e;
            stream_options_ok = false;
            stdio.stderr().print("[{s}] server refuses stream_options; asking again without usage\n", .{self.label}) catch {};
            return self.sendOnce(system_prompt, messages, tools_defs, text_cb, false);
        };
    }

    fn sendOnce(
        self: *const DeepSeekClient,
        system_prompt: []const u8,
        messages: []const protocol.Message,
        tools_defs: []const protocol.ToolDefinition,
        text_cb: ?sse.TextCallback,
        include_usage: bool,
    ) !protocol.Response {
        // Serialize request in OpenAI format
        const body = try serializeOpenAiRequest(
            self.alloc,
            self.model,
            system_prompt,
            messages,
            tools_defs,
            self.max_tokens,
            include_usage,
            self.reasoning_effort,
        );
        defer self.alloc.free(body);

        {
            const dbg = stdio.stderr();
            dbg.print("[{s}] request: {d} bytes (~{d}k tokens est)\n", .{ self.label, body.len, body.len / 3000 }) catch {};
        }

        // Initialize curl
        const handle = curl_easy_init() orelse return error.CurlInitFailed;
        curl_tls.configure(handle);
        defer curl_easy_cleanup(handle);

        // Set URL
        const url_z = try self.alloc.dupeZ(u8, self.api_url);
        defer self.alloc.free(url_z);
        _ = curl_easy_setopt(handle, CURLOPT_URL, url_z.ptr);

        // Build headers
        var headers: ?*CurlSlist = null;
        defer if (headers) |h| curl_slist_free_all(h);

        headers = curl_slist_append(headers, "Content-Type: application/json");

        // Bearer auth (OpenAI format)
        var auth_buf: [512]u8 = undefined;
        const auth_header = std.fmt.bufPrintZ(&auth_buf, "Authorization: Bearer {s}", .{self.api_key}) catch
            return error.ApiKeyTooLong;
        headers = curl_slist_append(headers, auth_header);

        _ = curl_easy_setopt(handle, CURLOPT_HTTPHEADER, headers);

        // Set POST body
        _ = curl_easy_setopt(handle, CURLOPT_POST, @as(c_long, 1));
        const body_z = try self.alloc.dupeZ(u8, body);
        defer self.alloc.free(body_z);
        _ = curl_easy_setopt(handle, CURLOPT_POSTFIELDS, body_z.ptr);
        _ = curl_easy_setopt(handle, CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(body.len)));

        // Set write callback for SSE streaming
        var parser = openai_sse.OpenAiStreamParser.init(self.alloc, text_cb);
        defer parser.deinit();

        _ = curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, &writeCallback);
        _ = curl_easy_setopt(handle, CURLOPT_WRITEDATA, &parser);

        // 10s to connect; after that only a stream gone quiet is dropped
        curl_timeouts.apply(handle, 10);

        // Perform with retry for rate limits
        const max_retries: usize = 3;
        var attempt: usize = 0;
        while (true) {
            const result = curl_easy_perform(handle);
            if (result != .ok) {
                const err_msg = curl_easy_strerror(result);
                const stderr = stdio.stderr();
                // 42: a /stop (curl_timeouts.zig), not a failure.
                if (result != .aborted_by_callback) stderr.print("\n[{s} curl error] {s}\n", .{ self.label, err_msg }) catch {};
                return error.CurlRequestFailed;
            }

            var http_code: c_long = 0;
            _ = curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &http_code);

            if (http_code == 200) break;

            if (http_code == 429 and attempt < max_retries) {
                attempt += 1;
                const wait_secs: u64 = std.math.shl(u64, 2, @as(u6, @intCast(attempt - 1)));
                const stderr = stdio.stderr();
                stderr.print("\n[{s}] Rate limited, waiting {d}s ({d}/{d})...\n", .{ self.label, wait_secs, attempt, max_retries }) catch {};
                fsio.sleepNs(wait_secs * 1_000_000_000);
                parser.reset();
                continue;
            }

            if (include_usage and rejectsStreamOptions(http_code, parser.raw_head.items)) return error.StreamOptionsRejected;

            const stderr = stdio.stderr();
            const error_text = parser.httpErrorText();
            if (error_text.len > 0) {
                stderr.print("\n[{s} HTTP {d}] {s}\n", .{ self.label, http_code, error_text }) catch {};
            } else {
                stderr.print("\n[{s} HTTP {d}] Request failed\n", .{ self.label, http_code }) catch {};
            }

            if (protocol.isContextOverflow(http_code, parser.raw_head.items)) return error.ContextOverflow;
            return error.HttpError;
        }

        // A provider error frame inside a 200 means the request failed even
        // though the status said otherwise. Returning the parser's empty
        // response instead would report a refused request as a blank answer.
        if (parser.stream_failed) {
            const stderr = stdio.stderr();
            stderr.print("\n[{s}] stream error: {s}\n", .{
                self.label,
                parser.stream_error orelse "provider reported an error frame",
            }) catch {};
            return error.HttpError;
        }

        var resp = parser.toResponse();
        resp.backend = self.label;
        resp.model = self.model;
        return resp;
    }
};

/// Whether servers here take `stream_options` (usage in the stream). Process
/// wide, as fallback clients are built per call; agents run on one thread.
var stream_options_ok: bool = true;

/// An older OpenAI-compatible server answers 400 naming the field it does not know.
pub fn rejectsStreamOptions(http_code: c_long, body: []const u8) bool {
    // 422: servers that validate the body strictly (FastAPI/pydantic).
    return (http_code == 400 or http_code == 422) and std.mem.indexOf(u8, body, "stream_options") != null;
}

/// curl write callback for OpenAI SSE streaming
fn writeCallback(
    ptr: [*]const u8,
    size: usize,
    nmemb: usize,
    userdata: *openai_sse.OpenAiStreamParser,
) callconv(.c) usize {
    const total = size * nmemb;
    userdata.feed(ptr[0..total]) catch return 0;
    return total;
}

// ---------------------------------------------------------------------------
// OpenAI-format request serialization
// ---------------------------------------------------------------------------

/// Serialize messages into OpenAI chat completions format.
fn serializeOpenAiRequest(
    alloc: Allocator,
    model: []const u8,
    system_prompt: []const u8,
    messages: []const protocol.Message,
    tools_defs: []const protocol.ToolDefinition,
    max_tokens: u32,
    include_usage: bool,
    reasoning_effort: ?protocol.ThinkLevel,
) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    const w = &buf.writer;

    try w.writeAll("{\"model\":\"");
    try writeJsonStr(w, model);
    try w.writeAll("\",\"max_tokens\":");
    try w.print("{d}", .{max_tokens});
    try w.writeAll(",\"stream\":true");
    if (include_usage) try w.writeAll(",\"stream_options\":{\"include_usage\":true}");
    if (reasoning_effort) |e| if (e != .off) try w.print(",\"reasoning_effort\":\"{s}\"", .{switch (e) {
        .low => "low",
        .medium => "medium",
        else => "high",
    }});

    // Messages array (system message first, then conversation)
    try w.writeAll(",\"messages\":[");

    // System message
    if (system_prompt.len > 0) {
        try w.writeAll("{\"role\":\"system\",\"content\":\"");
        try writeJsonStr(w, system_prompt);
        try w.writeAll("\"}");
    }

    // Conversation messages — properly handle tool_use and tool_result blocks
    var need_comma = (system_prompt.len > 0);
    for (messages) |msg| {
        // First pass: classify what this message contains
        var has_tool_use = false;
        var has_tool_result = false;
        var has_text = false;
        var has_image = false;
        for (msg.content.items) |block| {
            switch (block) {
                .tool_use => has_tool_use = true,
                .tool_result => has_tool_result = true,
                .text => has_text = true,
                .image => has_image = true,
                .thinking, .redacted_thinking => {}, // Claude's own; other APIs take none
            }
        }

        // Assistant message with tool_use → serialize as tool_calls array
        if (msg.role == .assistant and has_tool_use) {
            if (need_comma) try w.writeByte(',');
            need_comma = true;
            try w.writeAll("{\"role\":\"assistant\"");

            // Include text content if present alongside tool calls
            if (has_text) {
                try w.writeAll(",\"content\":\"");
                var text_first = true;
                for (msg.content.items) |block| {
                    switch (block) {
                        .text => |text| {
                            if (!text_first) try writeJsonStr(w, "\n");
                            try writeJsonStr(w, text);
                            text_first = false;
                        },
                        else => {},
                    }
                }
                try w.writeByte('"');
            } else {
                try w.writeAll(",\"content\":null");
            }

            try w.writeAll(",\"tool_calls\":[");
            var tc_first = true;
            for (msg.content.items) |block| {
                switch (block) {
                    .tool_use => |tu| {
                        if (!tc_first) try w.writeByte(',');
                        tc_first = false;
                        try w.writeAll("{\"id\":\"");
                        try writeJsonStr(w, tu.id);
                        try w.writeAll("\",\"type\":\"function\",\"function\":{\"name\":\"");
                        try writeJsonStr(w, tu.name);
                        try w.writeAll("\",\"arguments\":\"");
                        try writeJsonStr(w, tu.input_json);
                        try w.writeAll("\"}}");
                    },
                    else => {},
                }
            }
            try w.writeAll("]}");
            continue;
        }

        // User message with tool_result → each result becomes a {"role":"tool",...} message
        if (has_tool_result) {
            for (msg.content.items) |block| {
                switch (block) {
                    .tool_result => |tr| {
                        if (need_comma) try w.writeByte(',');
                        need_comma = true;
                        try w.writeAll("{\"role\":\"tool\",\"tool_call_id\":\"");
                        try writeJsonStr(w, tr.tool_use_id);
                        try w.writeAll("\",\"content\":\"");
                        try writeJsonStr(w, tr.content);
                        try w.writeAll("\"}");
                    },
                    .text => |text| {
                        // Non-tool text in same message → separate user message
                        if (text.len > 0) {
                            if (need_comma) try w.writeByte(',');
                            need_comma = true;
                            try w.writeAll("{\"role\":\"user\",\"content\":\"");
                            try writeJsonStr(w, text);
                            try w.writeAll("\"}");
                        }
                    },
                    else => {},
                }
            }
            // A tool message carries text only, so an image a tool returned
            // (camera, screenshot, view) follows as a user message.
            for (msg.content.items) |block| {
                const blocks = switch (block) {
                    .tool_result => |tr| tr.content_blocks orelse continue,
                    else => continue,
                };
                for (blocks) |cb| switch (cb) {
                    .image => |img| {
                        try w.writeAll(",{\"role\":\"user\",\"content\":[");
                        try writeImageUrlPart(w, img);
                        try w.writeAll("]}");
                    },
                    else => {},
                };
            }
            continue;
        }

        // Regular message (user/assistant text only)
        if (need_comma) try w.writeByte(',');
        need_comma = true;
        try w.writeAll("{\"role\":\"");
        try w.writeAll(msg.role.toString());
        if (has_image) {
            // Vision takes content parts: each image as a data: URL, the text beside it.
            try w.writeAll("\",\"content\":[");
            var part_first = true;
            for (msg.content.items) |block| {
                switch (block) {
                    .image => |img| {
                        if (!part_first) try w.writeByte(',');
                        part_first = false;
                        try writeImageUrlPart(w, img);
                    },
                    .text => |text| {
                        if (!part_first) try w.writeByte(',');
                        part_first = false;
                        try w.writeAll("{\"type\":\"text\",\"text\":\"");
                        try writeJsonStr(w, text);
                        try w.writeAll("\"}");
                    },
                    else => {},
                }
            }
            try w.writeAll("]}");
            continue;
        }
        try w.writeAll("\",\"content\":\"");
        var parts: usize = 0;
        for (msg.content.items) |block| {
            if (block == .thinking or block == .redacted_thinking) continue; // Claude's own
            if (parts > 0) try w.writeAll("\\n");
            parts += 1;
            switch (block) {
                .text => |text| try writeJsonStr(w, text),
                .image => try w.writeAll("[image]"),
                else => {},
            }
        }
        try w.writeAll("\"}");
    }
    try w.writeByte(']');

    // Tools array (OpenAI function calling format)
    if (tools_defs.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (tools_defs, 0..) |tool, ti| {
            if (ti > 0) try w.writeByte(',');
            try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":\"");
            try writeJsonStr(w, tool.name);
            try w.writeAll("\",\"description\":\"");
            try writeJsonStr(w, tool.description);
            try w.writeAll("\",\"parameters\":");
            try w.writeAll(tool.input_schema_json);
            try w.writeAll("}}");
        }
        try w.writeByte(']');
    }

    try w.writeByte('}');
    return buf.toOwnedSlice();
}

/// An image as an OpenAI content part: a data: URL.
fn writeImageUrlPart(w: anytype, img: protocol.ImageSource) !void {
    try w.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
    try writeJsonStr(w, img.media_type);
    try w.writeAll(";base64,");
    try w.writeAll(img.data); // base64 is JSON-safe
    try w.writeAll("\"}}");
}

/// Write a JSON-escaped string (without surrounding quotes).
fn writeJsonStr(w: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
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

test "openai request: a user image goes as an image_url part beside the text" {
    const alloc = std.testing.allocator;
    var msg = protocol.Message{ .role = .user };
    defer msg.deinit(alloc);
    try msg.content.append(alloc, .{ .image = .{ .media_type = "image/png", .data = "iVBORw0KGgo=" } });
    try msg.content.append(alloc, .{ .text = "what is this?" });

    const body = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, false, null);
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body,
        \\{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgo="}},{"type":"text","text":"what is this?"}]}
    ) != null);
}

test "openai request: a text-only message stays a plain string" {
    const alloc = std.testing.allocator;
    var msg = try protocol.Message.initUser(alloc, "hi");
    defer msg.deinit(alloc);

    const body = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, false, null);
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body,
        \\{"role":"user","content":"hi"}
    ) != null);
}

test "openai request: an image a tool returned follows its tool message as a user message" {
    const alloc = std.testing.allocator;
    const blocks = [_]protocol.ContentBlock{.{ .image = .{ .media_type = "image/jpeg", .data = "/9j/" } }};
    var msg = protocol.Message{ .role = .user };
    defer msg.deinit(alloc);
    try msg.content.append(alloc, .{ .tool_result = .{ .tool_use_id = "t1", .content = "Image attached.", .content_blocks = &blocks } });

    const body = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, false, null);
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body,
        \\{"role":"tool","tool_call_id":"t1","content":"Image attached."},{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,/9j/"}}]}
    ) != null);
}

test "stream_options: sent when asked, and a 400 naming it is recognised" {
    const alloc = std.testing.allocator;
    var msg = try protocol.Message.initUser(alloc, "hi");
    defer msg.deinit(alloc);
    const with = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, true, null);
    defer alloc.free(with);
    try std.testing.expect(std.mem.indexOf(u8, with, ",\"stream\":true,\"stream_options\":{\"include_usage\":true}") != null);
    const without = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, false, null);
    defer alloc.free(without);
    try std.testing.expect(std.mem.indexOf(u8, without, "stream_options") == null);

    try std.testing.expect(rejectsStreamOptions(400, "{\"error\":{\"message\":\"Unrecognized request argument supplied: stream_options\"}}"));
    try std.testing.expect(!rejectsStreamOptions(400, "{\"error\":{\"message\":\"bad model\"}}"));
    try std.testing.expect(!rejectsStreamOptions(500, "stream_options"));
}

test "openai request: a Claude thinking block is left out, the text kept" {
    const alloc = std.testing.allocator;
    var reply = protocol.Message{ .role = .assistant };
    defer reply.content.deinit(alloc);
    try reply.content.append(alloc, .{ .thinking = .{ .thinking = "secret plan", .signature = "sig" } });
    try reply.content.append(alloc, .{ .text = "ok" });
    const body = try serializeOpenAiRequest(alloc, "m", "", &.{reply}, &.{}, 64, false, null);
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "secret plan") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"ok\"") != null);
}

test "reasoning_effort: xhigh sends high; unset and off send nothing" {
    const alloc = std.testing.allocator;
    var msg = try protocol.Message.initUser(alloc, "hi");
    defer msg.deinit(alloc);
    const x = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, false, .xhigh);
    defer alloc.free(x);
    try std.testing.expect(std.mem.indexOf(u8, x, ",\"reasoning_effort\":\"high\"") != null);
    const n = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, false, null);
    defer alloc.free(n);
    const o = try serializeOpenAiRequest(alloc, "m", "", &.{msg}, &.{}, 64, false, .off);
    defer alloc.free(o);
    try std.testing.expect(std.mem.indexOf(u8, n, "reasoning_effort") == null and std.mem.indexOf(u8, o, "reasoning_effort") == null);
}

test "stream_options: a strict server's 422 is recognised too" {
    try std.testing.expect(rejectsStreamOptions(422, "{\"detail\":[{\"loc\":[\"body\",\"stream_options\"],\"msg\":\"extra fields not permitted\"}]}"));
}
