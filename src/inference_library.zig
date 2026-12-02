//! @file : src/inference_library.zig
//! @brief : Canonical, instance-independent register structures.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;
pub const Words = @import("word_ir.zig");

/// @type Atom : Atom representation used by inference library.
pub const Atom = struct { kind: enum { constant, input, register }, index: usize = 0, invert: bool = false };
/// @type Expression : Expression representation used by inference library.
pub const Expression = struct { condition: ?Atom = null, then_value: Atom, else_value: ?Atom = null };
/// @type Kind : Kind representation used by inference library.
pub const Kind = enum { zero, one, copy, invert, mux, hold_load, delay_line, enabled_delay_line };
/// @type Key : Key representation used by inference library.
pub const Key = struct { kind: Kind, width: usize = 1, stages: usize = 1 };
/// @type Structure : Structure representation used by inference library.
pub const Structure = struct { key: Key, updates: []const Expression, outputs: []const Expression };
/// @type Descriptor : Descriptor representation used by inference library.
pub const Descriptor = struct { kind: Kind, name: []const u8, description: []const u8 };
pub const catalog = [_]Descriptor{
    .{ .kind = .zero, .name = "zero", .description = "constant zero" },
    .{ .kind = .one, .name = "one", .description = "constant one" },
    .{ .kind = .copy, .name = "copy", .description = "copy input" },
    .{ .kind = .invert, .name = "invert", .description = "invert input" },
    .{ .kind = .mux, .name = "mux", .description = "select input" },
    .{ .kind = .hold_load, .name = "hold_load", .description = "enabled register" },
    .{ .kind = .delay_line, .name = "delay_line", .description = "register pipeline" },
    .{ .kind = .enabled_delay_line, .name = "enabled_delay_line", .description = "enabled register pipeline" },
};

/// @brief : Configure build artifacts and developer checks.
/// @param[in] key : Normalized template or lookup key.
/// @return : The computed result on success.
/// @error : InvalidStructureTemplate. Propagates allocation and called-operation failures.
pub fn build(key: Key) !Structure {
    const pipeline = key.kind == .delay_line or key.kind == .enabled_delay_line;
    if (key.width == 0 or key.width > 8 or key.stages == 0 or key.stages > (if (pipeline) @as(usize, 16) else 1) or key.width * key.stages > 64) return error.InvalidStructureTemplate;
    const updates = try A.alloc(Expression, key.width * key.stages);
    const outputs = try A.alloc(Expression, key.width);
    for (0..key.stages) |stage| for (0..key.width) |bit| {
        const index = stage * key.width + bit;
        const reg = Atom{ .kind = .register, .index = index };
        const data = Atom{ .kind = .input, .index = bit };
        updates[index] = switch (key.kind) {
            .zero => .{ .then_value = .{ .kind = .constant } },
            .one => .{ .then_value = .{ .kind = .constant, .invert = true } },
            .copy => .{ .then_value = data },
            .invert => .{ .then_value = .{ .kind = .input, .index = bit, .invert = true } },
            .mux => .{ .condition = .{ .kind = .input }, .then_value = .{ .kind = .input, .index = 1 + bit }, .else_value = .{ .kind = .input, .index = 1 + key.width + bit } },
            .hold_load => .{ .condition = .{ .kind = .input }, .then_value = .{ .kind = .input, .index = 1 + bit }, .else_value = reg },
            .delay_line => .{ .then_value = if (stage == 0) data else .{ .kind = .register, .index = index - key.width } },
            .enabled_delay_line => .{ .condition = .{ .kind = .input }, .then_value = if (stage == 0) .{ .kind = .input, .index = 1 + bit } else .{ .kind = .register, .index = index - key.width }, .else_value = reg },
        };
    };
    for (outputs, 0..) |*output, bit| output.* = .{ .then_value = .{ .kind = .register, .index = (key.stages - 1) * key.width + bit } };
    return .{ .key = key, .updates = updates, .outputs = outputs };
}

