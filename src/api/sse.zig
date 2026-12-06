// Copyright The Fantastic Planet - By David Clabaugh
//
// sse.zig — Server-Sent Events parser for Anthropic streaming API
//
// Parses the SSE wire format:
//   "event: <type>\n"
//   "data: <json>\n"
//   "\n"  (blank line = dispatch event)
//
// The Anthropic streaming API sends these event types:
//   message_start        — contains message metadata
//   content_block_start  — new content block (text or tool_use)
//   content_block_delta  — incremental content (text_delta or input_json_delta)
//   content_block_stop   — block complete
//   message_delta        — stop_reason, usage
//   message_stop         — stream complete
//   ping                 — keepalive
//   error                — API error

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const protocol = @import("protocol.zig");

pub const EventType = enum {
    message_start,
    content_block_start,
    content_block_delta,
    content_block_stop,
    message_delta,
    message_stop,
    ping,
    @"error",
    unknown,
};

pub const Event = struct {
    event_type: EventType,
    data: []const u8,
};

/// Callback type for streaming text output.
pub const TextCallback = *const fn (text: []const u8) void;

/// Accumulated state for parsing a streaming response.
pub const StreamParser = struct {
    alloc: Allocator,
    /// Accumulated text blocks (full text of each text content block)
    text_blocks: ArrayList([]u8) = .empty,
    /// Accumulated tool_use blocks: each entry is {id, name, accumulated_input_json}
    tool_ids: ArrayList([]u8) = .empty,
    tool_names: ArrayList([]u8) = .empty,
    tool_inputs: ArrayList(ArrayList(u8)) = .empty,
    /// Claude's thinking blocks: their text and signature, and redacted data.
    thinking_texts: ArrayList(ArrayList(u8)) = .empty,
    thinking_sigs: ArrayList(ArrayList(u8)) = .empty,
    redacted: ArrayList([]u8) = .empty,
    /// Every block in the order its content_block_start arrived: Claude needs
    /// thinking sent back where it was, before the tool call it led to.
    order: ArrayList(Slot) = .empty,
    /// Current block type being accumulated ("text" or "tool_use")
    current_block_type: ?[]const u8 = null,
    current_block_index: ?usize = null,
    /// Stop reason from message_delta
    stop_reason: protocol.StopReason = .unknown,
    /// Callback for streaming text to terminal
    text_cb: ?TextCallback = null,
    /// Line buffer for partial lines from curl chunks
    line_buf: ArrayList(u8) = .empty,
    /// Current event type (set by "event:" line)
    pending_event_type: ?EventType = null,
    /// An `event: error` arrived inside a 200 stream (overloaded_error and the
    /// like). The client turns it into a failed request, as openai_sse does.
    stream_failed: bool = false,
    /// That event's message, owned. Optional — stream_failed stands on its own.
    stream_error: ?[]u8 = null,
    /// Owned: what to tell the user when the stop reason is refusal.
    refusal: ?[]u8 = null,
    /// The first bytes of the body as sent. An error body is JSON, not SSE, and
    /// the line buffer is cleared at its newline; httpErrorText reads it here.
    raw_head: ArrayList(u8) = .empty,
    /// From message_start (input, cache) and message_delta (output, cumulative).
    usage: protocol.Usage = .{},

    const raw_head_cap = 4096;

    /// A block's kind and its index in that kind's list (text: the stream index).
    const Slot = struct { kind: enum { text, tool, thinking, redacted }, i: usize };

    fn freeThinking(self: *StreamParser) void {
        for (self.thinking_texts.items) |*t| t.deinit(self.alloc);
        for (self.thinking_sigs.items) |*t| t.deinit(self.alloc);
        for (self.redacted.items) |d| self.alloc.free(d);
    }

    pub fn init(alloc: Allocator, text_cb: ?TextCallback) StreamParser {
        return .{
            .alloc = alloc,
            .text_cb = text_cb,
        };
    }

    pub fn deinit(self: *StreamParser) void {
        for (self.text_blocks.items) |tb| self.alloc.free(tb);
        self.text_blocks.deinit(self.alloc);
        for (self.tool_ids.items) |id| self.alloc.free(id);
        self.tool_ids.deinit(self.alloc);
        for (self.tool_names.items) |n| self.alloc.free(n);
        self.tool_names.deinit(self.alloc);
        for (self.tool_inputs.items) |*inp| inp.deinit(self.alloc);
        self.tool_inputs.deinit(self.alloc);
        self.freeThinking();
        self.thinking_texts.deinit(self.alloc);
        self.thinking_sigs.deinit(self.alloc);
        self.redacted.deinit(self.alloc);
        self.order.deinit(self.alloc);
        self.line_buf.deinit(self.alloc);
        if (self.stream_error) |msg| self.alloc.free(msg);
        if (self.refusal) |msg| self.alloc.free(msg);
        self.raw_head.deinit(self.alloc);
    }

    /// Reset accumulated state for retry (e.g., after HTTP 429).
    /// Frees all collected data but retains ArrayList capacity for reuse.
    pub fn reset(self: *StreamParser) void {
        for (self.text_blocks.items) |tb| self.alloc.free(tb);
        self.text_blocks.clearRetainingCapacity();
        for (self.tool_ids.items) |id| self.alloc.free(id);
        self.tool_ids.clearRetainingCapacity();
        for (self.tool_names.items) |n| self.alloc.free(n);
        self.tool_names.clearRetainingCapacity();
        for (self.tool_inputs.items) |*inp| inp.deinit(self.alloc);
        self.tool_inputs.clearRetainingCapacity();
        self.freeThinking();
        self.thinking_texts.clearRetainingCapacity();
        self.thinking_sigs.clearRetainingCapacity();
        self.redacted.clearRetainingCapacity();
        self.order.clearRetainingCapacity();
        self.line_buf.clearRetainingCapacity();
        self.current_block_type = null;
        self.current_block_index = null;
        self.stop_reason = .unknown;
        self.pending_event_type = null;
        self.stream_failed = false;
        if (self.stream_error) |msg| self.alloc.free(msg);
        self.stream_error = null;
        if (self.refusal) |msg| self.alloc.free(msg);
        self.refusal = null;
        self.raw_head.clearRetainingCapacity();
        self.usage = .{};
    }

    /// Feed a chunk of raw SSE data from curl. May contain partial lines.
    pub fn feed(self: *StreamParser, chunk: []const u8) !void {
        const room = raw_head_cap - self.raw_head.items.len;
        try self.raw_head.appendSlice(self.alloc, chunk[0..@min(room, chunk.len)]);
        for (chunk) |byte| {
            if (byte == '\n') {
                const line = self.line_buf.items;
                try self.processLine(line);
                self.line_buf.clearRetainingCapacity();
            } else {
                try self.line_buf.append(self.alloc, byte);
            }
        }
    }

    fn processLine(self: *StreamParser, line: []const u8) !void {
        // Skip carriage returns
        const trimmed = if (line.len > 0 and line[line.len - 1] == '\r')
            line[0 .. line.len - 1]
        else
            line;

        if (trimmed.len == 0) {
            // Blank line = dispatch pending event
            self.pending_event_type = null;
            return;
        }

        if (fieldValue(trimmed, "event")) |event_name| {
            self.pending_event_type = parseEventType(event_name);
            return;
        }

        if (fieldValue(trimmed, "data")) |data| {
            const etype = self.pending_event_type orelse return;
            try self.handleEvent(etype, data);
            return;
        }
    }

    fn handleEvent(self: *StreamParser, etype: EventType, data: []const u8) !void {
        switch (etype) {
            .message_start => self.handleMessageStart(data),
            .content_block_start => try self.handleBlockStart(data),
            .content_block_delta => try self.handleBlockDelta(data),
            .content_block_stop => self.handleBlockStop(),
            .message_delta => try self.handleMessageDelta(data),
            .@"error" => self.handleError(data),
            else => {},
        }
    }

    fn handleBlockStart(self: *StreamParser, data: []const u8) !void {
        // Parse: {"type":"content_block_start","index":N,"content_block":{"type":"text",...}}
        // or:   {"type":"content_block_start","index":N,"content_block":{"type":"tool_use","id":"...","name":"..."}}
        const idx = extractIndex(data);
        self.current_block_index = idx;

        if (findJsonString(data, "content_block")) |block_json| {
            if (findJsonString(block_json, "type")) |btype| {
                if (std.mem.eql(u8, btype, "text")) {
                    self.current_block_type = "text";
                    // Ensure we have a text block at this index
                    while (self.text_blocks.items.len <= (idx orelse 0)) {
                        const empty = try self.alloc.alloc(u8, 0);
                        try self.text_blocks.append(self.alloc, empty);
                    }
                    try self.order.append(self.alloc, .{ .kind = .text, .i = idx orelse 0 });
                } else if (std.mem.eql(u8, btype, "tool_use")) {
                    self.current_block_type = "tool_use";
                    // Extract id and name
                    const id = findJsonString(block_json, "id") orelse "";
                    const name = findJsonString(block_json, "name") orelse "";
                    const id_copy = try self.alloc.dupe(u8, id);
                    const name_copy = try self.alloc.dupe(u8, name);
                    try self.tool_ids.append(self.alloc, id_copy);
                    try self.tool_names.append(self.alloc, name_copy);
                    try self.tool_inputs.append(self.alloc, .empty);
                    try self.order.append(self.alloc, .{ .kind = .tool, .i = self.tool_ids.items.len - 1 });
                } else if (std.mem.eql(u8, btype, "thinking")) {
                    self.current_block_type = "thinking";
                    try self.thinking_texts.append(self.alloc, .empty);
                    try self.thinking_sigs.append(self.alloc, .empty);
                    try self.order.append(self.alloc, .{ .kind = .thinking, .i = self.thinking_texts.items.len - 1 });
                } else if (std.mem.eql(u8, btype, "redacted_thinking")) {
                    self.current_block_type = "redacted_thinking";
                    try self.redacted.append(self.alloc, try self.alloc.dupe(u8, findJsonString(block_json, "data") orelse ""));
                    try self.order.append(self.alloc, .{ .kind = .redacted, .i = self.redacted.items.len - 1 });
                }
            }
        }
    }

    fn handleBlockDelta(self: *StreamParser, data: []const u8) !void {
        // text_delta: {"type":"content_block_delta","index":N,"delta":{"type":"text_delta","text":"..."}}
        // input_json_delta: {"type":"content_block_delta","index":N,"delta":{"type":"input_json_delta","partial_json":"..."}}

        if (findJsonString(data, "delta")) |delta_json| {
            if (findJsonString(delta_json, "type")) |dtype| {
                if (std.mem.eql(u8, dtype, "text_delta")) {
                    if (findJsonString(delta_json, "text")) |text| {
                        // Stream text to terminal immediately
                        if (self.text_cb) |cb| {
                            cb(text);
                        }
                        // Accumulate for history
                        const idx = self.current_block_index orelse 0;
                        if (idx < self.text_blocks.items.len) {
                            const old = self.text_blocks.items[idx];
                            const new = try self.alloc.alloc(u8, old.len + text.len);
                            @memcpy(new[0..old.len], old);
                            @memcpy(new[old.len..], text);
                            self.alloc.free(old);
                            self.text_blocks.items[idx] = new;
                        }
                    }
                } else if (std.mem.eql(u8, dtype, "thinking_delta")) {
                    // Never shown: thinking is not passed to text_cb.
                    if (findJsonString(delta_json, "thinking")) |t| if (self.thinking_texts.items.len > 0) {
                        try self.thinking_texts.items[self.thinking_texts.items.len - 1].appendSlice(self.alloc, t);
                    };
                } else if (std.mem.eql(u8, dtype, "signature_delta")) {
                    if (findJsonString(delta_json, "signature")) |sig| if (self.thinking_sigs.items.len > 0) {
                        try self.thinking_sigs.items[self.thinking_sigs.items.len - 1].appendSlice(self.alloc, sig);
                    };
                } else if (std.mem.eql(u8, dtype, "input_json_delta")) {
                    if (findJsonString(delta_json, "partial_json")) |pjson| {
                        // Accumulate tool input JSON fragments
                        if (self.tool_inputs.items.len > 0) {
                            const last_idx = self.tool_inputs.items.len - 1;
                            try self.tool_inputs.items[last_idx].appendSlice(self.alloc, pjson);
                        }
                    }
                }
            }
        }
    }

    fn handleBlockStop(self: *StreamParser) void {
        self.current_block_type = null;
        self.current_block_index = null;
    }

    fn handleMessageDelta(self: *StreamParser, data: []const u8) !void {
        // {"type":"message_delta","delta":{"stop_reason":"end_turn",...}}
        if (findJsonString(data, "stop_reason")) |sr| {
            self.stop_reason = protocol.StopReason.fromString(sr);
            if (self.stop_reason == .refusal) {
                // "stop_details":{"category":"cyber","explanation":"..."}, each may be null
                const category = findJsonString(data, "category");
                const why = findJsonString(data, "explanation");
                if (self.refusal) |old| self.alloc.free(old);
                self.refusal = null;
                self.refusal = try std.fmt.allocPrint(self.alloc, "Claude declined this request{s}{s}{s}{s}{s}", .{
                    if (category != null) " (" else "", category orelse "", if (category != null) ")" else "",
                    if (why != null) ": " else ".",     why orelse "",
                });
            }
        }
        // Cumulative: the last one is the call's total.
        if (findJsonUint(data, "output_tokens")) |n| {
            self.usage.output = n;
            self.usage.reported = true;
        }
    }

    fn handleMessageStart(self: *StreamParser, data: []const u8) void {
        // {"type":"message_start","message":{...,"usage":{"input_tokens":N,
        //   "cache_creation_input_tokens":N,"cache_read_input_tokens":N,...}}}
        const input = findJsonUint(data, "input_tokens") orelse return;
        self.usage.input = input;
        self.usage.cache_write = findJsonUint(data, "cache_creation_input_tokens") orelse 0;
        self.usage.cache_read = findJsonUint(data, "cache_read_input_tokens") orelse 0;
        self.usage.reported = true;
    }

    fn handleError(self: *StreamParser, data: []const u8) void {
        // {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
        const message = findJsonString(data, "message") orelse data;
        if (self.stream_error) |old| self.alloc.free(old);
        self.stream_error = self.alloc.dupe(u8, message) catch null;
        self.stream_failed = true;
    }

    /// Get accumulated raw text from text_blocks (useful for error response bodies).
    /// Returns the first text block if present, or the current line buffer content.
    pub fn getAccumulatedText(self: *StreamParser) []const u8 {
        for (self.text_blocks.items) |tb| {
            if (tb.len > 0) return tb;
        }
        // On error responses, the body isn't SSE so it stays in the line buffer
        if (self.line_buf.items.len > 0) return self.line_buf.items;
        return "";
    }

    /// A non-2xx body, for the error line and for isContextOverflow: the body's
    /// message when it has one, else its first 500 bytes.
    pub fn httpErrorText(self: *const StreamParser) []const u8 {
        const body = std.mem.trim(u8, self.raw_head.items, " \t\r\n");
        return findJsonString(body, "message") orelse body[0..@min(body.len, 500)];
    }

    /// Build a Response from the accumulated stream state.
    pub fn toResponse(self: *StreamParser) !protocol.Response {
        var resp = protocol.Response.init(self.alloc);
        resp.stop_reason = self.stop_reason;
        if (self.refusal) |msg| resp.refusal = try self.alloc.dupe(u8, msg);
        resp.usage = self.usage;

        for (self.order.items) |slot| switch (slot.kind) {
            .text => {
                const tb = self.text_blocks.items[slot.i];
                if (tb.len > 0) try resp.content.append(self.alloc, .{ .text = try self.alloc.dupe(u8, tb) });
            },
            .tool => {
                const raw_input = self.tool_inputs.items[slot.i].items;
                // Default to "{}" if accumulated input is empty (tool called with no args)
                try resp.content.append(self.alloc, .{ .tool_use = .{
                    .id = try self.alloc.dupe(u8, self.tool_ids.items[slot.i]),
                    .name = try self.alloc.dupe(u8, self.tool_names.items[slot.i]),
                    .input_json = try self.alloc.dupe(u8, if (raw_input.len == 0) "{}" else raw_input),
                } });
            },
            .thinking => try resp.content.append(self.alloc, .{ .thinking = .{
                .thinking = try self.alloc.dupe(u8, self.thinking_texts.items[slot.i].items),
                .signature = try self.alloc.dupe(u8, self.thinking_sigs.items[slot.i].items),
            } }),
            .redacted => try resp.content.append(self.alloc, .{ .redacted_thinking = try self.alloc.dupe(u8, self.redacted.items[slot.i]) }),
        };

        return resp;
    }
};

