//! @file : test/test_register_recovery.zig
//! @brief : Test register recovery regression checks.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const inference = @import("register_inference");
/// @type E : E representation used by test register recovery.
const E = struct { from: usize, input: u64, target: usize, valuation: u64 };

/// @brief : Evaluate and validate a Boolean expression atom.
/// @param[in] a : Allocator owning newly created data.
/// @param[in] input : Encoded environment input valuation.
/// @param[in] registers : Register bindings used by the template.
/// @return : True when the documented condition holds; false otherwise.
fn atom(a: inference.Atom, input: u64, registers: u64) bool {
    const v = switch (a.kind) {
        .constant => a.index != 0,
        .input => (input >> @as(u6, @intCast(a.index))) & 1 != 0,
        .register => (registers >> @as(u6, @intCast(a.index))) & 1 != 0,
    };
    return v != a.invert;
}
/// @brief : Expr for test register recovery.
/// @param[in] e : E used by this operation.
/// @param[in] input : Encoded environment input valuation.
/// @param[in] registers : Register bindings used by the template.
/// @return : True when the documented condition holds; false otherwise.
fn expr(e: inference.Expression, input: u64, registers: u64) bool {
    return if (e.condition) |condition| if (atom(condition, input, registers)) atom(e.then_value, input, registers) else atom(e.else_value.?, input, registers) else atom(e.then_value, input, registers);
}
/// @brief : Check file headers, declaration documentation, and advisory style rules.
/// @param[in] net : Net used by this operation.
/// @param[in] edges : Deterministic controller transitions.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn check(net: inference.Network, edges: []const E) !void {
    for (net.registers, 0..) |reg, i| try std.testing.expectEqual(reg.reset, (net.state_values[0] >> @as(u6, @intCast(i))) & 1 != 0);
    for (net.state_values, 0..) |value, i| {
        try std.testing.expect(net.residual_states[i] < net.residual_state_count);
        for (net.state_values[0..i], 0..) |prior, j| try std.testing.expect(value != prior or net.residual_states[i] != net.residual_states[j]);
    }
    for (edges) |edge| {
        const current = net.state_values[edge.from];
        for (net.registers, 0..) |reg, i| try std.testing.expectEqual((net.state_values[edge.target] >> @as(u6, @intCast(i))) & 1 != 0, expr(reg.update, edge.input, current));
        for (net.outputs) |output| if (output.expression) |value| try std.testing.expectEqual((edge.valuation >> output.offset) & 1 != 0, expr(value, edge.input, current));
    }
}

test "delay and partial domain rejection" {
    const edges = [_]E{
        .{ .from = 0, .input = 0, .target = 0, .valuation = 0 }, .{ .from = 0, .input = 1, .target = 1, .valuation = 0 },
        .{ .from = 1, .input = 0, .target = 0, .valuation = 2 }, .{ .from = 1, .input = 1, .target = 1, .valuation = 2 },
    };
    const net = (try inference.infer(&.{2}, &edges, 1, 2)).?;
    try check(net, &edges);
    try std.testing.expectEqual(@as(usize, 1), net.residual_state_count);
    try std.testing.expect((try inference.infer(&.{2}, edges[0..3], 1, 2)) == null);
    var bad = edges;
    bad[1].input = 0;
    try std.testing.expect((try inference.infer(&.{2}, &bad, 1, 2)) == null);
    bad = edges;
    bad[0].target = 2;
    try std.testing.expect((try inference.infer(&.{2}, &bad, 1, 2)) == null);
}

test "conditional hold and load" {
    var edges: [8]E = undefined;
    for (0..2) |q| for (0..4) |input| {
        const next = if (input & 2 != 0) input & 1 else q;
        edges[q * 4 + input] = .{ .from = q, .input = input, .target = next, .valuation = q << 2 };
    };
    const net = (try inference.infer(&.{4}, &edges, 3, 4)).?;
    try check(net, &edges);
    try std.testing.expectEqual(@as(usize, 1), net.residual_state_count);
    try std.testing.expect(net.registers[0].update.condition != null);
}

test "Mealy output uses current input and recovered register" {
    var edges: [8]E = undefined;
    for (0..2) |q| for (0..4) |input| {
        const enable = input >> 1;
        const next = if (enable != 0) input & 1 else q;
        edges[q * 4 + input] = .{ .from = q, .input = input, .target = next, .valuation = (q << 2) | ((q & enable) << 3) };
    };
    const net = (try inference.infer(&.{4}, &edges, 3, 12)).?;
    try check(net, &edges);
    try std.testing.expectEqual(@as(usize, 1), net.residual_state_count);
    try std.testing.expect(net.outputs[1].expression != null);
    try std.testing.expect(net.outputs[1].expression.?.condition != null);
}

test "two stage shift and permuted state ids" {
    var edges: [8]E = undefined;
    // State coordinates are stage 0 in bit 0 and stage 1 in bit 1.
    for (0..4) |state| for (0..2) |input| {
        edges[state * 2 + input] = .{ .from = state, .input = input, .target = input | ((state & 1) << 1), .valuation = (state & 2) << 1 };
    };
    const net = (try inference.infer(&.{ 2, 4, 6 }, &edges, 1, 4)).?;
    try check(net, &edges);
    try std.testing.expectEqual(@as(usize, 1), net.residual_state_count);
    const permutation = [_]usize{ 0, 3, 1, 2 };
    var permuted: [8]E = undefined;
    var states: [3]u64 = undefined;
    for (1..4) |old| states[permutation[old] - 1] = @as(u64, old) << 1;
    for (edges) |edge| permuted[permutation[edge.from] * 2 + @as(usize, @intCast(edge.input))] = .{ .from = permutation[edge.from], .input = edge.input, .target = permutation[edge.target], .valuation = edge.valuation };
    if (try inference.infer(&states, &permuted, 1, 4)) |p| try check(p, &permuted);
}

test "independent data bit and residual control" {
    var edges: [24]E = undefined;
    for (0..6) |state| for (0..4) |input| {
        const q = state / 3;
        const control = state % 3;
        const next_control = (control + 1 + ((input & 1) ^ (input >> 1))) % 3;
        edges[state * 4 + input] = .{ .from = state, .input = input, .target = (input & 1) * 3 + next_control, .valuation = (q << 2) | (control << 3) };
    };
    const states = [_]u64{ 8, 16, 4, 12, 20 };
    const net = (try inference.infer(&states, &edges, 3, 28)).?;
    try check(net, &edges);
    try std.testing.expectEqual(@as(usize, 3), net.residual_state_count);

    // Different numeric orders in each data group must not scramble control IDs.
    const permutation = [_]usize{ 0, 3, 4, 5, 1, 2 };
    var permuted: [24]E = undefined;
    var permuted_states: [5]u64 = undefined;
    for (1..6) |old| permuted_states[permutation[old] - 1] = states[old - 1];
    for (edges) |edge| permuted[permutation[edge.from] * 4 + @as(usize, @intCast(edge.input))] = .{ .from = permutation[edge.from], .input = edge.input, .target = permutation[edge.target], .valuation = edge.valuation };
    const coherent = (try inference.infer(&permuted_states, &permuted, 3, 28)).?;
    try check(coherent, &permuted);
    try std.testing.expectEqual(@as(usize, 3), coherent.residual_state_count);
    for (0..3) |control| try std.testing.expectEqual(coherent.residual_states[permutation[control]], coherent.residual_states[permutation[control + 3]]);
}
