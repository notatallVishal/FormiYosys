//! @file : src/sva_semantics.zig
//! @brief : Source expression/dependency graph retained alongside the GR(1) lowering.
//! Child IDs precede parents. Operators and temporal bounds are preserved rather
//! than interpreted as guaranteed hardware structures.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
/// @type Signal : Signal representation used by sva semantics.
pub const Signal = struct { name: []const u8, width: usize, input: bool, local: bool, bit: bool, vector: bool, helper: bool, bits: []const []const u8 };
/// @type Expr : Expr representation used by sva semantics.
pub const Expr = struct { op: []const u8, lhs: ?usize = null, rhs: ?usize = null, low: usize = 0, high: ?usize = 0, width: ?usize = null };
/// @type Property : Property representation used by sva semantics.
pub const Property = struct { root: usize, assumption: bool, initial: bool };
/// @type Graph : Graph representation used by sva semantics.
pub const Graph = struct { format_version: u32 = 1, signals: []const Signal, nodes: []const Expr, properties: []const Property };

/// @brief : Check the supplied representation without changing its semantics.
/// @param[in] graph : Expression or dependency graph to inspect.
/// @return : Completes the operation on success.
/// @error : InvalidSemanticGraph. Propagates allocation and called-operation failures.
pub fn validate(graph: Graph) !void {
    if (graph.format_version != 1 or graph.nodes.len > 16384 or graph.signals.len > 128) return error.InvalidSemanticGraph;
    for (graph.nodes, 0..) |expr, index| {
        if (expr.op.len == 0) return error.InvalidSemanticGraph;
        if (expr.lhs) |id| if (id >= index) return error.InvalidSemanticGraph;
        if (expr.rhs) |id| if (id >= index) return error.InvalidSemanticGraph;
        if (expr.width) |width| if (width == 0 or width > 32) return error.InvalidSemanticGraph;
    }
    for (graph.properties) |property| if (property.root >= graph.nodes.len) return error.InvalidSemanticGraph;
    for (graph.signals, 0..) |signal, index| {
        if (signal.name.len == 0 or signal.width == 0 or signal.width > 8 or signal.bits.len != signal.width) return error.InvalidSemanticGraph;
        for (graph.signals[0..index]) |previous| if (std.mem.eql(u8, previous.name, signal.name)) return error.InvalidSemanticGraph;
    }
}
