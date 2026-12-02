//! @file : test/test_spatial_words.zig
//! @brief : Test spatial words regression checks.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const spatial = @import("spatial_inference");
/// @type Edge : Edge representation used by test spatial words.
const Edge = struct { from: usize, input: u64, target: usize, valuation: u64 };
/// @type Group : Group representation used by test spatial words.
const Group = struct { name: []const u8, width: usize, bit_offsets: []const u6 };
/// @type Binding : Binding representation used by test spatial words.
const Binding = struct { name: []const u8, input: bool, bit_offsets: []const u6 };
test "enabled counter is inferred and incomplete controller falls back" {
    const groups = [_]Group{.{ .name = "q", .width = 2, .bit_offsets = &.{ 1, 2 } }};
    const bindings = [_]Binding{.{ .name = "en", .input = true, .bit_offsets = &.{0} }};
    var edges: [8]Edge = undefined;
    for (0..4) |q| for (0..2) |en| {
        edges[2 * q + en] = .{ .from = q, .input = en, .target = (q + en) % 4, .valuation = q << 1 };
    };
    var cache = spatial.IR.Cache{};
    const network = (try spatial.infer(&.{ 2, 4, 6 }, &edges, 1, 6, &groups, &bindings, &cache)).?;
    try std.testing.expectEqual(@as(usize, 1), network.words.len);
    try std.testing.expect((try spatial.infer(&.{ 2, 4, 6 }, edges[0..7], 1, 6, &groups, &bindings, &cache)) == null);
}
test "saturating word and derived output" {
    const groups = [_]Group{.{ .name = "q", .width = 3, .bit_offsets = &.{ 0, 1, 2 } }};
    const bindings = [_]Binding{};
    var edges: [8]Edge = undefined;
    for (0..8) |q| edges[q] = .{ .from = q, .input = 0, .target = @min(q + 1, 7), .valuation = q | (if (q == 7) @as(u64, 8) else 0) };
    var cache = spatial.IR.Cache{};
    const network = (try spatial.infer(&.{ 1, 2, 3, 4, 5, 6, 7 }, &edges, 0, 15, &groups, &bindings, &cache)).?;
    try std.testing.expectEqual(@as(usize, 4), network.outputs.len);
}
