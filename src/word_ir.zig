//! @file : src/word_ir.zig
//! @brief : Unsigned word-expression templates for spatial inference.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;

/// @type Op : Op representation used by word ir.
pub const Op = enum { constant, input, word, copy, bit_not, add, sub, bit_and, bit_or, bit_xor, eq, lt, le, bit, mux };
/// @type Node : Node representation used by word ir.
pub const Node = struct { op: Op, width: usize, index: usize = 0, value: u64 = 0, lhs: ?usize = null, rhs: ?usize = null, other: ?usize = null };
/// @type Input : Input representation used by word ir.
pub const Input = struct { name: []const u8, width: usize, bit_offsets: []const u6 };
/// @type Word : Word representation used by word ir.
pub const Word = struct { name: []const u8, width: usize, bit_offsets: []const u6, reset: u64, update: usize };
/// @type Output : Output representation used by word ir.
pub const Output = struct { offset: u6, expression: usize };
/// @type Network : Network representation used by word ir.
pub const Network = struct { inputs: []const Input, words: []const Word, nodes: []const Node, state_values: []const u64, outputs: []const Output };
/// @type Kind : Kind representation used by word ir.
pub const Kind = enum { constant, hold, copy_input, invert, add_constant, sub_constant, add_input, sub_input, and_input, or_input, xor_input, eq_constant, lt_constant, le_constant, bit, mux };
/// @type Key : Key representation used by word ir.
pub const Key = struct { kind: Kind, width: usize, input_width: usize = 0, value: u64 = 0 };
/// @type Template : Template representation used by word ir.
pub const Template = struct { key: Key, nodes: []const Node, root: usize };

/// @brief : Return a low-bit mask of the requested width.
/// @param[in] width : Unsigned expression or packed-signal width.
/// @return : The computed result on success.
pub fn mask(width: usize) u64 {
    return (@as(u64, 1) << @intCast(width)) - 1;
}

/// @brief : Configure build artifacts and developer checks.
/// @param[in] key : Normalized template or lookup key.
/// @return : The computed result on success.
/// @error : InvalidWordTemplate. Propagates allocation and called-operation failures.
pub fn build(key: Key) !Template {
    if (key.width == 0 or key.width > 8) return error.InvalidWordTemplate;
    const uses_input = switch (key.kind) {
        .copy_input, .add_input, .sub_input, .and_input, .or_input, .xor_input => true,
        else => false,
    };
    if (uses_input) {
        if (key.input_width == 0 or key.input_width > 8 or key.value != 0) return error.InvalidWordTemplate;
    } else if (key.input_width != 0) return error.InvalidWordTemplate;
    const uses_value = switch (key.kind) {
        .constant, .add_constant, .sub_constant, .eq_constant, .lt_constant, .le_constant, .bit => true,
        else => false,
    };
    if ((uses_value and key.value > mask(key.width)) or (!uses_value and key.value != 0) or (key.kind == .bit and key.value >= key.width)) return error.InvalidWordTemplate;
    var nodes = List(Node).init(A);
    switch (key.kind) {
        .constant => try nodes.append(.{ .op = .constant, .width = key.width, .value = key.value }),
        .hold => try nodes.append(.{ .op = .word, .width = key.width }),
        .copy_input => {
            try nodes.append(.{ .op = .input, .width = key.input_width });
            try nodes.append(.{ .op = .copy, .width = key.width, .lhs = 0 });
        },
        .invert, .bit => {
            try nodes.append(.{ .op = .word, .width = key.width });
            try nodes.append(.{ .op = if (key.kind == .invert) .bit_not else .bit, .width = if (key.kind == .bit) 1 else key.width, .lhs = 0, .index = @intCast(key.value) });
        },
        .mux => {
            try nodes.appendSlice(&.{ .{ .op = .input, .width = 1 }, .{ .op = .input, .width = key.width, .index = 1 }, .{ .op = .input, .width = key.width, .index = 2 }, .{ .op = .mux, .width = key.width, .lhs = 0, .rhs = 1, .other = 2 } });
        },
        else => {
            try nodes.append(.{ .op = .word, .width = key.width });
            if (uses_input) try nodes.append(.{ .op = .input, .width = key.input_width }) else try nodes.append(.{ .op = .constant, .width = key.width, .value = key.value });
            const op: Op = switch (key.kind) {
                .add_constant, .add_input => .add,
                .sub_constant, .sub_input => .sub,
                .and_input => .bit_and,
                .or_input => .bit_or,
                .xor_input => .bit_xor,
                .eq_constant => .eq,
                .lt_constant => .lt,
                .le_constant => .le,
                else => unreachable,
            };
            const predicate = op == .eq or op == .lt or op == .le;
            try nodes.append(.{ .op = op, .width = if (predicate) 1 else key.width, .lhs = 0, .rhs = 1 });
        },
    }
    return .{ .key = key, .root = nodes.items.len - 1, .nodes = try nodes.toOwnedSlice() };
}

