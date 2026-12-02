//! @file : src/spatial_inference.zig
//! @brief : Verified word-level inference from a complete deterministic controller.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;
pub const IR = @import("word_ir.zig");

/// @type Candidate : Candidate representation used by spatial inference.
const Candidate = struct { key: IR.Key, word: usize, input: usize, truth: []u64, arithmetic: bool = false };
/// @brief : Return a low-bit mask of the requested width.
/// @param[in] width : Unsigned expression or packed-signal width.
/// @return : The computed result on success.
fn mask(width: usize) u64 {
    return if (width == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(width)) - 1;
}
/// @brief : Gather selected bits into a contiguous unsigned word.
/// @param[in] v : V used by this operation.
/// @param[in] offsets : Offsets used by this operation.
/// @return : The computed result on success.
fn extract(v: u64, offsets: []const u6) u64 {
    var result: u64 = 0;
    for (offsets, 0..) |offset, i| result |= ((v >> offset) & 1) << @intCast(i);
    return result;
}
/// @brief : Append candidate for spatial inference.
/// @param[in,out] list : List used by this operation.
/// @param[in,out] cache : Reusable structural templates; every binding remains validated.
/// @param[in] key : Normalized template or lookup key.
/// @param[in] word : Packed-word index or expected token.
/// @param[in] input : Encoded environment input valuation.
/// @param[in] arithmetic : Arithmetic used by this operation.
/// @param[in] edge_words : Edge words used by this operation.
/// @param[in] edge_inputs : Edge inputs used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn appendCandidate(list: *List(Candidate), cache: *IR.Cache, key: IR.Key, word: usize, input: usize, arithmetic: bool, edge_words: []const []u64, edge_inputs: []const []u64) !void {
    _ = cache;
    const t = try IR.build(key);
    const truth = try A.alloc(u64, edge_words.len);
    for (truth, 0..) |*v, i| {
        const ws = [_]u64{edge_words[i][word]};
        const ins = [_]u64{if (input < edge_inputs[i].len) edge_inputs[i][input] else edge_words[i][input - edge_inputs[i].len]};
        v.* = try IR.evaluate(t.nodes, t.root, &ins, &ws);
    }
    try list.append(.{ .key = key, .word = word, .input = input, .truth = truth, .arithmetic = arithmetic });
}
/// @brief : Bind candidate for spatial inference.
/// @param[in] c : C used by this operation.
/// @param[in,out] cache : Reusable structural templates; every binding remains validated.
/// @param[in,out] nodes : Expression or BDD node storage.
/// @param[in] word_nodes : Word nodes used by this operation.
/// @param[in] input_nodes : Input nodes used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn bindCandidate(c: Candidate, cache: *IR.Cache, nodes: *List(IR.Node), word_nodes: []const usize, input_nodes: []const usize) !usize {
    const t = try cache.get(c.key);
    const ws = [_]usize{word_nodes[c.word]};
    const ins = [_]usize{if (c.input < input_nodes.len) input_nodes[c.input] else word_nodes[c.input - input_nodes.len]};
    return IR.bind(t, nodes, &ws, &ins);
}