// ---------------------------------------------------------------------------
// Minimal JSON helpers (no full parser needed — we extract known fields)
// ---------------------------------------------------------------------------

fn parseEventType(name: []const u8) EventType {
    if (std.mem.eql(u8, name, "message_start")) return .message_start;
    if (std.mem.eql(u8, name, "content_block_start")) return .content_block_start;
    if (std.mem.eql(u8, name, "content_block_delta")) return .content_block_delta;
    if (std.mem.eql(u8, name, "content_block_stop")) return .content_block_stop;
    if (std.mem.eql(u8, name, "message_delta")) return .message_delta;
    if (std.mem.eql(u8, name, "message_stop")) return .message_stop;
    if (std.mem.eql(u8, name, "ping")) return .ping;
    if (std.mem.eql(u8, name, "error")) return .@"error";
    return .unknown;
}

/// The value of SSE field `name` on this line, or null for any other line.
/// The spec strips one optional space after the colon: "data: x" and "data:x"
/// both carry "x".
pub fn fieldValue(line: []const u8, comptime name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, name ++ ":")) return null;
    const value = line[name.len + 1 ..];
    return if (value.len > 0 and value[0] == ' ') value[1..] else value;
}

/// The unsigned integer after `"key":`, or null when the key is missing or its
/// value is not a number (`null`, a string).
pub fn findJsonUint(json: []const u8, key: []const u8) ?u64 {
    var search_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;
    const pos = std.mem.indexOf(u8, json, needle) orelse return null;
    var start = pos + needle.len;
    while (start < json.len and (json[start] == ' ' or json[start] == '\t')) : (start += 1) {}
    var end = start;
    while (end < json.len and json[end] >= '0' and json[end] <= '9') : (end += 1) {}
    if (end == start) return null;
    return std.fmt.parseInt(u64, json[start..end], 10) catch null;
}

