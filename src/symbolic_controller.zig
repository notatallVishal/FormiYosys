//! @file : src/symbolic_controller.zig
//! @brief : Bounded symbolic Skolem extraction and certificate checking without state enumeration.
//! @author : vishal.
//! @see spectra_to_sv.zig, controller_audit.zig

const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;

/// @brief : Supply natural variable ranks when no backend order is specified.
/// @return : The checked result, or an error when the operation cannot complete.
fn identity() [128]u8 {
    var ranks: [128]u8 = undefined;
    for (&ranks, 0..) |*rank, i| rank.* = @intCast(i);
    return ranks;
}

/// @type Node : Canonical Boolean decision node; IDs zero and one are terminals.
pub const Node = struct { variable: u7, low: usize, high: usize };
/// @type Triple : Memoized if-then-else operands.
const Triple = struct { condition: usize, yes: usize, no: usize };
/// @type default_node_budget : Default maximum number of symbolic decision nodes.
pub const default_node_budget: usize = 500_000;
/// @type Certificate : Source relations and chosen functions sharing a canonical node table.
pub const Certificate = struct {
    bits: usize,
    environment: u64,
    order: []const u7 = &.{},
    nodes: []const Node,
    initial: usize,
    transition: usize,
    initial_functions: []const usize,
    transition_functions: []const usize,
};

