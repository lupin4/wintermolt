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
    /// The parent's in-memory totals, so /status counts its subagents too.
    totals: ?*Totals = null,

    /// Add a finished subagent's totals to the parent's.
    pub fn credit(self: Context, child: Totals) void {
        if (self.totals) |t| t.* = plus(t.*, child);
    }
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
    /// The backend and model of the last answer: a fallback when they differ.
    answered_backend_buf: [16]u8 = undefined,
    answered_backend_len: usize = 0,
    answered_model_buf: [96]u8 = undefined,
    answered_model_len: usize = 0,
    think: ?protocol.ThinkLevel = null,
    totals: Totals = .{},
    last: LastCall = .{},

    pub fn setStrings(self: *Snapshot, backend_name: []const u8, model_name: []const u8, conversation_id: ?[]const u8) void {
        self.backend_len = copyInto(&self.backend_buf, backend_name);
        self.model_len = copyInto(&self.model_buf, model_name);
        self.conversation_len = copyInto(&self.conversation_buf, conversation_id orelse "");
    }

    pub fn setAnswered(self: *Snapshot, backend_name: []const u8, model_name: []const u8) void {
        self.answered_backend_len = copyInto(&self.answered_backend_buf, backend_name);
        self.answered_model_len = copyInto(&self.answered_model_buf, model_name);
    }

    /// The backend and model that last answered, when not the configured ones.
    pub fn fallback(self: *const Snapshot) ?[2][]const u8 {
        const b = self.answered_backend_buf[0..self.answered_backend_len];
        const m = self.answered_model_buf[0..self.answered_model_len];
        if (!self.last.made or b.len == 0) return null;
        if (std.mem.eql(u8, b, self.backend()) and std.mem.eql(u8, m, self.model())) return null;
        return .{ b, m };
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

// ---------------------------------------------------------------------------
// What the commands print. `w` is any writer with writeAll and print.
// ---------------------------------------------------------------------------

/// "~" marks a number estimated at 3 characters a token.
fn writeTokens(w: anytype, n: u64, estimated: bool) !void {
    if (estimated) try w.writeAll("~");
    try writeCount(w, n);
}

fn writeCount(w: anytype, n: u64) !void {
    if (n < 1000) return w.print("{d}", .{n});
    try writeCount(w, n / 1000);
    try w.print(",{d:0>3}", .{n % 1000});
}

fn writeCost(w: anytype, micros: u64) !void {
    try w.print("${d}.{d:0>4}", .{ micros / 1_000_000, (micros % 1_000_000) / 100 });
}

/// Calls, tokens and cost; `local` prints "local" for the cost.
fn writeTotals(w: anytype, t: Totals, local: bool) !void {
    const est = t.estimated_calls > 0;
    try w.print("{d} call{s}, in ", .{ t.calls, if (t.calls == 1) "" else "s" });
    try writeTokens(w, t.input, est);
    try w.writeAll(", out ");
    try writeTokens(w, t.output, est);
    try w.writeAll(", cache read ");
    try writeCount(w, t.cache_read);
    try w.writeAll(" write ");
    try writeCount(w, t.cache_write);
    try w.writeAll(", ");
    if (local) return w.writeAll("local");
    if (t.calls > 0 and t.unpriced_calls == t.calls) return w.writeAll("n/a");
    try writeCost(w, t.cost_micros);
    if (t.unpriced_calls > 0) try w.print(" (+{d} unpriced)", .{t.unpriced_calls});
}

fn plus(a: Totals, b: Totals) Totals {
    var r = a;
    inline for (std.meta.fields(Totals)) |f| @field(r, f.name) += @field(b, f.name);
    return r;
}

/// /usage: one line per model, then the total.
pub fn writeUsage(w: anytype, label: []const u8, rows: []const ModelTotals) !void {
    if (rows.len == 0) return w.print("{s}: no calls\n", .{label});
    try w.print("{s}:\n", .{label});
    var total: Totals = .{};
    var all_local = true;
    for (rows) |r| {
        const local = isLocal(r.backend);
        all_local = all_local and local;
        try w.print("  {s} {s}: ", .{ r.backend, r.model });
        try writeTotals(w, r.t, local);
        try w.writeAll("\n");
        total = plus(total, r.t);
    }
    try w.writeAll("total: ");
    try writeTotals(w, total, all_local);
    try w.writeAll("\n");
}

/// /usage with no history database: the session's own totals.
pub fn writeUsageNoHistory(w: anytype, period: Period, totals: Totals) !void {
    if (period != .session) try w.writeAll("history is off; only this session is counted:\n");
    if (totals.calls == 0) return w.writeAll("session: no calls\n");
    try w.writeAll("session: ");
    try writeTotals(w, totals, false);
    try w.writeAll("\n");
}

/// One line: the last call's prompt against the model's window.
pub fn writeContextLine(w: anytype, snap: Snapshot) !void {
    const l = snap.last;
    if (!l.made) return w.writeAll("context: no call yet\n");
    try w.writeAll("context ");
    try writeTokens(w, l.input_total, !l.reported);
    if (l.window) |win| if (win > 0) {
        try w.writeAll(" / ");
        try writeCount(w, win);
        return w.print(" ({d}%)\n", .{(l.input_total * 100 + win / 2) / win});
    };
    try w.writeAll(" (window unknown)\n");
}

/// /context: the line, then the prompt split by the characters of each part.
pub fn writeContext(w: anytype, snap: Snapshot) !void {
    try writeContextLine(w, snap);
    const l = snap.last;
    const chars = l.system_chars + l.tool_chars + l.history_chars;
    if (!l.made or chars == 0) return;
    const parts = [_]struct { usize, []const u8 }{ .{ l.system_chars, " system prompt, " }, .{ l.tool_chars, " tool definitions, " }, .{ l.history_chars, " history" } };
    try w.writeAll("  ");
    for (parts) |p| {
        try w.writeAll("~");
        try writeCount(w, l.input_total * p[0] / chars);
        try w.writeAll(p[1]);
    }
    try w.writeAll(" (an estimate, split by characters)\n");
}

/// /status: what answers, at what think level, this session so far.
pub fn writeStatus(w: anytype, snap: Snapshot) !void {
    try w.print("backend: {s}\nmodel: {s}\n", .{ snap.backend(), snap.model() });
    if (snap.fallback()) |f| try w.print("answered by: {s} {s} (fallback)\n", .{ f[0], f[1] });
    try w.print("think: {s}\nsession: ", .{if (snap.think) |t| @tagName(t) else "default"});
    const t = snap.totals;
    if (t.calls == 0) {
        try w.writeAll("no calls\n");
    } else {
        try writeTotals(w, t, isLocal(snap.backend()) and t.cost_micros == 0 and t.unpriced_calls == 0);
        try w.writeAll("\n");
    }
    try writeContextLine(w, snap);
    if (snap.conversationId().len > 0) try w.print("conversation: {s}\n", .{snap.conversationId()});
}

pub fn writeThinkReply(w: anytype, level: ?protocol.ThinkLevel, reply: ThinkReply) !void {
    const name = if (level) |l| @tagName(l) else "default";
    switch (reply) {
        .applied => try w.print("think: {s}\n", .{name}),
        .applied_may_still_think => try w.writeAll("think: off. This model may think anyway; /think low keeps it short.\n"),
        .model_does_not_think => try w.print("think: {s}. This model does not think; the level applies once you switch to one that does.\n", .{name}),
        .backend_takes_none => try w.print("think: {s}. This backend takes no thinking setting; the level applies once you switch.\n", .{name}),
    }
}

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

fn testOut(buf: []u8) std.Io.Writer {
    return .fixed(buf);
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "writeUsage: local, unpriced and estimated rows read as such" {
    var b = "ollama".*;
    var m = "qwen3:8b".*;
    var b2 = "openai".*;
    var m2 = "gpt-4o".*;
    var b3 = "claude".*;
    var m3 = "claude-sonnet-4-6".*;
    const rows = [_]ModelTotals{
        .{ .backend = &b3, .model = &m3, .t = .{ .calls = 1, .input = 1200, .output = 40, .cost_micros = 12_340 } },
        .{ .backend = &b, .model = &m, .t = .{ .calls = 2, .input = 1800, .output = 80, .estimated_calls = 1 } },
        .{ .backend = &b2, .model = &m2, .t = .{ .calls = 1, .input = 10, .output = 2, .unpriced_calls = 1 } },
    };
    var arr: [2048]u8 = undefined;
    var w = testOut(&arr);
    try writeUsage(&w, "today", &rows);
    const out = w.buffered();
    try std.testing.expect(has(out, "$0.0123"));
    try std.testing.expect(has(out, "local"));
    try std.testing.expect(has(out, "n/a"));
    try std.testing.expect(has(out, "in ~1,800"));
    try std.testing.expect(has(out, "in 1,200"));
    try std.testing.expect(has(out, "total: 4 calls"));

    var arr2: [256]u8 = undefined;
    var w2 = testOut(&arr2);
    try writeUsage(&w2, "today", &.{});
    try std.testing.expect(has(w2.buffered(), "no calls"));
}

test "writeContext: no call yet, and an unknown window prints no percent" {
    var arr: [512]u8 = undefined;
    var w = testOut(&arr);
    try writeContext(&w, .{});
    try std.testing.expect(has(w.buffered(), "no call yet"));

    var snap: Snapshot = .{ .last = .{ .made = true, .reported = true, .input_total = 41_230, .window = 200_000, .system_chars = 100, .tool_chars = 100, .history_chars = 200 } };
    var arr2: [512]u8 = undefined;
    var w2 = testOut(&arr2);
    try writeContext(&w2, snap);
    try std.testing.expect(has(w2.buffered(), "41,230 / 200,000 (21%)"));
    try std.testing.expect(has(w2.buffered(), "~20,615 history"));
    try std.testing.expect(has(w2.buffered(), "estimate"));

    snap.last.window = null;
    var arr3: [512]u8 = undefined;
    var w3 = testOut(&arr3);
    try writeContextLine(&w3, snap);
    try std.testing.expect(has(w3.buffered(), "41,230") and !has(w3.buffered(), "%"));
}

test "writeStatus: think level shows 'default' when unset" {
    var snap: Snapshot = .{};
    snap.setStrings("claude", "claude-sonnet-4-6", "c-1");
    var arr: [1024]u8 = undefined;
    var w = testOut(&arr);
    try writeStatus(&w, snap);
    try std.testing.expect(has(w.buffered(), "think: default"));
    try std.testing.expect(has(w.buffered(), "claude-sonnet-4-6"));
    try std.testing.expect(has(w.buffered(), "c-1"));
    snap.think = .high;
    var arr2: [1024]u8 = undefined;
    var w2 = testOut(&arr2);
    try writeStatus(&w2, snap);
    try std.testing.expect(has(w2.buffered(), "think: high"));
}

test "writeUsageNoHistory: says history is off, except for the session" {
    const t: Totals = .{ .calls = 3, .input = 100, .output = 10 };
    var arr: [512]u8 = undefined;
    var w = testOut(&arr);
    try writeUsageNoHistory(&w, .week, t);
    try std.testing.expect(has(w.buffered(), "history is off") and has(w.buffered(), "3 calls"));
    var arr2: [512]u8 = undefined;
    var w2 = testOut(&arr2);
    try writeUsageNoHistory(&w2, .session, t);
    try std.testing.expect(!has(w2.buffered(), "history is off") and has(w2.buffered(), "3 calls"));
}

test "writeStatus: names the backend that answered when a fallback did" {
    var snap: Snapshot = .{ .last = .{ .made = true, .reported = true, .input_total = 10 } };
    snap.setStrings("claude", "claude-sonnet-4-6", null);
    snap.setAnswered("ollama", "qwen3:8b");
    var arr: [1024]u8 = undefined;
    var w = testOut(&arr);
    try writeStatus(&w, snap);
    try std.testing.expect(has(w.buffered(), "answered by: ollama qwen3:8b"));

    snap.setAnswered("claude", "claude-sonnet-4-6");
    var arr2: [1024]u8 = undefined;
    var w2 = testOut(&arr2);
    try writeStatus(&w2, snap);
    try std.testing.expect(!has(w2.buffered(), "answered by"));
}

test "Context.credit adds a subagent's totals to its parent's" {
    var parent: Totals = .{ .calls = 1, .cost_micros = 10 };
    const ctx: Context = .{ .totals = &parent };
    ctx.credit(.{ .calls = 2, .input = 50, .cost_micros = 5 });
    try std.testing.expectEqual(@as(u64, 3), parent.calls);
    try std.testing.expectEqual(@as(u64, 15), parent.cost_micros);
    const none: Context = .{};
    none.credit(.{ .calls = 9 }); // no parent: nothing to do
}
