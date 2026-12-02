//! @file : src/register_inference.zig
//! @brief : Bounded, exhaustively checked Boolean register-coordinate recovery.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;
pub const Library = @import("inference_library.zig");
pub const Atom = Library.Atom;
pub const Expression = Library.Expression;
/// @type Register : Register representation used by register inference.
pub const Register = struct { name: []const u8, reset: bool, update: Expression };
/// @type Output : Output representation used by register inference.
pub const Output = struct { offset: u6, expression: ?Expression };
/// @type Network : Network representation used by register inference.
pub const Network = struct { registers: []const Register, state_values: []const u64, residual_states: []const usize, residual_state_count: usize, outputs: []const Output };
/// @type Feature : Feature representation used by register inference.
const Feature = struct { values: []bool, name: []const u8 };
/// @type Leaf : Leaf representation used by register inference.
const Leaf = struct { atom: Atom, bits: []u64 };
const limit = 20_000_000;

/// @brief : Read a selected Boolean bit.
/// @param[in] value : Value to validate, transform, or store.
/// @param[in] offset : Encoded bit or source-byte offset.
/// @return : True when the documented condition holds; false otherwise.
fn bit(value: u64, offset: usize) bool {
    return (value & (@as(u64, 1) << @as(u6, @intCast(offset)))) != 0;
}
/// @brief : Add feature for register inference.
/// @param[in,out] features : Features used by this operation.
/// @param[in] values : Values used by this operation.
/// @param[in] name : Identifier to look up or render.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn addFeature(features: *List(Feature), values: []bool, name: []const u8) !void {
    var same = true;
    for (values) |v| if (v != values[0]) {
        same = false;
        break;
    };
    if (same) return;
    for (features.items) |feature| {
        var equal = true;
        var inverse = true;
        for (values, feature.values) |a, b| {
            if (a != b) equal = false else inverse = false;
        }
        if (equal or inverse) return;
    }
    try features.append(.{ .values = values, .name = name });
}
/// @brief : Make leaf for register inference.
/// @param[in] atom : Atom used by this operation.
/// @param[in] count : Number of entries or supported values.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn makeLeaf(atom: Atom, count: usize) !Leaf {
    return .{ .atom = atom, .bits = try A.alloc(u64, (count + 63) / 64) };
}
/// @brief : Set for register inference.
/// @param[in] bits : Bit width or Boolean bit storage.
/// @param[in] i : I used by this operation.
/// @param[in] value : Value to validate, transform, or store.
/// @return : Completes the operation on success.
fn set(bits: []u64, i: usize, value: bool) void {
    if (value) bits[i / 64] |= @as(u64, 1) << @as(u6, @intCast(i % 64));
}
/// @brief : Match for register inference.
/// @param[in] target : Selected hierarchical interface or target value.
/// @param[in] leaves : Leaves used by this operation.
/// @param[in,out] comparisons : Comparisons used by this operation.
/// @param[in,out] cache : Reusable structural templates; every binding remains validated.
/// @param[in] target_register : Target register used by this operation.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
fn match(target: []const u64, leaves: []const Leaf, comparisons: *usize, cache: *Library.StructureCache, target_register: ?usize) !?Expression {
    for (leaves) |leaf| {
        comparisons.* += target.len;
        if (comparisons.* > limit) return null;
        if (std.mem.eql(u64, target, leaf.bits)) {
            const kind: Library.Kind = if (leaf.atom.kind == .constant)
                (if ((leaf.atom.index != 0) != leaf.atom.invert) .one else .zero)
            else if (leaf.atom.invert) .invert else .copy;
            const template = try cache.get(.{ .kind = kind });
            var operand = leaf.atom;
            operand.invert = false;
            const expression = try Library.bindPrimitive(template, if (kind == .zero or kind == .one) &.{} else &.{operand}, &.{});
            cache.validations += 1;
            return expression;
        }
    }
    // ponytail: cubic template search is bounded; index bitset signatures if larger graphs matter.
    for (leaves) |cond| {
        if (cond.atom.kind == .constant or cond.atom.invert) continue;
        for (leaves) |yes| for (leaves) |no| {
            var equal = true;
            for (target, 0..) |word, w| {
                comparisons.* += 1;
                if (comparisons.* > limit) return null;
                if ((cond.bits[w] & yes.bits[w]) | (~cond.bits[w] & no.bits[w]) != word) {
                    equal = false;
                    break;
                }
            }
            if (equal) {
                const hold = no.atom.kind == .register and !no.atom.invert and target_register != null and no.atom.index == target_register.?;
                const template = try cache.get(.{ .kind = if (hold) .hold_load else .mux });
                const expression = if (hold)
                    try Library.bindPrimitive(template, &.{ cond.atom, yes.atom }, &.{no.atom})
                else
                    try Library.bindPrimitive(template, &.{ cond.atom, yes.atom, no.atom }, &.{});
                cache.validations += 1;
                return expression;
            }
        };
    }
    return null;
}
/// @brief : Use atom for register inference.
/// @param[in] atom : Atom used by this operation.
/// @param[in] active : Active used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn useAtom(atom: Atom, active: []const bool) bool {
    return atom.kind != .register or active[atom.index];
}
/// @brief : Mark atom for register inference.
/// @param[in] atom : Atom used by this operation.
/// @param[in] used : Used used by this operation.
/// @return : Completes the operation on success.
fn markAtom(atom: Atom, used: []bool) void {
    if (atom.kind == .register) used[atom.index] = true;
}
/// @brief : Mark for register inference.
/// @param[in] expr : Expression to evaluate or render.
/// @param[in] used : Used used by this operation.
/// @return : Completes the operation on success.
fn mark(expr: Expression, used: []bool) void {
    markAtom(expr.then_value, used);
    if (expr.condition) |a| markAtom(a, used);
    if (expr.else_value) |a| markAtom(a, used);
}
/// @brief : Remap atom for register inference.
/// @param[in,out] atom : Atom used by this operation.
/// @param[in] mapping : Mapping used by this operation.
/// @return : Completes the operation on success.
fn remapAtom(atom: *Atom, mapping: []const usize) void {
    if (atom.kind == .register) atom.index = mapping[atom.index];
}
/// @brief : Remap for register inference.
/// @param[in,out] expr : Expression to evaluate or render.
/// @param[in] mapping : Mapping used by this operation.
/// @return : Completes the operation on success.
fn remap(expr: *Expression, mapping: []const usize) void {
    remapAtom(&expr.then_value, mapping);
    if (expr.condition) |*a| remapAtom(a, mapping);
    if (expr.else_value) |*a| remapAtom(a, mapping);
}

