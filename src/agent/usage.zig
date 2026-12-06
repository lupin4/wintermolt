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
