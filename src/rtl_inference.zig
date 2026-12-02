//! @file : src/rtl_inference.zig
//! @brief : Infer RTL structure from one selected deterministic Spectra controller.
//! This pass runs once during Spectra-to-SV conversion, before PPA evaluation.
//! The source graph proposes structures; controller equivalence decides whether
//! they may replace the FSM. No technology-dependent selection runs here.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;
pub const SourceSemantics = @import("sva_semantics.zig");
const semantics = SourceSemantics;
pub const RegisterInference = @import("register_inference.zig");
pub const StructureLibrary = @import("inference_library.zig");
pub const SpatialInference = @import("spatial_inference.zig");
pub const WordIR = StructureLibrary.Words;

/// @type Edge : Edge representation used by rtl inference.
pub const Edge = struct { from: usize, input: u64, target: usize, valuation: u64 };
/// @type Mode : Mode representation used by rtl inference.
pub const Mode = enum { none, minimize, counter };
// Original packed words may be flattened into nonadjacent BDD valuation bits.
// bit_offsets[i] identifies the valuation bit for original word bit i (LSB first).
// These hints describe grouping, not a register update or an arithmetic operation.
/// @type PackedGroup : Packed group representation used by rtl inference.
pub const PackedGroup = struct { name: []const u8, width: usize, bit_offsets: []const u6 };
/// @type SignalBinding : Signal binding representation used by rtl inference.
pub const SignalBinding = struct { name: []const u8, input: bool, bit_offsets: []const u6 };
/// @type ControllerField : Controller field representation used by rtl inference.
pub const ControllerField = struct { name: []const u8, offset: u6, width: u6, input: bool, boolean: bool };
/// @type TemporalRelation : Temporal relation representation used by rtl inference.
pub const TemporalRelation = struct {
    property_index: usize,
    source: []const u8,
    target: []const u8,
    min_samples: usize,
    max_samples: ?usize,
    assumption: bool,
    owner: enum { design, environment, unknown },
};
/// @type Hints : Hints representation used by rtl inference.
pub const Hints = struct {
    packed_groups: []const PackedGroup = &.{},
    semantic_graph: ?semantics.Graph = null,
    signal_bindings: []const SignalBinding = &.{},
    environment_mask: u64 = 0,
    boolean_mask: u64 = 0,
};
/// @type Pipeline : Pipeline representation used by rtl inference.
pub const Pipeline = struct {
    source: []const u8,
    target: []const u8,
    stages: usize,
    input_offset: u6,
    output_offset: u6,
    state_values: []const u64,
};
// Only the supported scalar delayed-obligation family is canonicalized here.
// Names, BDD offsets, state IDs, and proof results are instance data, never keys.
/// @type TemplateKey : Template key representation used by rtl inference.
pub const TemplateKey = struct {
    relationship: enum { delayed_obligation } = .delayed_obligation,
    samples: usize,
    input_width: u8 = 1,
    output_width: u8 = 1,
};
/// @type Template : Template representation used by rtl inference.
pub const Template = struct {
    key: TemplateKey,
    // null means the bound input; an index means an old register-stage value.
    next_sources: []const ?usize,
    output_stage: usize,
};
/// @type CacheDocument : Cache document representation used by rtl inference.
pub const CacheDocument = struct { format_version: u32 = 1, templates: []const Template, library_version: u32 = 1, structures: []const StructureLibrary.Structure = &.{}, word_library_version: u32 = 1, word_templates: []const WordIR.Template = &.{} };
/// @type CacheStats : Cache stats representation used by rtl inference.
pub const CacheStats = struct { hits: usize = 0, misses: usize = 0, entries: usize = 0, validations: usize = 0, library_hits: usize = 0, library_misses: usize = 0, library_entries: usize = 0, library_validations: usize = 0, word_hits: usize = 0, word_misses: usize = 0, word_entries: usize = 0, word_validations: usize = 0 };
/// @type TemplateCache : Template cache representation used by rtl inference.
pub const TemplateCache = struct {
    library: StructureLibrary.StructureCache = .{},
    words: WordIR.Cache = .{},
    entries: List(Template) = List(Template).init(A),
    hits: usize = 0,
    misses: usize = 0,
    validations: usize = 0,

    /// @brief : Find or create a normalized delay-line template.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] samples : Samples used by this operation.
    /// @return : The computed result on success.
    /// @error : InvalidTemplateShape. Propagates allocation and called-operation failures.
    pub fn getDelay(self: *TemplateCache, samples: usize) !Template {
        if (samples == 0 or samples > 16) return error.InvalidTemplateShape;
        const key = TemplateKey{ .samples = samples };
        for (self.entries.items) |entry| if (std.meta.eql(entry.key, key)) {
            self.hits += 1;
            return entry;
        };
        const structure = try self.library.get(.{ .kind = .delay_line, .stages = samples });
        const sources = try A.alloc(?usize, samples);
        for (structure.updates, 0..) |update, i| sources[i] = if (update.then_value.kind == .input) null else update.then_value.index;
        const template = Template{ .key = key, .next_sources = sources, .output_stage = samples - 1 };
        try self.entries.append(template);
        self.misses += 1;
        return template;
    }

    /// @brief : Export only normalized reusable template definitions.
    /// @param[in] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    pub fn snapshot(self: *const TemplateCache) CacheDocument {
        return .{ .templates = self.entries.items, .structures = self.library.entries.items, .word_templates = self.words.entries.items };
    }

    /// @brief : Validate and load a persisted template-cache document.
    /// @param[in] document : Document used by this operation.
    /// @return : The computed result on success.
    /// @error : InvalidTemplateCache. Propagates allocation and called-operation failures.
    pub fn fromDocument(document: CacheDocument) !TemplateCache {
        if (document.format_version != 1 or document.library_version != 1 or document.word_library_version != 1 or document.templates.len > 16) return error.InvalidTemplateCache;
        var result = TemplateCache{};
        result.library = try StructureLibrary.StructureCache.fromEntries(document.structures);
        result.words = try WordIR.Cache.fromEntries(document.word_templates);
        for (document.templates) |template| {
            const n = template.key.samples;
            if (n == 0 or n > 16 or template.key.input_width != 1 or template.key.output_width != 1 or template.next_sources.len != n or template.output_stage != n - 1) return error.InvalidTemplateCache;
            for (template.next_sources, 0..) |source, i| {
                const expected: ?usize = if (i == 0) null else i - 1;
                if (source != expected) return error.InvalidTemplateCache;
            }
            for (result.entries.items) |previous| if (std.meta.eql(previous.key, template.key)) return error.InvalidTemplateCache;
            // Own the template arrays independently of the parser's lifetime.
            try result.entries.append(.{ .key = template.key, .next_sources = try A.dupe(?usize, template.next_sources), .output_stage = template.output_stage });
        }
        return result;
    }

    /// @brief : Read cache lookup and validation counters.
    /// @param[in] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    fn stats(self: *const TemplateCache) CacheStats {
        return .{ .hits = self.hits, .misses = self.misses, .entries = self.entries.items.len, .validations = self.validations, .library_hits = self.library.hits, .library_misses = self.library.misses, .library_entries = self.library.entries.items.len, .library_validations = self.library.validations, .word_hits = self.words.hits, .word_misses = self.words.misses, .word_entries = self.words.entries.items.len, .word_validations = self.words.validations };
    }
};
/// @type Result : Result representation used by rtl inference.
pub const Result = struct {
    states: List(u64),
    edges: List(Edge),
    partition: []const usize,
    phase_blocks: []const usize,
    hints: Hints,
    pipeline: ?Pipeline = null,
    cache_stats: CacheStats = .{},
    temporal_relations: []const TemporalRelation = &.{},
    register_network: ?RegisterInference.Network = null,
    word_network: ?WordIR.Network = null,
};

