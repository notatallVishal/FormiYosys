//! @file : src/spectra_to_sv.zig
//! @brief : Convert Spectra static controller exports to RTL, including optional datapath
//! inference (state minimization and cycle-to-counter recognition) before emission.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const rtl_inference = @import("rtl_inference.zig");
const semantics = @import("sva_semantics.zig");
const symbolic = @import("symbolic_controller.zig");
const pipeline_schedule = @import("pipeline_schedule.zig");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;
/// @type Field : Field representation used by spectra to sv.
const Field = struct { name: []const u8, values: [][]const u8, env: bool, offset: u6, bits: u6 };

// The metadata is Java ArrayList<String[]>. Decode only that schema, never
// instantiate arbitrary Java objects. Handles include descriptors and arrays.
/// @type Java : Java representation used by spectra to sv.
const Java = struct {
    data: []const u8,
    pos: usize = 0,
    handles: List(?[]const u8) = List(?[]const u8).init(A),
    /// @brief : Read the requested number of serialized bytes with bounds checking.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] n : Expression node or requested element count.
    /// @return : The computed result on success.
    /// @error : TruncatedMetadata. Propagates allocation and called-operation failures.
    fn bytes(self: *Java, n: usize) ![]const u8 {
        if (n > self.data.len - self.pos) return error.TruncatedMetadata;
        const s = self.data[self.pos..][0..n];
        self.pos += n;
        return s;
    }
    /// @brief : Read an unsigned big-endian integer from serialized metadata.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] n : Expression node or requested element count.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn num(self: *Java, n: usize) !usize {
        var v: usize = 0;
        for (try self.bytes(n)) |b| v = (v << 8) | b;
        return v;
    }
    /// @brief : Require and consume the expected token.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] n : Expression node or requested element count.
    /// @param[in] value : Value to validate, transform, or store.
    /// @return : Completes the operation on success.
    /// @error : UnsupportedMetadata. Propagates allocation and called-operation failures.
    fn expect(self: *Java, n: usize, value: usize) !void {
        if (try self.num(n) != value) return error.UnsupportedMetadata;
    }
    /// @brief : Read a length-prefixed Java metadata string.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn utf(self: *Java) ![]const u8 {
        return self.bytes(try self.num(2));
    }
    /// @brief : Record a supported Java serialization handle.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] value : Value to validate, transform, or store.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn handle(self: *Java, value: ?[]const u8) !void {
        try self.handles.append(value);
    }
    /// @brief : Resolve a previously recorded serialization reference.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success; optional results may be null.
    /// @error : BadReference. Propagates allocation and called-operation failures.
    fn reference(self: *Java) !?[]const u8 {
        const id = try self.num(4);
        if (id < 0x7e0000 or id - 0x7e0000 >= self.handles.items.len) return error.BadReference;
        return self.handles.items[id - 0x7e0000];
    }
    /// @brief : Decode a supported Java serialized string or string reference.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    /// @error : BadStringReference, UnsupportedMetadata. Propagates allocation and called-operation
    /// failures.
    fn string(self: *Java) ![]const u8 {
        switch (try self.num(1)) {
            0x74 => {
                const s = try self.utf();
                try self.handle(s);
                return s;
            },
            0x71 => return (try self.reference()) orelse error.BadStringReference,
            else => return error.UnsupportedMetadata,
        }
    }
    /// @brief : Validate an expected Java class descriptor.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] expected : Expected used by this operation.
    /// @param[in] field_count : Field count used by this operation.
    /// @return : Completes the operation on success.
    /// @error : BadDescriptor, UnsupportedMetadata. Propagates allocation and called-operation
    /// failures.
    fn descriptor(self: *Java, expected: []const u8, field_count: usize) !void {
        const tag = try self.num(1);
        if (tag == 0x71) {
            const name = (try self.reference()) orelse return error.BadDescriptor;
            if (!std.mem.eql(u8, name, expected)) return error.BadDescriptor;
            return;
        }
        if (tag != 0x72) return error.BadDescriptor;
        const name = try self.utf();
        if (!std.mem.eql(u8, name, expected)) return error.UnsupportedMetadata;
        _ = try self.bytes(8); // serialVersionUID
        try self.handle(name);
        try self.expect(1, if (field_count == 0) 2 else 3);
        try self.expect(2, field_count);
        if (field_count != 0) {
            try self.expect(1, 'I');
            if (!std.mem.eql(u8, try self.utf(), "size")) return error.UnsupportedMetadata;
        }
        try self.expect(1, 0x78); // end annotations
        try self.expect(1, 0x70); // no superclass
    }
    /// @brief : Decode variable domains and ownership from Java controller metadata.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    /// @error : ControllerTooLarge, DuplicateName, InvalidIdentifier, ReservedPortName,
    /// TooManyFields, TrailingMetadata, UnknownOwner, UnsupportedDomain. Propagates allocation and
    /// called-operation failures.
    fn fields(self: *Java) ![]Field {
        try self.expect(4, 0xaced0005);
        try self.expect(1, 0x73);
        try self.descriptor("java.util.ArrayList", 1);
        try self.handle(null);
        const count = try self.num(4);
        if (count == 0 or count > 64) return error.TooManyFields;
        try self.expect(1, 0x77);
        try self.expect(1, 4);
        try self.expect(4, count);
        var result = List(Field).init(A);
        var offset: usize = 0;
        for (0..count) |_| {
            try self.expect(1, 0x75);
            try self.descriptor("[Ljava.lang.String;", 0);
            try self.handle(null);
            const len = try self.num(4);
            if (len < 3 or len > 4098) return error.UnsupportedDomain;
            const owner = try self.string();
            const name = try self.string();
            const values = try A.alloc([]const u8, len - 2);
            for (values) |*v| v.* = try self.string();
            const bits = width(values.len);
            if (offset + bits > 64) return error.ControllerTooLarge;
            if (!std.mem.endsWith(u8, owner, "_env") and !std.mem.endsWith(u8, owner, "_sys")) return error.UnknownOwner;
            if (std.mem.eql(u8, name, "clk") or std.mem.startsWith(u8, name, "__spectra_")) return error.ReservedPortName;
            for (name) |c| if (c < 33 or c > 126 or c == '\\') return error.InvalidIdentifier;
            for (result.items) |f| if (std.mem.eql(u8, f.name, name)) return error.DuplicateName;
            try result.append(.{ .name = name, .values = values, .env = std.mem.endsWith(u8, owner, "_env"), .offset = @intCast(offset), .bits = bits });
            offset += bits;
        }
        try self.expect(1, 0x78);
        if (self.pos != self.data.len) return error.TrailingMetadata;
        return result.toOwnedSlice();
    }
};
/// @brief : Compute the number of encoded bits needed for a finite domain.
/// @param[in] count : Number of entries or supported values.
/// @return : The computed result on success.
fn width(count: usize) u6 {
    return @intCast(@max(1, std.math.log2_int_ceil(usize, count)));
}
/// @type Node : Node representation used by spectra to sv.
const Node = struct { variable: u7, low: u64, high: u64 };
/// @type Bdd : Bdd representation used by spectra to sv.
const Bdd = struct {
    nodes: std.AutoHashMap(u64, Node),
    root: u64,
    order: []const u7 = &.{},
    /// @brief : Parse the input and validate supported declarations and properties.
    /// @param[in] data : Serialized bytes or current register values.
    /// @param[in] fields : Controller variable domains and encoded offsets.
    /// @return : The computed result on success.
    /// @error : BadBddChild, BadBddNode, BadConstantBdd, BadVariableOrder, EmptyBdd,
    /// IncompatibleBddVariables. Propagates allocation and called-operation failures.
    fn parse(data: []const u8, fields: []Field) !Bdd {
        var bits: usize = 0;
        var mapping: [128]u7 = undefined;
        // Spectra allocates each current domain, then its prime domain.
        // Within each domain the binary encoding is least-significant bit first.
        for (fields) |f| {
            for (0..f.bits) |j| {
                mapping[2 * bits + j] = @intCast(2 * (bits + j));
                mapping[2 * bits + f.bits + j] = @intCast(2 * (bits + j) + 1);
            }
            bits += f.bits;
        }
        var tokens = std.mem.tokenizeAny(u8, data, " \r\n\t");
        const n = try number(tokens.next());
        var result = Bdd{ .nodes = std.AutoHashMap(u64, Node).init(A), .root = 0 };
        if (n == 0) {
            result.root = try number(tokens.next());
            if (result.root > 1 or tokens.next() != null) return error.BadConstantBdd;
            return result;
        }
        if (n != bits * 2) return error.IncompatibleBddVariables;
        var seen: u128 = 0;
        const order = try A.alloc(u7, @intCast(n));
        for (0..n) |i| {
            const v = try number(tokens.next());
            if (v >= n or (seen & (@as(u128, 1) << @intCast(v))) != 0) return error.BadVariableOrder;
            seen |= @as(u128, 1) << @intCast(v);
            order[i] = mapping[v];
        }
        result.order = order;
        while (tokens.next()) |id_token| {
            const id = try std.fmt.parseInt(u64, id_token, 10);
            const v = try number(tokens.next());
            const lo = try number(tokens.next());
            const hi = try number(tokens.next());
            if (id < 2 or v >= n or result.nodes.contains(id)) return error.BadBddNode;
            // JavaBDD save writes children before parents, root last.
            if ((lo > 1 and !result.nodes.contains(lo)) or (hi > 1 and !result.nodes.contains(hi))) return error.BadBddChild;
            try result.nodes.put(id, .{ .variable = mapping[v], .low = lo, .high = hi });
            result.root = id;
        }
        if (result.nodes.count() == 0) return error.EmptyBdd;
        return result;
    }
    /// @brief : Evaluate a BDD under the supplied current and next valuations.
    /// @param[in] self : Current instance; mutable pointers may update its state.
    /// @param[in] current : Current encoded controller valuation.
    /// @param[in] next : Next encoded controller valuation.
    /// @return : True when the documented condition holds; false otherwise.
    fn eval(self: Bdd, current: u64, next: u64) bool {
        var id = self.root;
        while (id > 1) {
            const node = self.nodes.get(id).?;
            const value = if (node.variable % 2 == 0) current else next;
            const bit: u6 = @intCast(node.variable / 2);
            id = if ((value & (@as(u64, 1) << bit)) == 0) node.low else node.high;
        }
        return id == 1;
    }
};
/// @brief : Number for spectra to sv.
/// @param[in] token : Token used by this operation.
/// @return : The computed result on success.
/// @error : TruncatedBdd. Propagates allocation and called-operation failures.
fn number(token: ?[]const u8) !u64 {
    return std.fmt.parseInt(u64, token orelse return error.TruncatedBdd, 10);
}
/// @brief : Extract a field value from a controller valuation.
/// @param[in] f : F used by this operation.
/// @param[in] state : State used by this operation.
/// @return : The computed result on success.
fn fieldValue(f: Field, state: u64) usize {
    return @intCast((state >> f.offset) & ((@as(u64, 1) << f.bits) - 1));
}
/// @brief : Check whether an exported field has a Boolean domain.
/// @param[in] f : F used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn isBool(f: Field) bool {
    return f.values.len == 2 and std.mem.eql(u8, f.values[0], "false") and std.mem.eql(u8, f.values[1], "true");
}
/// @brief : Check whether a field domain is represented by numeric values.
/// @param[in] f : F used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn numeric(f: Field) bool {
    for (f.values) |v| _ = std.fmt.parseInt(i32, v, 10) catch return false;
    return true;
}
/// @brief : Decode a supported literal and its expression width.
/// @param[in] f : F used by this operation.
/// @param[in] index : Index used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn literal(f: Field, index: usize) ![]const u8 {
    if (isBool(f)) return if (index == 0) "1'b0" else "1'b1";
    if (numeric(f)) return f.values[index];
    return std.fmt.allocPrint(A, "{d}'d{d}", .{ f.bits, index });
}
/// @type Out : Out representation used by spectra to sv.
const Out = struct {
    text: List(u8) = List(u8).init(A),
    /// @brief : Append formatted output to the growable text buffer.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] fmt : Compile-time formatting pattern.
    /// @param[in] args : Arguments consumed by this operation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn add(self: *Out, comptime fmt: []const u8, args: anytype) !void {
        try self.text.appendSlice(try std.fmt.allocPrint(A, fmt, args));
    }
};
/// @brief : Find or append a reachable controller valuation.
/// @param[in,out] states : Reachable controller-state valuations.
/// @param[in] valuation : Valuation used by this operation.
/// @return : The computed result on success.
/// @error : TooManyReachableStates. Propagates allocation and called-operation failures.
fn stateId(states: *List(u64), valuation: u64) !usize {
    for (states.items, 0..) |s, i| if (s == valuation) return i + 1;
    if (states.items.len >= 1024) return error.TooManyReachableStates;
    try states.append(valuation);
    return states.items.len;
}
/// @brief : Check whether a field is requested as a visible output.
/// @param[in] f : F used by this operation.
/// @param[in] outputs : Outputs used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn visibleOutput(f: Field, outputs: ?[]const u8) bool {
    if (f.env or std.mem.eql(u8, f.name, "Zn")) return false;
    if (outputs) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ',');
        while (it.next()) |name| if (std.mem.eql(u8, name, f.name)) return true;
        return false;
    }
    return true;
}
/// @brief : Check whether a field is marked as module-local state.
/// @param[in] f : F used by this operation.
/// @param[in] internals : Internals used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn internalField(f: Field, internals: ?[]const u8) bool {
    if (internals) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ',');
        while (it.next()) |name| if (std.mem.eql(u8, name, f.name)) return true;
    }
    return false;
}
/// @brief : Select an externally visible system-owned output.
/// @param[in] f : F used by this operation.
/// @param[in] outputs : Outputs used by this operation.
/// @param[in] internals : Internals used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn externalOutput(f: Field, outputs: ?[]const u8, internals: ?[]const u8) bool {
    return visibleOutput(f, outputs) and !internalField(f, internals);
}
/// @brief : Check whether RTL owns and must drive the field.
/// @param[in] f : F used by this operation.
/// @param[in] outputs : Outputs used by this operation.
/// @param[in] internals : Internals used by this operation.
/// @return : True when the documented condition holds; false otherwise.
fn drivenField(f: Field, outputs: ?[]const u8, internals: ?[]const u8) bool {
    return externalOutput(f, outputs, internals) or internalField(f, internals);
}
/// @brief : Find a field value shared by all outgoing transitions.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] state : State used by this operation.
/// @param[in] f : F used by this operation.
/// @return : The computed result on success; optional results may be null.
fn constantOutput(edges: []const Edge, state: usize, f: Field) ?usize {
    var result: ?usize = null;
    for (edges) |edge| if (edge.from == state) {
        const v = fieldValue(f, edge.valuation);
        if (result) |first| {
            if (first != v) return null;
        } else result = v;
    };
    return result orelse 0;
}
/// @type Reset : Reset representation used by spectra to sv.
const Reset = struct {
    asynchronous: bool,
    active_low: bool,
    name: []const u8,
};

