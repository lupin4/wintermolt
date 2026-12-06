// Copyright The Fantastic Planet - By David Clabaugh
//
// usage.zig — one row per model call, its totals, and the lines /status,
// /usage and /context print. Imports only protocol.zig and prices.zig, so the
// chat reader thread can use it without the agent.

const std = @import("std");
const protocol = @import("../api/protocol.zig");
const prices = @import("../api/prices.zig");

/// One model call, as the usage table stores it. Strings are borrowed.
pub const Row = struct {
    created_at: i64,
    conversation_id: ?[]const u8,
    session_key: []const u8,
    backend: []const u8,
    model: []const u8,
    u: protocol.Usage,
    cost_micros: ?u64, // null: no price for this model
};

/// A backend on this machine: its calls cost nothing.
pub fn isLocal(backend: []const u8) bool {
    const local = [_][]const u8{ "ollama", "kernel", "forai" };
    for (local) |l| if (std.mem.eql(u8, backend, l)) return true;
    return false;
}

pub fn makeRow(now: i64, conversation_id: ?[]const u8, session_key: []const u8, resp_backend: []const u8, resp_model: []const u8, u: protocol.Usage) Row {
    return .{
        .created_at = now,
        .conversation_id = conversation_id,
        .session_key = session_key,
        .backend = resp_backend,
        .model = resp_model,
        .u = u,
        .cost_micros = if (isLocal(resp_backend)) 0 else prices.costMicros(resp_model, u),
    };
}

pub const Totals = struct {
    calls: u64 = 0,
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    cost_micros: u64 = 0,
    unpriced_calls: u64 = 0,
    estimated_calls: u64 = 0,

    pub fn add(self: *Totals, row: Row) void {
        self.calls += 1;
        self.input += row.u.input;
        self.output += row.u.output;
        self.cache_read += row.u.cache_read;
        self.cache_write += row.u.cache_write;
        if (row.cost_micros) |c| self.cost_micros += c else self.unpriced_calls += 1;
        if (!row.u.reported) self.estimated_calls += 1;
    }
};

/// Totals for one backend and model; the strings belong to whoever returned it.
pub const ModelTotals = struct { backend: []u8, model: []u8, t: Totals };

pub const Filter = union(enum) { all, conversation: []const u8, session_key: []const u8 };

pub const Period = enum {
    session,
    today,
    week,
    all,

    /// "" is today, the default.
    pub fn parse(arg: []const u8) ?Period {
        if (arg.len == 0) return .today;
        return std.meta.stringToEnum(Period, arg);
    }

    /// The first second the period covers. Session is filtered by its key,
    /// not by time.
    pub fn since(self: Period, now: i64) i64 {
        return switch (self) {
            .session, .all => 0,
            .today => now - @mod(now, 86_400), // UTC midnight
            .week => now - 7 * 86_400,
        };
    }
};

/// What /think did, for the terminal and chat to word the same way.
pub const ThinkReply = enum {
    applied,
    /// off on a Claude model that may think anyway.
    applied_may_still_think,
    /// A Claude 3 model without thinking.
    model_does_not_think,
    /// kernel and forAI take no thinking setting.
    backend_takes_none,
};

/// Who a call is billed to: a subagent's calls count toward its parent's
/// conversation and session.
pub const Context = struct {
    conversation_id: ?[]const u8 = null,
    session_key: []const u8 = "repl",
    think: ?protocol.ThinkLevel = null,
};

/// The last call's prompt size and what it was made of, for /context.
pub const LastCall = struct {
    made: bool = false,
    input_total: u64 = 0, // input + cache read + cache write
    reported: bool = false,
    system_chars: usize = 0,
    tool_chars: usize = 0,
    history_chars: usize = 0,
    window: ?u64 = null,
};

