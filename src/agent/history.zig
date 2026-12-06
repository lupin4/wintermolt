// Copyright The Fantastic Planet - By David Clabaugh
//
// history.zig — Conversation history management
//
// Maintains the message history for the agentic loop. The Anthropic API
// requires alternating user/assistant roles, and tool results must be
// sent as user messages following the assistant's tool_use response.
//
// Context window management: when history exceeds a threshold, older
// messages (except the system prompt, which is separate) are dropped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const protocol = @import("../api/protocol.zig");

pub const History = struct {
    alloc: Allocator,
    messages: ArrayList(protocol.Message) = .empty,
    /// Approximate token count (rough estimate: 1 token ~ 3 chars for JSON-heavy content)
    approx_tokens: usize = 0,
    /// Fixed overhead: system prompt + tool definitions + max output tokens (set by loop.zig)
    overhead_tokens: usize = 0,
    /// Effective max = API limit - overhead. Defaults conservatively until setOverhead() called.
    max_tokens: usize = 150_000,

    pub fn init(alloc: Allocator) History {
        return .{ .alloc = alloc };
    }

    /// Set fixed overhead from system prompt, tool definitions, and max output tokens.
    /// Called once from loop.zig init to compute the real history budget.
    pub fn setOverhead(self: *History, system_prompt_len: usize, tool_defs_len: usize, max_output: u32) void {
        self.overhead_tokens = system_prompt_len / 3 + tool_defs_len / 3 + max_output;
        const api_limit: usize = 200_000;
        self.max_tokens = if (api_limit > self.overhead_tokens) api_limit - self.overhead_tokens else 50_000;
    }

    /// Emergency compaction — aggressively drop to 40% of budget.
    /// Called by loop.zig when the API returns a context overflow error.
    pub fn emergencyCompact(self: *History) void {
        if (self.messages.items.len <= 4) return;
        const target = self.max_tokens * 2 / 5; // compact to 40% of budget
        while (self.approx_tokens > target and self.messages.items.len > 4) {
            self.forget(self.messages.orderedRemove(0));
        }
    }

    /// Drop the newest turn: back to and including the user's own message, with
    /// any tool rounds after it.
    pub fn dropLastTurn(self: *History) void {
        while (self.messages.pop()) |msg| {
            const typed = msg.role == .user and for (msg.content.items) |b| {
                if (b == .tool_result) break false;
            } else true;
            self.forget(msg);
            if (typed) return;
        }
    }

    /// Free a message already taken off the list, and its share of the estimate.
    fn forget(self: *History, removed: protocol.Message) void {
        var msg = removed;
        for (msg.content.items) |block| {
            switch (block) {
                .text => |t| self.approx_tokens -|= t.len / 3,
                .tool_use => |tu| self.approx_tokens -|= (tu.input_json.len + tu.name.len) / 3,
                .tool_result => |tr| self.approx_tokens -|= tr.content.len / 3,
                .image => self.approx_tokens -|= 1600,
                .thinking => |t| self.approx_tokens -|= (t.thinking.len + t.signature.len) / 3,
                .redacted_thinking => |d| self.approx_tokens -|= d.len / 3,
            }
        }
        msg.deinit(self.alloc);
    }

    pub fn deinit(self: *History) void {
        for (self.messages.items) |*msg| {
            msg.deinit(self.alloc);
        }
        self.messages.deinit(self.alloc);
    }

    /// Add a pre-built message directly (used by /look and /watch for image messages).
    pub fn addMessage(self: *History, msg: protocol.Message) !void {
        // Deep-copy content blocks
        var copy = protocol.Message{ .role = msg.role };
        for (msg.content.items) |block| {
            switch (block) {
                .text => |text| {
                    const t = try self.alloc.dupe(u8, text);
                    try copy.content.append(self.alloc, .{ .text = t });
                    self.approx_tokens += text.len / 3;
                },
                .image => |img| {
                    try copy.content.append(self.alloc, .{ .image = .{
                        .media_type = try self.alloc.dupe(u8, img.media_type),
                        .data = try self.alloc.dupe(u8, img.data),
                    } });
                    // Images cost ~(w*h)/750 tokens, estimate ~1600 for a typical frame
                    self.approx_tokens += 1600;
                },
                .tool_use => |tu| {
                    try copy.content.append(self.alloc, .{ .tool_use = .{
                        .id = try self.alloc.dupe(u8, tu.id),
                        .name = try self.alloc.dupe(u8, tu.name),
                        .input_json = try self.alloc.dupe(u8, tu.input_json),
                    } });
                    self.approx_tokens += (tu.input_json.len + tu.name.len) / 3;
                },
                .tool_result => |tr| {
                    try copy.content.append(self.alloc, .{ .tool_result = .{
                        .tool_use_id = try self.alloc.dupe(u8, tr.tool_use_id),
                        .content = try self.alloc.dupe(u8, tr.content),
                        .is_error = tr.is_error,
                    } });
                    self.approx_tokens += tr.content.len / 3;
                },
                .thinking, .redacted_thinking => try self.copyThinking(&copy, block),
            }
        }
        try self.messages.append(self.alloc, copy);
        self.maybeCompact();
    }

    /// Add a user text message.
    pub fn addUserMessage(self: *History, text: []const u8) !void {
        const text_copy = try self.alloc.dupe(u8, text);
        var msg = protocol.Message{ .role = .user };
        try msg.content.append(self.alloc, .{ .text = text_copy });
        try self.messages.append(self.alloc, msg);
        self.approx_tokens += text.len / 3;
        self.maybeCompact();
    }

    /// Add an assistant response (text + tool_use blocks).
    pub fn addAssistantResponse(self: *History, response: *const protocol.Response) !void {
        var msg = protocol.Message{ .role = .assistant };

        for (response.content.items) |block| {
            switch (block) {
                .text => |text| {
                    const copy = try self.alloc.dupe(u8, text);
                    try msg.content.append(self.alloc, .{ .text = copy });
                    self.approx_tokens += text.len / 3;
                },
                .tool_use => |tu| {
                    try msg.content.append(self.alloc, .{ .tool_use = .{
                        .id = try self.alloc.dupe(u8, tu.id),
                        .name = try self.alloc.dupe(u8, tu.name),
                        .input_json = try self.alloc.dupe(u8, tu.input_json),
                    } });
                    self.approx_tokens += (tu.input_json.len + tu.name.len) / 3;
                },
                .image => |img| {
                    try msg.content.append(self.alloc, .{ .image = .{
                        .media_type = try self.alloc.dupe(u8, img.media_type),
                        .data = try self.alloc.dupe(u8, img.data),
                    } });
                    self.approx_tokens += 1600;
                },
                .tool_result => {
                    // Tool results don't appear in assistant messages
                },
                .thinking, .redacted_thinking => try self.copyThinking(&msg, block),
            }
        }

        try self.messages.append(self.alloc, msg);
    }

    /// Deep-copy a thinking block into `msg`, counting it as text: it is sent
    /// back to Claude with the turn, so it takes context.
    fn copyThinking(self: *History, msg: *protocol.Message, block: protocol.ContentBlock) !void {
        switch (block) {
            .thinking => |t| {
                try msg.content.append(self.alloc, .{ .thinking = .{
                    .thinking = try self.alloc.dupe(u8, t.thinking),
                    .signature = try self.alloc.dupe(u8, t.signature),
                } });
                self.approx_tokens += (t.thinking.len + t.signature.len) / 3;
            },
            .redacted_thinking => |d| {
                try msg.content.append(self.alloc, .{ .redacted_thinking = try self.alloc.dupe(u8, d) });
                self.approx_tokens += d.len / 3;
            },
            else => unreachable,
        }
    }

    /// Add tool results as a user message (API requires this pattern).
    pub fn addToolResults(self: *History, results: []const protocol.ToolResult) !void {
        var msg = protocol.Message{ .role = .user };

        for (results) |result| {
            // Deep-copy content_blocks if present
            var blocks_copy: ?[]const protocol.ContentBlock = null;
            if (result.content_blocks) |blocks| {
                const copy = try self.alloc.alloc(protocol.ContentBlock, blocks.len);
                for (blocks, 0..) |block, i| {
                    switch (block) {
                        .text => |text| {
                            copy[i] = .{ .text = try self.alloc.dupe(u8, text) };
                        },
                        .image => |img| {
                            copy[i] = .{ .image = .{
                                .media_type = try self.alloc.dupe(u8, img.media_type),
                                .data = try self.alloc.dupe(u8, img.data),
                            } };
                            self.approx_tokens += 1600;
                        },
                        else => {
                            copy[i] = .{ .text = try self.alloc.dupe(u8, "[unsupported block]") };
                        },
                    }
                }
                blocks_copy = copy;
            }

            try msg.content.append(self.alloc, .{ .tool_result = .{
                .tool_use_id = try self.alloc.dupe(u8, result.tool_use_id),
                .content = try self.alloc.dupe(u8, result.content),
                .is_error = result.is_error,
                .content_blocks = blocks_copy,
            } });
            self.approx_tokens += result.content.len / 4;
        }

        try self.messages.append(self.alloc, msg);
    }

    /// Replace base64 image blocks in history with text placeholders.
    /// Call after Claude has seen and responded to an image, so the
    /// ~300KB base64 data isn't resent on every subsequent turn.
    pub fn evictImages(self: *History) void {
        const placeholder = "[image was here — evicted from context to save tokens]";
        for (self.messages.items) |*msg| {
            for (msg.content.items) |*block| {
                switch (block.*) {
                    .tool_result => |*tr| {
                        if (tr.content_blocks) |blocks| {
                            // Cast away const — we own this allocation
                            const mutable = @as([*]protocol.ContentBlock, @constCast(blocks.ptr))[0..blocks.len];
                            for (mutable) |*cb| {
                                switch (cb.*) {
                                    .image => {
                                        cb.* = .{ .text = placeholder };
                                    },
                                    else => {},
                                }
                            }
                        }
                    },
                    .image => {
                        block.* = .{ .text = placeholder };
                    },
                    else => {},
                }
            }
        }
    }

    /// Get messages as a slice for API serialization.
    pub fn getMessages(self: *const History) []const protocol.Message {
        return self.messages.items;
    }

    /// Drop older messages if we're over budget, keeping the most recent
    /// conversation turns. Always keeps at least the last 4 messages
    /// (2 turn pairs) for coherence.
    /// Triggers at 50% of budget (aggressive — prevents rate limit hits on smaller plans).
    fn maybeCompact(self: *History) void {
        const threshold = self.max_tokens * 50 / 100;
        if (self.approx_tokens <= threshold) return;
        if (self.messages.items.len <= 4) return;

        // Drop messages from the front until under 75% of threshold
        const target = threshold * 3 / 4;
        while (self.approx_tokens > target and self.messages.items.len > 4) {
            self.forget(self.messages.orderedRemove(0));
        }
    }
};

test "dropLastTurn: the message and its tool rounds go, earlier turns stay" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try h.addUserMessage("first question");
    const before = h.approx_tokens;

    try h.addUserMessage("the refused one");
    var resp = protocol.Response.init(alloc);
    defer resp.deinit();
    try resp.content.append(alloc, .{ .tool_use = .{ .id = "t1", .name = "bash", .input_json = "{}" } });
    try h.addAssistantResponse(&resp);
    try h.addToolResults(&.{.{ .tool_use_id = "t1", .content = "output", .is_error = false }});

    h.dropLastTurn();
    try std.testing.expectEqual(@as(usize, 1), h.messages.items.len);
    try std.testing.expectEqualStrings("first question", h.messages.items[0].content.items[0].text);
    try std.testing.expect(h.approx_tokens <= before);
    h.dropLastTurn();
    h.dropLastTurn(); // nothing left to drop
    try std.testing.expectEqual(@as(usize, 0), h.messages.items.len);
}