/// @brief : Render a safe SystemVerilog identifier, escaping it when needed.
/// @param[in] name : Identifier to look up or render.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn svName(name: []const u8) ![]const u8 {
    return if (@import("sv_names.zig").plainName(name)) name else try std.fmt.allocPrint(A, "\\{s} ", .{name});
}
/// @type Vector : Vector representation used by spectra to sv.
const Vector = struct { name: []const u8, bits: usize };
/// @type VectorBit : Vector bit representation used by spectra to sv.
const VectorBit = struct { vector: Vector, index: usize };
/// @brief : Resolve a Boolean field as a bit of an original packed signal.
/// @param[in] name : Identifier to look up or render.
/// @param[in] vectors : Vectors used by this operation.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
fn vectorBit(name: []const u8, vectors: []const Vector) !?VectorBit {
    for (vectors) |v| for (0..v.bits) |i| {
        const flat = try std.fmt.allocPrint(A, "__bv_{s}_{d}", .{ v.name, i });
        if (std.mem.eql(u8, name, flat)) return .{ .vector = v, .index = i };
    };
    return null;
}
/// @brief : Map a controller field to its scalar or packed RTL reference.
/// @param[in] name : Identifier to look up or render.
/// @param[in] vectors : Vectors used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn portName(name: []const u8, vectors: []const Vector) ![]const u8 {
    if (try vectorBit(name, vectors)) |b| return std.fmt.allocPrint(A, "{s}[{d}]", .{ try svName(b.vector.name), b.index });
    return svName(name);
}
/// @brief : Find the RTL reference for an encoded controller bit.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @param[in] offset : Encoded bit or source-byte offset.
/// @return : The computed result on success.
/// @error : UnknownPipelineSignal. Propagates allocation and called-operation failures.
fn offsetPortName(fields: []const Field, vectors: []const Vector, offset: u6) ![]const u8 {
    for (fields) |f| if (f.offset == offset) return portName(f.name, vectors);
    return error.UnknownPipelineSignal;
}
/// @brief : Parse and validate packed-interface width annotations.
/// @param[in] spec : Spec used by this operation.
/// @return : The computed result on success.
/// @error : DuplicateVectorInterface, InvalidVectorInterface. Propagates allocation and
/// called-operation failures.
fn parseVectors(spec: ?[]const u8) ![]const Vector {
    var result = List(Vector).init(A);
    if (spec) |text| {
        var groups = std.mem.splitScalar(u8, text, ',');
        while (groups.next()) |group| {
            const colon = std.mem.indexOfScalar(u8, group, ':') orelse return error.InvalidVectorInterface;
            const name = group[0..colon];
            const bits = std.fmt.parseInt(usize, group[colon + 1 ..], 10) catch return error.InvalidVectorInterface;
            if (!@import("sv_names.zig").plainName(name) or std.mem.eql(u8, name, "clk") or std.mem.startsWith(u8, name, "__bv_") or std.mem.startsWith(u8, name, "__sva_") or std.mem.startsWith(u8, name, "__spectra_") or bits == 0 or bits > 8) return error.InvalidVectorInterface;
            for (result.items) |v| if (std.mem.eql(u8, name, v.name)) return error.DuplicateVectorInterface;
            try result.append(.{ .name = name, .bits = bits });
        }
    }
    return result.toOwnedSlice();
}
const Edge = rtl_inference.Edge;
/// @type Choice : Choice representation used by spectra to sv.
const Choice = enum { low, high, min_toggle, seeded };
/// @brief : Render the controller-choice policy name.
/// @param[in] choice : Choice used by this operation.
/// @return : The computed result on success.
fn choiceName(choice: Choice) []const u8 {
    return switch (choice) {
        .low => "low",
        .high => "high",
        .min_toggle => "min-toggle",
        .seeded => "seeded",
    };
}
// SplitMix64 finalizer, with explicit wrapping so results do not depend on runtime state.
/// @brief : Mix a deterministic unsigned seed for controller-choice scoring.
/// @param[in] value : Value to validate, transform, or store.
/// @return : The computed result on success.
fn mix(value: u64) u64 {
    var x = value +% 0x9e3779b97f4a7c15;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}
