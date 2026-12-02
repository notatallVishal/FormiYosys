//! @file : src/controller_audit.zig
//! @brief : Independent certificate checks, separate from inference and RTL generation.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const inference = @import("rtl_inference.zig");
const symbolic = @import("symbolic_controller.zig");
const pipeline_schedule = @import("pipeline_schedule.zig");
const Edge = inference.Edge;
/// @type Field : Field representation used by controller audit.
const Field = struct { name: []const u8, values: []const []const u8, env: bool, offset: u6, bits: u6 };
/// @type BddNode : Bdd node representation used by controller audit.
const BddNode = struct { id: u64, variable: u7, low: u64, high: u64 };
/// @type Bdd : Bdd representation used by controller audit.
const Bdd = struct {
    root: u64,
    nodes: []const BddNode,

    /// @brief : Evaluate a BDD under the supplied current and next valuations.
    /// @param[in] self : Current instance; mutable pointers may update its state.
    /// @param[in] current : Current encoded controller valuation.
    /// @param[in] following : Next encoded controller valuation.
    /// @return : True when the documented condition holds; false otherwise.
    /// @error : InvalidAuditBdd. Propagates allocation and called-operation failures.
    fn eval(self: Bdd, current: u64, following: u64) !bool {
        var at = self.root;
        var steps: usize = 0;
        while (at > 1) {
            if (steps >= self.nodes.len) return error.InvalidAuditBdd;
            steps += 1;
            var found = false;
            for (self.nodes) |node| if (node.id == at) {
                const value = if (node.variable % 2 == 0) current else following;
                at = if ((value >> @as(u6, @intCast(node.variable / 2))) & 1 != 0) node.high else node.low;
                found = true;
                break;
            };
            if (!found) return error.InvalidAuditBdd;
        }
        return at == 1;
    }
};
/// @type Optimization : Optimization representation used by controller audit.
const Optimization = struct {
    partition: []const usize,
    optimized_state_count: usize,
    encoding: []const u8,
    phase_blocks: []const usize,
    pipeline: ?inference.Pipeline,
    register_network: ?inference.RegisterInference.Network,
    word_network: ?inference.WordIR.Network,
};
/// @type Audit : Audit representation used by controller audit.
const Audit = struct {
    fields: []const Field,
    states: []const u64,
    edges: []const Edge,
    optimized_edges: []const Edge,
    optimization: Optimization,
    initial_bdd: Bdd,
    transition_bdd: Bdd,
};
/// @type Key : Key representation used by controller audit.
const Key = struct { state: usize, input: u64 };

/// @brief : Return a low-bit mask of the requested width.
/// @param[in] bits : Bit width or Boolean bit storage.
/// @return : The computed result on success.
fn mask(bits: usize) u64 {
    return if (bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}

/// @brief : Enumerate legal field-domain valuations for one player.
/// @param[in] a : Allocator owning newly created data.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] environment : Environment used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn valuations(a: std.mem.Allocator, fields: []const Field, environment: bool) ![]const u64 {
    var values = std.array_list.Managed(u64).init(a);
    try values.append(0);
    for (fields) |field| if (field.env == environment) {
        const previous = try values.toOwnedSlice();
        for (previous) |value| for (0..field.values.len) |v| try values.append(value | (@as(u64, @intCast(v)) << field.offset));
    };
    return values.toOwnedSlice();
}

/// @brief : Evaluate and validate a Boolean expression atom.
/// @param[in] node : Expression or BDD node to inspect.
/// @param[in] input : Encoded environment input valuation.
/// @param[in] data : Serialized bytes or current register values.
/// @param[in] env_mask : Encoded environment-owned input bits.
/// @param[in] count : Number of entries or supported values.
/// @return : The computed result on success.
/// @error : InvalidAuditAtom. Propagates allocation and called-operation failures.
fn atom(node: inference.RegisterInference.Atom, input: u64, data: u64, env_mask: u64, count: usize) !u64 {
    const value: u64 = switch (node.kind) {
        .constant => if (node.index <= 1) node.index else return error.InvalidAuditAtom,
        .input => if (node.index < 64 and env_mask & (@as(u64, 1) << @intCast(node.index)) != 0)
            (input >> @intCast(node.index)) & 1
        else
            return error.InvalidAuditAtom,
        .register => if (node.index < count) (data >> @intCast(node.index)) & 1 else return error.InvalidAuditAtom,
    };
    return value ^ @intFromBool(node.invert);
}

