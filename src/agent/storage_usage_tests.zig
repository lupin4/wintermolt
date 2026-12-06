// Copyright The Fantastic Planet - By David Clabaugh
//
// The usage table against a real database file. Its own file, imported only by
// chat_tests.zig: every other test root reaches storage.zig through the agent
// and links no sqlite3.

const std = @import("std");
const storage = @import("storage.zig");
const usage = @import("usage.zig");
const chat_usage = @import("../chat/usage_reply.zig");

test "usage table: rows sum by period, conversation and session key, read back read-only" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/h.db", .{&tmp.sub_path});
    defer gpa.free(path);

    var s = try storage.Storage.initAt(gpa, path);
    defer s.deinit();
    const row = struct {
        fn r(t: i64, conv: []const u8, key: []const u8, backend: []const u8, model: []const u8, in: u64, out: u64, cost: u64) usage.Row {
            return .{ .created_at = t, .conversation_id = conv, .session_key = key, .backend = backend, .model = model, .u = .{ .input = in, .output = out, .reported = true }, .cost_micros = cost };
        }
    }.r;
    try s.saveUsage(row(1000, "a", "k1", "claude", "sonnet", 10, 5, 7));
    try s.saveUsage(row(1000, "a", "k1", "claude", "sonnet", 20, 5, 3));
    try s.saveUsage(row(10, "b", "k2", "ollama", "qwen", 1, 1, 0));

    const recent = try s.sumUsage(gpa, 500, .all);
    defer storage.freeModelTotals(gpa, recent);
    try std.testing.expectEqual(@as(usize, 1), recent.len);
    try std.testing.expectEqual(@as(u64, 2), recent[0].t.calls);
    try std.testing.expectEqual(@as(u64, 30), recent[0].t.input);
    try std.testing.expectEqual(@as(u64, 10), recent[0].t.cost_micros);

    const k2 = try s.sumUsage(gpa, 0, .{ .session_key = "k2" });
    defer storage.freeModelTotals(gpa, k2);
    try std.testing.expectEqual(@as(usize, 1), k2.len);
    try std.testing.expectEqualStrings("ollama", k2[0].backend);

    const conv_a = try s.sumUsage(gpa, 0, .{ .conversation = "a" });
    defer storage.freeModelTotals(gpa, conv_a);
    try std.testing.expectEqual(@as(u64, 2), conv_a[0].t.calls);

    var ro = try storage.Storage.openReadOnlyAt(gpa, path);
    defer ro.deinit();
    const all = try ro.sumUsage(gpa, 0, .all);
    defer storage.freeModelTotals(gpa, all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("claude", all[0].backend); // most expensive first
    try std.testing.expectError(error.SqliteStepFailed, ro.saveUsage(row(2000, "c", "k3", "claude", "sonnet", 1, 1, 1)));
}

test "chat /usage with history off answers from memory, never from a database file" {
    const gpa = std.testing.allocator;
    var board = usage.Board.init(gpa);
    defer board.deinit();
    var snap: usage.Snapshot = .{};
    snap.totals.calls = 2;
    board.publish("k", snap);
    var reader: chat_usage.Reader = .{ .board = &board, .history_enabled = false };
    defer reader.deinit();
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try reader.write(&buf.writer, gpa, "/usage week", "k");
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "history is off") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "2 calls") != null);
    try std.testing.expect(!reader.tried);
}