/// @brief : Compute a deterministic candidate score for the selected policy.
/// @param[in] choice : Choice used by this operation.
/// @param[in] seed : Unsigned deterministic controller-choice seed.
/// @param[in] current : Current encoded controller valuation.
/// @param[in] input : Encoded environment input valuation.
/// @param[in] system : System used by this operation.
/// @param[in] system_mask : System mask used by this operation.
/// @return : The computed result on success.
fn score(choice: Choice, seed: u64, current: u64, input: u64, system: u64, system_mask: u64) u64 {
    return switch (choice) {
        .low => system,
        .high => ~system,
        .min_toggle => @popCount((system ^ current) & system_mask),
        .seeded => mix(mix(mix(mix(seed) ^ current) ^ input) ^ system),
    };
}
const Optimize = rtl_inference.Mode;
/// @type Result : Result representation used by spectra to sv.
const Result = struct {
    rtl: []const u8,
    states: []const u64,
    edges: []const Edge,
    partition: []const usize,
    optimized_edges: []const Edge,
    optimized_state_count: usize,
    encoding: []const u8,
    phase_blocks: []const usize,
    hints: rtl_inference.Hints,
    pipeline: ?rtl_inference.Pipeline,
    cache_stats: rtl_inference.CacheStats,
    temporal_relations: []const rtl_inference.TemporalRelation,
    register_network: ?rtl_inference.RegisterInference.Network,
    word_network: ?rtl_inference.WordIR.Network,
};
/// @type AuditNode : Audit node representation used by spectra to sv.
const AuditNode = struct { id: u64, variable: u7, low: u64, high: u64 };
/// @type AuditBdd : Audit bdd representation used by spectra to sv.
const AuditBdd = struct { root: u64, nodes: []const AuditNode };
/// @brief : Export BDD nodes in stable order for independent checking.
/// @param[in] bdd : Bdd used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn auditBdd(bdd: Bdd) !AuditBdd {
    var nodes = List(AuditNode).init(A);
    var it = bdd.nodes.iterator();
    while (it.next()) |entry| try nodes.append(.{ .id = entry.key_ptr.*, .variable = entry.value_ptr.variable, .low = entry.value_ptr.low, .high = entry.value_ptr.high });
    std.mem.sort(AuditNode, nodes.items, {}, struct {
        /// @brief : Compare audit-node identifiers for deterministic ordering.
        /// @param[in] a : Allocator owning newly created data.
        /// @param[in] b : B used by this operation.
        /// @return : True when the documented condition holds; false otherwise.
        fn less(_: void, a: AuditNode, b: AuditNode) bool {
            return a.id < b.id;
        }
    }.less);
    return .{ .root = bdd.root, .nodes = try nodes.toOwnedSlice() };
}
// ponytail: enumerate small controllers for readable RTL; use symbolic function extraction for larger ones.
/// @brief : Extract a deterministic controller, infer structure, and emit RTL.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] initial : Whether this is an initial constraint.
/// @param[in] trans : Trans used by this operation.
/// @param[in] module : Generated SystemVerilog module name.
/// @param[in] reset : Reset used by this operation.
/// @param[in] outputs : Outputs used by this operation.
/// @param[in] vectors : Vectors used by this operation.
/// @param[in] internals : Internals used by this operation.
/// @param[in] choice : Choice used by this operation.
/// @param[in] seed : Unsigned deterministic controller-choice seed.
/// @param[in] optimize : Optimize used by this operation.
/// @param[in] semantic_graph : Semantic graph used by this operation.
/// @param[in,out] template_cache : Template cache used by this operation.
/// @return : The computed result on success.
/// @error : EmptyOutputInterface, EnumerationLimit, InvalidVectorInterface, NoInitialState,
/// ResetPortCollision, UnknownInternalName, UnknownOutputName, VectorPortCollision. Propagates
/// allocation and called-operation failures.
fn generateRtl(fields: []Field, initial: Bdd, trans: Bdd, module: []const u8, reset: Reset, outputs: ?[]const u8, vectors: []const Vector, internals: ?[]const u8, choice: Choice, seed: u64, optimize: Optimize, semantic_graph: ?semantics.Graph, template_cache: *rtl_inference.TemplateCache) !Result {
    for (fields) |f| if (std.mem.eql(u8, f.name, reset.name)) return error.ResetPortCollision;
    if (internals) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ',');
        while (it.next()) |name| {
            var found = false;
            for (fields) |f| if (!f.env and !std.mem.eql(u8, f.name, "Zn") and std.mem.eql(u8, f.name, name)) {
                found = true;
            };
            if (!found) return error.UnknownInternalName;
        }
    }
    var hint_groups = List(rtl_inference.PackedGroup).init(A);
    for (vectors) |v| {
        const bit_offsets = try A.alloc(u6, v.bits);
        if (std.mem.eql(u8, v.name, reset.name)) return error.ResetPortCollision;
        for (fields) |f| if (std.mem.eql(u8, f.name, v.name)) return error.VectorPortCollision;
        var owner: ?bool = null;
        for (0..v.bits) |i| {
            const flat = try std.fmt.allocPrint(A, "__bv_{s}_{d}", .{ v.name, i });
            var found = false;
            for (fields) |f| if (std.mem.eql(u8, f.name, flat)) {
                if (!isBool(f) or (!f.env and !drivenField(f, outputs, internals))) return error.InvalidVectorInterface;
                if (owner) |env| {
                    if (env != f.env) return error.InvalidVectorInterface;
                }
                owner = f.env;
                bit_offsets[i] = f.offset;
                found = true;
            };
            if (!found) return error.InvalidVectorInterface;
        }
        try hint_groups.append(.{ .name = v.name, .width = v.bits, .bit_offsets = bit_offsets });
    }
    if (outputs) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ',');
        var count: usize = 0;
        while (it.next()) |name| {
            var found = false;
            for (fields) |f| if (!f.env and std.mem.eql(u8, f.name, name)) {
                found = true;
            };
            if (!found) return error.UnknownOutputName;
            count += 1;
        }
        if (count == 0) return error.EmptyOutputInterface;
    }
    const reset_signal = try svName(reset.name);
    var bits: u6 = 0;
    var env_mask: u64 = 0;
    var output_mask: u64 = 0;
    var has_environment = false;
    for (fields) |f| {
        bits += f.bits;
        if (f.env) {
            has_environment = true;
            env_mask |= ((@as(u64, 1) << f.bits) - 1) << f.offset;
        }
        if (drivenField(f, outputs, internals)) output_mask |= ((@as(u64, 1) << f.bits) - 1) << f.offset;
    }
    const system_mask = ((@as(u64, 1) << bits) - 1) & ~env_mask;
    var inputs = List(u64).init(A);
    var systems = List(u64).init(A);
    for (0..@as(usize, 1) << bits) |s| {
        var valid = true;
        for (fields) |f| if (fieldValue(f, s) >= f.values.len) {
            valid = false;
            break;
        };
        if (!valid) continue;
        if (s & ~env_mask == 0) try inputs.append(s);
        if (s & env_mask == 0) try systems.append(s);
    }
    var states = List(u64).init(A);
    var edges = List(Edge).init(A);
    var from: usize = 0; // 0 is BOOT; subsequent IDs store previous valuations.
    var work: usize = 0;
    while (from <= states.items.len) : (from += 1) {
        const current = if (from == 0) 0 else states.items[from - 1];
        for (inputs.items) |input| {
            var best: ?u64 = null;
            var best_score: u64 = 0;
            for (systems.items) |system| {
                work += 1;
                if (work > 10_000_000) return error.EnumerationLimit;
                const next = input | system;
                const allowed = if (from == 0) initial.eval(next, 0) else trans.eval(current, next);
                if (!allowed) continue;
                const candidate_score = score(choice, seed, current, input, system, system_mask);
                if (best == null or candidate_score < best_score or (candidate_score == best_score and system < best.?)) {
                    best = system;
                    best_score = candidate_score;
                }
                if (choice == .low) break;
            }
            if (best) |system| {
                const next = input | system;
                try edges.append(.{ .from = from, .input = input, .target = try stateId(&states, next), .valuation = next });
            }
        }
    }
    if (states.items.len == 0) return error.NoInitialState;
    const original_states = try A.dupe(u64, states.items);
    const original_edges = try A.dupe(Edge, edges.items);
    var controller_fields = List(rtl_inference.ControllerField).init(A);
    for (fields) |field| try controller_fields.append(.{ .name = field.name, .offset = field.offset, .width = field.bits, .input = field.env, .boolean = isBool(field) });
    const hints = try rtl_inference.resolveSpatial(semantic_graph, controller_fields.items, hint_groups.items);
    const inferred = try rtl_inference.inferWithCache(states, edges, output_mask, has_environment, optimize, hints, template_cache);
    states = inferred.states;
    edges = inferred.edges;
    const partition = inferred.partition;
    const phase_blocks = inferred.phase_blocks;
    const encoding: []const u8 = if (inferred.word_network != null) "word_datapath" else if (inferred.register_network != null) "register_network" else if (inferred.pipeline != null) "shift_register" else if (phase_blocks.len > 0) "counter" else "fsm";
    var mealy = false;
    for (0..states.items.len + 1) |state| for (fields) |f| {
        if (externalOutput(f, outputs, internals) and constantOutput(edges.items, state, f) == null) mealy = true;
    };
    var out = Out{};
    try out.add("`default_nettype none\n// Generated from a Spectra static symbolic controller.\n// Choice: {s}; seed: {d}; optimization: {s}; encoding: {s}.\n// BOOT handles the initial logical step. Reset: {s}, active {s}.\nmodule {s}(\n    input logic clk,\n    input logic {s}", .{ choiceName(choice), seed, @tagName(optimize), encoding, if (reset.asynchronous) "asynchronous" else "synchronous", if (reset.active_low) "low" else "high", try svName(module), reset_signal });
    for (fields) |f| {
        if (!f.env and !externalOutput(f, outputs, internals)) continue;
        const kind = if (f.env) "input" else "output";
        if (try vectorBit(f.name, vectors)) |b| {
            if (b.index == 0) try out.add(",\n    {s} logic [{d}:0] {s}", .{ kind, b.vector.bits - 1, try svName(b.vector.name) });
            continue;
        }
        const ty = if (isBool(f)) "logic" else if (numeric(f)) "integer" else try std.fmt.allocPrint(A, "logic [{d}:0]", .{f.bits - 1});
        try out.add(",\n    {s} {s} {s}", .{ kind, ty, try svName(f.name) });
    }
    try out.add("\n);\n    // Interface behavior: {s}; classified after resolving controller choices.\n", .{if (mealy) "Mealy" else "Moore"});
    for (fields) |f| if (internalField(f, internals)) {
        if (try vectorBit(f.name, vectors)) |b| {
            if (b.index == 0) try out.add("    logic [{d}:0] {s};\n", .{ b.vector.bits - 1, try svName(b.vector.name) });
        } else try out.add("    logic {s};\n", .{try svName(f.name)});
    };
    for (fields) |f| {
        try out.add("    // {s} domain:", .{f.name});
        for (f.values, 0..) |v, i| try out.add(" {d}={s}", .{ i, v });
        try out.add("\n", .{});
    }
    if (inferred.word_network) |network| {
        try emitWordNetwork(&out, network, fields, vectors, reset, reset_signal);
        return .{ .rtl = try out.text.toOwnedSlice(), .states = original_states, .edges = original_edges, .partition = partition, .optimized_edges = try edges.toOwnedSlice(), .optimized_state_count = states.items.len + 1, .encoding = encoding, .phase_blocks = phase_blocks, .hints = inferred.hints, .pipeline = inferred.pipeline, .cache_stats = inferred.cache_stats, .temporal_relations = inferred.temporal_relations, .register_network = inferred.register_network, .word_network = network };
    }
    if (inferred.register_network) |network| {
        try emitRegisterNetwork(&out, network, fields, vectors, edges.items, reset, reset_signal);
        return .{ .rtl = try out.text.toOwnedSlice(), .states = original_states, .edges = original_edges, .partition = partition, .optimized_edges = try edges.toOwnedSlice(), .optimized_state_count = states.items.len + 1, .encoding = encoding, .phase_blocks = phase_blocks, .hints = inferred.hints, .pipeline = inferred.pipeline, .cache_stats = inferred.cache_stats, .temporal_relations = inferred.temporal_relations, .register_network = network, .word_network = inferred.word_network };
    }
    if (inferred.pipeline) |pipeline| {
        const input_name = try offsetPortName(fields, vectors, pipeline.input_offset);
        const output_name = try offsetPortName(fields, vectors, pipeline.output_offset);
        try out.add("\n    logic [{d}:0] __spectra_pipeline, __spectra_pipeline_next;\n    always_comb begin\n        {s} = __spectra_pipeline[{d}];\n", .{ pipeline.stages - 1, output_name, pipeline.stages - 1 });
        if (pipeline.stages == 1) {
            try out.add("        __spectra_pipeline_next = {s};\n", .{input_name});
        } else {
            try out.add("        __spectra_pipeline_next = {{__spectra_pipeline[{d}:0], {s}}};\n", .{ pipeline.stages - 2, input_name });
        }
        try out.add("    end\n    always_ff @(posedge clk", .{});
        if (reset.asynchronous) try out.add(" or {s} {s}", .{ if (reset.active_low) "negedge" else "posedge", reset_signal });
        try out.add(") begin\n        if ({s}{s}) __spectra_pipeline <= '0;\n        else __spectra_pipeline <= __spectra_pipeline_next;\n    end\nendmodule\n", .{ if (reset.active_low) "~" else "", reset_signal });
        return .{ .rtl = try out.text.toOwnedSlice(), .states = original_states, .edges = original_edges, .partition = partition, .optimized_edges = try edges.toOwnedSlice(), .optimized_state_count = states.items.len + 1, .encoding = encoding, .phase_blocks = phase_blocks, .hints = inferred.hints, .pipeline = pipeline, .cache_stats = inferred.cache_stats, .temporal_relations = inferred.temporal_relations, .register_network = inferred.register_network, .word_network = inferred.word_network };
    }
    if (phase_blocks.len > 0) {
        const phase_width = width(phase_blocks.len);
        try out.add("\n    logic [{d}:0] __spectra_phase;\n    always_comb begin\n", .{phase_width - 1});
        for (fields) |f| if (drivenField(f, outputs, internals)) {
            var direct: ?[]const u8 = null;
            if (isBool(f)) {
                const first = fieldValue(f, edges.items[phase_blocks[0]].valuation);
                var constant = true;
                for (phase_blocks) |block| if (fieldValue(f, edges.items[block].valuation) != first) {
                    constant = false;
                };
                if (constant) direct = try literal(f, first);
                for (0..phase_width) |bit| {
                    if (direct != null) break;
                    var same = true;
                    var inverse = true;
                    for (phase_blocks, 0..) |block, phase| {
                        const value = fieldValue(f, edges.items[block].valuation);
                        const phase_bit = (phase >> @intCast(bit)) & 1;
                        if (value != phase_bit) same = false;
                        if (value == phase_bit) inverse = false;
                    }
                    if (same or inverse) {
                        direct = try std.fmt.allocPrint(A, "{s}__spectra_phase[{d}]", .{ if (inverse) "~" else "", bit });
                        break;
                    }
                }
            }
            if (direct) |expr| {
                try out.add("        {s} = {s};\n", .{ try portName(f.name, vectors), expr });
            } else {
                try out.add("        {s} = {s};\n", .{ try portName(f.name, vectors), try literal(f, fieldValue(f, edges.items[phase_blocks[0]].valuation)) });
                try out.add("        case (__spectra_phase)\n", .{});
                for (phase_blocks, 0..) |block, phase| try out.add("            {d}'d{d}: {s} = {s};\n", .{ phase_width, phase, try portName(f.name, vectors), try literal(f, fieldValue(f, edges.items[block].valuation)) });
                try out.add("            default: ;\n        endcase\n", .{});
            }
        };
        try out.add("    end\n    always_ff @(posedge clk", .{});
        if (reset.asynchronous) try out.add(" or {s} {s}", .{ if (reset.active_low) "negedge" else "posedge", reset_signal });
        try out.add(") begin\n        if ({s}{s}) __spectra_phase <= '0;\n        else __spectra_phase <= __spectra_phase + 1'b1;\n    end\nendmodule\n", .{ if (reset.active_low) "~" else "", reset_signal });
        return .{ .rtl = try out.text.toOwnedSlice(), .states = original_states, .edges = original_edges, .partition = partition, .optimized_edges = try edges.toOwnedSlice(), .optimized_state_count = states.items.len + 1, .encoding = encoding, .phase_blocks = phase_blocks, .hints = inferred.hints, .pipeline = inferred.pipeline, .cache_stats = inferred.cache_stats, .temporal_relations = inferred.temporal_relations, .register_network = inferred.register_network, .word_network = inferred.word_network };
    }
    try out.add("\n    typedef enum logic [{d}:0] {{\n        __spectra_BOOT = {d}'d0", .{ width(states.items.len + 1) - 1, width(states.items.len + 1) });
    for (states.items, 0..) |_, i| try out.add(",\n        __spectra_S{d} = {d}'d{d}", .{ i + 1, width(states.items.len + 1), i + 1 });
    try out.add("\n    }} __spectra_state_t;\n    __spectra_state_t __spectra_state, __spectra_next;\n", .{});
    for (states.items, 0..) |s, i| {
        try out.add("    // S{d} remembers:", .{i + 1});
        for (fields) |f| try out.add(" {s}={s}", .{ f.name, f.values[fieldValue(f, s)] });
        try out.add("\n", .{});
    }
    try out.add("\n    always_comb begin\n        __spectra_next = __spectra_state;\n", .{});
    for (fields) |f| if (drivenField(f, outputs, internals)) {
        try out.add("        {s} = {s};\n", .{ try portName(f.name, vectors), try literal(f, 0) });
    };
    try out.add("        // Unmatched inputs violate the exported controller's domain:\n        // hold state and use default outputs; guarantees apply under assumptions.\n        case (__spectra_state)\n", .{});
    for (0..states.items.len + 1) |s| {
        const label = if (s == 0) "__spectra_BOOT" else try std.fmt.allocPrint(A, "__spectra_S{d}", .{s});
        try out.add("            {s}: begin\n", .{label});
        for (fields) |f| if (drivenField(f, outputs, internals)) {
            if (constantOutput(edges.items, s, f)) |v| try out.add("                {s} = {s};\n", .{ try portName(f.name, vectors), try literal(f, v) });
        };
        var first = true;
        for (edges.items) |edge| {
            if (edge.from != s) continue;
            try out.add("                {s} (", .{if (first) "if" else "else if"});
            var first_input = true;
            for (fields) |f| if (f.env) {
                if (!first_input) try out.add(" && ", .{});
                if (isBool(f)) {
                    try out.add("{s}{s}", .{ if (fieldValue(f, edge.input) == 0) "~" else "", try portName(f.name, vectors) });
                } else {
                    try out.add("({s} == {s})", .{ try portName(f.name, vectors), try literal(f, fieldValue(f, edge.input)) });
                }
                first_input = false;
            };
            if (first_input) try out.add("1'b1", .{});
            try out.add(") begin\n", .{});
            for (fields) |f| if (drivenField(f, outputs, internals) and constantOutput(edges.items, s, f) == null) {
                try out.add("                    {s} = {s};\n", .{ try portName(f.name, vectors), try literal(f, fieldValue(f, edge.valuation)) });
            };
            if (edge.target == 0) {
                try out.add("                    __spectra_next = __spectra_BOOT;\n                end\n", .{});
            } else try out.add("                    __spectra_next = __spectra_S{d};\n                end\n", .{edge.target});
            first = false;
        }
        try out.add("            end\n", .{});
    }
    try out.add("            default: __spectra_next = __spectra_BOOT;\n        endcase\n    end\n\n", .{});
    try out.add("    always_ff @(posedge clk", .{});
    if (reset.asynchronous) try out.add(" or {s} {s}", .{ if (reset.active_low) "negedge" else "posedge", reset_signal });
    try out.add(") begin\n        if ({s}{s})\n            __spectra_state <= __spectra_BOOT;\n        else\n            __spectra_state <= __spectra_next;\n    end\nendmodule\n", .{ if (reset.active_low) "~" else "", reset_signal });
    std.debug.print("Generated {d} reachable states (+ BOOT), {d} edges\n", .{ states.items.len, edges.items.len });
    return .{ .rtl = try out.text.toOwnedSlice(), .states = original_states, .edges = original_edges, .partition = partition, .optimized_edges = try edges.toOwnedSlice(), .optimized_state_count = states.items.len + 1, .encoding = encoding, .phase_blocks = phase_blocks, .hints = inferred.hints, .pipeline = inferred.pipeline, .cache_stats = inferred.cache_stats, .temporal_relations = inferred.temporal_relations, .register_network = inferred.register_network, .word_network = inferred.word_network };
}
/// @brief : Find a packed RTL signal covering the supplied bit offsets.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @param[in] name : Identifier to look up or render.
/// @param[in] offsets : Offsets used by this operation.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
fn packedPort(fields: []const Field, vectors: []const Vector, name: []const u8, offsets: []const u6) !?[]const u8 {
    for (vectors) |vector| {
        if (!std.mem.eql(u8, vector.name, name) or vector.bits != offsets.len) continue;
        var found: usize = 0;
        for (offsets, 0..) |offset, bit| {
            const flat = try std.fmt.allocPrint(A, "__bv_{s}_{d}", .{ name, bit });
            for (fields) |field| if (field.offset == offset and std.mem.eql(u8, field.name, flat)) {
                found += 1;
                break;
            };
        }
        if (found == offsets.len) return try svName(name);
    }
    return null;
}
/// @brief : Render a validated word-expression node as SystemVerilog.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] network : Verified register or word-level decomposition.
/// @param[in] id : Id used by this operation.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn emitWordNode(out: *Out, network: rtl_inference.WordIR.Network, id: usize, fields: []const Field, vectors: []const Vector) anyerror!void {
    const node = network.nodes[id];
    switch (node.op) {
        .constant => try out.add("{d}'d{d}", .{ node.width, node.value }),
        .word => try out.add("__spectra_w{d}", .{node.index}),
        .input => {
            const input = network.inputs[node.index];
            if (try packedPort(fields, vectors, input.name, input.bit_offsets)) |name| {
                try out.add("{s}", .{name});
            } else if (input.width == 1) {
                try out.add("{s}", .{try offsetPortName(fields, vectors, input.bit_offsets[0])});
            } else {
                try out.add("{{", .{});
                var bit = input.width;
                while (bit > 0) {
                    bit -= 1;
                    try out.add("{s}{s}", .{ try offsetPortName(fields, vectors, input.bit_offsets[bit]), if (bit > 0) ", " else "" });
                }
                try out.add("}}", .{});
            }
        },
        .bit => {
            const source = network.nodes[node.lhs.?];
            if (source.op == .word) {
                try out.add("__spectra_w{d}[{d}]", .{ source.index, node.index });
            } else if (source.op == .input) {
                try out.add("{s}", .{try offsetPortName(fields, vectors, network.inputs[source.index].bit_offsets[node.index])});
            } else {
                try out.add("1'((", .{});
                try emitWordNode(out, network, node.lhs.?, fields, vectors);
                try out.add(") >> {d})", .{node.index});
            }
        },
        .mux => {
            try out.add("(", .{});
            try emitWordNode(out, network, node.lhs.?, fields, vectors);
            try out.add(" ? ", .{});
            try emitWordNode(out, network, node.rhs.?, fields, vectors);
            try out.add(" : ", .{});
            try emitWordNode(out, network, node.other.?, fields, vectors);
            try out.add(")", .{});
        },
        .copy, .bit_not => {
            try out.add("{d}'({s}", .{ node.width, if (node.op == .bit_not) "~" else "" });
            try emitWordNode(out, network, node.lhs.?, fields, vectors);
            try out.add(")", .{});
        },
        else => {
            const comparison = node.op == .eq or node.op == .lt or node.op == .le;
            if (!comparison) try out.add("{d}'(", .{node.width});
            try out.add("(", .{});
            try emitWordNode(out, network, node.lhs.?, fields, vectors);
            const op: []const u8 = switch (node.op) {
                .add => "+",
                .sub => "-",
                .bit_and => "&",
                .bit_or => "|",
                .bit_xor => "^",
                .eq => "==",
                .lt => "<",
                .le => "<=",
                else => unreachable,
            };
            try out.add(" {s} ", .{op});
            try emitWordNode(out, network, node.rhs.?, fields, vectors);
            try out.add(")", .{});
            if (!comparison) try out.add(")", .{});
        },
    }
}
/// @brief : Render verified word registers, updates, outputs, and reset.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] network : Verified register or word-level decomposition.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @param[in] reset : Reset used by this operation.
/// @param[in] reset_signal : Reset signal used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn emitWordNetwork(out: *Out, network: rtl_inference.WordIR.Network, fields: []const Field, vectors: []const Vector, reset: Reset, reset_signal: []const u8) anyerror!void {
    try rtl_inference.WordIR.validateNodes(network.nodes);
    for (network.words, 0..) |word, i| try out.add("    logic [{d}:0] __spectra_w{d}, __spectra_w{d}_next; // {s}\n", .{ word.width - 1, i, i, word.name });
    try out.add("    always_comb begin\n", .{});
    for (network.words, 0..) |word, i| {
        try out.add("        __spectra_w{d}_next = ", .{i});
        try emitWordNode(out, network, word.update, fields, vectors);
        try out.add(";\n", .{});
    }
    var assigned: u64 = 0;
    for (network.words, 0..) |word, wi| {
        const name = (try packedPort(fields, vectors, word.name, word.bit_offsets)) orelse continue;
        var covered: usize = 0;
        for (word.bit_offsets, 0..) |offset, bit| for (network.outputs) |output| {
            if (output.offset != offset) continue;
            const expr = network.nodes[output.expression];
            if (expr.op == .bit and expr.index == bit and expr.lhs != null and network.nodes[expr.lhs.?].op == .word and network.nodes[expr.lhs.?].index == wi) covered += 1;
        };
        if (covered != word.width) continue;
        try out.add("        {s} = __spectra_w{d};\n", .{ name, wi });
        for (word.bit_offsets) |offset| assigned |= @as(u64, 1) << offset;
    }
    for (network.outputs) |output| {
        if (assigned & (@as(u64, 1) << output.offset) != 0) continue;
        try out.add("        {s} = ", .{try offsetPortName(fields, vectors, output.offset)});
        try emitWordNode(out, network, output.expression, fields, vectors);
        try out.add(";\n", .{});
    }
    try out.add("    end\n    always_ff @(posedge clk", .{});
    if (reset.asynchronous) try out.add(" or {s} {s}", .{ if (reset.active_low) "negedge" else "posedge", reset_signal });
    try out.add(") begin\n        if ({s}{s}) begin\n", .{ if (reset.active_low) "~" else "", reset_signal });
    for (network.words, 0..) |word, i| try out.add("            __spectra_w{d} <= {d}'d{d};\n", .{ i, word.width, word.reset });
    try out.add("        end else begin\n", .{});
    for (network.words, 0..) |_, i| try out.add("            __spectra_w{d} <= __spectra_w{d}_next;\n", .{ i, i });
    try out.add("        end\n    end\nendmodule\n", .{});
}