/// @type Manager : Reduced ordered BDD operations with an explicit node budget.
pub const Manager = struct {
    node_budget: usize = default_node_budget,
    ranks: [128]u8 = identity(),
    nodes: List(Node) = List(Node).init(A),
    unique: std.AutoHashMap(Node, usize) = std.AutoHashMap(Node, usize).init(A),
    cache: std.AutoHashMap(Triple, usize) = std.AutoHashMap(Triple, usize).init(A),

    /// @brief : Release the canonical node tables and operation cache.
    /// @param[in,out] self : Manager whose owned storage is released.
    /// @return : Completes without retaining symbolic storage.
    pub fn deinit(self: *Manager) void {
        self.nodes.deinit();
        self.unique.deinit();
        self.cache.deinit();
    }

    /// @brief : Intern a reduced node, preserving variable order.
    /// @param[in] self : Self used by this operation.
    /// @param[in] variable : Variable used by this operation.
    /// @param[in] low : Low used by this operation.
    /// @param[in] high : High used by this operation.
    /// @return : The checked result, or an error when the operation cannot complete.
    pub fn node(self: *Manager, variable: u7, low: usize, high: usize) anyerror!usize {
        if (low == high) return low;
        if (self.unique.get(.{ .variable = variable, .low = low, .high = high })) |id| return id;
        if (self.nodes.items.len >= self.node_budget) return error.SymbolicNodeBudgetExceeded;
        for ([_]usize{ low, high }) |child| if (child > 1 and self.ranks[self.nodes.items[child - 2].variable] <= self.ranks[variable]) return error.UnorderedSymbolicNode;
        const n = Node{ .variable = variable, .low = low, .high = high };
        const id = self.nodes.items.len + 2;
        try self.nodes.append(n);
        try self.unique.put(n, id);
        return id;
    }

    /// @brief : Compute a canonical Boolean if-then-else.
    /// @param[in] self : Self used by this operation.
    /// @param[in] condition : Condition used by this operation.
    /// @param[in] yes : Yes used by this operation.
    /// @param[in] no : No used by this operation.
    /// @return : The checked result, or an error when the operation cannot complete.
    pub fn ite(self: *Manager, condition: usize, yes: usize, no: usize) anyerror!usize {
        if (condition == 0) return no;
        if (condition == 1 or yes == no) return yes;
        if (yes == 1 and no == 0) return condition;
        const key = Triple{ .condition = condition, .yes = yes, .no = no };
        if (self.cache.get(key)) |id| return id;
        var top: u7 = 0;
        var rank: u8 = 128;
        for ([_]usize{ condition, yes, no }) |id| if (id > 1) {
            const variable = self.nodes.items[id - 2].variable;
            if (self.ranks[variable] < rank) { top = variable; rank = self.ranks[variable]; }
        };
        var low = [_]usize{ condition, yes, no };
        var high = low;
        for (low, 0..) |id, i| if (id > 1 and self.nodes.items[id - 2].variable == top) {
            low[i] = self.nodes.items[id - 2].low;
            high[i] = self.nodes.items[id - 2].high;
        };
        const lo = try self.ite(low[0], low[1], low[2]);
        const hi = try self.ite(high[0], high[1], high[2]);
        const result = try self.node(@intCast(top), lo, hi);
        try self.cache.put(key, result);
        return result;
    }

    /// @brief : Existentially quantify variables using a per-operation memo.
    /// @param[in] self : Self used by this operation.
    /// @param[in] root : Root used by this operation.
    /// @param[in] variables : Variables used by this operation.
    /// @return : The checked result, or an error when the operation cannot complete.
    pub fn exists(self: *Manager, root: usize, variables: u128) !usize {
        var memo = std.AutoHashMap(usize, usize).init(A);
        defer memo.deinit();
        return self.quantify(root, variables, &memo);
    }

    /// @brief : Recursively quantify a fixed variable set.
    /// @param[in] self : Self used by this operation.
    /// @param[in] root : Root used by this operation.
    /// @param[in] variables : Variables used by this operation.
    /// @param[in] memo : Memo used by this operation.
    /// @return : The checked result, or an error when the operation cannot complete.
    fn quantify(self: *Manager, root: usize, variables: u128, memo: *std.AutoHashMap(usize, usize)) anyerror!usize {
        if (root < 2) return root;
        if (memo.get(root)) |id| return id;
        const n = self.nodes.items[root - 2];
        const lo = try self.quantify(n.low, variables, memo);
        const hi = try self.quantify(n.high, variables, memo);
        const id = if ((variables >> n.variable) & 1 != 0) try self.ite(lo, 1, hi) else try self.node(n.variable, lo, hi);
        try memo.put(root, id);
        return id;
    }

    /// @brief : Simultaneously substitute variables with Boolean functions.
    /// @param[in] self : Self used by this operation.
    /// @param[in] root : Root used by this operation.
    /// @param[in] replacements : Replacements used by this operation.
    /// @return : The checked result, or an error when the operation cannot complete.
    pub fn compose(self: *Manager, root: usize, replacements: [128]?usize) !usize {
        var memo = std.AutoHashMap(usize, usize).init(A);
        defer memo.deinit();
        return self.substitute(root, &replacements, &memo);
    }

    /// @brief : Recursively substitute with a shared memo, allowing variable reordering.
    /// @param[in] self : Self used by this operation.
    /// @param[in] root : Root used by this operation.
    /// @param[in] replacements : Replacements used by this operation.
    /// @param[in] memo : Memo used by this operation.
    /// @return : The checked result, or an error when the operation cannot complete.
    fn substitute(self: *Manager, root: usize, replacements: *const [128]?usize, memo: *std.AutoHashMap(usize, usize)) anyerror!usize {
        if (root < 2) return root;
        if (memo.get(root)) |id| return id;
        const n = self.nodes.items[root - 2];
        const lo = try self.substitute(n.low, replacements, memo);
        const hi = try self.substitute(n.high, replacements, memo);
        const condition = replacements[n.variable] orelse try self.node(n.variable, 0, 1);
        const id = try self.ite(condition, hi, lo);
        try memo.put(root, id);
        return id;
    }

    /// @brief : Determinize all system variables, preferring zero where completion exists.
    /// @param[in] self : Self used by this operation.
    /// @param[in] root : Root used by this operation.
    /// @param[in] bits : Bits used by this operation.
    /// @param[in] environment : Environment used by this operation.
    /// @param[in] prime : Prime used by this operation.
    /// @return : The checked result, or an error when the operation cannot complete.
    pub fn choose(self: *Manager, root: usize, bits: usize, environment: u64, prime: bool) ![]const usize {
        const functions = try A.alloc(usize, bits);
        var remaining: u128 = 0;
        for (0..bits) |bit| if ((environment >> @intCast(bit)) & 1 == 0) {
            remaining |= @as(u128, 1) << @intCast(2 * bit + @intFromBool(prime));
        };
        var relation = root;
        for (0..bits) |bit| {
            const variable: u7 = @intCast(2 * bit + @intFromBool(prime));
            if ((environment >> @intCast(bit)) & 1 != 0) {
                functions[bit] = try self.node(variable, 0, 1);
                continue;
            }
            var replace: [128]?usize = @splat(null);
            replace[variable] = 0;
            const low = try self.compose(relation, replace);
            remaining &= ~(@as(u128, 1) << variable);
            const possible = try self.exists(low, remaining);
            functions[bit] = try self.ite(possible, 0, 1);
            replace[variable] = functions[bit];
            relation = try self.compose(relation, replace);
        }
        return functions;
    }
};

/// @brief : Check chosen functions preserve the entire source relation's environment domain.
/// @param[in] certificate : Certificate used by this operation.
/// @return : The checked result, or an error when the operation cannot complete.
pub fn validate(certificate: Certificate) !void {
    return validateWithBudget(certificate, default_node_budget);
}

