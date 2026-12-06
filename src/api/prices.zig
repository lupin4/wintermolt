// Copyright The Fantastic Planet - By David Clabaugh
//
// prices.zig — Anthropic list prices and context windows, for /usage and /context.

const std = @import("std");
const protocol = @import("protocol.zig");

/// Millidollars per million tokens ($3 = 3000); window in tokens.
pub const Price = struct { input: u32, output: u32, cache_write: u32, cache_read: u32, window: u64 };

const Entry = struct { prefix: []const u8, price: Price, above_100k: ?Price = null };

fn p(input: u32, output: u32, cache_write: u32, cache_read: u32, win: u64) Price {
    return .{ .input = input, .output = output, .cache_write = cache_write, .cache_read = cache_read, .window = win };
}

const k200 = 200_000;
const m1 = 1_000_000;

// Read from the Anthropic pricing page 2026-12-06. Cache write is the 5-minute rate.
const table = [_]Entry{
    .{ .prefix = "claude-fable-5-2", .price = p(8000, 40000, 10000, 200, m1) },
    .{ .prefix = "claude-mythos-5-2", .price = p(8000, 40000, 10000, 200, m1) },
    .{ .prefix = "claude-fable-5-1", .price = p(10000, 50000, 12500, 250, m1) },
    .{ .prefix = "claude-mythos-5-1", .price = p(10000, 50000, 12500, 250, m1) },
    .{ .prefix = "claude-fable-5", .price = p(10000, 50000, 12500, 1000, m1) },
    .{ .prefix = "claude-mythos-5", .price = p(10000, 50000, 12500, 1000, m1) },
    .{ .prefix = "claude-opus-5-5", .price = p(4000, 20000, 5000, 200, m1) },
    .{ .prefix = "claude-opus-5", .price = p(5000, 25000, 6250, 500, m1) },
    .{ .prefix = "claude-opus-4-8", .price = p(5000, 25000, 6250, 500, m1) },
    .{ .prefix = "claude-opus-4-7", .price = p(5000, 25000, 6250, 500, m1) },
    .{ .prefix = "claude-opus-4-6", .price = p(5000, 25000, 6250, 500, m1) },
    .{ .prefix = "claude-opus-4-5", .price = p(5000, 25000, 6250, 500, k200) },
    .{ .prefix = "claude-opus-4-1", .price = p(15000, 75000, 18750, 1500, k200) },
    .{ .prefix = "claude-opus-4", .price = p(15000, 75000, 18750, 1500, k200) },
    .{ .prefix = "claude-sonnet-5-5", .price = p(2000, 10000, 2500, 100, m1) },
    .{ .prefix = "claude-sonnet-5", .price = p(2000, 10000, 2500, 200, m1) },
    .{ .prefix = "claude-sonnet-4-6", .price = p(3000, 15000, 3750, 300, m1) },
    .{ .prefix = "claude-sonnet-4-5", .price = p(3000, 15000, 3750, 300, k200) },
    .{ .prefix = "claude-sonnet-4", .price = p(3000, 15000, 3750, 300, k200) },
    .{ .prefix = "claude-haiku-5-5", .price = p(100, 500, 125, 10, m1), .above_100k = p(500, 2500, 625, 50, m1) },
    .{ .prefix = "claude-haiku-4-5", .price = p(1000, 5000, 1250, 100, k200) },
};

/// The price of the longest table prefix of `model`, or null when none matches.
/// `prompt_tokens` picks Haiku 5.5's tier.
pub fn lookup(model: []const u8, prompt_tokens: u64) ?Price {
    var best: ?*const Entry = null;
    for (&table) |*e| {
        if (!std.mem.startsWith(u8, model, e.prefix)) continue;
        if (best == null or e.prefix.len > best.?.prefix.len) best = e;
    }
    const e = best orelse return null;
    if (prompt_tokens > 100_000) if (e.above_100k) |hi| return hi;
    return e.price;
}

/// The call's cost in micro-dollars, or null for a model with no price.
pub fn costMicros(model: []const u8, u: protocol.Usage) ?u64 {
    const pr = lookup(model, u.input + u.cache_read + u.cache_write) orelse return null;
    return (u.input * pr.input + u.output * pr.output + u.cache_write * pr.cache_write + u.cache_read * pr.cache_read) / 1000;
}

pub fn window(model: []const u8) ?u64 {
    return (lookup(model, 0) orelse return null).window;
}

test "costMicros: the default Sonnet 4 snapshot at list price" {
    try std.testing.expectEqual(@as(?u64, 18_000_000), costMicros("claude-sonnet-4-20250514", .{ .input = 1_000_000, .output = 1_000_000, .reported = true }));
}
test "lookup: the longest prefix wins" {
    try std.testing.expectEqual(@as(?u64, 200_000), window("claude-sonnet-4-20250514"));
    try std.testing.expectEqual(@as(?u64, 1_000_000), window("claude-sonnet-4-6"));
    try std.testing.expectEqual(@as(u32, 15_000), lookup("claude-opus-4-20250514", 0).?.input);
    try std.testing.expectEqual(@as(u32, 5_000), lookup("claude-opus-4-8", 0).?.input);
    try std.testing.expectEqual(@as(u32, 1_000), lookup("claude-haiku-4-5-20251001", 0).?.input);
}
test "costMicros: cache reads at the model's own rate" {
    try std.testing.expectEqual(@as(?u64, 200_000), costMicros("claude-opus-5-5", .{ .cache_read = 1_000_000, .reported = true }));
    try std.testing.expectEqual(@as(?u64, 100_000), costMicros("claude-sonnet-5-5", .{ .cache_read = 1_000_000, .reported = true }));
}
test "costMicros: Haiku 5.5 changes tier above 100,000 prompt tokens" {
    try std.testing.expectEqual(@as(?u64, 10_000), costMicros("claude-haiku-5-5", .{ .input = 100_000, .reported = true }));
    // 100,001 prompt tokens: $0.50 input; the one cache-read token rounds away.
    try std.testing.expectEqual(@as(?u64, 50_000), costMicros("claude-haiku-5-5", .{ .input = 100_000, .cache_read = 1, .reported = true }));
}
test "costMicros: an unpriced model is null" {
    try std.testing.expectEqual(@as(?u64, null), costMicros("gpt-4o", .{ .input = 10, .reported = true }));
}