/// @brief : Render a verified Boolean expression atom.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] atom : Atom used by this operation.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn emitAtom(out: *Out, atom: rtl_inference.RegisterInference.Atom, fields: []const Field, vectors: []const Vector) anyerror!void {
    if (atom.kind == .constant) return out.add("1'b{d}", .{@as(u1, @intFromBool((atom.index != 0) != atom.invert))});
    if (atom.invert) try out.add("~", .{});
    switch (atom.kind) {
        .input => try out.add("{s}", .{try offsetPortName(fields, vectors, @intCast(atom.index))}),
        .register => try out.add("__spectra_r{d}", .{atom.index}),
        .constant => unreachable,
    }
}
/// @brief : Render a direct or conditional Boolean update expression.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] expression : Expression to evaluate or render.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn emitExpression(out: *Out, expression: rtl_inference.RegisterInference.Expression, fields: []const Field, vectors: []const Vector) anyerror!void {
    if (expression.condition) |condition| {
        try out.add("(", .{});
        try emitAtom(out, condition, fields, vectors);
        try out.add(" ? ", .{});
        try emitAtom(out, expression.then_value, fields, vectors);
        try out.add(" : ", .{});
        try emitAtom(out, expression.else_value.?, fields, vectors);
        try out.add(")", .{});
    } else try emitAtom(out, expression.then_value, fields, vectors);
}
/// @type Cube : Cube representation used by spectra to sv.
const Cube = struct { mask: u128, value: u128 };
/// @brief : Append a nonduplicate Boolean input cube.
/// @param[in,out] list : List used by this operation.
/// @param[in] cube : Cube used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn appendCube(list: *List(Cube), cube: Cube) !void {
    for (list.items) |prior| if (prior.mask == cube.mask and prior.value == cube.value) return;
    try list.append(cube);
}
// Exact adjacent-cube merges keep the original truth set. Bound formatting work;
// larger functions retain their enumerated guards rather than expanding a cover.
/// @brief : Combine compatible cubes without changing their covered inputs.
/// @param[in] original : Original used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn mergeCubes(original: []const Cube) ![]const Cube {
    if (original.len > 256) return original;
    var current = List(Cube).init(A);
    try current.appendSlice(original);
    var primes = List(Cube).init(A);
    var work: usize = 0;
    while (current.items.len > 0) {
        const used = try A.alloc(bool, current.items.len);
        @memset(used, false);
        var next = List(Cube).init(A);
        for (current.items, 0..) |a, i| for (current.items[i + 1 ..], i + 1..) |b, j| {
            work += 1;
            if (work > 100_000 or next.items.len > 1024) return original;
            if (a.mask == b.mask and @popCount(a.value ^ b.value) == 1) {
                const mask = a.mask & ~(a.value ^ b.value);
                try appendCube(&next, .{ .mask = mask, .value = a.value & mask });
                used[i] = true;
                used[j] = true;
            }
        };
        for (current.items, used) |cube, merged| if (!merged) try appendCube(&primes, cube);
        current = next;
    }
    return primes.toOwnedSlice();
}
/// @brief : Render a Boolean condition from verified controller cubes.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] cubes : Cubes used by this operation.
/// @param[in] register_count : Register count used by this operation.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn emitCubes(out: *Out, cubes: []const Cube, register_count: usize, fields: []const Field, vectors: []const Vector) anyerror!void {
    for (cubes, 0..) |cube, i| {
        if (i != 0) try out.add(" || ", .{});
        try out.add("(", .{});
        var first = true;
        var position: usize = 0;
        for (0..register_count) |r| {
            const bit_mask = @as(u128, 1) << @intCast(position);
            position += 1;
            if (cube.mask & bit_mask == 0) continue;
            if (!first) try out.add(" && ", .{});
            try out.add("{s}__spectra_r{d}", .{ if (cube.value & bit_mask == 0) "~" else "", r });
            first = false;
        }
        for (fields) |field| if (field.env) {
            const bit_mask = @as(u128, 1) << @intCast(position);
            position += 1;
            if (cube.mask & bit_mask == 0) continue;
            if (!first) try out.add(" && ", .{});
            try out.add("{s}{s}", .{ if (cube.value & bit_mask == 0) "~" else "", try portName(field.name, vectors) });
            first = false;
        };
        if (first) try out.add("1'b1", .{});
        try out.add(")", .{});
    }
}
/// @brief : Render the control state remaining after register recovery.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] network : Verified register or word-level decomposition.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @param[in] edges : Deterministic controller transitions.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn emitResidualControl(out: *Out, network: rtl_inference.RegisterInference.Network, fields: []const Field, vectors: []const Vector, edges: []const Edge) anyerror!void {
    const control = network.residual_state_count > 1;
    var bit_count = network.registers.len;
    for (fields) |field| if (field.env) {
        bit_count += 1;
    };
    const full_mask = (@as(u128, 1) << @intCast(bit_count)) - 1;
    if (control) try out.add("        case (__spectra_control)\n", .{});
    for (0..network.residual_state_count) |state| {
        if (control) try out.add("            __spectra_C{d}: begin\n", .{state});
        // Each target control state and unresolved output has its own exact guard.
        for (0..network.residual_state_count + network.outputs.len) |action| {
            const transition = action < network.residual_state_count;
            if (transition and (!control or action == state)) continue;
            const output = if (!transition) network.outputs[action - network.residual_state_count] else null;
            if (output) |item| if (item.expression != null) continue;
            var points = List(Cube).init(A);
            for (edges) |edge| {
                if (network.residual_states[edge.from] != state) continue;
                const selected = if (transition) network.residual_states[edge.target] == action else ((edge.valuation >> output.?.offset) & 1) != 0;
                if (!selected) continue;
                var value: u128 = network.state_values[edge.from];
                var position = network.registers.len;
                for (fields) |field| if (field.env) {
                    value |= @as(u128, fieldValue(field, edge.input)) << @intCast(position);
                    position += 1;
                };
                try appendCube(&points, .{ .mask = full_mask, .value = value });
            }
            if (points.items.len == 0) continue;
            const cubes = try mergeCubes(points.items);
            try out.add("                ", .{});
            if (!(cubes.len == 1 and cubes[0].mask == 0)) {
                try out.add("if (", .{});
                try emitCubes(out, cubes, network.registers.len, fields, vectors);
                try out.add(") ", .{});
            }
            if (transition) {
                try out.add("__spectra_control_next = __spectra_C{d};\n", .{action});
            } else try out.add("{s} = 1'b1;\n", .{try offsetPortName(fields, vectors, output.?.offset)});
        }
        if (control) try out.add("            end\n", .{});
    }
    if (control) try out.add("            default: ;\n        endcase\n", .{});
}