/// @brief : Validate a symbolic certificate with a caller-selected node budget.
/// @param[in] certificate : Source relations and selected functions to check.
/// @param[in] node_budget : Maximum decision nodes used during validation.
/// @return : Completes if the certificate preserves the source relation.
/// @error : Propagates certificate and BDD operation failures.
pub fn validateWithBudget(certificate: Certificate, node_budget: usize) !void {
    const c = certificate;
    if (c.bits == 0 or c.bits > 64 or c.initial_functions.len != c.bits or c.transition_functions.len != c.bits) return error.InvalidSymbolicCertificate;
    if (c.nodes.len > node_budget) return error.SymbolicNodeBudgetExceeded;
    if (c.bits < 64 and c.environment >> @intCast(c.bits) != 0) return error.InvalidSymbolicCertificate;
    var manager = Manager{ .node_budget = node_budget };
    defer manager.deinit();
    if (c.order.len != 0) {
        if (c.order.len != c.bits * 2) return error.InvalidSymbolicCertificate;
        var seen: u128 = 0;
        for (c.order, 0..) |v, i| {
            if (v >= c.bits * 2 or seen & (@as(u128, 1) << v) != 0) return error.InvalidSymbolicCertificate;
            seen |= @as(u128, 1) << v;
            manager.ranks[v] = @intCast(i);
        }
    }
    const max_id = c.nodes.len + 1;
    for (c.nodes, 0..) |n, i| {
        if (n.low >= i + 2 or n.high >= i + 2 or n.variable >= c.bits * 2 or n.low == n.high) return error.InvalidSymbolicCertificate;
        if (try manager.node(n.variable, n.low, n.high) != i + 2) return error.InvalidSymbolicCertificate;
    }
    for ([_]usize{ c.initial, c.transition }) |id| if (id > max_id) return error.InvalidSymbolicCertificate;
    for (0..2) |phase| {
        const root = if (phase == 0) c.initial else c.transition;
        const functions = if (phase == 0) c.initial_functions else c.transition_functions;
        var variables: u128 = 0;
        var replacements: [128]?usize = @splat(null);
        for (functions, 0..) |id, bit| {
            if (id > max_id) return error.InvalidSymbolicCertificate;
            const v: u7 = @intCast(2 * bit + phase);
            if ((c.environment >> @intCast(bit)) & 1 != 0) {
                if (id != try manager.node(v, 0, 1)) return error.InvalidSymbolicEnvironment;
            } else {
                variables |= @as(u128, 1) << v;
                replacements[v] = id;
            }
        }
        // Support checks also reject circular equations through unselected system bits.
        for (functions) |id| if (try manager.exists(id, variables) != id) return error.SymbolicFunctionDependsOnSystem;
        if (phase == 0) {
            var forbidden: u128 = 0;
            for (0..c.bits) |bit| forbidden |= @as(u128, 1) << @intCast(2 * bit + 1);
            if (try manager.exists(root, forbidden) != root) return error.PrimedVariableInInitialBdd;
            for (functions) |id| if (try manager.exists(id, forbidden) != id) return error.InvalidInitialFunction;
        }
        const domain = try manager.exists(root, variables);
        if (try manager.compose(root, replacements) != domain) return error.SymbolicControllerMismatch;
    }
}

test "symbolic selection preserves domains and rejects corrupted functions" {
    var m = Manager{};
    defer m.deinit();
    const input = try m.node(0, 0, 1);
    const output = try m.node(2, 0, 1);
    const relation = try m.ite(input, output, try m.ite(output, 0, 1));
    const initial_functions = try m.choose(relation, 2, 1, false);
    const transition_functions = try m.choose(1, 2, 1, true);
    var c = Certificate{ .bits = 2, .environment = 1, .nodes = m.nodes.items, .initial = relation, .transition = 1, .initial_functions = initial_functions, .transition_functions = transition_functions };
    try validate(c);
    try validateWithBudget(c, 100);
    try std.testing.expectError(error.SymbolicNodeBudgetExceeded, validateWithBudget(c, 1));
    const bad = try A.dupe(usize, initial_functions);
    bad[1] = 0;
    c.initial_functions = bad;
    try std.testing.expectError(error.SymbolicControllerMismatch, validate(c));
}

test "64 model bits and 128 BDD variables retain high-bit dependencies" {
    var m = Manager{};
    defer m.deinit();
    const current_input = try m.node(0, 0, 1);
    const next_high = try m.node(127, 0, 1);
    const relation = try m.ite(current_input, next_high, try m.ite(next_high, 0, 1));
    const initial_functions = try m.choose(1, 64, 1, false);
    const transition_functions = try m.choose(relation, 64, 1, true);
    try std.testing.expectEqual(current_input, transition_functions[63]);
    var c = Certificate{ .bits = 64, .environment = 1, .nodes = m.nodes.items, .initial = 1, .transition = relation, .initial_functions = initial_functions, .transition_functions = transition_functions };
    try validate(c);
    const bad = try A.dupe(usize, transition_functions);
    bad[63] = next_high;
    c.transition_functions = bad;
    try std.testing.expectError(error.SymbolicFunctionDependsOnSystem, validate(c));
}

test "coupled nondeterministic outputs are selected together and preserve restricted domains" {
    var m = Manager{};
    defer m.deinit();
    const next_input = try m.node(1, 0, 1);
    const first = try m.node(3, 0, 1);
    const second = try m.node(5, 0, 1);
    const different = try m.ite(first, try m.ite(second, 0, 1), second);
    const relation = try m.ite(next_input, different, 0);
    const initial_functions = try m.choose(1, 3, 1, false);
    const transition_functions = try m.choose(relation, 3, 1, true);
    const c = Certificate{ .bits = 3, .environment = 1, .nodes = m.nodes.items, .initial = 1, .transition = relation, .initial_functions = initial_functions, .transition_functions = transition_functions };
    try validate(c);
}