/// Extract the value of "index":N from JSON
fn extractIndex(json: []const u8) ?usize {
    const needle = "\"index\":";
    const pos = std.mem.indexOf(u8, json, needle) orelse return null;
    const start = pos + needle.len;
    if (start >= json.len) return null;
    var end = start;
    while (end < json.len and json[end] >= '0' and json[end] <= '9') : (end += 1) {}
    if (end == start) return null;
    return std.fmt.parseInt(usize, json[start..end], 10) catch null;
}

/// Find the string value for a given key in JSON. Returns the unescaped content
/// between quotes. For nested objects, finds the key and returns a reasonable
/// substring. This is a lightweight extractor, not a full JSON parser.
pub fn findJsonString(json: []const u8, key: []const u8) ?[]const u8 {
    // Search for "key": or "key":"
    var search_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;

    const pos = std.mem.indexOf(u8, json, needle) orelse return null;
    var i = pos + needle.len;

    // Skip whitespace
    while (i < json.len and (json[i] == ' ' or json[i] == '\t')) : (i += 1) {}
    if (i >= json.len) return null;

    if (json[i] == '"') {
        // String value — find the closing quote (handling escapes)
        i += 1;
        const start = i;
        while (i < json.len) {
            if (json[i] == '\\') {
                i += 2; // skip escaped char
                continue;
            }
            if (json[i] == '"') {
                return unescapeJson(json[start..i]);
            }
            i += 1;
        }
        return null;
    }

    if (json[i] == '{') {
        // Object value — find matching closing brace
        var depth: u32 = 1;
        const start = i;
        i += 1;
        while (i < json.len and depth > 0) {
            if (json[i] == '{') depth += 1;
            if (json[i] == '}') depth -= 1;
            if (json[i] == '"') {
                // Skip string contents
                i += 1;
                while (i < json.len and json[i] != '"') {
                    if (json[i] == '\\') i += 1;
                    i += 1;
                }
            }
            i += 1;
        }
        return json[start..i];
    }

    return null;
}

