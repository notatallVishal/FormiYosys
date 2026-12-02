//! @file : src/pipeline_schedule.zig
//! @brief : Recover and schedule fixed-latency feed-forward Boolean datapaths.
//! @author : vishal.
//! @see README.md

const std = @import("std");
const symbolic = @import("symbolic_controller.zig");
const semantics = @import("sva_semantics.zig");

/// @type max_stages : Largest fixed delay accepted by the SVA reducer.
pub const max_stages = 8;

/// @type Value : A constant, input, or multiplexer and its assigned stage.
pub const Value = struct {
    op: enum { constant, input, mux },
    offset: u6 = 0,
    select: usize = 0,
    low: usize = 0,
    high: usize = 0,
    depth: usize = 0,
    stage: usize = 0,
    last_use: usize = 0,
    reset: bool = false,
};

/// @type Plan : Scheduled DAG with outputs in controller bit order.
pub const Plan = struct { values: []Value, roots: []usize, stages: usize };

/// @brief : Find explicit fixed-cycle candidates in the source expression graph.
/// @param[in] graph : Validated source expression graph.
/// @return : Bit mask indexed by requested pipeline latency.
pub fn candidates(graph: semantics.Graph) u16 {
    var result: u16 = 0;
    property_loop: for (graph.properties) |property| {
        if (property.initial or property.assumption) continue;
        var node = graph.nodes[property.root];
        while (std.mem.eql(u8, node.op, "@property")) node = graph.nodes[node.lhs orelse break];
        const nonoverlap = std.mem.eql(u8, node.op, "|=>");
        if (!nonoverlap and !std.mem.eql(u8, node.op, "|->")) continue;
        var delay: usize = @intFromBool(nonoverlap);
        node = graph.nodes[node.rhs orelse continue];
        while (true) {
            const sequence = std.mem.eql(u8, node.op, "##");
            if (!sequence and !std.mem.eql(u8, node.op, "nexttime") and !std.mem.eql(u8, node.op, "s_nexttime")) break;
            if (node.high != @as(?usize, node.low) or node.low > max_stages - delay) continue :property_loop;
            if (sequence and !std.mem.eql(u8, graph.nodes[node.lhs orelse continue :property_loop].op, "1")) continue :property_loop;
            delay += node.low;
            node = graph.nodes[(if (sequence) node.rhs else node.lhs) orelse continue :property_loop];
        }
        if (delay >= 2) result |= @as(u16, 1) << @intCast(delay);
    }
    return result;
}