/// @brief : Recover hardware structure only when controller behavior is preserved.
/// @param[in] states : Reachable controller-state valuations.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] input_mask : Encoded environment-owned input bits.
/// @param[in] output_mask : Encoded system-owned output bits.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
pub fn infer(states: []const u64, edges: anytype, input_mask: u64, output_mask: u64) !?Network {
    var cache = Library.StructureCache{};
    return inferWithCache(states, edges, input_mask, output_mask, &cache);
}

/// @brief : Infer equivalent hardware using revalidated structural templates.
/// @param[in] states : Reachable controller-state valuations.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] input_mask : Encoded environment-owned input bits.
/// @param[in] output_mask : Encoded system-owned output bits.
/// @param[in,out] cache : Reusable structural templates; every binding remains validated.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
pub fn inferWithCache(states: []const u64, edges: anytype, input_mask: u64, output_mask: u64, cache: *Library.StructureCache) !?Network {
    try cache.seed();
    const n = states.len + 1;
    if (edges.len == 0) return null;
    const input_count: usize = @popCount(input_mask);
    if (input_count >= @bitSizeOf(usize)) return null;
    const domain = @as(usize, 1) << @as(std.math.Log2Int(usize), @intCast(input_count));
    if (domain > edges.len / n or domain * n != edges.len) return null;
    const counts = try A.alloc(usize, n);
    @memset(counts, 0);
    for (edges) |edge| {
        if (edge.from >= n or edge.target >= n or edge.input & ~input_mask != 0) return null;
        counts[edge.from] += 1;
    }
    for (counts) |count| if (count != domain) return null;
    // The minimized graph is sorted by source and then input.
    for (edges[1..], edges[0 .. edges.len - 1]) |edge, prior| {
        if (edge.from < prior.from or (edge.from == prior.from and edge.input <= prior.input)) return null;
    }
    var features = List(Feature).init(A);
    for (0..64) |offset| {
        if (!bit(output_mask, offset)) continue;
        const vals = try A.alloc(bool, n);
        const seen = try A.alloc(bool, n);
        @memset(seen, false);
        var moore = true;
        for (edges) |edge| {
            const v = bit(edge.valuation, offset);
            if (seen[edge.from] and vals[edge.from] != v) moore = false;
            vals[edge.from] = v;
            seen[edge.from] = true;
        }
        if (moore) try addFeature(&features, vals, try std.fmt.allocPrint(A, "output_bit_{d}", .{offset}));
    }
    for (0..64) |offset| {
        const vals = try A.alloc(bool, n);
        vals[0] = false;
        for (states, 0..) |state, i| vals[i + 1] = bit(state, offset);
        try addFeature(&features, vals, try std.fmt.allocPrint(A, "valuation_bit_{d}", .{offset}));
    }
    var offset: usize = 0;
    while (offset < @bitSizeOf(usize) and (n - 1) >> @intCast(offset) != 0) : (offset += 1) {
        const vals = try A.alloc(bool, n);
        for (vals, 0..) |*v, i| v.* = ((i >> @intCast(offset)) & 1) != 0;
        try addFeature(&features, vals, try std.fmt.allocPrint(A, "state_bit_{d}", .{offset}));
    }
    if (features.items.len == 0) return null;
    var leaves = List(Leaf).init(A);
    for (0..2) |v| try leaves.append(try makeLeaf(.{ .kind = .constant, .index = v }, edges.len));
    for (0..64) |i| if (bit(input_mask, i)) {
        for (0..2) |inv| try leaves.append(try makeLeaf(.{ .kind = .input, .index = i, .invert = inv != 0 }, edges.len));
    };
    for (features.items, 0..) |_, i| for (0..2) |inv| {
        try leaves.append(try makeLeaf(.{ .kind = .register, .index = i, .invert = inv != 0 }, edges.len));
    };
    for (leaves.items) |leaf| {
        @memset(leaf.bits, 0);
        for (edges, 0..) |edge, i| {
            const value = switch (leaf.atom.kind) {
                .constant => leaf.atom.index != 0,
                .input => bit(edge.input, leaf.atom.index),
                .register => features.items[leaf.atom.index].values[edge.from],
            };
            set(leaf.bits, i, value != leaf.atom.invert);
        }
    }
    const words = (edges.len + 63) / 64;
    const target = try A.alloc(u64, words);
    const active = try A.alloc(bool, features.items.len);
    @memset(active, true);
    const updates = try A.alloc(?Expression, features.items.len);
    var comparisons: usize = 0;
    while (true) {
        var available = List(Leaf).init(A);
        for (leaves.items) |leaf| if (useAtom(leaf.atom, active)) try available.append(leaf);
        var changed = false;
        for (features.items, 0..) |feature, i| {
            if (!active[i]) continue;
            @memset(target, 0);
            for (edges, 0..) |edge, j| set(target, j, feature.values[edge.target]);
            updates[i] = try match(target, available.items, &comparisons, cache, i);
            if (comparisons > limit) return null;
            if (updates[i] == null) {
                active[i] = false;
                changed = true;
            }
        }
        if (!changed) break;
    }
    var available = List(Leaf).init(A);
    for (leaves.items) |leaf| if (useAtom(leaf.atom, active)) try available.append(leaf);
    var outputs = List(Output).init(A);
    const used = try A.alloc(bool, features.items.len);
    @memset(used, false);
    for (0..64) |i| {
        if (!bit(output_mask, i)) continue;
        @memset(target, 0);
        for (edges, 0..) |edge, j| set(target, j, bit(edge.valuation, i));
        const expr = try match(target, available.items, &comparisons, cache, null);
        if (comparisons > limit) return null;
        if (expr) |e| mark(e, used);
        try outputs.append(.{ .offset = @intCast(i), .expression = expr });
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (used, 0..) |u, i| if (u) {
            const before = try A.dupe(bool, used);
            mark(updates[i].?, used);
            if (!std.mem.eql(bool, before, used)) changed = true;
        };
    }
    const mapping = try A.alloc(usize, features.items.len);
    var registers = List(Register).init(A);
    for (used, 0..) |u, i| if (u) {
        mapping[i] = registers.items.len;
        try registers.append(.{ .name = features.items[i].name, .reset = features.items[i].values[0], .update = updates[i].? });
    };
    if (registers.items.len == 0 or registers.items.len > 64) return null;
    for (registers.items) |*reg| remap(&reg.update, mapping);
    for (outputs.items) |*output| if (output.expression) |*expr| remap(expr, mapping);
    const values = try A.alloc(u64, n);
    @memset(values, 0);
    for (used, 0..) |u, i| if (u) for (values, 0..) |*value, s| {
        if (features.items[i].values[s]) value.* |= @as(u64, 1) << @as(u6, @intCast(mapping[i]));
    };
    const residual = try A.alloc(usize, n);
    var max: usize = 0;
    for (values, 0..) |value, i| {
        var ordinal: usize = 0;
        for (values[0..i]) |prior| if (prior == value) {
            ordinal += 1;
        };
        residual[i] = ordinal;
        max = @max(max, ordinal + 1);
    }
    if (max >= n) return null;
    // Prefer shared control coordinates when they require no extra residual states.
    // The ordinal encoding above remains the fallback if this search is expensive.
    const raw = try A.alloc(u64, n);
    @memset(raw, 0);
    var selected: usize = 0;
    var work: usize = 0;
    var coherent = true;
    while (true) {
        var first: ?usize = null;
        var second: usize = 0;
        outer: for (0..n) |i| for (0..i) |j| {
            work += 1;
            if (work > limit) {
                coherent = false;
                break :outer;
            }
            if (values[i] == values[j] and raw[i] == raw[j]) {
                first = i;
                second = j;
                break :outer;
            }
        };
        if (!coherent or first == null) break;
        if (selected == 64) {
            coherent = false;
            break;
        }
        var found = false;
        for (features.items, 0..) |feature, i| {
            work += 1;
            if (work > limit) {
                coherent = false;
                break;
            }
            if (!used[i] and feature.values[first.?] != feature.values[second]) {
                for (raw, 0..) |*code, state| if (feature.values[state]) {
                    code.* |= @as(u64, 1) << @as(u6, @intCast(selected));
                };
                selected += 1;
                found = true;
                break;
            }
        }
        if (!found) {
            coherent = false;
            break;
        }
    }
    if (coherent) {
        const distinct = try A.alloc(u64, max);
        const candidate = try A.alloc(usize, n);
        var count: usize = 0;
        for (raw, 0..) |code, i| {
            var id: usize = 0;
            while (id < count and distinct[id] != code) : (id += 1) {
                work += 1;
                if (work > limit) {
                    coherent = false;
                    break;
                }
            }
            if (!coherent) break;
            if (id == count) {
                if (count == max) {
                    coherent = false;
                    break;
                }
                distinct[count] = code;
                count += 1;
            }
            candidate[i] = id;
        }
        if (coherent) @memcpy(residual, candidate);
    }
    return .{ .registers = try registers.toOwnedSlice(), .state_values = values, .residual_states = residual, .residual_state_count = max, .outputs = try outputs.toOwnedSlice() };
}