/// Module-level buffer for JSON string unescaping.
/// Safe for single-threaded use; each findJsonString result is consumed before the next call.
var unescape_buf: [32768]u8 = undefined;

/// Unescape JSON string escapes (\n, \t, \\, \", \/, \r, \uXXXX).
/// Returns a slice into the module-level buffer, or the original slice if no escapes.
pub fn unescapeJson(s: []const u8) []const u8 {
    // Fast path: no backslashes
    if (std.mem.indexOf(u8, s, "\\") == null) return s;

    var out: usize = 0;
    var i: usize = 0;
    while (i < s.len and out < unescape_buf.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            switch (s[i]) {
                'n' => {
                    unescape_buf[out] = '\n';
                    out += 1;
                },
                'r' => {
                    unescape_buf[out] = '\r';
                    out += 1;
                },
                't' => {
                    unescape_buf[out] = '\t';
                    out += 1;
                },
                '"' => {
                    unescape_buf[out] = '"';
                    out += 1;
                },
                '\\' => {
                    unescape_buf[out] = '\\';
                    out += 1;
                },
                '/' => {
                    unescape_buf[out] = '/';
                    out += 1;
                },
                'u' => {
                    // \uXXXX — decode BMP codepoint to UTF-8
                    if (i + 4 < s.len) {
                        const hex = s[i + 1 .. i + 5];
                        const cp = std.fmt.parseInt(u21, hex, 16) catch {
                            // Invalid hex — pass through raw
                            unescape_buf[out] = '\\';
                            out += 1;
                            if (out < unescape_buf.len) {
                                unescape_buf[out] = 'u';
                                out += 1;
                            }
                            i += 1;
                            continue;
                        };
                        // Encode codepoint as UTF-8
                        const utf8_len = std.unicode.utf8Encode(cp, unescape_buf[out..@min(out + 4, unescape_buf.len)]) catch {
                            i += 5;
                            continue;
                        };
                        out += utf8_len;
                        i += 5;
                    } else {
                        unescape_buf[out] = '\\';
                        out += 1;
                        if (out < unescape_buf.len) {
                            unescape_buf[out] = 'u';
                            out += 1;
                        }
                        i += 1;
                    }
                    continue;
                },
                else => {
                    // Unknown escape — pass through both chars
                    unescape_buf[out] = '\\';
                    out += 1;
                    if (out < unescape_buf.len) {
                        unescape_buf[out] = s[i];
                        out += 1;
                    }
                },
            }
            i += 1;
        } else {
            unescape_buf[out] = s[i];
            out += 1;
            i += 1;
        }
    }
    return unescape_buf[0..out];
}