/// @brief : Bind a normalized expression template to concrete graph operands.
/// @param[in] template : Template used by this operation.
/// @param[in,out] nodes : Expression or BDD node storage.
/// @param[in] words : Packed-word bindings or current values.
/// @param[in] inputs : Environment input bindings or values.
/// @return : The computed result on success.
/// @error : InvalidWordBinding. Propagates allocation and called-operation failures.
pub fn bind(template: Template, nodes: *List(Node), words: []const usize, inputs: []const usize) !usize {
    const mapping = try A.alloc(usize, template.nodes.len);
    for (template.nodes, 0..) |node, i| {
        if (node.op == .word or node.op == .input) {
            const refs = if (node.op == .word) words else inputs;
            if (node.index >= refs.len or refs[node.index] >= nodes.items.len or nodes.items[refs[node.index]].width != node.width) return error.InvalidWordBinding;
            mapping[i] = refs[node.index];
        } else {
            var copy = node;
            if (copy.lhs) |id| {
                if (id >= i) return error.InvalidWordBinding;
                copy.lhs = mapping[id];
            }
            if (copy.rhs) |id| {
                if (id >= i) return error.InvalidWordBinding;
                copy.rhs = mapping[id];
            }
            if (copy.other) |id| {
                if (id >= i) return error.InvalidWordBinding;
                copy.other = mapping[id];
            }
            mapping[i] = nodes.items.len;
            try nodes.append(copy);
        }
    }
    if (template.root >= mapping.len) return error.InvalidWordBinding;
    return mapping[template.root];
}

/// @brief : Validate expression widths, operands, and graph ordering.
/// @param[in] nodes : Expression or BDD node storage.
/// @return : Completes the operation on success.
/// @error : InvalidWordExpression. Propagates allocation and called-operation failures.
pub fn validateNodes(nodes: []const Node) !void {
    if (nodes.len > 16384) return error.InvalidWordExpression;
    for (nodes, 0..) |node, i| {
        if (node.width == 0 or node.width > 8) return error.InvalidWordExpression;
        if (node.lhs) |id| if (id >= i) return error.InvalidWordExpression;
        if (node.rhs) |id| if (id >= i) return error.InvalidWordExpression;
        if (node.other) |id| if (id >= i) return error.InvalidWordExpression;
        switch (node.op) {
            .constant, .input, .word => if (node.lhs != null or node.rhs != null or node.other != null) return error.InvalidWordExpression,
            .copy, .bit_not => if (node.lhs == null or node.rhs != null or node.other != null) return error.InvalidWordExpression,
            .bit => if (node.width != 1 or node.lhs == null or node.index >= nodes[node.lhs.?].width or node.rhs != null or node.other != null) return error.InvalidWordExpression,
            .mux => if (node.lhs == null or node.rhs == null or node.other == null or nodes[node.lhs.?].width != 1 or nodes[node.rhs.?].width != node.width or nodes[node.other.?].width != node.width) return error.InvalidWordExpression,
            else => {
                if (node.lhs == null or node.rhs == null or node.other != null) return error.InvalidWordExpression;
                if ((node.op == .eq or node.op == .lt or node.op == .le) and node.width != 1) return error.InvalidWordExpression;
            },
        }
    }
}