// Spatial resolution preserves source words even when their controller bits are
// nonadjacent. Grouping is a hint, never evidence of an arithmetic recurrence.
/// @brief : Bind source signals to controller bits while preserving ownership.
/// @param[in] semantic_graph : Semantic graph used by this operation.
/// @param[in] fields : Controller variable domains and encoded offsets.
/// @param[in] packed_groups : Packed groups used by this operation.
/// @return : The computed result on success.
/// @error : InvalidSpatialBinding. Propagates allocation and called-operation failures.
pub fn resolveSpatial(semantic_graph: ?semantics.Graph, fields: []const ControllerField, packed_groups: []const PackedGroup) !Hints {
    var occupied: u64 = 0;
    var environment: u64 = 0;
    var booleans: u64 = 0;
    for (fields, 0..) |field, i| {
        if (field.width == 0 or @as(usize, field.offset) + field.width > 64) return error.InvalidSpatialBinding;
        const mask = ((@as(u64, 1) << field.width) - 1) << field.offset;
        if (occupied & mask != 0) return error.InvalidSpatialBinding;
        for (fields[0..i]) |previous| if (std.mem.eql(u8, previous.name, field.name)) return error.InvalidSpatialBinding;
        occupied |= mask;
        if (field.input) environment |= mask;
        if (field.boolean and field.width == 1) booleans |= mask;
    }
    var groups = List(PackedGroup).init(A);
    try groups.appendSlice(packed_groups);
    var bindings = List(SignalBinding).init(A);
    if (semantic_graph) |graph| {
        try semantics.validate(graph);
        for (graph.signals) |signal| {
            const offsets = try A.alloc(u6, signal.bits.len);
            var found: usize = 0;
            for (signal.bits, 0..) |name, bit| {
                for (fields) |field| if (std.mem.eql(u8, name, field.name)) {
                    if (field.width != 1 or !field.boolean or field.input != signal.input) return error.InvalidSpatialBinding;
                    offsets[bit] = field.offset;
                    found += 1;
                    break;
                };
            }
            // A monitor optimized out of the export has no invented binding.
            if (found != offsets.len) continue;
            try bindings.append(.{ .name = signal.name, .input = signal.input, .bit_offsets = offsets });
            if (signal.vector) {
                var existing = false;
                for (groups.items) |group| if (std.mem.eql(u8, group.name, signal.name)) {
                    if (group.width != signal.width or !std.mem.eql(u6, group.bit_offsets, offsets)) return error.InvalidSpatialBinding;
                    existing = true;
                };
                if (!existing) try groups.append(.{ .name = signal.name, .width = signal.width, .bit_offsets = offsets });
            }
        }
    }
    for (groups.items) |group| {
        var owner: ?bool = null;
        for (group.bit_offsets) |offset| {
            var found = false;
            for (fields) |field| if (field.offset == offset and field.width == 1 and field.boolean) {
                if (owner) |input| if (input != field.input) return error.InvalidSpatialBinding;
                owner = field.input;
                found = true;
                break;
            };
            if (!found) return error.InvalidSpatialBinding;
        }
    }
    const hints = Hints{ .semantic_graph = semantic_graph, .packed_groups = try groups.toOwnedSlice(), .signal_bindings = try bindings.toOwnedSlice(), .environment_mask = environment, .boolean_mask = booleans };
    try validateHints(hints);
    return hints;
}