// The SSE spec makes the space after a field's colon optional (#7). A stream
// written without it must read the same as one written with it.
test "field lines: event: and data: parse the same with or without the space" {
    const spaced =
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n";
    const compact =
        "event:content_block_start\n" ++
        "data:{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event:content_block_delta\n" ++
        "data:{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n";

    for ([_][]const u8{ spaced, compact }) |stream| {
        var parser = StreamParser.init(std.testing.allocator, null);
        defer parser.deinit();
        try parser.feed(stream);
        try std.testing.expectEqual(@as(usize, 1), parser.text_blocks.items.len);
        try std.testing.expectEqualStrings("hi", parser.text_blocks.items[0]);
        try std.testing.expect(!parser.stream_failed);
    }
}

test "usage: message_start input and cache fields, message_delta's last output count" {
    var parser = StreamParser.init(std.testing.allocator, null);
    defer parser.deinit();
    try parser.feed("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":25,\"cache_creation_input_tokens\":100,\"cache_read_input_tokens\":4000,\"output_tokens\":1}}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"output_tokens\":15}}\n\n");
    var resp = try parser.toResponse();
    defer resp.deinit();
    try std.testing.expectEqual(protocol.Usage{ .input = 25, .output = 15, .cache_read = 4000, .cache_write = 100, .reported = true }, resp.usage);
}

