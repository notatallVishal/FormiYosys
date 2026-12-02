//! @file : test/test_template_cache.zig
//! @brief : Run: zig test --dep rtl_inference -Mroot=test/test_template_cache.zig
//! -Mrtl_inference=src/rtl_inference.zig
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const inference = @import("rtl_inference");
const List = std.array_list.Managed;
const A = std.heap.page_allocator;

test "delay templates are bounded, reusable, and serializable" {
    var cache = inference.TemplateCache{};
    _ = try cache.getDelay(4);
    _ = try cache.getDelay(4);
    _ = try cache.getDelay(3);
    try std.testing.expectEqual(@as(usize, 1), cache.hits);
    try std.testing.expectEqual(@as(usize, 2), cache.misses);
    try std.testing.expectError(error.InvalidTemplateShape, cache.getDelay(0));
    try std.testing.expectError(error.InvalidTemplateShape, cache.getDelay(17));

    const saved = cache.snapshot();
    var restored = try inference.TemplateCache.fromDocument(saved);
    try std.testing.expectEqual(@as(usize, 0), restored.hits);
    try std.testing.expectEqual(@as(usize, 0), restored.misses);
    _ = try restored.getDelay(4);
    try std.testing.expectEqual(@as(usize, 1), restored.hits);

    var malformed = saved;
    var templates = A.dupe(inference.Template, saved.templates) catch unreachable;
    templates[0].output_stage += 1;
    malformed.templates = templates;
    try std.testing.expectError(error.InvalidTemplateCache, inference.TemplateCache.fromDocument(malformed));
}

/// @brief : Delay hints for test template cache.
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

/// @brief : Delayed edges for test template cache.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn delayedEdges() !struct { states: List(u64), edges: List(inference.Edge) } {
    var states = List(u64).init(A);
    try states.append(1);
    var edges = List(inference.Edge).init(A);
    try edges.appendSlice(&.{
        .{ .from = 0, .input = 0, .target = 0, .valuation = 0 },
        .{ .from = 0, .input = 1, .target = 1, .valuation = 1 },
        .{ .from = 1, .input = 0, .target = 0, .valuation = 2 },
        .{ .from = 1, .input = 1, .target = 1, .valuation = 3 },
    });
    return .{ .states = states, .edges = edges };
}

test "cached structure is validated against each renamed controller" {
    const graph = try delayedEdges();
    var cache = inference.TemplateCache{};
    const first = try inference.inferWithCache(graph.states, graph.edges, 2, true, .counter, delayHints(), &cache);
    try std.testing.expect(first.pipeline != null);
    try std.testing.expectEqual(@as(usize, 1), first.cache_stats.misses);
    try std.testing.expectEqual(@as(usize, 1), first.cache_stats.validations);

    var renamed = delayHints();
    renamed.signal_bindings = &.{
        .{ .name = "start", .input = true, .bit_offsets = &.{2} },
        .{ .name = "done", .input = false, .bit_offsets = &.{1} },
    };
    renamed.environment_mask = 4;
    renamed.semantic_graph.? = .{
        .signals = &.{},
        .nodes = &.{
            .{ .op = "start", .width = 1 },
            .{ .op = "1", .width = 32 },
            .{ .op = "done", .width = 1 },
            .{ .op = "##", .lhs = 1, .rhs = 2, .low = 0, .high = 0 },
            .{ .op = "|=>", .lhs = 0, .rhs = 3 },
        },
        .properties = &.{.{ .root = 4, .assumption = false, .initial = false }},
    };
    graph.edges.items[0].input = 0;
    graph.edges.items[1].input = 4;
    graph.edges.items[2].input = 0;
    graph.edges.items[3].input = 4;
    const hit = try inference.inferWithCache(graph.states, graph.edges, 2, true, .counter, renamed, &cache);
    try std.testing.expect(hit.pipeline != null);
    try std.testing.expectEqual(@as(usize, 1), hit.cache_stats.hits);
    try std.testing.expectEqual(@as(usize, 2), hit.cache_stats.validations);

    for (graph.edges.items) |*edge| edge.valuation |= 2;
    const rejected = try inference.inferWithCache(graph.states, graph.edges, 2, true, .counter, renamed, &cache);
    try std.testing.expect(rejected.pipeline == null);
    try std.testing.expectEqual(@as(usize, 2), rejected.cache_stats.hits);
    try std.testing.expectEqual(@as(usize, 3), rejected.cache_stats.validations);
}