// Preserve temporal windows and ownership. A loose obligation is not silently
// converted into a fixed-latency pipeline, nor an input wait into a design choice.
/// @brief : Extract supported temporal offsets and obligation windows.
/// @param[in] graph : Expression or dependency graph to inspect.
/// @return : The computed result on success.
/// @error : InvalidSemanticGraph. Propagates allocation and called-operation failures.
pub fn resolveTemporal(graph: semantics.Graph) ![]const TemporalRelation {
    try semantics.validate(graph);
    var relations = List(TemporalRelation).init(A);
    for (graph.properties, 0..) |property, index| {
        if (property.initial) continue;
        var root = graph.nodes[property.root];
        while (std.mem.eql(u8, root.op, "@property") and root.lhs != null) root = graph.nodes[root.lhs.?];
        const nonoverlap = std.mem.eql(u8, root.op, "|=>");
        if (!nonoverlap and !std.mem.eql(u8, root.op, "|->")) continue;
        const antecedent = graph.nodes[root.lhs orelse continue];
        var consequent = graph.nodes[root.rhs orelse continue];
        if (antecedent.lhs != null or antecedent.rhs != null) continue;
        var low: usize = 0;
        var high: ?usize = 0;
        if (std.mem.eql(u8, consequent.op, "##")) {
            const prefix = graph.nodes[consequent.lhs orelse continue];
            if (!std.mem.eql(u8, prefix.op, "1") or prefix.lhs != null or prefix.rhs != null) continue;
            low = consequent.low;
            high = consequent.high;
            consequent = graph.nodes[consequent.rhs orelse continue];
        } else if (std.mem.eql(u8, consequent.op, "nexttime") or std.mem.eql(u8, consequent.op, "s_nexttime")) {
            // Only fixed nexttime counts share this relationship family.
            if (consequent.high == null or consequent.high.? != consequent.low) continue;
            low = consequent.low;
            high = consequent.high;
            consequent = graph.nodes[consequent.lhs orelse continue];
        }
        if (consequent.lhs != null or consequent.rhs != null) continue;
        if (high) |bound| if (bound < low) return error.InvalidSemanticGraph;
        if (nonoverlap) {
            low = std.math.add(usize, low, 1) catch return error.InvalidSemanticGraph;
            if (high) |bound| high = std.math.add(usize, bound, 1) catch return error.InvalidSemanticGraph;
        }
        var relation = TemporalRelation{ .property_index = index, .source = antecedent.op, .target = consequent.op, .min_samples = low, .max_samples = high, .assumption = property.assumption, .owner = .unknown };
        for (graph.signals) |signal| if (std.mem.eql(u8, signal.name, consequent.op)) {
            relation.owner = if (signal.input) .environment else .design;
            break;
        };
        try relations.append(relation);
    }
    return relations.toOwnedSlice();
}