test "usage: a stream without usage events leaves reported false" {
    var parser = StreamParser.init(std.testing.allocator, null);
    defer parser.deinit();
    try parser.feed("event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n");
    var resp = try parser.toResponse();
    defer resp.deinit();
    try std.testing.expect(!resp.usage.reported);
}

test "refusal: the category and explanation are kept; both can be null; reset clears them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = StreamParser.init(arena.allocator(), null);
    try parser.feed("event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"bio\",\"explanation\":\"Not \\\"allowed\\\".\"}},\"usage\":{\"output_tokens\":2}}\n\n");
    const named = try parser.toResponse();
    try std.testing.expectEqual(protocol.StopReason.refusal, named.stop_reason);
    try std.testing.expectEqualStrings("Claude declined this request (bio): Not \"allowed\".", named.refusal);

    parser.reset();
    try std.testing.expectEqualStrings("", (try parser.toResponse()).refusal);
    try parser.feed("event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":null,\"explanation\":null}}}\n\n");
    try std.testing.expectEqualStrings("Claude declined this request.", (try parser.toResponse()).refusal);
}

test "http error body: kept even when it ends in a newline" {
    var parser = StreamParser.init(std.testing.allocator, null);
    defer parser.deinit();
    try parser.feed("{\"type\":\"error\",\"error\":{\"message\":\"prompt is too long: 1 tokens > 0 maximum\"}}\n");
    try std.testing.expect(std.mem.indexOf(u8, parser.httpErrorText(), "prompt is too long") != null);
}