/// @brief : Prove the outputs are one fixed-delay function and schedule its logic.
/// @param[in] a : Allocator for the returned plan.
/// @param[in] c : Validated certificate for the selected controller.
/// @param[in] observed : Mask of outputs and internal signals to preserve.
/// @param[in] stages : Fixed latency to check.
/// @param[in] node_budget : Maximum decision nodes during verification.
/// @return : A pipeline when startup and steady-state behavior agree.
/// @error : Propagates BDD and allocation failures.
pub fn infer(a: std.mem.Allocator, c: symbolic.Certificate, observed: u64, stages: usize, node_budget: usize) !?Plan {
    const inputs: usize = @popCount(c.environment);
    if (stages < 2 or stages > max_stages or observed == 0 or inputs == 0 or
        2 * c.bits + (stages + 1) * inputs > 128) return null;

    var manager = symbolic.Manager{ .node_budget = node_budget };
    defer manager.deinit();
    for (c.order, 0..) |v, i| manager.ranks[v] = @intCast(i);
    for (c.nodes, 0..) |node, i| {
        if (try manager.node(node.variable, node.low, node.high) != i + 2) return null;
    }

    var samples: [max_stages + 1][64]?usize = @splat(@splat(null));
    var offsets: [128]?u6 = @splat(null);
    var variable = 2 * c.bits;
    for (samples[0 .. stages + 1], 0..) |*sample, t| {
        for (0..c.bits) |bit| {
            if ((c.environment >> @intCast(bit)) & 1 == 0) continue;
            sample[bit] = try manager.node(@intCast(variable), 0, 1);
            if (t == 0) offsets[variable] = @intCast(bit);
            variable += 1;
        }
    }
    var hidden: u128 = std.math.maxInt(u128);
    for (offsets, 0..) |offset, id| if (offset != null) {
        hidden &= ~(@as(u128, 1) << @intCast(id));
    };

    // Retain the controller bits that are provably constant after BOOT.
    // Other bits start arbitrary, an overapproximation of reachable state.
    var steady: [64]usize = @splat(0);
    for (steady[0..c.bits], 0..) |*value, i| value.* = try manager.node(@intCast(2 * i), 0, 1);
    var invariant = steady;
    for (c.initial_functions, 0..) |function, bit| {
        if (function < 2) invariant[bit] = function;
    }
    while (true) {
        const next = try step(&manager, c.transition_functions, invariant, samples[0]);
        var changed = false;
        for (invariant[0..c.bits], next[0..c.bits], steady[0..c.bits]) |*value, update, arbitrary| {
            if (value.* < 2 and value.* != update) {
                value.* = arbitrary;
                changed = true;
            }
        }
        if (!changed) break;
    }
    steady = invariant;
    // After the proposed latency, outputs must depend only on the oldest input.
    for (samples[0 .. stages + 1]) |sample| steady = try step(&manager, c.transition_functions, steady, sample);
    var roots: [64]usize = @splat(0);
    for (steady[0..c.bits], 0..) |function, bit| {
        if ((observed >> @intCast(bit)) & 1 == 0) continue;
        if (try manager.exists(function, hidden) != function) return null;
        roots[bit] = function;
    }

    // Check reset and the first full result separately because BOOT uses
    // the initial relation on its first update.
    var startup = try step(&manager, c.initial_functions, null, samples[0]);
    for (samples[1 .. stages + 1]) |sample| {
        for (startup[0..c.bits], 0..) |function, bit| {
            if ((observed >> @intCast(bit)) & 1 != 0 and function != 0) return null;
        }
        startup = try step(&manager, c.transition_functions, startup, sample);
    }
    for (startup[0..c.bits], 0..) |function, bit| {
        if ((observed >> @intCast(bit)) & 1 != 0 and function != roots[bit]) return null;
    }

    var values = std.array_list.Managed(Value).init(a);
    try values.appendSlice(&.{ .{ .op = .constant }, .{ .op = .constant, .reset = true } });
    var memo = std.AutoHashMap(usize, usize).init(a);
    var input_values: [128]?usize = @splat(null);
    const outputs = try a.alloc(usize, c.bits);
    var depth: usize = 0;
    for (roots[0..c.bits], outputs) |root, *output| {
        output.* = try lower(manager.nodes.items, root, offsets, &values, &memo, &input_values);
        const value = values.items[output.*];
        if (value.reset) return null;
        depth = @max(depth, value.depth);
    }
    if (depth < 2) return null;

    for (values.items[2..]) |*value| {
        value.stage = if (value.depth == 0) 0 else (value.depth - 1) * stages / depth;
        value.last_use = value.stage;
        if (value.op == .mux) for ([_]usize{ value.select, value.low, value.high }) |dependency| {
            if (dependency > 1) values.items[dependency].last_use = @max(values.items[dependency].last_use, value.stage);
        };
    }
    for (outputs) |output| if (output > 1) {
        values.items[output].last_use = stages;
    };
    return .{ .values = try values.toOwnedSlice(), .roots = outputs, .stages = stages };
}

/// @brief : Evaluate one sample with simultaneous Boolean substitutions.
/// @param[in,out] manager : Canonical controller BDD manager.
/// @param[in] functions : Initial or transition functions by controller bit.
/// @param[in] state : Remembered controller valuation for a transition.
/// @param[in] sample : Free input functions for the current sample.
/// @return : Selected valuation as Boolean functions.
/// @error : Propagates BDD failures.
fn step(manager: *symbolic.Manager, functions: []const usize, state: ?[64]usize, sample: [64]?usize) ![64]usize {
    var replacements: [128]?usize = @splat(null);
    for (sample[0..functions.len], 0..) |input, bit| {
        if (state) |previous| {
            replacements[2 * bit] = previous[bit];
            replacements[2 * bit + 1] = input;
        } else {
            replacements[2 * bit] = input;
        }
    }
    var selected: [64]usize = @splat(0);
    for (selected[0..functions.len], functions) |*value, function| value.* = try manager.compose(function, replacements);
    return selected;
}