/// What /status and /context print, copied out of the agent so the chat
/// reader thread can answer without touching it. Strings that do not fit are
/// cut short.
pub const Snapshot = struct {
    backend_buf: [16]u8 = undefined,
    backend_len: usize = 0,
    model_buf: [96]u8 = undefined,
    model_len: usize = 0,
    conversation_buf: [36]u8 = undefined,
    conversation_len: usize = 0,
    think: ?protocol.ThinkLevel = null,
    totals: Totals = .{},
    last: LastCall = .{},

    pub fn setStrings(self: *Snapshot, backend_name: []const u8, model_name: []const u8, conversation_id: ?[]const u8) void {
        self.backend_len = copyInto(&self.backend_buf, backend_name);
        self.model_len = copyInto(&self.model_buf, model_name);
        self.conversation_len = copyInto(&self.conversation_buf, conversation_id orelse "");
    }

    pub fn backend(self: *const Snapshot) []const u8 {
        return self.backend_buf[0..self.backend_len];
    }
    pub fn model(self: *const Snapshot) []const u8 {
        return self.model_buf[0..self.model_len];
    }
    /// Empty when there is none.
    pub fn conversationId(self: *const Snapshot) []const u8 {
        return self.conversation_buf[0..self.conversation_len];
    }

    fn copyInto(buf: []u8, s: []const u8) usize {
        const n = @min(buf.len, s.len);
        @memcpy(buf[0..n], s[0..n]);
        return n;
    }
};

/// The latest Snapshot per chat session. The main thread publishes after each
/// call; the reader thread gets a copy. The same spin lock as chat/queue.zig:
/// each critical section is a copy.
pub const Board = struct {
    alloc: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(Snapshot) = .empty,
    locked: std.atomic.Value(bool) = .init(false),

    pub fn init(alloc: std.mem.Allocator) Board {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Board) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.map.deinit(self.alloc);
    }

    /// Out of memory drops the update; /status then shows the previous one.
    pub fn publish(self: *Board, session_key: []const u8, snap: Snapshot) void {
        self.lock();
        defer self.unlock();
        const entry = self.map.getOrPut(self.alloc, session_key) catch return;
        if (!entry.found_existing) {
            entry.key_ptr.* = self.alloc.dupe(u8, session_key) catch {
                self.map.removeByPtr(entry.key_ptr);
                return;
            };
        }
        entry.value_ptr.* = snap;
    }

    pub fn get(self: *Board, session_key: []const u8) ?Snapshot {
        self.lock();
        defer self.unlock();
        return self.map.get(session_key);
    }

    fn lock(self: *Board) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlock(self: *Board) void {
        self.locked.store(false, .release);
    }
};

test "makeRow: the backend that answered, local at no cost" {
    const r = makeRow(100, "c1", "repl", "ollama", "qwen3:8b", .{ .input = 900, .output = 40, .reported = true });
    try std.testing.expectEqualStrings("ollama", r.backend);
    try std.testing.expectEqual(@as(?u64, 0), r.cost_micros);
    try std.testing.expectEqual(@as(?u64, null), makeRow(100, null, "repl", "openai", "gpt-4o", .{}).cost_micros);
}

test "Totals.add counts unpriced and estimated calls" {
    var t: Totals = .{};
    t.add(makeRow(1, null, "repl", "claude", "claude-sonnet-4-20250514", .{ .input = 1_000_000, .reported = true }));
    t.add(makeRow(1, null, "repl", "openai", "gpt-4o", .{ .input = 10, .output = 2, .reported = true }));
    t.add(makeRow(1, null, "repl", "claude", "claude-sonnet-4-20250514", .{ .input = 100 }));
    try std.testing.expectEqual(@as(u64, 3), t.calls);
    try std.testing.expectEqual(@as(u64, 1), t.unpriced_calls);
    try std.testing.expectEqual(@as(u64, 1), t.estimated_calls);
    try std.testing.expectEqual(@as(u64, 1_000_110), t.input);
    try std.testing.expectEqual(@as(u64, 3_000_300), t.cost_micros);
}

test "Period.parse and since" {
    try std.testing.expectEqual(@as(?Period, .today), Period.parse(""));
    try std.testing.expectEqual(@as(?Period, .week), Period.parse("week"));
    try std.testing.expectEqual(@as(?Period, null), Period.parse("bogus"));
    try std.testing.expectEqual(@as(i64, 86_400), Period.today.since(90_000));
    try std.testing.expectEqual(@as(i64, 90_000 - 7 * 86_400), Period.week.since(90_000));
    try std.testing.expectEqual(@as(i64, 0), Period.all.since(90_000));
}

test "Board: get returns the published copy, independent of the publisher's memory" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var model_buf = "claude-sonnet-4-6".*;
    var snap: Snapshot = .{};
    snap.setStrings("claude", &model_buf, "conv-1");
    snap.totals.calls = 2;
    board.publish("k1", snap);
    model_buf[0] = 'X';
    const got = board.get("k1").?;
    try std.testing.expectEqualStrings("claude-sonnet-4-6", got.model());
    try std.testing.expectEqual(@as(u64, 2), got.totals.calls);
    try std.testing.expect(board.get("k2") == null);
}