/// @brief : Evaluate a word-expression graph with modular unsigned arithmetic.
/// @param[in] nodes : Expression or BDD node storage.
/// @param[in] root : Root expression or BDD identifier.
/// @param[in] inputs : Environment input bindings or values.
/// @param[in] words : Packed-word bindings or current values.
/// @return : The computed result on success.
/// @error : InvalidWordBinding, InvalidWordExpression. Propagates allocation and called-operation
/// failures.
pub fn evaluate(nodes: []const Node, root: usize, inputs: []const u64, words: []const u64) anyerror!u64 {
    if (root >= nodes.len) return error.InvalidWordExpression;
    const node = nodes[root];
    if (node.width == 0 or node.width > 8) return error.InvalidWordExpression;
    // Canonical/bound DAGs have backward-only references. Validate before replay.
    const value = switch (node.op) {
        .constant => node.value,
        .input => if (node.index < inputs.len) inputs[node.index] else return error.InvalidWordBinding,
        .word => if (node.index < words.len) words[node.index] else return error.InvalidWordBinding,
        .copy => try evaluate(nodes, node.lhs.?, inputs, words),
        .bit_not => ~(try evaluate(nodes, node.lhs.?, inputs, words)),
        .bit => (try evaluate(nodes, node.lhs.?, inputs, words)) >> @as(u6, @intCast(node.index)),
        .mux => if (try evaluate(nodes, node.lhs.?, inputs, words) != 0) try evaluate(nodes, node.rhs.?, inputs, words) else try evaluate(nodes, node.other.?, inputs, words),
        else => blk: {
            const a = try evaluate(nodes, node.lhs.?, inputs, words);
            const b = try evaluate(nodes, node.rhs.?, inputs, words);
            break :blk switch (node.op) {
                .add => a +% b,
                .sub => a -% b,
                .bit_and => a & b,
                .bit_or => a | b,
                .bit_xor => a ^ b,
                .eq => @intFromBool(a == b),
                .lt => @intFromBool(a < b),
                .le => @intFromBool(a <= b),
                else => unreachable,
            };
        },
    };
    return value & mask(node.width);
}

/// @type Cache : Cache representation used by word ir.
pub const Cache = struct {
    entries: List(Template) = List(Template).init(A),
    hits: usize = 0,
    misses: usize = 0,
    validations: usize = 0,
    /// @brief : Find or construct a normalized structural template.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] key : Normalized template or lookup key.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn get(self: *Cache, key: Key) !Template {
        for (self.entries.items) |entry| if (std.meta.eql(entry.key, key)) {
            self.hits += 1;
            return entry;
        };
        const result = try build(key);
        if (self.entries.items.len < 64) try self.entries.append(result);
        self.misses += 1;
        return result;
    }
    /// @brief : Load and validate persisted template entries.
    /// @param[in] entries : Entries used by this operation.
    /// @return : The computed result on success.
    /// @error : InvalidWordCache. Propagates allocation and called-operation failures.
    pub fn fromEntries(entries: []const Template) !Cache {
        if (entries.len > 64) return error.InvalidWordCache;
        var cache = Cache{};
        for (entries) |entry| {
            for (cache.entries.items) |prior| if (std.meta.eql(prior.key, entry.key)) return error.InvalidWordCache;
            const canonical = build(entry.key) catch return error.InvalidWordCache;
            if (canonical.root != entry.root or canonical.nodes.len != entry.nodes.len) return error.InvalidWordCache;
            for (canonical.nodes, entry.nodes) |a, b| if (!std.meta.eql(a, b)) return error.InvalidWordCache;
            try cache.entries.append(canonical);
        }
        return cache;
    }
};
