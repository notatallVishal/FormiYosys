//! Convert Spectra static controller exports to a small explicit Mealy FSM.
const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;
const Field = struct { name: []const u8, values: [][]const u8, env: bool, offset: u6, bits: u6 };

// The metadata is Java ArrayList<String[]>. Decode only that schema, never
// instantiate arbitrary Java objects. Handles include descriptors and arrays.
const Java = struct {
    data: []const u8,
    pos: usize = 0,
    handles: List(?[]const u8) = List(?[]const u8).init(A),
    fn bytes(self: *Java, n: usize) ![]const u8 {
        if (n > self.data.len - self.pos) return error.TruncatedMetadata;
        const s = self.data[self.pos..][0..n];
        self.pos += n;
        return s;
    }
    fn num(self: *Java, n: usize) !usize {
        var v: usize = 0;
        for (try self.bytes(n)) |b| v = (v << 8) | b;
        return v;
    }
    fn expect(self: *Java, n: usize, value: usize) !void {
        if (try self.num(n) != value) return error.UnsupportedMetadata;
    }
    fn utf(self: *Java) ![]const u8 {
        return self.bytes(try self.num(2));
    }
    fn handle(self: *Java, value: ?[]const u8) !void {
        try self.handles.append(value);
    }
    fn reference(self: *Java) !?[]const u8 {
        const id = try self.num(4);
        if (id < 0x7e0000 or id - 0x7e0000 >= self.handles.items.len) return error.BadReference;
        return self.handles.items[id - 0x7e0000];
    }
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
            if (offset + bits > 12) return error.ControllerTooLarge;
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
fn width(count: usize) u6 {
    return @intCast(@max(1, std.math.log2_int_ceil(usize, count)));
}
const Node = struct { variable: u7, low: u64, high: u64 };
const Bdd = struct {
    nodes: std.AutoHashMap(u64, Node),
    root: u64,
    fn parse(data: []const u8, fields: []Field) !Bdd {
        var bits: usize = 0;
        var mapping: [24]u7 = undefined;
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
        var seen: u64 = 0;
        for (0..n) |_| {
            const v = try number(tokens.next());
            if (v >= n or (seen & (@as(u64, 1) << @intCast(v))) != 0) return error.BadVariableOrder;
            seen |= @as(u64, 1) << @intCast(v);
        }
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
fn number(token: ?[]const u8) !u64 {
    return std.fmt.parseInt(u64, token orelse return error.TruncatedBdd, 10);
}
fn fieldValue(f: Field, state: u64) usize {
    return @intCast((state >> f.offset) & ((@as(u64, 1) << f.bits) - 1));
}
fn isBool(f: Field) bool {
    return f.values.len == 2 and std.mem.eql(u8, f.values[0], "false") and std.mem.eql(u8, f.values[1], "true");
}
fn numeric(f: Field) bool {
    for (f.values) |v| _ = std.fmt.parseInt(i32, v, 10) catch return false;
    return true;
}
fn literal(f: Field, index: usize) ![]const u8 {
    if (isBool(f)) return if (index == 0) "1'b0" else "1'b1";
    if (numeric(f)) return f.values[index];
    return std.fmt.allocPrint(A, "{d}'d{d}", .{ f.bits, index });
}
const Out = struct {
    text: List(u8) = List(u8).init(A),
    fn add(self: *Out, comptime fmt: []const u8, args: anytype) !void {
        try self.text.appendSlice(try std.fmt.allocPrint(A, fmt, args));
    }
};
fn stateId(states: *List(u64), valuation: u64) !usize {
    for (states.items, 0..) |s, i| if (s == valuation) return i + 1;
    if (states.items.len >= 1024) return error.TooManyReachableStates;
    try states.append(valuation);
    return states.items.len;
}
fn visibleOutput(f: Field, outputs: ?[]const u8) bool {
    if (f.env or std.mem.eql(u8, f.name, "Zn")) return false;
    if (outputs) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ',');
        while (it.next()) |name| if (std.mem.eql(u8, name, f.name)) return true;
        return false;
    }
    return true;
}
fn internalField(f: Field, internals: ?[]const u8) bool {
    if (internals) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ',');
        while (it.next()) |name| if (std.mem.eql(u8, name, f.name)) return true;
    }
    return false;
}
fn externalOutput(f: Field, outputs: ?[]const u8, internals: ?[]const u8) bool {
    return visibleOutput(f, outputs) and !internalField(f, internals);
}
fn drivenField(f: Field, outputs: ?[]const u8, internals: ?[]const u8) bool {
    return externalOutput(f, outputs, internals) or internalField(f, internals);
}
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
const Reset = struct {
    asynchronous: bool,
    active_low: bool,
    name: []const u8,
};

