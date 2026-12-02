//! @file : src/ppa.zig
//! @brief : Generic Yosys cell-count and gate-depth proxies. No physical PPA claims.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");

/// @type Metrics : Metrics representation used by ppa.
pub const Metrics = struct {
    generic_cells: usize,
    flip_flops: usize,
    logic_depth: usize,
    area_um2: ?f64 = null,
    delay_ns: ?f64 = null,
    power_w: ?f64 = null,

    /// @brief : Compute a deterministic candidate score for the selected policy.
    /// @param[in] self : Current instance; mutable pointers may update its state.
    /// @param[in] objective : Primary proxy to minimize: area or depth.
    /// @return : The computed result on success.
    pub fn score(self: Metrics, objective: []const u8) [3]usize {
        return if (std.mem.eql(u8, objective, "depth"))
            .{ self.logic_depth, self.generic_cells, self.flip_flops }
        else
            .{ self.generic_cells, self.logic_depth, self.flip_flops };
    }

    /// @brief : Check Pareto dominance using generic cell, depth, and register proxies.
    /// @param[in] self : Current instance; mutable pointers may update its state.
    /// @param[in] other : Other used by this operation.
    /// @return : True when the documented condition holds; false otherwise.
    pub fn dominates(self: Metrics, other: Metrics) bool {
        return self.generic_cells <= other.generic_cells and self.logic_depth <= other.logic_depth and
            self.flip_flops <= other.flip_flops and (self.generic_cells < other.generic_cells or
            self.logic_depth < other.logic_depth or self.flip_flops < other.flip_flops);
    }
};

/// @type Cell : Cell representation used by ppa.
const Cell = struct {
    type: []const u8,
    port_directions: std.json.ArrayHashMap([]const u8),
    connections: std.json.ArrayHashMap([]const std.json.Value),
};
/// @type Module : Module representation used by ppa.
const Module = struct { cells: std.json.ArrayHashMap(Cell) };
/// @type Design : Design representation used by ppa.
const Design = struct { modules: std.json.ArrayHashMap(Module) };

/// @type Graph : Graph representation used by ppa.
const Graph = struct {
    cells: []const Cell,
    sequential: []bool,
    depths: []usize,
    visiting: []bool,
    drivers: std.AutoHashMap(i64, usize),

    /// @brief : Compute combinational depth, stopping at sequential cells.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] index : Index used by this operation.
    /// @return : The computed result on success.
    /// @error : CombinationalLoop, MissingPortConnection. Propagates allocation and
    /// called-operation failures.
    fn depth(self: *Graph, index: usize) anyerror!usize {
        if (self.sequential[index]) return 0;
        if (self.depths[index] != 0) return self.depths[index];
        if (self.visiting[index]) return error.CombinationalLoop;
        self.visiting[index] = true;
        const cell = self.cells[index];
        var longest: usize = 0;
        for (cell.port_directions.map.keys(), cell.port_directions.map.values()) |port, direction| {
            if (!std.mem.eql(u8, direction, "input")) continue;
            const bits = cell.connections.map.get(port) orelse return error.MissingPortConnection;
            for (bits) |bit| if (bit == .integer) {
                if (self.drivers.get(bit.integer)) |driver| longest = @max(longest, try self.depth(driver));
            };
        }
        self.visiting[index] = false;
        self.depths[index] = longest + 1;
        return longest + 1;
    }
};

/// @brief : Measure generic cell counts and gate depth from a Yosys JSON netlist.
/// @param[in] a : Allocator owning newly created data.
/// @param[in] bytes : Serialized input bytes.
/// @param[in] module : Generated SystemVerilog module name.
/// @return : The computed result on success.
/// @error : MissingNetlistModule, MissingPortConnection. Propagates allocation and called-operation
/// failures.
pub fn measure(a: std.mem.Allocator, bytes: []const u8, module: []const u8) !Metrics {
    const document = try std.json.parseFromSlice(Design, a, bytes, .{ .ignore_unknown_fields = true });
    defer document.deinit();
    const design = document.value.modules.map.get(module) orelse return error.MissingNetlistModule;
    const cells = design.cells.map.values();
    var graph = Graph{
        .cells = cells,
        .sequential = try a.alloc(bool, cells.len),
        .depths = try a.alloc(usize, cells.len),
        .visiting = try a.alloc(bool, cells.len),
        .drivers = std.AutoHashMap(i64, usize).init(a),
    };
    defer a.free(graph.sequential);
    defer a.free(graph.depths);
    defer a.free(graph.visiting);
    defer graph.drivers.deinit();
    @memset(graph.depths, 0);
    @memset(graph.visiting, false);
    var metrics = Metrics{ .generic_cells = cells.len, .flip_flops = 0, .logic_depth = 0 };
    for (cells, 0..) |cell, index| {
        const upper = try std.ascii.allocUpperString(a, cell.type);
        defer a.free(upper);
        graph.sequential[index] = std.mem.indexOf(u8, upper, "DFF") != null or std.mem.indexOf(u8, upper, "LATCH") != null;
        if (graph.sequential[index]) metrics.flip_flops += 1;
        for (cell.port_directions.map.keys(), cell.port_directions.map.values()) |port, direction| {
            if (!std.mem.eql(u8, direction, "output")) continue;
            const bits = cell.connections.map.get(port) orelse return error.MissingPortConnection;
            for (bits) |bit| if (bit == .integer) {
                try graph.drivers.put(bit.integer, index);
            };
        }
    }
    for (0..cells.len) |index| metrics.logic_depth = @max(metrics.logic_depth, try graph.depth(index));
    return metrics;
}

test "sequential feedback ends a three-gate path; combinational feedback fails" {
    const a = std.testing.allocator;
    const json =
        \\{"modules":{"Top":{"cells":{
        \\"ff":{"type":"$_DFF_P_","port_directions":{"D":"input","Q":"output"},"connections":{"D":[7],"Q":[4]}},
        \\"g1":{"type":"$_AND_","port_directions":{"A":"input","Y":"output"},"connections":{"A":[4],"Y":[5]}},
        \\"g2":{"type":"$_XOR_","port_directions":{"A":"input","Y":"output"},"connections":{"A":[5],"Y":[6]}},
        \\"g3":{"type":"$_OR_","port_directions":{"A":"input","Y":"output"},"connections":{"A":[6],"Y":[7]}}
        \\}}}}
    ;
    const metrics = try measure(a, json, "Top");
    try std.testing.expectEqual(@as(usize, 4), metrics.generic_cells);
    try std.testing.expectEqual(@as(usize, 1), metrics.flip_flops);
    try std.testing.expectEqual(@as(usize, 3), metrics.logic_depth);
    const cyclic = try a.dupe(u8, json);
    defer a.free(cyclic);
    const at = std.mem.indexOf(u8, cyclic, "\"A\":[4]").?;
    cyclic[at + 5] = '7';
    try std.testing.expectError(error.CombinationalLoop, measure(a, cyclic, "Top"));
    const empty = try measure(a, "{\"modules\":{\"Top\":{\"cells\":{}}}}", "Top");
    try std.testing.expectEqual(@as(usize, 0), empty.logic_depth);
}