/// @brief : Recover hardware structure only when controller behavior is preserved.
/// @param[in] states : Reachable controller-state valuations.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] input_mask : Encoded environment-owned input bits.
/// @param[in] output_mask : Encoded system-owned output bits.
/// @param[in] groups : Groups used by this operation.
/// @param[in] bindings : Bindings used by this operation.
/// @param[in,out] cache : Reusable structural templates; every binding remains validated.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
pub fn infer(states: []const u64, edges: anytype, input_mask: u64, output_mask: u64, groups: anytype, bindings: anytype, cache: *IR.Cache) !?IR.Network {
    const n = states.len + 1;
    if (edges.len == 0 or @popCount(input_mask) > 12) return null;
    const domain = @as(usize, 1) << @intCast(@popCount(input_mask));
    if (n > 1025 or edges.len != n * domain) return null;
    for (edges, 0..) |e, i| {
        if (e.from >= n or e.target >= n or e.input & ~input_mask != 0) return null;
        if (i > 0 and (e.from < edges[i - 1].from or (e.from == edges[i - 1].from and e.input <= edges[i - 1].input))) return null;
    }
    const counts = try A.alloc(usize, n);
    @memset(counts, 0);
    for (edges) |e| counts[e.from] += 1;
    for (counts) |count| if (count != domain) return null;

    var inputs = List(IR.Input).init(A);
    var covered: u64 = 0;
    for (bindings) |b| if (b.input) {
        if (b.bit_offsets.len == 0 or b.bit_offsets.len > 8) return null;
        for (b.bit_offsets) |offset| {
            const bit = @as(u64, 1) << offset;
            if (covered & bit != 0 or input_mask & bit == 0) return null;
            covered |= bit;
        }
        try inputs.append(.{ .name = b.name, .width = b.bit_offsets.len, .bit_offsets = b.bit_offsets });
    };
    if (covered != input_mask) return null;
    var words = List(IR.Word).init(A);
    var used: u64 = 0;
    var total: usize = 0;
    for (groups) |g| {
        if (g.width < 2 or g.width > 8 or g.bit_offsets.len != g.width) continue;
        var is_input = false;
        for (bindings) |b| if (std.mem.eql(u8, b.name, g.name) and b.input) {
            is_input = true;
        };
        if (is_input) continue;
        var bits: u64 = 0;
        for (g.bit_offsets) |offset| bits |= @as(u64, 1) << offset;
        if (@popCount(bits) != g.width or bits & (used | input_mask) != 0 or bits & ~output_mask != 0) return null;
        used |= bits;
        total += g.width;
        if (total > 64) return null;
        try words.append(.{ .name = g.name, .width = g.width, .bit_offsets = g.bit_offsets, .reset = 0, .update = 0 });
    }
    if (words.items.len == 0) return null;
    const values = try A.alloc(u64, n);
    @memset(values, 0);
    const seen = try A.alloc(bool, n);
    @memset(seen, false);
    for (edges) |e| {
        var packed_value: u64 = 0;
        var shift: usize = 0;
        for (words.items) |w| {
            packed_value |= extract(e.valuation, w.bit_offsets) << @intCast(shift);
            shift += w.width;
        }
        if (seen[e.from] and values[e.from] != packed_value) return null;
        values[e.from] = packed_value;
        seen[e.from] = true;
    }
    for (values, 0..) |v, i| for (values[0..i]) |other| if (v == other) return null;
    var nodes = List(IR.Node).init(A);
    const word_nodes = try A.alloc(usize, words.items.len);
    const input_nodes = try A.alloc(usize, inputs.items.len);
    var shift: usize = 0;
    for (words.items, 0..) |*w, i| {
        w.reset = (values[0] >> @intCast(shift)) & mask(w.width);
        shift += w.width;
        word_nodes[i] = nodes.items.len;
        try nodes.append(.{ .op = .word, .width = w.width, .index = i });
    }
    for (inputs.items, 0..) |inp, i| {
        input_nodes[i] = nodes.items.len;
        try nodes.append(.{ .op = .input, .width = inp.width, .index = i });
    }
    // Bound truth-table storage before allocating per-edge data.
    var truth_cells: usize = 0;
    for (words.items) |w| {
        const count = 2 + 3 * (@as(usize, 1) << @intCast(w.width)) + 6 * (inputs.items.len + words.items.len);
        if (count > (2_000_000 - truth_cells) / edges.len) return null;
        truth_cells += count * edges.len;
    }
    const ew = try A.alloc([]u64, edges.len);
    const ei = try A.alloc([]u64, edges.len);
    for (edges, 0..) |e, i| {
        ew[i] = try A.alloc(u64, words.items.len);
        ei[i] = try A.alloc(u64, inputs.items.len);
        var s: usize = 0;
        for (words.items, 0..) |w, j| {
            ew[i][j] = (values[e.from] >> @intCast(s)) & mask(w.width);
            s += w.width;
        }
        for (inputs.items, 0..) |inp, j| ei[i][j] = extract(e.input, inp.bit_offsets);
    }
    var arithmetic_used = false;
    var comparisons: usize = 0;
    for (words.items, 0..) |*w, wi| {
        // ponytail: cap exhaustive truth tables; use symbolic pruning for larger domains.
        var candidates = List(Candidate).init(A);
        try appendCandidate(&candidates, cache, .{ .kind = .hold, .width = w.width }, wi, inputs.items.len + wi, false, ew, ei);
        for (0..(@as(usize, 1) << @intCast(w.width))) |v| try appendCandidate(&candidates, cache, .{ .kind = .constant, .width = w.width, .value = v }, wi, inputs.items.len + wi, false, ew, ei);
        try appendCandidate(&candidates, cache, .{ .kind = .invert, .width = w.width }, wi, inputs.items.len + wi, false, ew, ei);
        for (1..(@as(usize, 1) << @intCast(w.width))) |v| for ([_]IR.Kind{ .add_constant, .sub_constant }) |kind| try appendCandidate(&candidates, cache, .{ .kind = kind, .width = w.width, .value = v }, wi, inputs.items.len + wi, true, ew, ei);
        for (0..inputs.items.len + words.items.len) |source| {
            if (source == inputs.items.len + wi) continue;
            const width = if (source < inputs.items.len) inputs.items[source].width else words.items[source - inputs.items.len].width;
            for ([_]IR.Kind{ .copy_input, .add_input, .sub_input, .and_input, .or_input, .xor_input }) |kind| try appendCandidate(&candidates, cache, .{ .kind = kind, .width = w.width, .input_width = width }, wi, source, kind != .copy_input, ew, ei);
        }
        const target = try A.alloc(u64, edges.len);
        var s: usize = 0;
        for (words.items[0..wi]) |prior| s += prior.width;
        for (edges, 0..) |e, i| target[i] = (values[e.target] >> @intCast(s)) & mask(w.width);
        var selected: ?usize = null;
        for (candidates.items, 0..) |c, ci| {
            comparisons += edges.len;
            if (comparisons > 20_000_000) return null;
            if (std.mem.eql(u64, c.truth, target)) {
                selected = ci;
                break;
            }
        }
        if (selected) |ci| {
            w.update = try bindCandidate(candidates.items[ci], cache, &nodes, word_nodes, input_nodes);
            arithmetic_used = arithmetic_used or candidates.items[ci].arithmetic;
            continue;
        }
        // One predicate and two base expressions cover enables, loads and saturation.
        var found = false;
        const pred = try A.alloc(bool, edges.len);
        predicate: for (0..inputs.items.len + words.items.len) |source| {
            const width = if (source < inputs.items.len) inputs.items[source].width else words.items[source - inputs.items.len].width;
            const source_node = if (source < inputs.items.len) input_nodes[source] else word_nodes[source - inputs.items.len];
            for (0..width + (if (source < inputs.items.len) @as(usize, 0) else 3 * (@as(usize, 1) << @intCast(width)))) |p| {
                const is_bit = p < width;
                const kind: IR.Kind = if (is_bit) .bit else switch ((p - width) / (@as(usize, 1) << @intCast(width))) {
                    0 => .eq_constant,
                    1 => .lt_constant,
                    else => .le_constant,
                };
                const val = if (is_bit) p else (p - width) % (@as(usize, 1) << @intCast(width));
                const pk = IR.Key{ .kind = kind, .width = width, .value = val };
                const pt = try IR.build(pk);
                for (edges, 0..) |_, i| {
                    comparisons += 1;
                    if (comparisons > 20_000_000) return null;
                    const x = if (source < inputs.items.len) ei[i][source] else ew[i][source - inputs.items.len];
                    pred[i] = (try IR.evaluate(pt.nodes, pt.root, &.{}, &.{x})) != 0;
                }
                var yes: ?usize = null;
                var no: ?usize = null;
                for (candidates.items, 0..) |c, ci| {
                    var y = true;
                    var z = true;
                    for (target, 0..) |v, i| {
                        comparisons += 1;
                        if (comparisons > 20_000_000) return null;
                        if (c.truth[i] != v) {
                            if (pred[i]) y = false else z = false;
                        }
                    }
                    if (y and yes == null) yes = ci;
                    if (z and no == null) no = ci;
                    if (yes != null and no != null) break;
                }
                if (yes != null and no != null and (candidates.items[yes.?].arithmetic or candidates.items[no.?].arithmetic)) {
                    const pn = try IR.bind(try cache.get(pk), &nodes, &.{source_node}, &.{});
                    const yn = try bindCandidate(candidates.items[yes.?], cache, &nodes, word_nodes, input_nodes);
                    const nn = try bindCandidate(candidates.items[no.?], cache, &nodes, word_nodes, input_nodes);
                    const mt = try cache.get(.{ .kind = .mux, .width = w.width });
                    w.update = try IR.bind(mt, &nodes, &.{}, &.{ pn, yn, nn });
                    arithmetic_used = true;
                    found = true;
                    break :predicate;
                }
            }
        }
        if (!found) return null;
    }
    if (!arithmetic_used) return null;
    var outputs = List(IR.Output).init(A);
    for (0..64) |offset| if (output_mask & (@as(u64, 1) << @intCast(offset)) != 0) {
        var expression: ?usize = null;
        for (words.items, 0..) |w, wi| for (w.bit_offsets, 0..) |o, b| if (o == offset) {
            const t = try cache.get(.{ .kind = .bit, .width = w.width, .value = b });
            expression = try IR.bind(t, &nodes, &.{word_nodes[wi]}, &.{});
        };
        if (expression == null) {
            const target = try A.alloc(u64, edges.len);
            for (edges, 0..) |e, i| target[i] = (e.valuation >> @intCast(offset)) & 1;
            outer: for (0..inputs.items.len + words.items.len) |source| {
                const width = if (source < inputs.items.len) inputs.items[source].width else words.items[source - inputs.items.len].width;
                const source_node = if (source < inputs.items.len) input_nodes[source] else word_nodes[source - inputs.items.len];
                for (0..width + (if (source < inputs.items.len) @as(usize, 0) else 3 * (@as(usize, 1) << @intCast(width)))) |p| {
                    const is_bit = p < width;
                    const kind: IR.Kind = if (is_bit) .bit else switch ((p - width) / (@as(usize, 1) << @intCast(width))) {
                        0 => .eq_constant,
                        1 => .lt_constant,
                        else => .le_constant,
                    };
                    const key = IR.Key{ .kind = kind, .width = width, .value = if (is_bit) p else (p - width) % (@as(usize, 1) << @intCast(width)) };
                    const t = try IR.build(key);
                    var match = true;
                    for (edges, 0..) |_, i| {
                        comparisons += 1;
                        if (comparisons > 20_000_000) return null;
                        const x = if (source < inputs.items.len) ei[i][source] else ew[i][source - inputs.items.len];
                        if (try IR.evaluate(t.nodes, t.root, &.{}, &.{x}) != target[i]) {
                            match = false;
                            break;
                        }
                    }
                    if (match) {
                        expression = try IR.bind(try cache.get(key), &nodes, &.{source_node}, &.{});
                        break :outer;
                    }
                }
            }
            if (expression == null) for (0..2) |v| {
                var match = true;
                for (target) |x| if (x != v) {
                    match = false;
                    break;
                };
                if (match) {
                    const t = try cache.get(.{ .kind = .constant, .width = 1, .value = v });
                    expression = try IR.bind(t, &nodes, &.{}, &.{});
                    break;
                }
            };
        }
        try outputs.append(.{ .offset = @intCast(offset), .expression = expression orelse return null });
    };
    cache.validations += 1;
    return .{ .inputs = try inputs.toOwnedSlice(), .words = try words.toOwnedSlice(), .nodes = try nodes.toOwnedSlice(), .state_values = values, .outputs = try outputs.toOwnedSlice() };
}