// State 0 is BOOT; states[i] holds the valuation associated with state i + 1.
// Edges must be sorted by source, then input, with at most one edge per input.
// output_mask includes every materialized output and internal signal.
// Results use the converter's process-lifetime page allocator.
/// @brief : Recover hardware structure only when controller behavior is preserved.
/// @param[in] states : Reachable controller-state valuations.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] output_mask : Encoded system-owned output bits.
/// @param[in] has_environment : Has environment used by this operation.
/// @param[in] mode : Requested synthesis or reset mode.
/// @param[in] hints : Hints used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
pub fn infer(states: List(u64), edges: List(Edge), output_mask: u64, has_environment: bool, mode: Mode, hints: Hints) !Result {
    var cache = TemplateCache{};
    return inferWithCache(states, edges, output_mask, has_environment, mode, hints, &cache);
}

/// @brief : Infer equivalent hardware using revalidated structural templates.
/// @param[in] states : Reachable controller-state valuations.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] output_mask : Encoded system-owned output bits.
/// @param[in] has_environment : Has environment used by this operation.
/// @param[in] mode : Requested synthesis or reset mode.
/// @param[in] hints : Hints used by this operation.
/// @param[in,out] cache : Reusable structural templates; every binding remains validated.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
pub fn inferWithCache(states: List(u64), edges: List(Edge), output_mask: u64, has_environment: bool, mode: Mode, hints: Hints, cache: *TemplateCache) !Result {
    try cache.library.seed();
    try validateHints(hints);
    const temporal = if (hints.semantic_graph) |source| try resolveTemporal(source) else &.{};
    var graph = Graph{ .states = states, .edges = edges, .partition = try A.alloc(usize, states.items.len + 1) };
    for (graph.partition, 0..) |*block, i| block.* = i;
    if (mode != .none) graph = try minimize(states, edges, output_mask);
    const phases = if (mode == .counter) try cycleOrder(graph.states.items.len + 1, graph.edges.items, has_environment) else &.{};
    const pipeline = if (mode == .counter and phases.len == 0) try inferTemporal(graph, output_mask, hints, temporal, cache) else null;
    const word_network = if (mode == .counter and phases.len == 0 and pipeline == null and (output_mask | hints.environment_mask) & ~hints.boolean_mask == 0)
        try SpatialInference.infer(graph.states.items, graph.edges.items, hints.environment_mask, output_mask, hints.packed_groups, hints.signal_bindings, &cache.words)
    else
        null;
    const network = if (mode == .counter and phases.len == 0 and pipeline == null and word_network == null and (output_mask | hints.environment_mask) & ~hints.boolean_mask == 0)
        try RegisterInference.inferWithCache(graph.states.items, graph.edges.items, hints.environment_mask, output_mask, &cache.library)
    else
        null;
    return .{ .states = graph.states, .edges = graph.edges, .partition = graph.partition, .phase_blocks = phases, .hints = hints, .pipeline = pipeline, .cache_stats = cache.stats(), .temporal_relations = temporal, .register_network = network, .word_network = word_network };
}

