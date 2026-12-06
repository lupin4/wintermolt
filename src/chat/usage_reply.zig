// Copyright The Fantastic Planet - By David Clabaugh
//
// /usage in chat, answered on the reader thread while the main thread runs the
// agents: the board the main thread publishes, and a read-only connection of
// its own. Its test sits in agent/storage_usage_tests.zig, the one file whose
// root links sqlite3.

const std = @import("std");
const fsio = @import("../fsio.zig");
const usage = @import("../agent/usage.zig");
const storage = @import("../agent/storage.zig");

pub const Reader = struct {
    /// What the main thread published after each call: /status and /context too.
    board: *usage.Board,
    /// WINTERMOLT_NO_HISTORY: the agents record nothing, so /usage answers
    /// from the board and never opens a database left by an earlier run.
    history_enabled: bool,
    /// The read-only connection (WAL allows it beside the writer); opened at
    /// the first /usage, null when that failed.
    db: ?storage.Storage = null,
    tried: bool = false,

    pub fn deinit(self: *Reader) void {
        if (self.db) |*d| d.deinit();
    }

    /// The reply to `text` ("/usage [period]") for one chat session.
    pub fn write(self: *Reader, w: *std.Io.Writer, gpa: std.mem.Allocator, text: []const u8, session_key: []const u8) !void {
        var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
        _ = it.next(); // /usage
        const period = usage.Period.parse(it.next() orelse "") orelse return w.writeAll("Use: /usage [session|today|week|all]");
        const snap = self.board.get(session_key) orelse usage.Snapshot{};
        if (!self.history_enabled) return usage.writeUsageNoHistory(w, period, snap.totals);
        if (!self.tried) {
            self.tried = true;
            self.db = storage.Storage.openReadOnly(gpa) catch null;
        }
        const db = if (self.db) |*d| d else return usage.writeUsageNoHistory(w, period, snap.totals);
        const filter: usage.Filter = if (period == .session)
            (if (snap.conversationId().len > 0) .{ .conversation = snap.conversationId() } else return usage.writeUsage(w, "session", &.{}))
        else
            .{ .session_key = session_key };
        const rows = try db.sumUsage(gpa, period.since(fsio.timestamp()), filter);
        defer storage.freeModelTotals(gpa, rows);
        try usage.writeUsage(w, @tagName(period), rows);
    }
};
