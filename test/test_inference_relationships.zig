//! @file : test/test_inference_relationships.zig
//! @brief : Run: zig test --dep rtl_inference -Mroot=test/test_inference_relationships.zig
//! -Mrtl_inference=src/rtl_inference.zig
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const inference = @import("rtl_inference");
const semantics = inference.SourceSemantics;

/// @brief : Signal for test inference relationships.
/// @param[in] name : Identifier to look up or render.
/// @param[in] width : Unsigned expression or packed-signal width.
/// @param[in] input : Encoded environment input valuation.
/// @param[in] vector : Vector used by this operation.
/// @param[in] bit_names : Bit names used by this operation.
/// @return : The computed result on success.
fn signal(name: []const u8, width: usize, input: bool, vector: bool, bit_names: []const []const u8) semantics.Signal {
    return .{ .name = name, .width = width, .input = input, .local = false, .bit = !vector, .vector = vector, .helper = false, .bits = bit_names };
}

/// @brief : Temporal graph for test inference relationships.
/// @param[in] nodes : Expression or BDD node storage.
/// @param[in] properties : Properties used by this operation.
/// @param[in] signals : Signals used by this operation.
/// @return : The computed result on success.
fn temporalGraph(nodes: []const semantics.Expr, properties: []const semantics.Property, signals: []const semantics.Signal) semantics.Graph {
    return .{ .signals = signals, .nodes = nodes, .properties = properties };
}

test "spatial resolver maps scalar and vector bits to controller offsets" {
    const graph = temporalGraph(&.{
        .{ .op = "req" },
        .{ .op = "grant" },
        .{ .op = "word" },
    }, &.{}, &.{
        signal("req", 1, true, false, &.{"req"}),
        signal("grant", 1, false, false, &.{"grant"}),
        signal("word", 3, false, true, &.{ "word_0", "word_1", "word_2" }),
    });
    const fields = [_]inference.ControllerField{
        .{ .name = "req", .offset = 0, .width = 1, .input = true, .boolean = true },
        .{ .name = "grant", .offset = 1, .width = 1, .input = false, .boolean = true },
        .{ .name = "word_0", .offset = 3, .width = 1, .input = false, .boolean = true },
        .{ .name = "word_1", .offset = 5, .width = 1, .input = false, .boolean = true },
        .{ .name = "word_2", .offset = 4, .width = 1, .input = false, .boolean = true },
    };
    const hints = try inference.resolveSpatial(graph, &fields, &.{});
    try std.testing.expectEqual(@as(u64, 1), hints.environment_mask);
    try std.testing.expectEqual(@as(usize, 3), hints.signal_bindings.len);
    try std.testing.expectEqualStrings("req", hints.signal_bindings[0].name);
    try std.testing.expectEqualSlices(u6, &.{0}, hints.signal_bindings[0].bit_offsets);
    try std.testing.expectEqualStrings("grant", hints.signal_bindings[1].name);
    try std.testing.expectEqualSlices(u6, &.{ 3, 5, 4 }, hints.signal_bindings[2].bit_offsets);
    try std.testing.expectEqual(@as(usize, 1), hints.packed_groups.len);
    try std.testing.expectEqualStrings("word", hints.packed_groups[0].name);
    try std.testing.expectEqualSlices(u6, &.{ 3, 5, 4 }, hints.packed_groups[0].bit_offsets);
}

test "spatial resolver skips absent source bindings and rejects bad ownership, width, and overlaps" {
    const graph = temporalGraph(&.{.{ .op = "missing" }}, &.{}, &.{signal("missing", 1, false, false, &.{"missing"})});
    const absent = try inference.resolveSpatial(graph, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), absent.signal_bindings.len);
    try std.testing.expectEqual(@as(u64, 0), absent.environment_mask);

    const input_field = [_]inference.ControllerField{.{ .name = "missing", .offset = 2, .width = 1, .input = true, .boolean = true }};
    try std.testing.expectError(error.InvalidSpatialBinding, inference.resolveSpatial(graph, &input_field, &.{}));
    const wide_field = [_]inference.ControllerField{.{ .name = "missing", .offset = 2, .width = 2, .input = false, .boolean = true }};
    try std.testing.expectError(error.InvalidSpatialBinding, inference.resolveSpatial(graph, &wide_field, &.{}));
    const non_boolean = [_]inference.ControllerField{.{ .name = "missing", .offset = 2, .width = 1, .input = false, .boolean = false }};
    try std.testing.expectError(error.InvalidSpatialBinding, inference.resolveSpatial(graph, &non_boolean, &.{}));
    const duplicate = [_]inference.ControllerField{
        .{ .name = "missing", .offset = 2, .width = 1, .input = false, .boolean = true },
        .{ .name = "other", .offset = 2, .width = 1, .input = false, .boolean = true },
    };
    try std.testing.expectError(error.InvalidSpatialBinding, inference.resolveSpatial(null, &duplicate, &.{}));
}