/// @brief : Parse an expression using precedence climbing.
/// @param[in] expr : Expression to evaluate or render.
/// @param[in] input : Encoded environment input valuation.
/// @param[in] data : Serialized bytes or current register values.
/// @param[in] env_mask : Encoded environment-owned input bits.
/// @param[in] count : Number of entries or supported values.
/// @return : The computed result on success.
/// @error : InvalidAuditExpression. Propagates allocation and called-operation failures.
fn expression(expr: inference.RegisterInference.Expression, input: u64, data: u64, env_mask: u64, count: usize) !u64 {
    const yes = try atom(expr.then_value, input, data, env_mask, count);
    if (expr.condition) |condition| {
        const no = try atom(expr.else_value orelse return error.InvalidAuditExpression, input, data, env_mask, count);
        return if (try atom(condition, input, data, env_mask, count) != 0) yes else no;
    }
    if (expr.else_value != null) return error.InvalidAuditExpression;
    return yes;
}

/// @brief : Gather selected bits into a contiguous unsigned word.
/// @param[in] value : Value to validate, transform, or store.
/// @param[in] offsets : Offsets used by this operation.
/// @return : The computed result on success.
fn extract(value: u64, offsets: []const u6) u64 {
    var result: u64 = 0;
    for (offsets, 0..) |offset, i| result |= ((value >> offset) & 1) << @intCast(i);
    return result;
}

/// @brief : Require a Boolean field with the expected signal ownership.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] offset : Encoded bit or source-byte offset.
/// @param[in] environment : Environment used by this operation.
/// @return : Completes the operation on success.
/// @error : InvalidWordCertificate. Propagates allocation and called-operation failures.
fn booleanBinding(fields: []const Field, offset: u6, environment: bool) !void {
    for (fields) |field| {
        if (field.offset == offset and field.bits == 1 and field.env == environment and
            field.values.len == 2 and std.mem.eql(u8, field.values[0], "false") and
            std.mem.eql(u8, field.values[1], "true")) return;
    }
    return error.InvalidWordCertificate;
}

/// @brief : Check the supplied representation without changing its semantics.
/// @param[in] a : Allocator owning newly created data.
/// @param[in] bytes : Serialized input bytes.
/// @param[in] observed_names : Signals whose behavior must be preserved.
/// @return : Completes the operation on success.
/// @error : AuditDroppedEnvironmentInput, AuditEdgeOutsideController,
/// AuditReductionChangedBehavior, AuditResourceLimit, AuditValuationOutsideDomain,
/// InvalidAuditEdge, InvalidAuditField, InvalidAuditPartition, InvalidAuditQuotient,
/// InvalidCounterCertificate, InvalidPipelineCertificate, InvalidRegisterCertificate,
/// InvalidWordCertificate, NondeterministicAudit, OverlappingAuditFields, UnknownAuditEncoding.
/// Propagates allocation and called-operation failures.
pub fn validate(a: std.mem.Allocator, bytes: []const u8, observed_names: []const []const u8) !void {
    return validateWithSymbolicBudget(a, bytes, observed_names, symbolic.default_node_budget);
}