/// @brief : Reject inconsistent source-to-controller inference bindings.
/// @param[in] hints : Hints used by this operation.
/// @return : Completes the operation on success.
/// @error : InvalidInferenceHints. Propagates allocation and called-operation failures.
fn validateHints(hints: Hints) !void {
    if (hints.semantic_graph) |graph| try semantics.validate(graph);
    var used_bits: u64 = 0;
    for (hints.packed_groups, 0..) |group, index| {
        if (group.name.len == 0 or group.width == 0 or group.width > 64 or group.width != group.bit_offsets.len) return error.InvalidInferenceHints;
        for (hints.packed_groups[0..index]) |previous| {
            if (std.mem.eql(u8, group.name, previous.name)) return error.InvalidInferenceHints;
        }
        for (group.bit_offsets) |offset| {
            const bit = @as(u64, 1) << offset;
            if (used_bits & bit != 0) return error.InvalidInferenceHints;
            used_bits |= bit;
        }
    }
}

/// @brief : Find the controller binding for a source signal.
/// @param[in] hints : Hints used by this operation.
/// @param[in] name : Identifier to look up or render.
/// @return : The computed result on success; optional results may be null.
fn binding(hints: Hints, name: []const u8) ?SignalBinding {
    for (hints.signal_bindings) |signal| if (std.mem.eql(u8, signal.name, name)) return signal;
    return null;
}

// A delayed implication is only a proposal: constant-high outputs satisfy the
// same property but will fail the exact controller-equivalence check below.
/// @brief : Propose and verify delay structures from temporal relationships.
/// @param[in] graph : Expression or dependency graph to inspect.
/// @param[in] output_mask : Encoded system-owned output bits.
/// @param[in] hints : Hints used by this operation.
/// @param[in] relations : Relations used by this operation.
/// @param[in,out] cache : Reusable structural templates; every binding remains validated.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
fn inferTemporal(graph: Graph, output_mask: u64, hints: Hints, relations: []const TemporalRelation, cache: *TemplateCache) !?Pipeline {
    for (relations) |relation| {
        if (relation.assumption or relation.max_samples == null or relation.min_samples != relation.max_samples.?) continue;
        const stages = relation.min_samples;
        if (stages == 0 or stages > 16) continue;
        const input = binding(hints, relation.source) orelse continue;
        const output = binding(hints, relation.target) orelse continue;
        if (!input.input or output.input or input.bit_offsets.len != 1 or output.bit_offsets.len != 1) continue;
        const input_offset = input.bit_offsets[0];
        const output_offset = output.bit_offsets[0];
        // Scalar delay recognition requires one input and one materialized output.
        // Never silently drop other ports/internal signals or input restrictions.
        if (hints.environment_mask != @as(u64, 1) << input_offset or output_mask != @as(u64, 1) << output_offset) continue;
        const template = try cache.getDelay(stages);
        cache.validations += 1;
        cache.library.validations += 1;
        if (try pipelineMapping(graph, template, input_offset, output_offset)) |values| return .{
            .source = input.name,
            .target = output.name,
            .stages = stages,
            .input_offset = input_offset,
            .output_offset = output_offset,
            .state_values = values,
        };
    }
    return null;
}