test "temporal resolver canonicalizes implication delays and preserves bounded windows" {
    const graph = temporalGraph(&.{
        .{ .op = "req" },
        .{ .op = "1" },
        .{ .op = "grant" },
        .{ .op = "##", .lhs = 1, .rhs = 2, .low = 4, .high = 4 },
        .{ .op = "|->", .lhs = 0, .rhs = 3 },
        .{ .op = "start" },
        .{ .op = "1" },
        .{ .op = "done" },
        .{ .op = "##", .lhs = 6, .rhs = 7, .low = 3, .high = 3 },
        .{ .op = "|=>", .lhs = 5, .rhs = 8 },
        .{ .op = "##", .lhs = 1, .rhs = 2, .low = 2, .high = 5 },
        .{ .op = "|->", .lhs = 0, .rhs = 10 },
    }, &.{
        .{ .root = 4, .assumption = false, .initial = false },
        .{ .root = 9, .assumption = false, .initial = false },
        .{ .root = 11, .assumption = false, .initial = false },
    }, &.{
        signal("req", 1, true, false, &.{"req"}),
        signal("grant", 1, false, false, &.{"grant"}),
        signal("start", 1, true, false, &.{"start"}),
        signal("done", 1, false, false, &.{"done"}),
    });
    const relations = try inference.resolveTemporal(graph);
    try std.testing.expectEqual(@as(usize, 3), relations.len);
    try std.testing.expectEqualStrings("req", relations[0].source);
    try std.testing.expectEqualStrings("grant", relations[0].target);
    try std.testing.expectEqual(@as(usize, 4), relations[0].min_samples);
    try std.testing.expectEqual(@as(?usize, 4), relations[0].max_samples);
    try std.testing.expectEqual(@as(usize, 4), relations[1].min_samples);
    try std.testing.expectEqual(@as(?usize, 4), relations[1].max_samples);
    try std.testing.expectEqual(@as(usize, 2), relations[2].min_samples);
    try std.testing.expectEqual(@as(?usize, 5), relations[2].max_samples);
}

test "temporal resolver marks assumptions and ownership, implicit nexttime, and skips unsupported consequents" {
    const graph = temporalGraph(&.{
        .{ .op = "req" },
        .{ .op = "req" },
        .{ .op = "|=>", .lhs = 0, .rhs = 1 },
        .{ .op = "req" },
        .{ .op = "grant" },
        .{ .op = "|->", .lhs = 3, .rhs = 4 },
        .{ .op = "+", .lhs = 1, .rhs = 4 },
        .{ .op = "|->", .lhs = 0, .rhs = 6 },
    }, &.{
        .{ .root = 2, .assumption = true, .initial = false },
        .{ .root = 5, .assumption = false, .initial = false },
        .{ .root = 7, .assumption = false, .initial = false },
    }, &.{
        signal("req", 1, true, false, &.{"req"}),
        signal("grant", 1, false, false, &.{"grant"}),
    });
    const relations = try inference.resolveTemporal(graph);
    try std.testing.expectEqual(@as(usize, 2), relations.len);
    try std.testing.expectEqual(@as(usize, 1), relations[0].min_samples);
    try std.testing.expectEqual(@as(?usize, 1), relations[0].max_samples);
    try std.testing.expectEqualStrings("req", relations[0].target);
    try std.testing.expect(relations[0].assumption);
    try std.testing.expect(relations[0].owner == .environment);
    try std.testing.expectEqual(@as(usize, 0), relations[1].min_samples);
    try std.testing.expectEqual(@as(?usize, 0), relations[1].max_samples);
    try std.testing.expect(!relations[1].assumption);
    try std.testing.expect(relations[1].owner == .design);
}

test "temporal resolver validates malformed semantic graphs" {
    const graph = temporalGraph(&.{.{ .op = "|->", .lhs = 0 }}, &.{.{ .root = 0, .assumption = false, .initial = false }}, &.{});
    try std.testing.expectError(error.InvalidSemanticGraph, inference.resolveTemporal(graph));
}
