//! @file : test/test_rtl_inference.zig
//! @brief : Run: zig test --dep rtl_inference -Mroot=test/test_rtl_inference.zig
//! -Mrtl_inference=src/rtl_inference.zig
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const inference = @import("rtl_inference");
const List = std.array_list.Managed;
const A = std.heap.page_allocator;

/// @brief : Run an external command under the configured deadline.
/// @param[in] mode : Requested synthesis or reset mode.
/// @param[in] environment : Environment used by this operation.
/// @param[in] mask : Mask used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn run(mode: inference.Mode, environment: bool, mask: u64) !inference.Result {
    var states = List(u64).init(A);
    try states.appendSlice(&.{ 0, 1 });
    var edges = List(inference.Edge).init(A);
    try edges.appendSlice(&.{
        .{ .from = 0, .input = 0, .target = 1, .valuation = 0 },
        .{ .from = 1, .input = 0, .target = 2, .valuation = 1 },
        .{ .from = 2, .input = 0, .target = 1, .valuation = 0 },
    });
    return inference.infer(states, edges, mask, environment, mode, .{});
}

test "merge BOOT with equivalent phase and recognize a two-phase counter" {
    const result = try run(.counter, false, 1);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 0 }, result.partition);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, result.phase_blocks);
    try std.testing.expectEqual(@as(usize, 2), result.edges.items.len);
    try std.testing.expectEqual(@as(u64, 0), result.edges.items[0].valuation);
    try std.testing.expectEqual(@as(u64, 1), result.edges.items[1].valuation);
    try std.testing.expectEqual(@as(usize, 1), result.edges.items[0].target);
    try std.testing.expectEqual(@as(usize, 0), result.edges.items[1].target);
}

test "respect disabled inference, minimization only, and environment restriction" {
    const unchanged = try run(.none, false, 1);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, unchanged.partition);
    try std.testing.expectEqual(@as(usize, 3), unchanged.edges.items.len);
    try std.testing.expectEqual(@as(usize, 0), unchanged.phase_blocks.len);
    for ([_]inference.Result{ try run(.minimize, false, 1), try run(.counter, true, 1) }) |result| {
        try std.testing.expectEqualSlices(usize, &.{ 0, 1, 0 }, result.partition);
        try std.testing.expectEqual(@as(usize, 0), result.phase_blocks.len);
    }
}

test "unobservable toggles collapse to a constant rather than a counter" {
    const result = try run(.counter, false, 0);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 0 }, result.partition);
    try std.testing.expectEqual(@as(usize, 0), result.phase_blocks.len);
}

test "different input availability prevents a state merge" {
    var states = List(u64).init(A);
    try states.append(0);
    var edges = List(inference.Edge).init(A);
    try edges.appendSlice(&.{
        .{ .from = 0, .input = 0, .target = 1, .valuation = 0 },
        .{ .from = 1, .input = 0, .target = 1, .valuation = 0 },
        .{ .from = 1, .input = 1, .target = 1, .valuation = 0 },
    });
    const result = try inference.infer(states, edges, 1, true, .counter, .{});
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, result.partition);
    try std.testing.expectEqual(@as(usize, 0), result.phase_blocks.len);
}

test "packed hints preserve bit order without changing inferred behavior" {
    const plain = try run(.counter, false, 1);
    const groups = [_]inference.PackedGroup{
        .{ .name = "word", .width = 3, .bit_offsets = &.{ 5, 1, 3 } },
    };
    const hinted = try inference.infer(plain.states, plain.edges, 1, false, .counter, .{ .packed_groups = &groups });
    try std.testing.expectEqualSlices(usize, plain.phase_blocks, hinted.phase_blocks);
    try std.testing.expectEqualDeep(plain.edges.items, hinted.edges.items);
    try std.testing.expectEqual(@as(usize, 3), hinted.hints.packed_groups[0].width);
    try std.testing.expectEqualSlices(u6, &.{ 5, 1, 3 }, hinted.hints.packed_groups[0].bit_offsets);
}

test "reject inconsistent widths, duplicate names, and overlapping hint bits" {
    const base = try run(.none, false, 1);
    const cases = [_][]const inference.PackedGroup{
        &.{.{ .name = "word", .width = 3, .bit_offsets = &.{ 0, 1 } }},
        &.{.{ .name = "word", .width = 2, .bit_offsets = &.{ 0, 0 } }},
        &.{
            .{ .name = "word", .width = 1, .bit_offsets = &.{0} },
            .{ .name = "word", .width = 1, .bit_offsets = &.{1} },
        },
        &.{
            .{ .name = "a", .width = 1, .bit_offsets = &.{0} },
            .{ .name = "b", .width = 1, .bit_offsets = &.{0} },
        },
    };
    for (cases) |groups| {
        try std.testing.expectError(error.InvalidInferenceHints, inference.infer(base.states, base.edges, 1, false, .counter, .{ .packed_groups = groups }));
    }
}

/// @brief : Delay hints for test rtl inference.
/// @return : The computed result on success.
fn delayHints() inference.Hints {
    return .{
        .environment_mask = 1,
        .signal_bindings = &.{
            .{ .name = "req", .input = true, .bit_offsets = &.{0} },
            .{ .name = "gnt", .input = false, .bit_offsets = &.{1} },
        },
        .semantic_graph = .{
            .signals = &.{},
            .nodes = &.{
                .{ .op = "req", .width = 1 },
                .{ .op = "1", .width = 32 },
                .{ .op = "gnt", .width = 1 },
                .{ .op = "##", .lhs = 1, .rhs = 2, .low = 1, .high = 1 },
                .{ .op = "|->", .lhs = 0, .rhs = 3 },
            },
            .properties = &.{.{ .root = 4, .assumption = false, .initial = false }},
        },
    };
}

test "source delay proposes a structure but the selected controller must prove it" {
    var states = List(u64).init(A);
    try states.append(1);
    var edges = List(inference.Edge).init(A);
    try edges.appendSlice(&.{
        .{ .from = 0, .input = 0, .target = 0, .valuation = 0 },
        .{ .from = 0, .input = 1, .target = 1, .valuation = 1 },
        .{ .from = 1, .input = 0, .target = 0, .valuation = 2 },
        .{ .from = 1, .input = 1, .target = 1, .valuation = 3 },
    });
    const no_hint = try inference.infer(states, edges, 2, true, .counter, .{});
    try std.testing.expect(no_hint.pipeline == null);
    const result = try inference.infer(states, edges, 2, true, .counter, delayHints());
    try std.testing.expectEqual(@as(usize, 1), result.pipeline.?.stages);
    try std.testing.expectEqualSlices(u64, &.{ 0, 1 }, result.pipeline.?.state_values);
    const other_output = try inference.infer(states, edges, 6, true, .counter, delayHints());
    try std.testing.expect(other_output.pipeline == null);
    for (edges.items) |*edge| edge.valuation |= 2;
    const constant_high = try inference.infer(states, edges, 2, true, .counter, delayHints());
    try std.testing.expect(constant_high.pipeline == null);
}

test "malformed semantic graph fails before inference" {
    var hints = delayHints();
    hints.semantic_graph.?.nodes = &.{.{ .op = "##", .lhs = 0 }};
    try std.testing.expectError(error.InvalidSemanticGraph, inference.infer(List(u64).init(A), List(inference.Edge).init(A), 2, true, .counter, hints));
}