/// @brief : Render verified registers and any remaining controller state.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] network : Verified register or word-level decomposition.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] vectors : Vectors used by this operation.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] reset : Reset used by this operation.
/// @param[in] reset_signal : Reset signal used by this operation.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn emitRegisterNetwork(out: *Out, network: rtl_inference.RegisterInference.Network, fields: []const Field, vectors: []const Vector, edges: []const Edge, reset: Reset, reset_signal: []const u8) anyerror!void {
    for (network.registers, 0..) |reg, i| try out.add("    logic __spectra_r{d}, __spectra_r{d}_next; // {s}\n", .{ i, i, reg.name });
    const control = network.residual_state_count > 1;
    const control_width = if (control) width(network.residual_state_count) else 0;
    if (control) {
        try out.add("    typedef enum logic [{d}:0] {{\n        __spectra_C0 = {d}'d0", .{ control_width - 1, control_width });
        for (1..network.residual_state_count) |i| try out.add(",\n        __spectra_C{d} = {d}'d{d}", .{ i, control_width, i });
        try out.add("\n    }} __spectra_control_t;\n    __spectra_control_t __spectra_control, __spectra_control_next;\n", .{});
    }
    try out.add("    always_comb begin\n", .{});
    for (network.registers, 0..) |reg, i| {
        try out.add("        __spectra_r{d}_next = ", .{i});
        try emitExpression(out, reg.update, fields, vectors);
        try out.add(";\n", .{});
    }
    var lookup = control;
    for (network.outputs) |output| {
        try out.add("        {s} = ", .{try offsetPortName(fields, vectors, output.offset)});
        if (output.expression) |expression| {
            try emitExpression(out, expression, fields, vectors);
        } else {
            lookup = true;
            try out.add("1'b0", .{});
        }
        try out.add(";\n", .{});
    }
    if (control) try out.add("        __spectra_control_next = __spectra_control;\n", .{});
    if (lookup and edges.len <= 1024 and network.state_values.len <= 128) {
        try emitResidualControl(out, network, fields, vectors, edges);
    } else if (lookup) {
        try out.add("        case ({{", .{});
        if (control) try out.add("__spectra_control, ", .{});
        var i = network.registers.len;
        while (i > 0) {
            i -= 1;
            try out.add("__spectra_r{d}{s}", .{ i, if (i > 0) ", " else "" });
        }
        try out.add("}})\n", .{});
        for (network.state_values, network.residual_states, 0..) |value, residual, state| {
            const combined_state = (@as(u128, residual) << @intCast(network.registers.len)) | value;
            try out.add("            {d}'d{d}: begin\n", .{ network.registers.len + control_width, combined_state });
            for (edges) |edge| {
                if (edge.from != state) continue;
                try out.add("                if (", .{});
                var first = true;
                for (fields) |f| if (f.env) {
                    if (!first) try out.add(" && ", .{});
                    try out.add("{s}{s}", .{ if (fieldValue(f, edge.input) == 0) "~" else "", try portName(f.name, vectors) });
                    first = false;
                };
                if (first) try out.add("1'b1", .{});
                try out.add(") begin\n", .{});
                if (control) try out.add("                    __spectra_control_next = __spectra_C{d};\n", .{network.residual_states[edge.target]});
                for (network.outputs) |output| if (output.expression == null) {
                    try out.add("                    {s} = 1'b{d};\n", .{ try offsetPortName(fields, vectors, output.offset), (edge.valuation >> output.offset) & 1 });
                };
                try out.add("                end\n", .{});
            }
            try out.add("            end\n", .{});
        }
        try out.add("            default: ;\n        endcase\n", .{});
    }
    try out.add("    end\n    always_ff @(posedge clk", .{});
    if (reset.asynchronous) try out.add(" or {s} {s}", .{ if (reset.active_low) "negedge" else "posedge", reset_signal });
    try out.add(") begin\n        if ({s}{s}) begin\n", .{ if (reset.active_low) "~" else "", reset_signal });
    for (network.registers, 0..) |reg, i| try out.add("            __spectra_r{d} <= 1'b{d};\n", .{ i, @intFromBool(reg.reset) });
    if (control) try out.add("            __spectra_control <= __spectra_C{d};\n", .{network.residual_states[0]});
    try out.add("        end else begin\n", .{});
    for (network.registers, 0..) |_, i| try out.add("            __spectra_r{d} <= __spectra_r{d}_next;\n", .{ i, i });
    if (control) try out.add("            __spectra_control <= __spectra_control_next;\n", .{});
    try out.add("        end\n    end\nendmodule\n", .{});
}