fn svName(name: []const u8) ![]const u8 {
    return if (@import("sv_names.zig").plainName(name)) name else try std.fmt.allocPrint(A, "\\{s} ", .{name});
}
const Vector = struct { name: []const u8, bits: usize };
const VectorBit = struct { vector: Vector, index: usize };
fn vectorBit(name: []const u8, vectors: []const Vector) !?VectorBit {
    for (vectors) |v| for (0..v.bits) |i| {
        const flat = try std.fmt.allocPrint(A, "__bv_{s}_{d}", .{ v.name, i });
        if (std.mem.eql(u8, name, flat)) return .{ .vector = v, .index = i };
    };
    return null;
}
fn portName(name: []const u8, vectors: []const Vector) ![]const u8 {
    if (try vectorBit(name, vectors)) |b| return std.fmt.allocPrint(A, "{s}[{d}]", .{ try svName(b.vector.name), b.index });
    return svName(name);
}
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
const Edge = struct { from: usize, input: u64, target: usize, valuation: u64 };
// ponytail: enumerate small controllers for readable RTL; use symbolic function extraction for larger ones.
fn generateRtl(fields: []Field, initial: Bdd, trans: Bdd, module: []const u8, reset: Reset, outputs: ?[]const u8, vectors: []const Vector, internals: ?[]const u8) ![]const u8 {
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
    for (vectors) |v| {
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
                found = true;
            };
            if (!found) return error.InvalidVectorInterface;
        }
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
    for (fields) |f| {
        bits += f.bits;
        if (f.env) env_mask |= ((@as(u64, 1) << f.bits) - 1) << f.offset;
    }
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
            for (systems.items) |system| {
                work += 1;
                if (work > 10_000_000) return error.EnumerationLimit;
                const next = input | system;
                const allowed = if (from == 0) initial.eval(next, 0) else trans.eval(current, next);
                if (allowed) {
                    try edges.append(.{ .from = from, .input = input, .target = try stateId(&states, next), .valuation = next });
                    break; // Determinize: choose the lowest satisfying system valuation.
                }
            }
        }
    }
    if (states.items.len == 0) return error.NoInitialState;
    var mealy = false;
    for (0..states.items.len + 1) |state| for (fields) |f| {
        if (externalOutput(f, outputs, internals) and constantOutput(edges.items, state, f) == null) mealy = true;
    };
    var out = Out{};
    try out.add("`default_nettype none\n// Generated from a Spectra static symbolic controller.\n// BOOT handles the initial logical step. Reset: {s}, active {s}.\nmodule {s}(\n    input logic clk,\n    input logic {s}", .{ if (reset.asynchronous) "asynchronous" else "synchronous", if (reset.active_low) "low" else "high", try svName(module), reset_signal });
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
            try out.add("                    __spectra_next = __spectra_S{d};\n                end\n", .{edge.target});
            first = false;
        }
        try out.add("            end\n", .{});
    }
    try out.add("            default: __spectra_next = __spectra_BOOT;\n        endcase\n    end\n\n", .{});
    try out.add("    always_ff @(posedge clk", .{});
    if (reset.asynchronous) try out.add(" or {s} {s}", .{ if (reset.active_low) "negedge" else "posedge", reset_signal });
    try out.add(") begin\n        if ({s}{s})\n            __spectra_state <= __spectra_BOOT;\n        else\n            __spectra_state <= __spectra_next;\n    end\nendmodule\n", .{ if (reset.active_low) "~" else "", reset_signal });
    std.debug.print("Generated {d} reachable states (+ BOOT), {d} edges\n", .{ states.items.len, edges.items.len });
    return out.text.toOwnedSlice();
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(A);
    if (args.len < 6 or args.len % 2 != 0) {
        std.debug.print("Usage: spectra_to_sv CONTROLLER_PREFIX OUTPUT.sv MODULE_NAME --reset sync-high|sync-low|async-high|async-low [--reset-name NAME] [--outputs name1,name2] [--vectors name:width,...] [--internals name1,name2]\nPrefix ends before .vars.doms; use Spectra -s --static exports.\n", .{});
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
    var option: usize = 6;
    while (option < args.len) : (option += 2) {
        if (std.mem.eql(u8, args[option], "--reset-name") and reset_name == null) reset_name = args[option + 1] else if (std.mem.eql(u8, args[option], "--outputs") and outputs == null) outputs = args[option + 1] else if (std.mem.eql(u8, args[option], "--vectors") and vector_spec == null) vector_spec = args[option + 1] else if (std.mem.eql(u8, args[option], "--internals") and internals == null) internals = args[option + 1] else return error.InvalidArguments;
    }
    const reset = Reset{ .asynchronous = std.mem.startsWith(u8, mode, "async-"), .active_low = active_low, .name = reset_name orelse if (active_low) "rst_n" else "rst" };
    if (reset.name.len == 0 or std.mem.eql(u8, reset.name, "clk") or std.mem.startsWith(u8, reset.name, "__spectra_")) return error.InvalidResetName;
    for (reset.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidResetName;
    for (args[3]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidModuleName;
    if (args[3].len == 0) return error.InvalidModuleName;
    const cwd = std.Io.Dir.cwd();
    const metadata = try cwd.readFileAlloc(init.io, try std.fmt.allocPrint(A, "{s}.vars.doms", .{args[1]}), A, .limited(4 * 1024 * 1024));
    var java = Java{ .data = metadata };
    const fields = try java.fields();
    const initial = try Bdd.parse(try cwd.readFileAlloc(init.io, try std.fmt.allocPrint(A, "{s}.controller.init.bdd", .{args[1]}), A, .limited(16 * 1024 * 1024)), fields);
    var initial_nodes = initial.nodes.valueIterator();
    while (initial_nodes.next()) |node| {
        if (node.variable % 2 != 0) return error.PrimedVariableInInitialBdd;
    }
    const trans = try Bdd.parse(try cwd.readFileAlloc(init.io, try std.fmt.allocPrint(A, "{s}.controller.trans.bdd", .{args[1]}), A, .limited(16 * 1024 * 1024)), fields);
    const rtl = try generateRtl(fields, initial, trans, args[3], reset, outputs, try parseVectors(vector_spec), internals);
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = rtl });
}