/// @brief : Check a delay-template state mapping against every transition.
/// @param[in] graph : Expression or dependency graph to inspect.
/// @param[in] template : Template used by this operation.
/// @param[in] input_offset : Input offset used by this operation.
/// @param[in] output_offset : Output offset used by this operation.
/// @return : The computed result on success; optional results may be null.
/// @error : Propagates allocation and called-operation failures.
fn pipelineMapping(graph: Graph, template: Template, input_offset: u6, output_offset: u6) !?[]const u64 {
    const n = graph.states.items.len + 1;
    const values = try A.alloc(u64, n);
    @memset(values, std.math.maxInt(u64));
    values[0] = 0; // Match the converter's BOOT reset state, not an assumed reset.
    var queue = List(usize).init(A);
    try queue.append(0);
    var at: usize = 0;
    while (at < queue.items.len) : (at += 1) {
        const state = queue.items[at];
        var inputs: u2 = 0;
        for (graph.edges.items) |edge| {
            if (edge.from != state) continue;
            const input = (edge.input >> input_offset) & 1;
            inputs |= @as(u2, 1) << @intCast(input);
            if ((edge.valuation >> output_offset) & 1 != (values[state] >> @intCast(template.output_stage)) & 1) return null;
            var next: u64 = 0;
            for (template.next_sources, 0..) |source, stage| {
                const bit = if (source) |index| (values[state] >> @intCast(index)) & 1 else input;
                next |= bit << @intCast(stage);
            }
            if (values[edge.target] == std.math.maxInt(u64)) {
                values[edge.target] = next;
                try queue.append(edge.target);
            } else if (values[edge.target] != next) return null;
        }
        // Partial controllers require explicit assumption/domain handling; keep FSM.
        if (inputs != 3) return null;
    }
    if (queue.items.len != n) return null;
    return values;
}

/// @type Graph : Graph representation used by rtl inference.
const Graph = struct { states: List(u64), edges: List(Edge), partition: []usize };
// Refine the complete observable transition signature, including missing edges.
/// @brief : Compute an observable-behavior-preserving controller quotient.
/// @param[in] states : Reachable controller-state valuations.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] output_mask : Encoded system-owned output bits.
/// @return : The computed result on success.
/// @error : EnumerationLimit. Propagates allocation and called-operation failures.
fn minimize(states: List(u64), edges: List(Edge), output_mask: u64) !Graph {
    const n = states.items.len + 1;
    var offsets = try A.alloc(usize, n + 1);
    var pos: usize = 0;
    for (0..n) |i| {
        offsets[i] = pos;
        while (pos < edges.items.len and edges.items[pos].from == i) : (pos += 1) {}
    }
    offsets[n] = pos;
    var partition = try A.alloc(usize, n);
    @memset(partition, 0);
    var comparisons: usize = 0;
    while (true) {
        var next = try A.alloc(usize, n);
        var representatives = List(usize).init(A);
        for (0..n) |i| {
            var found: ?usize = null;
            for (representatives.items, 0..) |r, block| {
                if (offsets[i + 1] - offsets[i] != offsets[r + 1] - offsets[r]) continue;
                var equal = true;
                for (edges.items[offsets[i]..offsets[i + 1]], edges.items[offsets[r]..offsets[r + 1]]) |a, b| {
                    comparisons += 1;
                    if (comparisons > 10_000_000) return error.EnumerationLimit;
                    if (a.input != b.input or (a.valuation & output_mask) != (b.valuation & output_mask) or partition[a.target] != partition[b.target]) {
                        equal = false;
                        break;
                    }
                }
                if (equal) {
                    found = block;
                    break;
                }
            }
            if (found) |block| next[i] = block else {
                next[i] = representatives.items.len;
                try representatives.append(i);
            }
        }
        const stable = std.mem.eql(usize, partition, next);
        partition = next;
        if (!stable) continue;
        var result = Graph{ .states = List(u64).init(A), .edges = List(Edge).init(A), .partition = partition };
        for (representatives.items, 0..) |r, block| {
            if (block != 0) try result.states.append(states.items[r - 1]);
            for (edges.items[offsets[r]..offsets[r + 1]]) |e| try result.edges.append(.{ .from = block, .input = e.input, .target = partition[e.target], .valuation = e.valuation });
        }
        return result;
    }
}
/// @brief : Recognize a complete unconditional power-of-two controller cycle.
/// @param[in] n : Expression node or requested element count.
/// @param[in] edges : Deterministic controller transitions.
/// @param[in] has_environment : Has environment used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn cycleOrder(n: usize, edges: []const Edge, has_environment: bool) ![]const usize {
    if (has_environment or n < 2 or !std.math.isPowerOfTwo(n) or edges.len != n) return &.{};
    const order = try A.alloc(usize, n);
    const seen = try A.alloc(bool, n);
    @memset(seen, false);
    var state: usize = 0;
    for (0..n) |i| {
        if (seen[state] or edges[state].from != state or edges[state].input != 0) return &.{};
        seen[state] = true;
        order[i] = state;
        state = edges[state].target;
    }
    return if (state == 0) order else &.{};
}