/// @brief : Run the command-line entry point and report failures.
/// @param[in] init : Process I/O, argument access, and arena lifetime.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
pub fn main(init: std.process.Init) !void {
    try convert(init.io, try init.minimal.args.toSlice(A));
}

/// @brief : Import a controller BDD into the canonical symbolic manager.
/// @param[in] manager : Manager used by this operation.
/// @param[in] bdd : Bdd used by this operation.
/// @param[in] root : Root used by this operation.
/// @param[in] memo : Memo used by this operation.
/// @return : The checked result, or an error when the operation cannot complete.
fn importSymbolic(manager: *symbolic.Manager, bdd: Bdd, root: u64, memo: *std.AutoHashMap(u64, usize)) anyerror!usize {
    if (root < 2) return @intCast(root);
    if (memo.get(root)) |id| return id;
    const n = bdd.nodes.get(root).?;
    const lo = try importSymbolic(manager, bdd, n.low, memo);
    const hi = try importSymbolic(manager, bdd, n.high, memo);
    const id = try manager.ite(try manager.node(n.variable, 0, 1), hi, lo);
    try memo.put(root, id);
    return id;
}

/// @brief : Mark only nodes used by the extracted circuit.
/// @param[in] nodes : Nodes used by this operation.
/// @param[in] root : Root used by this operation.
/// @param[in] used : Used used by this operation.
/// @return : The checked result, or an error when the operation cannot complete.
fn markSymbolic(nodes: []const symbolic.Node, root: usize, used: []bool) void {
    if (root < 2 or used[root - 2]) return;
    used[root - 2] = true;
    const n = nodes[root - 2];
    markSymbolic(nodes, n.low, used);
    markSymbolic(nodes, n.high, used);
}

/// @brief : Render a symbolic terminal or wire name.
/// @param[in] phase : Phase used by this operation.
/// @param[in] id : Id used by this operation.
/// @return : The checked result, or an error when the operation cannot complete.
fn symbolicRef(phase: usize, id: usize) ![]const u8 {
    return if (id < 2) std.fmt.allocPrint(A, "1'b{d}", .{id}) else std.fmt.allocPrint(A, "__spectra_sym_{d}_{d}", .{ phase, id });
}