/// @brief : Validate a controller audit with a caller-selected symbolic node budget.
/// @param[in] a : Allocator for temporary validation data.
/// @param[in] bytes : Serialized audit document.
/// @param[in] observed_names : Controller signals exposed by the converter.
/// @param[in] node_budget : Maximum decision nodes used during symbolic validation.
/// @return : Completes if the original and converted controllers agree.
/// @error : Propagates audit and certificate validation failures.
pub fn validateWithSymbolicBudget(a: std.mem.Allocator, bytes: []const u8, observed_names: []const []const u8, node_budget: usize) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const envelope = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    if (envelope.value.object.get("symbolic") != null) {
        const document = try std.json.parseFromSlice(struct {
            fields: []const Field,
            symbolic: symbolic.Certificate,
            optimization: struct { encoding: []const u8 = "", pipeline_stages: ?usize = null } = .{},
        }, alloc, bytes, .{ .ignore_unknown_fields = true });
        const c = document.value.symbolic;
        if (c.bits == 0 or c.bits > 64) return error.InvalidAuditField;
        var occupied: u64 = 0;
        var environment: u64 = 0;
        for (document.value.fields, 0..) |field, i| {
            if (field.bits != 1 or field.values.len != 2 or field.offset >= c.bits) return error.InvalidAuditField;
            const bit = @as(u64, 1) << field.offset;
            if (occupied & bit != 0) return error.OverlappingAuditFields;
            for (document.value.fields[0..i]) |previous| if (std.mem.eql(u8, previous.name, field.name)) return error.InvalidAuditField;
            occupied |= bit;
            if (field.env) environment |= bit;
        }
        if (occupied != mask(c.bits) or environment != c.environment) return error.InvalidAuditField;
        var observed: u64 = 0;
        for (observed_names) |name| {
            for (document.value.fields) |field| {
                if (field.env or !std.mem.eql(u8, field.name, name)) continue;
                observed |= @as(u64, 1) << field.offset;
                break;
            } else return error.InvalidAuditField;
        }
        try symbolic.validateWithBudget(c, node_budget);
        const optimization = document.value.optimization;
        if (std.mem.eql(u8, optimization.encoding, "scheduled_pipeline")) {
            const stages = optimization.pipeline_stages orelse return error.InvalidPipelineCertificate;
            if (try pipeline_schedule.infer(alloc, c, observed, stages, node_budget) == null) return error.InvalidPipelineCertificate;
        }
        return;
    }
    const document = try std.json.parseFromSlice(Audit, alloc, bytes, .{ .ignore_unknown_fields = true });
    const audit = document.value;
    var observed: u64 = 0;
    var env_mask: u64 = 0;
    var occupied: u64 = 0;
    for (audit.fields) |field| {
        if (field.bits == 0 or @as(usize, field.offset) + field.bits > 64 or field.values.len == 0 or field.values.len > mask(field.bits) + 1) return error.InvalidAuditField;
        const bits = mask(field.bits) << field.offset;
        if (bits & occupied != 0) return error.OverlappingAuditFields;
        occupied |= bits;
        if (field.env) env_mask |= bits;
        for (observed_names) |name| if (std.mem.eql(u8, name, field.name)) {
            observed |= bits;
        };
    }
    // Match the converter's explicit enumeration limit.
    if (@popCount(occupied) > 12 or audit.states.len > 4096) return error.AuditResourceLimit;
    const env_values = try valuations(alloc, audit.fields, true);
    const sys_values = try valuations(alloc, audit.fields, false);
    var original = std.AutoHashMap(Key, Edge).init(alloc);
    for (audit.edges) |edge| {
        if (edge.from > audit.states.len or edge.target == 0 or edge.target > audit.states.len or audit.states[edge.target - 1] != edge.valuation) return error.InvalidAuditEdge;
        for (audit.fields) |field| if (((edge.valuation >> field.offset) & mask(field.bits)) >= field.values.len) return error.AuditValuationOutsideDomain;
        if (edge.valuation & env_mask != edge.input or original.contains(.{ .state = edge.from, .input = edge.input })) return error.NondeterministicAudit;
        const allowed = if (edge.from == 0) try audit.initial_bdd.eval(edge.valuation, 0) else try audit.transition_bdd.eval(audit.states[edge.from - 1], edge.valuation);
        if (!allowed) return error.AuditEdgeOutsideController;
        try original.put(.{ .state = edge.from, .input = edge.input }, edge);
    }
    for (0..audit.states.len + 1) |source| for (env_values) |input| {
        if (original.contains(.{ .state = source, .input = input })) continue;
        for (sys_values) |system| {
            const allowed = if (source == 0) try audit.initial_bdd.eval(input | system, 0) else try audit.transition_bdd.eval(audit.states[source - 1], input | system);
            if (allowed) return error.AuditDroppedEnvironmentInput;
        }
    };
    const opt = audit.optimization;
    const count = opt.optimized_state_count;
    if (count == 0 or count > audit.states.len + 1 or opt.partition.len != audit.states.len + 1 or opt.partition[0] != 0) return error.InvalidAuditPartition;
    const seen = try alloc.alloc(bool, count);
    @memset(seen, false);
    for (opt.partition) |block| {
        if (block >= count) return error.InvalidAuditPartition;
        seen[block] = true;
    }
    for (seen) |value| if (!value) return error.InvalidAuditPartition;
    var reduced = std.AutoHashMap(Key, Edge).init(alloc);
    for (audit.optimized_edges) |edge| {
        if (edge.from >= count or edge.target >= count or edge.input & ~env_mask != 0 or reduced.contains(.{ .state = edge.from, .input = edge.input })) return error.InvalidAuditQuotient;
        for (audit.fields) |field| if (field.env and ((edge.input >> field.offset) & mask(field.bits)) >= field.values.len) return error.InvalidAuditQuotient;
        try reduced.put(.{ .state = edge.from, .input = edge.input }, edge);
    }
    for (0..audit.states.len + 1) |source| for (env_values) |input| {
        const before = original.get(.{ .state = source, .input = input });
        const after = reduced.get(.{ .state = opt.partition[source], .input = input });
        if ((before == null) != (after == null)) return error.AuditReductionChangedBehavior;
        if (before) |edge| if (after.?.target != opt.partition[edge.target] or (after.?.valuation & observed) != (edge.valuation & observed)) return error.AuditReductionChangedBehavior;
    };
    if (std.mem.eql(u8, opt.encoding, "counter")) {
        const phases = opt.phase_blocks;
        if (env_mask != 0 or count < 2 or count & (count - 1) != 0 or phases.len != count or phases[0] != 0) return error.InvalidCounterCertificate;
        @memset(seen, false);
        for (phases, 0..) |block, phase| {
            if (block >= count or seen[block]) return error.InvalidCounterCertificate;
            seen[block] = true;
            const edge = reduced.get(.{ .state = block, .input = 0 }) orelse return error.InvalidCounterCertificate;
            if (edge.target != phases[(phase + 1) % count]) return error.InvalidCounterCertificate;
        }
    } else if (std.mem.eql(u8, opt.encoding, "shift_register")) {
        const pipeline = opt.pipeline orelse return error.InvalidPipelineCertificate;
        if (pipeline.stages < 1 or pipeline.stages > 16 or pipeline.state_values.len != count or pipeline.state_values[0] != 0 or
            env_mask != @as(u64, 1) << pipeline.input_offset or observed != @as(u64, 1) << pipeline.output_offset) return error.InvalidPipelineCertificate;
        for (pipeline.state_values) |value| if (value > mask(pipeline.stages)) return error.InvalidPipelineCertificate;
        if (audit.optimized_edges.len != count * 2) return error.InvalidPipelineCertificate;
        for (audit.optimized_edges) |edge| {
            const value = pipeline.state_values[edge.from];
            if (edge.valuation & observed != (value >> @intCast(pipeline.stages - 1)) << pipeline.output_offset or
                pipeline.state_values[edge.target] != ((value << 1) | @intFromBool(edge.input != 0)) & mask(pipeline.stages)) return error.InvalidPipelineCertificate;
        }
    } else if (std.mem.eql(u8, opt.encoding, "register_network")) {
        const network = opt.register_network orelse return error.InvalidRegisterCertificate;
        const n = network.registers.len;
        if (n == 0 or n > 64 or network.state_values.len != count or network.residual_states.len != count or
            network.residual_state_count == 0 or network.residual_state_count >= count) return error.InvalidRegisterCertificate;
        var reset: u64 = 0;
        for (network.registers, 0..) |reg, i| reset |= @as(u64, @intFromBool(reg.reset)) << @intCast(i);
        if (network.state_values[0] != reset) return error.InvalidRegisterCertificate;
        for (network.state_values, 0..) |value, i| {
            if (value > mask(n) or network.residual_states[i] >= network.residual_state_count) return error.InvalidRegisterCertificate;
            for (0..i) |j| if (network.state_values[j] == value and network.residual_states[j] == network.residual_states[i]) return error.InvalidRegisterCertificate;
        }
        var output_mask: u64 = 0;
        for (network.outputs) |out| {
            const bit = @as(u64, 1) << out.offset;
            if (output_mask & bit != 0) return error.InvalidRegisterCertificate;
            output_mask |= bit;
        }
        if (output_mask != observed or audit.optimized_edges.len != count * env_values.len) return error.InvalidRegisterCertificate;
        for (audit.optimized_edges) |edge| {
            var next: u64 = 0;
            for (network.registers, 0..) |reg, i| next |= (try expression(reg.update, edge.input, network.state_values[edge.from], env_mask, n)) << @intCast(i);
            if (next != network.state_values[edge.target]) return error.InvalidRegisterCertificate;
            for (network.outputs) |out| if (out.expression) |expr| {
                if (try expression(expr, edge.input, network.state_values[edge.from], env_mask, n) != (edge.valuation >> out.offset) & 1) return error.InvalidRegisterCertificate;
            };
        }
    } else if (std.mem.eql(u8, opt.encoding, "word_datapath")) {
        const network = opt.word_network orelse return error.InvalidWordCertificate;
        if (network.words.len == 0 or network.nodes.len == 0 or network.nodes.len > 16384 or network.state_values.len != count) return error.InvalidWordCertificate;
        var bits: u64 = 0;
        for (network.inputs) |input| {
            if (input.width == 0 or input.width > 8 or input.width != input.bit_offsets.len) return error.InvalidWordCertificate;
            for (input.bit_offsets) |offset| {
                try booleanBinding(audit.fields, offset, true);
                const bit = @as(u64, 1) << offset;
                if (bits & bit != 0 or env_mask & bit == 0) return error.InvalidWordCertificate;
                bits |= bit;
            }
        }
        if (bits != env_mask) return error.InvalidWordCertificate;
        var total: usize = 0;
        var reset: u64 = 0;
        for (network.words) |word| {
            if (word.width < 2 or word.width > 8 or word.width != word.bit_offsets.len or total + word.width > 64 or word.reset > mask(word.width)) return error.InvalidWordCertificate;
            reset |= word.reset << @intCast(total);
            total += word.width;
            for (word.bit_offsets) |offset| {
                try booleanBinding(audit.fields, offset, false);
                const bit = @as(u64, 1) << offset;
                if (bits & bit != 0 or occupied & bit == 0) return error.InvalidWordCertificate;
                bits |= bit;
            }
        }
        if (network.state_values[0] != reset or audit.optimized_edges.len != count * env_values.len) return error.InvalidWordCertificate;
        for (network.state_values, 0..) |value, i| {
            if (value > mask(total)) return error.InvalidWordCertificate;
            for (network.state_values[0..i]) |other| if (value == other) return error.InvalidWordCertificate;
        }
        var output_mask: u64 = 0;
        for (network.outputs) |out| {
            const bit = @as(u64, 1) << out.offset;
            if (output_mask & bit != 0 or out.expression >= network.nodes.len or network.nodes[out.expression].width != 1) return error.InvalidWordCertificate;
            output_mask |= bit;
        }
        if (output_mask != observed) return error.InvalidWordCertificate;
        for (network.nodes, 0..) |node, i| {
            if (node.width == 0 or node.width > 8) return error.InvalidWordCertificate;
            for ([_]?usize{ node.lhs, node.rhs, node.other }) |operand| if (operand) |index| {
                if (index >= i) return error.InvalidWordCertificate;
            };
            switch (node.op) {
                .constant, .input, .word => if (node.lhs != null or node.rhs != null or node.other != null) return error.InvalidWordCertificate,
                .copy, .bit_not, .bit => if (node.rhs != null or node.other != null) return error.InvalidWordCertificate,
                .mux => {},
                else => if (node.other != null) return error.InvalidWordCertificate,
            }
            switch (node.op) {
                .constant => if (node.value > mask(node.width)) return error.InvalidWordCertificate,
                .input => if (node.index >= network.inputs.len or network.inputs[node.index].width != node.width) return error.InvalidWordCertificate,
                .word => if (node.index >= network.words.len or network.words[node.index].width != node.width) return error.InvalidWordCertificate,
                .copy, .bit_not => if (node.lhs == null) return error.InvalidWordCertificate,
                .bit => if (node.lhs == null or node.width != 1 or node.index >= network.nodes[node.lhs.?].width) return error.InvalidWordCertificate,
                .mux => if (node.lhs == null or node.rhs == null or node.other == null or network.nodes[node.lhs.?].width != 1 or network.nodes[node.rhs.?].width != node.width or network.nodes[node.other.?].width != node.width) return error.InvalidWordCertificate,
                else => if (node.lhs == null or node.rhs == null or ((node.op == .eq or node.op == .lt or node.op == .le) and node.width != 1)) return error.InvalidWordCertificate,
            }
        }
        for (network.words) |word| if (word.update >= network.nodes.len or network.nodes[word.update].width != word.width) return error.InvalidWordCertificate;
        const computed = try alloc.alloc(u64, network.nodes.len);
        const words = try alloc.alloc(u64, network.words.len);
        for (audit.optimized_edges) |edge| {
            var current = network.state_values[edge.from];
            for (network.words, 0..) |word, i| {
                words[i] = current & mask(word.width);
                current = if (word.width == 64) 0 else current >> @intCast(word.width);
            }
            for (network.nodes, 0..) |node, i| {
                const lhs = if (node.lhs) |index| computed[index] else 0;
                const rhs = if (node.rhs) |index| computed[index] else 0;
                computed[i] = (switch (node.op) {
                    .constant => node.value,
                    .input => extract(edge.input, network.inputs[node.index].bit_offsets),
                    .word => words[node.index],
                    .copy => lhs,
                    .bit_not => ~lhs,
                    .bit => lhs >> @intCast(node.index),
                    .add => lhs +% rhs,
                    .sub => lhs -% rhs,
                    .bit_and => lhs & rhs,
                    .bit_or => lhs | rhs,
                    .bit_xor => lhs ^ rhs,
                    .eq => @as(u64, @intFromBool(lhs == rhs)),
                    .lt => @as(u64, @intFromBool(lhs < rhs)),
                    .le => @as(u64, @intFromBool(lhs <= rhs)),
                    .mux => if (lhs != 0) rhs else computed[node.other.?],
                }) & mask(node.width);
            }
            var next = network.state_values[edge.target];
            for (network.words) |word| {
                if (computed[word.update] != next & mask(word.width)) return error.InvalidWordCertificate;
                next >>= @intCast(word.width);
            }
            for (network.outputs) |out| if (computed[out.expression] != (edge.valuation >> out.offset) & 1) return error.InvalidWordCertificate;
        }
    } else if (!std.mem.eql(u8, opt.encoding, "fsm")) return error.UnknownAuditEncoding;
}

test "audit rejects a quotient that changes observable output" {
    const bytes =
        \\{"fields":[{"name":"q","values":["false","true"],"env":false,"offset":0,"bits":1}],
        \\"states":[0],"edges":[{"from":0,"target":1,"input":0,"valuation":0},{"from":1,"target":1,"input":0,"valuation":0}],
        \\"optimized_edges":[{"from":0,"target":0,"input":0,"valuation":0}],
        \\"optimization":{"partition":[0,0],"optimized_state_count":1,"encoding":"fsm","phase_blocks":[],"pipeline":null,"register_network":null,"word_network":null},
        \\"initial_bdd":{"root":1,"nodes":[]},"transition_bdd":{"root":1,"nodes":[]}}
    ;
    try validate(std.testing.allocator, bytes, &.{"q"});
    const corrupted = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(corrupted);
    const edge = std.mem.indexOf(u8, corrupted, "\"optimized_edges\"").?;
    const value = edge + std.mem.indexOf(u8, corrupted[edge..], "\"valuation\":0").?;
    corrupted[value + "\"valuation\":".len] = '1';
    try std.testing.expectError(error.AuditReductionChangedBehavior, validate(std.testing.allocator, corrupted, &.{"q"}));
}