// Anthropic sends overloaded_error and the like inside a 200 stream. Printed
// and then dropped, it ended the request as a blank, successful answer, and no
// fallback ran.
test "stream error: an error event fails the stream, and reset clears it" {
    var parser = StreamParser.init(std.testing.allocator, null);
    defer parser.deinit();

    try parser.feed("event: error\n" ++
        "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n");
    try std.testing.expect(parser.stream_failed);
    try std.testing.expectEqualStrings("Overloaded", parser.stream_error orelse "");

    // A 429 retry reuses the parser; the previous attempt's error must not
    // outlive it.
    parser.reset();
    try std.testing.expect(!parser.stream_failed);
    try std.testing.expectEqual(@as(?[]u8, null), parser.stream_error);
}

test "thinking: thinking, text and a tool call come back in stream order, signature joined" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = StreamParser.init(arena.allocator(), null);
    defer parser.deinit();
    try parser.feed("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Let me \"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"check.\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"EqQB\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Looking.\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"ls\",\"input\":{}}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":2}\n\n");
    var resp = try parser.toResponse();
    defer resp.deinit();
    const items = resp.content.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("Let me check.", items[0].thinking.thinking);
    try std.testing.expectEqualStrings("EqQB", items[0].thinking.signature);
    try std.testing.expectEqualStrings("Looking.", items[1].text);
    try std.testing.expectEqualStrings("ls", items[2].tool_use.name);
}

test "thinking: a tool call before text keeps its place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = StreamParser.init(arena.allocator(), null);
    defer parser.deinit();
    try parser.feed("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"ls\",\"input\":{}}}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"after\"}}\n\n");
    var resp = try parser.toResponse();
    defer resp.deinit();
    try std.testing.expectEqualStrings("ls", resp.content.items[0].tool_use.name);
    try std.testing.expectEqualStrings("after", resp.content.items[1].text);
}

test "thinking: a redacted block keeps its data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = StreamParser.init(arena.allocator(), null);
    defer parser.deinit();
    try parser.feed("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"ZW5jcnlwdGVk\"}}\n\n");
    var resp = try parser.toResponse();
    defer resp.deinit();
    try std.testing.expectEqualStrings("ZW5jcnlwdGVk", resp.content.items[0].redacted_thinking);
}