/// @brief : Emit a certificate-backed register circuit for models beyond enumeration bounds.
/// @param[in] io : Io used by this operation.
/// @param[in] args : Args used by this operation.
/// @param[in] fields : Fields used by this operation.
/// @param[in] initial : Initial used by this operation.
/// @param[in] trans : Trans used by this operation.
/// @param[in] reset : Reset used by this operation.
/// @param[in] outputs : Outputs used by this operation.
/// @param[in] internals : Internals used by this operation.
/// @param[in] vectors : Vectors used by this operation.
/// @param[in] audit : Audit used by this operation.
/// @param[in] cache_path : Cache path used by this operation.
/// @param[in] cache : Cache used by this operation.
/// @param[in] node_budget : Maximum decision nodes for extraction and validation.
/// @param[in] schedule_hints : Fixed-latency candidates from the source contract.
/// @return : The checked result, or an error when the operation cannot complete.
fn convertSymbolic(io: std.Io, args: []const []const u8, fields: []Field, initial: Bdd, trans: Bdd, reset: Reset, outputs: ?[]const u8, internals: ?[]const u8, vectors: []const Vector, audit: ?[]const u8, cache_path: ?[]const u8, cache: *rtl_inference.TemplateCache, node_budget: usize, schedule_hints: u16) !void {
    var bits: usize = 0;
    var environment: u64 = 0;
    for (fields) |f| {
        // Finite non-Boolean domains require additional legal-code guards.
        if (f.bits != 1 or f.values.len != 2) return error.SymbolicRequiresBooleanDomains;
        bits += f.bits;
        if (f.env) environment |= @as(u64, 1) << f.offset;
    }
    var manager = symbolic.Manager{ .node_budget = node_budget };
    defer manager.deinit();
    for (trans.order, 0..) |v, i| manager.ranks[v] = @intCast(i);
    var memo = std.AutoHashMap(u64, usize).init(A);
    defer memo.deinit();
    var init_root = try importSymbolic(&manager, initial, initial.root, &memo);
    if (init_root == 0) return error.NoInitialState;
    memo.clearRetainingCapacity();
    var trans_root = try importSymbolic(&manager, trans, trans.root, &memo);
    var initial_functions = try manager.choose(init_root, bits, environment, false);
    var transition_functions = try manager.choose(trans_root, bits, environment, true);
    // Discard extraction intermediates; retain source relations and circuit roots.
    const used_nodes = try A.alloc(bool, manager.nodes.items.len);
    defer A.free(used_nodes);
    @memset(used_nodes, false);
    markSymbolic(manager.nodes.items, init_root, used_nodes);
    markSymbolic(manager.nodes.items, trans_root, used_nodes);
    for (initial_functions) |id| markSymbolic(manager.nodes.items, id, used_nodes);
    for (transition_functions) |id| markSymbolic(manager.nodes.items, id, used_nodes);
    var compact = symbolic.Manager{ .node_budget = node_budget };
    compact.ranks = manager.ranks;
    const mapping = try A.alloc(usize, manager.nodes.items.len + 2);
    defer A.free(mapping);
    mapping[0] = 0;
    mapping[1] = 1;
    for (manager.nodes.items, 0..) |n, i| if (used_nodes[i]) {
        mapping[i + 2] = try compact.node(n.variable, mapping[n.low], mapping[n.high]);
    };
    init_root = mapping[init_root];
    trans_root = mapping[trans_root];
    const init_compact = try A.alloc(usize, bits);
    const trans_compact = try A.alloc(usize, bits);
    for (0..bits) |bit| {
        init_compact[bit] = mapping[initial_functions[bit]];
        trans_compact[bit] = mapping[transition_functions[bit]];
    }
    A.free(initial_functions);
    A.free(transition_functions);
    initial_functions = init_compact;
    transition_functions = trans_compact;
    defer A.free(initial_functions);
    defer A.free(transition_functions);
    manager.deinit();
    manager = compact;
    const certificate = symbolic.Certificate{ .bits = bits, .environment = environment, .order = trans.order, .nodes = manager.nodes.items, .initial = init_root, .transition = trans_root, .initial_functions = initial_functions, .transition_functions = transition_functions };
    try symbolic.validateWithBudget(certificate, node_budget);
    var plan_arena = std.heap.ArenaAllocator.init(A);
    defer plan_arena.deinit();
    var observed: u64 = 0;
    for (fields) |field| if (drivenField(field, outputs, internals)) {
        observed |= @as(u64, 1) << field.offset;
    };
    var plan: ?pipeline_schedule.Plan = null;
    for (2..pipeline_schedule.max_stages + 1) |stages| {
        if (schedule_hints & (@as(u16, 1) << @intCast(stages)) == 0) continue;
        plan = pipeline_schedule.infer(plan_arena.allocator(), certificate, observed, stages, node_budget) catch |err| switch (err) {
            error.SymbolicNodeBudgetExceeded => null,
            else => return err,
        };
        if (plan != null) break;
    }
    var out = Out{};
    try out.add("`default_nettype none\n// Symbolic controller extraction; no state enumeration.\nmodule {s}(\n    input logic clk,\n    input logic {s}", .{ try svName(args[3]), try svName(reset.name) });
    for (fields) |f| {
        if (!f.env and !externalOutput(f, outputs, internals)) continue;
        const kind = if (f.env) "input" else "output";
        if (try vectorBit(f.name, vectors)) |b| {
            if (b.index == 0) try out.add(",\n    {s} logic [{d}:0] {s}", .{ kind, b.vector.bits - 1, try svName(b.vector.name) });
        } else try out.add(",\n    {s} logic {s}", .{ kind, try svName(f.name) });
    }
    try out.add("\n);\n", .{});
    for (fields) |f| if (internalField(f, internals)) {
        if (try vectorBit(f.name, vectors)) |b| {
            if (b.index == 0) try out.add("    wire [{d}:0] {s};\n", .{ b.vector.bits - 1, try svName(b.vector.name) });
        } else try out.add("    wire {s};\n", .{try svName(f.name)});
    };
    if (plan) |scheduled| {
        try emitSchedule(&out, plan_arena.allocator(), scheduled, fields, vectors, observed, reset);
    } else {
        try out.add("    logic __spectra_sym_boot;\n    logic [{d}:0] __spectra_sym_state;\n    wire [{d}:0] __spectra_sym_selected;\n", .{ bits - 1, bits - 1 });
        for (0..2) |phase| {
            const functions = if (phase == 0) initial_functions else transition_functions;
            const used = try A.alloc(bool, certificate.nodes.len);
            defer A.free(used);
            @memset(used, false);
            for (functions) |id| markSymbolic(certificate.nodes, id, used);
            for (certificate.nodes, 0..) |n, i| if (used[i]) {
                const bit: u6 = @intCast(n.variable / 2);
                const condition = if (phase == 1 and n.variable % 2 == 0)
                    try std.fmt.allocPrint(A, "__spectra_sym_state[{d}]", .{bit})
                else
                    try offsetPortName(fields, vectors, bit);
                try out.add("    wire __spectra_sym_{d}_{d} = {s} ? {s} : {s};\n", .{ phase, i + 2, condition, try symbolicRef(phase, n.high), try symbolicRef(phase, n.low) });
            };
        }
        for (0..bits) |bit| try out.add("    assign __spectra_sym_selected[{d}] = __spectra_sym_boot ? {s} : {s};\n", .{ bit, try symbolicRef(0, initial_functions[bit]), try symbolicRef(1, transition_functions[bit]) });
        for (fields) |f| if (drivenField(f, outputs, internals)) try out.add("    assign {s} = __spectra_sym_selected[{d}];\n", .{ try portName(f.name, vectors), f.offset });
        try out.add("    always_ff @(posedge clk", .{});
        if (reset.asynchronous) try out.add(" or {s}edge {s}", .{ if (reset.active_low) "neg" else "pos", try svName(reset.name) });
        try out.add(") begin\n        if ({s}{s}) begin\n            __spectra_sym_boot <= 1'b1;\n            __spectra_sym_state <= '0;\n        end else begin\n            __spectra_sym_boot <= 1'b0;\n            __spectra_sym_state <= __spectra_sym_selected;\n        end\n    end\nendmodule\n", .{ if (reset.active_low) "!" else "", try svName(reset.name) });
    }
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out.text.items });
    if (audit) |path| {
        const bytes = try std.json.Stringify.valueAlloc(A, .{
            .format_version = 2,
            .fields = fields,
            .symbolic = certificate,
            .optimization = .{ .encoding = if (plan != null) "scheduled_pipeline" else "symbolic_register_network", .pipeline_stages = if (plan) |scheduled| scheduled.stages else null, .original_state_count = @as(?usize, null), .optimized_state_count = @as(?usize, null), .model_bits = bits, .enumeration_performed = false },
            .template_cache = @as(rtl_inference.CacheStats, .{}),
        }, .{ .whitespace = .indent_2 });
        try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
    }
    if (cache_path) |path| try cwd.writeFile(io, .{ .sub_path = path, .data = try std.json.Stringify.valueAlloc(A, cache.snapshot(), .{ .whitespace = .indent_2 }) });
    std.debug.print("Symbolically extracted {d} model bits; {d} BDD nodes; no state enumeration\n", .{ bits, certificate.nodes.len });
}

/// @brief : Name a scheduled value as seen in a given stage.
/// @param[in] a : Temporary name allocator.
/// @param[in] value : Scheduled DAG value ID.
/// @param[in] stage : Stage reading the value.
/// @return : RTL expression or signal name.
/// @error : Propagates allocation failures.
fn scheduledRef(a: std.mem.Allocator, value: usize, stage: usize) ![]const u8 {
    if (value < 2) return if (value == 0) "1'b0" else "1'b1";
    return std.fmt.allocPrint(a, "__spectra_p{d}_s{d}", .{ value, stage });
}

/// @brief : Emit each logic value once and carry it through the required registers.
/// @param[in,out] out : Growable SystemVerilog output buffer.
/// @param[in] a : Temporary name allocator.
/// @param[in] plan : Verified schedule.
/// @param[in] fields : Controller variable domains.
/// @param[in] vectors : Packed port declarations.
/// @param[in] observed : Driven controller offsets.
/// @param[in] reset : RTL reset timing and polarity.
/// @return : Completes when the scheduled module is emitted.
/// @error : Propagates output and name binding failures.
fn emitSchedule(out: *Out, a: std.mem.Allocator, plan: pipeline_schedule.Plan, fields: []const Field, vectors: []const Vector, observed: u64, reset: Reset) !void {
    try out.add("    // Fixed-latency logic schedule: {d} register stages.\n", .{plan.stages});
    for (plan.values[2..], 2..) |value, id| {
        const name = try scheduledRef(a, id, value.stage);
        switch (value.op) {
            .input => try out.add("    wire {s} = {s};\n", .{ name, try offsetPortName(fields, vectors, value.offset) }),
            .mux => try out.add("    wire {s} = {s} ? {s} : {s};\n", .{
                name,
                try scheduledRef(a, value.select, value.stage),
                try scheduledRef(a, value.high, value.stage),
                try scheduledRef(a, value.low, value.stage),
            }),
            .constant => unreachable,
        }
        for (value.stage + 1..value.last_use + 1) |stage| {
            try out.add("    logic {s};\n", .{try scheduledRef(a, id, stage)});
        }
    }
    for (fields) |field| {
        if (observed & (@as(u64, 1) << field.offset) == 0) continue;
        try out.add("    assign {s} = {s};\n", .{
            try portName(field.name, vectors),
            try scheduledRef(a, plan.roots[field.offset], plan.stages),
        });
    }
    const reset_name = try svName(reset.name);
    try out.add("    always_ff @(posedge clk", .{});
    if (reset.asynchronous) try out.add(" or {s}edge {s}", .{ if (reset.active_low) "neg" else "pos", reset_name });
    try out.add(") begin\n        if ({s}{s}) begin\n", .{ if (reset.active_low) "!" else "", reset_name });
    for (plan.values[2..], 2..) |value, id| {
        for (value.stage + 1..value.last_use + 1) |stage| {
            try out.add("            {s} <= 1'b{d};\n", .{ try scheduledRef(a, id, stage), @intFromBool(value.reset) });
        }
    }
    try out.add("        end else begin\n", .{});
    for (plan.values[2..], 2..) |value, id| {
        for (value.stage + 1..value.last_use + 1) |stage| {
            try out.add("            {s} <= {s};\n", .{ try scheduledRef(a, id, stage), try scheduledRef(a, id, stage - 1) });
        }
    }
    try out.add("        end\n    end\nendmodule\n", .{});
}