/// @brief : Resolve a template atom against input and register bindings.
/// @param[in] atom : Atom used by this operation.
/// @param[in] inputs : Environment input bindings or values.
/// @param[in] registers : Register bindings used by the template.
/// @return : The computed result on success.
/// @error : InvalidStructureBinding. Propagates allocation and called-operation failures.
fn bindAtom(atom: Atom, inputs: []const Atom, registers: []const Atom) !Atom {
    var result = switch (atom.kind) {
        .constant => return atom,
        .input => if (atom.index < inputs.len) inputs[atom.index] else return error.InvalidStructureBinding,
        .register => if (atom.index < registers.len) registers[atom.index] else return error.InvalidStructureBinding,
    };
    result.invert = result.invert != atom.invert;
    return result;
}
/// @brief : Instantiate a primitive structural expression.
/// @param[in] structure : Structure used by this operation.
/// @param[in] inputs : Environment input bindings or values.
/// @param[in] registers : Register bindings used by the template.
/// @return : The computed result on success.
/// @error : InvalidStructureBinding. Propagates allocation and called-operation failures.
pub fn bindPrimitive(structure: Structure, inputs: []const Atom, registers: []const Atom) !Expression {
    if (structure.key.width != 1 or structure.key.stages != 1 or structure.key.kind == .delay_line or structure.key.kind == .enabled_delay_line or structure.updates.len != 1) return error.InvalidStructureBinding;
    const expr = structure.updates[0];
    return .{ .condition = if (expr.condition) |a| try bindAtom(a, inputs, registers) else null, .then_value = try bindAtom(expr.then_value, inputs, registers), .else_value = if (expr.else_value) |a| try bindAtom(a, inputs, registers) else null };
}

/// @type StructureCache : Structure cache representation used by inference library.
pub const StructureCache = struct {
    entries: List(Structure) = List(Structure).init(A),
    hits: usize = 0,
    misses: usize = 0,
    validations: usize = 0,

    /// @brief : Populate the cache with the standard structural primitives.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn seed(self: *StructureCache) !void {
        const keys = [_]Key{ .{ .kind = .zero }, .{ .kind = .one }, .{ .kind = .copy }, .{ .kind = .invert }, .{ .kind = .mux }, .{ .kind = .hold_load }, .{ .kind = .delay_line, .stages = 2 }, .{ .kind = .enabled_delay_line, .stages = 2 } };
        for (keys) |key| {
            var found = false;
            for (self.entries.items) |entry| if (std.meta.eql(entry.key, key)) {
                found = true;
                break;
            };
            if (!found) {
                if (self.entries.items.len < 64) try self.entries.append(try build(key));
            }
        }
    }
    /// @brief : Find or construct a normalized structural template.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] key : Normalized template or lookup key.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn get(self: *StructureCache, key: Key) !Structure {
        try self.seed();
        for (self.entries.items) |entry| if (std.meta.eql(entry.key, key)) {
            self.hits += 1;
            return entry;
        };
        const value = try build(key);
        if (self.entries.items.len < 64) try self.entries.append(value);
        self.misses += 1;
        return value;
    }
    /// @brief : Load and validate persisted template entries.
    /// @param[in] entries : Entries used by this operation.
    /// @return : The computed result on success.
    /// @error : InvalidStructureCache, InvalidStructureTemplate. Propagates allocation and
    /// called-operation failures.
    pub fn fromEntries(entries: []const Structure) !StructureCache {
        if (entries.len > 64) return error.InvalidStructureCache;
        var result = StructureCache{};
        for (entries) |entry| {
            for (result.entries.items) |prev| if (std.meta.eql(prev.key, entry.key)) return error.InvalidStructureCache;
            const canonical = build(entry.key) catch |err| switch (err) {
                error.InvalidStructureTemplate => return error.InvalidStructureCache,
                else => return err,
            };
            if (canonical.updates.len != entry.updates.len or canonical.outputs.len != entry.outputs.len) return error.InvalidStructureCache;
            for (canonical.updates, entry.updates) |a, b| if (!std.meta.eql(a, b)) return error.InvalidStructureCache;
            for (canonical.outputs, entry.outputs) |a, b| if (!std.meta.eql(a, b)) return error.InvalidStructureCache;
            try result.entries.append(canonical);
        }
        try result.seed();
        return result;
    }
};