/// @brief : Lower the verified oldest-sample function into a shared logic DAG.
/// @param[in] nodes : Canonical BDD decision nodes.
/// @param[in] root : Current BDD function.
/// @param[in] offsets : Binding of fresh oldest-sample variables to input bits.
/// @param[in,out] values : Dependency-first logic values.
/// @param[in,out] memo : Previously lowered BDD functions.
/// @param[in,out] inputs : Shared input values by BDD variable.
/// @return : Logic value ID.
/// @error : Propagates allocation errors or an unexpected non-input dependency.
fn lower(nodes: []const symbolic.Node, root: usize, offsets: [128]?u6, values: *std.array_list.Managed(Value), memo: *std.AutoHashMap(usize, usize), inputs: *[128]?usize) anyerror!usize {
    if (root < 2) return root;
    if (memo.get(root)) |index| return index;
    const n = nodes[root - 2];
    const offset = offsets[n.variable] orelse return error.UnscheduledDependency;
    if (inputs[n.variable] == null) {
        inputs[n.variable] = values.items.len;
        try values.append(.{ .op = .input, .offset = offset });
    }
    const select = inputs[n.variable].?;
    if (n.low == 0 and n.high == 1) return select;
    const lo = try lower(nodes, n.low, offsets, values, memo, inputs);
    const hi = try lower(nodes, n.high, offsets, values, memo, inputs);
    const index = values.items.len;
    try values.append(.{
        .op = .mux,
        .select = select,
        .low = lo,
        .high = hi,
        .depth = 1 + @max(values.items[lo].depth, values.items[hi].depth),
        .reset = values.items[lo].reset,
    });
    try memo.put(root, index);
    return index;
}

test "schedule shares a fixed-latency Boolean function across register stages" {
    var manager = symbolic.Manager{};
    defer manager.deinit();
    const a = try manager.node(0, 0, 1);
    const b = try manager.node(2, 0, 1);
    const c = try manager.node(4, 0, 1);
    const a_next = try manager.node(1, 0, 1);
    const b_next = try manager.node(3, 0, 1);
    const c_next = try manager.node(5, 0, 1);
    const stage0 = try manager.node(6, 0, 1);
    const stage1 = try manager.node(8, 0, 1);
    const first = try manager.ite(a, try manager.ite(b, 1, c), 0);
    const next = try manager.ite(a_next, try manager.ite(b_next, 1, c_next), 0);
    var certificate = symbolic.Certificate{
        .bits = 6,
        .environment = 0b000111,
        .nodes = manager.nodes.items,
        .initial = 1,
        .transition = 1,
        .initial_functions = &.{ a, b, c, first, 0, 0 },
        .transition_functions = &.{ a_next, b_next, c_next, next, stage0, stage1 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const observed = 0b100000;
    const plan = (try infer(arena.allocator(), certificate, observed, 2, symbolic.default_node_budget)).?;
    const root = plan.values[plan.roots[5]];
    try std.testing.expectEqual(@as(usize, 1), root.stage);
    try std.testing.expectEqual(@as(usize, 2), root.last_use);
    try std.testing.expectEqual(@as(usize, 0), plan.values[root.high].stage);
    try std.testing.expectEqual(@as(usize, 1), plan.values[root.high].last_use);
    try std.testing.expect((try infer(arena.allocator(), certificate, observed, 3, symbolic.default_node_budget)) == null);
    certificate.initial_functions = &.{ a, b, c, first, 0, 1 };
    try std.testing.expect((try infer(arena.allocator(), certificate, observed, 2, symbolic.default_node_budget)) == null);
}