/// @brief : Shared CLI adapter used by the unified synthesis executable.
/// @param[in] io : I/O implementation used for filesystem and child-process work.
/// @param[in] args : Arguments consumed by this operation.
/// @return : Completes the operation on success.
/// @error : FileNotFound, InvalidArguments, InvalidAuditPath, InvalidChoice, InvalidModuleName,
/// InvalidOptimization, InvalidResetMode, InvalidResetName, InvalidSeed, InvalidTemplateCachePath,
/// MissingResetMode, PrimedVariableInInitialBdd. Propagates allocation and called-operation
/// failures.
pub fn convert(io: std.Io, args: []const []const u8) !void {
    return convertWithSymbolicBudget(io, args, symbolic.default_node_budget);
}

/// @brief : Convert a controller with a caller-selected symbolic node budget.
/// @param[in] io : Process I/O.
/// @param[in] args : Controller paths and conversion options.
/// @param[in] node_budget : Maximum decision nodes for extraction and validation.
/// @return : Completes after emitting the selected controller as RTL.
/// @error : Propagates controller parsing, extraction, and validation failures.
pub fn convertWithSymbolicBudget(io: std.Io, args: []const []const u8, node_budget: usize) !void {
    if (args.len < 6 or args.len % 2 != 0) {
        std.debug.print("Usage: spectra_to_sv CONTROLLER_PREFIX OUTPUT.sv MODULE_NAME --reset sync-high|sync-low|async-high|async-low [--reset-name NAME] [--outputs name1,name2] [--vectors name:width,...] [--internals name1,name2] [--choice low|high|min-toggle|seeded] [--seed U64] [--audit PATH] [--optimize none|minimize|counter] [--sva-metadata PATH] [--template-cache PATH]\nPrefix ends before .vars.doms; use Spectra -s --static exports.\n", .{});
        return error.InvalidArguments;
    }
    if (!std.mem.eql(u8, args[4], "--reset")) return error.MissingResetMode;
    const mode = args[5];
    if (!std.mem.eql(u8, mode, "sync-high") and !std.mem.eql(u8, mode, "sync-low") and !std.mem.eql(u8, mode, "async-high") and !std.mem.eql(u8, mode, "async-low")) return error.InvalidResetMode;
    const active_low = std.mem.endsWith(u8, mode, "-low");
    var reset_name: ?[]const u8 = null;
    var outputs: ?[]const u8 = null;
    var vector_spec: ?[]const u8 = null;
    var internals: ?[]const u8 = null;
    var choice_arg: ?[]const u8 = null;
    var seed_arg: ?[]const u8 = null;
    var audit: ?[]const u8 = null;
    var optimize_arg: ?[]const u8 = null;
    var metadata_path: ?[]const u8 = null;
    var cache_path: ?[]const u8 = null;
    var option: usize = 6;
    while (option < args.len) : (option += 2) {
        if (std.mem.eql(u8, args[option], "--reset-name") and reset_name == null) reset_name = args[option + 1] else if (std.mem.eql(u8, args[option], "--outputs") and outputs == null) outputs = args[option + 1] else if (std.mem.eql(u8, args[option], "--vectors") and vector_spec == null) vector_spec = args[option + 1] else if (std.mem.eql(u8, args[option], "--internals") and internals == null) internals = args[option + 1] else if (std.mem.eql(u8, args[option], "--choice") and choice_arg == null) choice_arg = args[option + 1] else if (std.mem.eql(u8, args[option], "--seed") and seed_arg == null) seed_arg = args[option + 1] else if (std.mem.eql(u8, args[option], "--audit") and audit == null) audit = args[option + 1] else if (std.mem.eql(u8, args[option], "--optimize") and optimize_arg == null) optimize_arg = args[option + 1] else if (std.mem.eql(u8, args[option], "--sva-metadata") and metadata_path == null) metadata_path = args[option + 1] else if (std.mem.eql(u8, args[option], "--template-cache") and cache_path == null) cache_path = args[option + 1] else return error.InvalidArguments;
    }
    const optimize = std.meta.stringToEnum(Optimize, optimize_arg orelse "none") orelse return error.InvalidOptimization;
    if (audit) |path| {
        if (path.len == 0 or std.mem.eql(u8, path, args[2])) return error.InvalidAuditPath;
    }
    const choice_text = choice_arg orelse "low";
    const choice: Choice = if (std.mem.eql(u8, choice_text, "low")) .low else if (std.mem.eql(u8, choice_text, "high")) .high else if (std.mem.eql(u8, choice_text, "min-toggle")) .min_toggle else if (std.mem.eql(u8, choice_text, "seeded")) .seeded else return error.InvalidChoice;
    const seed = if (seed_arg) |arg| std.fmt.parseInt(u64, arg, 10) catch return error.InvalidSeed else 0;
    const reset = Reset{ .asynchronous = std.mem.startsWith(u8, mode, "async-"), .active_low = active_low, .name = reset_name orelse if (active_low) "rst_n" else "rst" };
    if (reset.name.len == 0 or std.mem.eql(u8, reset.name, "clk") or std.mem.startsWith(u8, reset.name, "__spectra_")) return error.InvalidResetName;
    for (reset.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidResetName;
    for (args[3]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidModuleName;
    if (args[3].len == 0) return error.InvalidModuleName;
    const cwd = std.Io.Dir.cwd();
    var template_cache = rtl_inference.TemplateCache{};
    if (cache_path) |path| {
        if (path.len == 0 or std.mem.eql(u8, path, args[2]) or (if (audit) |value| std.mem.eql(u8, path, value) else false) or (if (metadata_path) |value| std.mem.eql(u8, path, value) else false)) return error.InvalidTemplateCachePath;
        for ([_][]const u8{ ".vars.doms", ".controller.init.bdd", ".controller.trans.bdd" }) |suffix| {
            if (std.mem.eql(u8, path, try std.fmt.allocPrint(A, "{s}{s}", .{ args[1], suffix }))) return error.InvalidTemplateCachePath;
        }
        const cached = cwd.readFileAlloc(io, path, A, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (cached) |bytes| {
            const document = try std.json.parseFromSlice(rtl_inference.CacheDocument, A, bytes, .{});
            defer document.deinit();
            template_cache = try rtl_inference.TemplateCache.fromDocument(document.value);
        }
    }
    const metadata = try cwd.readFileAlloc(io, try std.fmt.allocPrint(A, "{s}.vars.doms", .{args[1]}), A, .limited(4 * 1024 * 1024));
    var java = Java{ .data = metadata };
    const fields = try java.fields();
    const initial = try Bdd.parse(try cwd.readFileAlloc(io, try std.fmt.allocPrint(A, "{s}.controller.init.bdd", .{args[1]}), A, .limited(16 * 1024 * 1024)), fields);
    var initial_nodes = initial.nodes.valueIterator();
    while (initial_nodes.next()) |node| {
        if (node.variable % 2 != 0) return error.PrimedVariableInInitialBdd;
    }
    const trans = try Bdd.parse(try cwd.readFileAlloc(io, try std.fmt.allocPrint(A, "{s}.controller.trans.bdd", .{args[1]}), A, .limited(16 * 1024 * 1024)), fields);
    var model_bits: usize = 0;
    for (fields) |field| model_bits += field.bits;
    const semantic_graph: ?semantics.Graph = if (metadata_path) |path| (try std.json.parseFromSlice(semantics.Graph, A, try cwd.readFileAlloc(io, path, A, .limited(4 * 1024 * 1024)), .{})).value else null;
    if (model_bits > 12) {
        if (choice != .low) return error.SymbolicRequiresLowChoice;
        var hints: u16 = 0;
        if (optimize == .counter) if (semantic_graph) |graph| {
            try semantics.validate(graph);
            hints = pipeline_schedule.candidates(graph);
        };
        return convertSymbolic(io, args, fields, initial, trans, reset, outputs, internals, try parseVectors(vector_spec), audit, cache_path, &template_cache, node_budget, hints);
    }
    const result = try generateRtl(fields, initial, trans, args[3], reset, outputs, try parseVectors(vector_spec), internals, choice, seed, optimize, semantic_graph, &template_cache);
    const audit_json = if (audit != null) try std.json.Stringify.valueAlloc(A, .{
        .format_version = 1,
        .choice = choiceName(choice),
        .seed = seed,
        .fields = fields,
        .states = result.states,
        .edges = result.edges,
        .optimization = .{ .partition = result.partition, .original_state_count = result.states.len + 1, .optimized_state_count = result.optimized_state_count, .encoding = result.encoding, .phase_blocks = result.phase_blocks, .pipeline = result.pipeline, .register_network = result.register_network, .word_network = result.word_network },
        .template_cache = result.cache_stats,
        .temporal_relations = result.temporal_relations,
        .inference_hints = result.hints,
        .optimized_edges = result.optimized_edges,
        .initial_bdd = try auditBdd(initial),
        .transition_bdd = try auditBdd(trans),
    }, .{ .whitespace = .indent_2 }) else null;
    // Persist only validated, parameterized templates; never instance bindings,
    // state mappings, or proof results. Atomic replacement avoids partial files.
    if (cache_path) |path| {
        const bytes = try std.json.Stringify.valueAlloc(A, template_cache.snapshot(), .{ .whitespace = .indent_2 });
        var atomic = try cwd.createFileAtomic(io, path, .{ .replace = true, .make_path = true });
        defer atomic.deinit(io);
        var buffer: [4096]u8 = undefined;
        var writer = atomic.file.writer(io, &buffer);
        try writer.interface.writeAll(bytes);
        try writer.flush();
        try atomic.replace(io);
    }
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = result.rtl });
    if (audit) |path| try cwd.writeFile(io, .{ .sub_path = path, .data = audit_json.? });
}
