//! @file : test/test_word_ir.zig
//! @brief : zig test --dep word_ir -Mroot=test/test_word_ir.zig -Mword_ir=src/word_ir.zig
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const ir = @import("word_ir");

test "word arithmetic is unsigned and modular across operand widths" {
    for ([_]ir.Kind{ .add_input, .sub_input, .and_input, .or_input, .xor_input }) |kind| {
        const t = try ir.build(.{ .kind = kind, .width = 3, .input_width = 2 });
        try ir.validateNodes(t.nodes);
        for (0..8) |a| for (0..4) |b| {
            const expected = switch (kind) {
                .add_input => a + b,
                .sub_input => a + 8 - b,
                .and_input => a & b,
                .or_input => a | b,
                .xor_input => a ^ b,
                else => unreachable,
            };
            try std.testing.expectEqual(@as(u64, expected & 7), try ir.evaluate(t.nodes, t.root, &.{b}, &.{a}));
        };
    }
    const truncate = try ir.build(.{ .kind = .copy_input, .width = 2, .input_width = 3 });
    try std.testing.expectEqual(@as(u64, 3), try ir.evaluate(truncate.nodes, truncate.root, &.{7}, &.{}));
}

test "predicates and conditional templates preserve widths" {
    for ([_]ir.Kind{ .eq_constant, .lt_constant, .le_constant }) |kind| {
        const t = try ir.build(.{ .kind = kind, .width = 3, .value = 5 });
        for (0..8) |a| {
            const expected = switch (kind) {
                .eq_constant => a == 5,
                .lt_constant => a < 5,
                .le_constant => a <= 5,
                else => unreachable,
            };
            try std.testing.expectEqual(@as(u64, @intFromBool(expected)), try ir.evaluate(t.nodes, t.root, &.{}, &.{a}));
        }
    }
    const mux = try ir.build(.{ .kind = .mux, .width = 3 });
    try ir.validateNodes(mux.nodes);
    try std.testing.expectEqual(@as(u64, 6), try ir.evaluate(mux.nodes, mux.root, &.{ 1, 6, 2 }, &.{}));
    try std.testing.expectEqual(@as(u64, 2), try ir.evaluate(mux.nodes, mux.root, &.{ 0, 6, 2 }, &.{}));
}

test "word cache rejects altered templates and stays bounded" {
    var cache = ir.Cache{};
    const key = ir.Key{ .kind = .add_constant, .width = 3, .value = 1 };
    const t = try cache.get(key);
    _ = try cache.get(key);
    try std.testing.expectEqual(@as(usize, 1), cache.hits);
    _ = try ir.Cache.fromEntries(cache.entries.items);
    var nodes = try std.heap.page_allocator.dupe(ir.Node, t.nodes);
    nodes[2].op = .sub;
    try std.testing.expectError(error.InvalidWordCache, ir.Cache.fromEntries(&.{.{ .key = key, .nodes = nodes, .root = t.root }}));
    try std.testing.expectError(error.InvalidWordCache, ir.Cache.fromEntries(&.{ t, t }));
    try std.testing.expectError(error.InvalidWordTemplate, ir.build(.{ .kind = .bit, .width = 3, .value = 3 }));
    for (0..100) |value| _ = try cache.get(.{ .kind = .constant, .width = 8, .value = value });
    try std.testing.expectEqual(@as(usize, 64), cache.entries.items.len);
}
