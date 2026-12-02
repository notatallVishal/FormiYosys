//! @file : src/full_sva_contract.zig
//! @brief : Project bound assertions onto a selected module interface for GR(1) reduction.
//! No ownership inference from assert/assume roles: module port directions own signals.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const project = @import("full_sva_project.zig");
const syntax = @import("full_sva_syntax.zig");
const A = syntax.A;
const eq = syntax.eq;
const List = std.array_list.Managed;
const Map = std.StringHashMap([]const u8);
/// @type Port : Port representation used by full sva contract.
pub const Port = struct { name: []const u8, direction: []const u8, two_state: bool, declaration: []const u8, packed_range: []const u8 = "" };
/// @brief : Collect the declared ports and supported scalar or packed widths.
/// @param[in] definition : Definition used by this operation.
/// @return : The computed result on success.
/// @error : IntegerPortNeedsModel, InvalidPortList, NonAnsiInterfaceNeedsElaboration,
/// SignedPortNeedsModel, UnpackedOrMultidimensionalPortNeedsModel. Propagates allocation and
/// called-operation failures.
pub fn ports(definition: project.Definition) ![]Port {
    const tree = try syntax.lex(definition.source, definition.header);
    var p = syntax.Parser{ .tree = tree };
    p.pos += 1;
    _ = p.take("automatic");
    _ = p.take("static");
    _ = try p.identifier();
    if (p.take("#")) _ = try p.balanced("(", ")", "parameters");
    if (!p.take("(")) return error.NonAnsiInterfaceNeedsElaboration;
    var result = List(Port).init(A);
    var direction: []const u8 = "input";
    var bit = false;
    var packed_range: []const u8 = "";
    while (!p.take(")")) {
        const start = p.pos;
        var name: []const u8 = "";
        var nested: usize = 0;
        var default_value = false;
        while (!(nested == 0 and (eq(p.peek(), ",") or eq(p.peek(), ")")))) {
            const word = p.peek();
            if (eq(word, "<EOF>")) return error.InvalidPortList;
            if (eq(word, "input") or eq(word, "output") or eq(word, "inout") or eq(word, "ref")) {
                direction = word;
                bit = false;
                packed_range = "";
            }
            if (eq(word, "bit") or eq(word, "logic")) {
                bit = eq(word, "bit");
                packed_range = "";
            }
            if (eq(word, "signed")) return error.SignedPortNeedsModel;
            if (eq(word, "int") or eq(word, "integer") or eq(word, "byte") or eq(word, "shortint") or eq(word, "longint") or eq(word, "time")) return error.IntegerPortNeedsModel;
            if (nested == 0 and eq(word, "[")) {
                if (name.len > 0 or packed_range.len > 0) return error.UnpackedOrMultidimensionalPortNeedsModel;
                packed_range = (try p.balanced("[", "]", "packed_range")).text;
                continue;
            }
            if (eq(word, "=")) default_value = true;
            if (nested == 0 and !default_value and @import("sv_names.zig").plainName(word)) name = word;
            if (eq(word, "(") or eq(word, "[") or eq(word, "{")) nested += 1;
            if (eq(word, ")") or eq(word, "]") or eq(word, "}")) {
                if (nested == 0) return error.InvalidPortList;
                nested -= 1;
            }
            p.pos += 1;
        }
        if (name.len == 0) return error.InvalidPortList;
        const text = definition.header[tree.tokens[start].offset..tree.tokens[p.pos - 1].end];
        try result.append(.{ .name = name, .direction = direction, .two_state = bit, .declaration = text, .packed_range = packed_range });
        if (p.take(")")) break;
        try p.expect(",");
    }
    return result.toOwnedSlice();
}
/// @brief : Append for full sva contract.
/// @param[in,out] list : List used by this operation.
/// @param[in] text : Text to inspect or emit.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn append(list: *List(u8), text: []const u8) !void {
    try list.appendSlice(text);
}
/// @brief : Collect local signals that can be represented in a contract.
/// @param[in] definition : Definition used by this operation.
/// @return : The computed result on success.
/// @error : InitializedLocalNeedsExecutionModel, NetTypeMustBeFourState. Propagates allocation and
/// called-operation failures.
fn localPorts(definition: project.Definition) ![]Port {
    var result = List(Port).init(A);
    for (definition.local_signals) |declaration| {
        const tree = try syntax.lex(declaration.source, declaration.text);
        for (tree.tokens) |token| if (eq(token.text, "=")) return error.InitializedLocalNeedsExecutionModel;
        const wire = eq(tree.tokens[0].text, "wire");
        const first: usize = if (wire) 1 else 0;
        if (wire and eq(tree.tokens[first].text, "bit")) return error.NetTypeMustBeFourState;
        const typed = eq(tree.tokens[first].text, "bit") or eq(tree.tokens[first].text, "logic");
        const body = declaration.text[tree.tokens[first].offset..tree.tokens[tree.tokens.len - 2].offset];
        var fake = definition;
        fake.header = try std.fmt.allocPrint(A, "module LocalSignals(output {s}{s});", .{ if (typed) "" else "logic ", body });
        for (try ports(fake)) |port| try result.append(port);
    }
    return result.toOwnedSlice();
}
/// @brief : Create a collision-free name for a local signal in an instance.
/// @param[in] report : Resolved project inventory or incremental-verification report.
/// @param[in] instance : Instance used by this operation.
/// @param[in] target : Selected hierarchical interface or target value.
/// @param[in] name : Identifier to look up or render.
/// @return : The computed result on success.
/// @error : UnresolvedInstance. Propagates allocation and called-operation failures.
fn scopedLocal(report: project.Report, instance: project.Instance, target: []const u8, name: []const u8) ![]const u8 {
    if (eq(instance.path, target)) return name;
    for (report.instances, 0..) |item, i| if (eq(item.path, instance.path)) return std.fmt.allocPrint(A, "__local_{d}_{s}", .{ i, name });
    return error.UnresolvedInstance;
}
/// @type Render : Render representation used by full sva contract.
const Render = struct {
    definition: *project.Definition,
    names: Map,
    expansions: usize = 0,
    /// @brief : Render a token using the current contract-name bindings.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] text : Text to inspect or emit.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn tokenText(self: *Render, text: []const u8) ![]const u8 {
        const tree = try syntax.lex(self.definition.source, text);
        var words = List([]const u8).init(A);
        for (tree.tokens) |t| {
            if (eq(t.text, "<EOF>")) break;
            try words.append(self.names.get(t.text) orelse t.text);
        }
        return std.mem.join(A, " ", words.items);
    }
    /// @brief : Render a syntax node while preserving supported assertion semantics.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in,out] n : Expression node or requested element count.
    /// @param[in] depth : Depth used by this operation.
    /// @return : The computed result on success.
    /// @error : AbortPropertyNeedsEventModel, AssertionExpansionLimit,
    /// AsynchronousAbortNeedsEventModel, ClockDomainNeedsReduction, DuplicateAssertionArgument,
    /// ExtraAssertionArgument, FormalArgumentNeedsElaboration, FunctionCallRequiresAssumptionInput,
    /// HierarchicalSignalRequiresAssumptionInput, InvalidAssertion,
    /// LocalAssertionStateNeedsAutomaton, LocalMatchVariablesNeedAutomaton,
    /// MissingAssertionArgument, NoEstablishedGr1Reduction, PositionalArgumentAfterNamed,
    /// UnknownAssertionArgument, UnresolvedContractSignal, VectorPropertyArgumentsNeedTypeModel.
    /// Propagates allocation and called-operation failures.
    fn source(self: *Render, n: *syntax.Node, depth: usize) anyerror![]const u8 {
        if (depth > 128 or self.expansions > 10000) return error.AssertionExpansionLimit;
        self.expansions += 1;
        if (eq(n.kind, "atom")) {
            if (self.names.get(n.op)) |mapped| return mapped;
            for (self.definition.declarations) |d| if (eq(d.name, n.op) and d.formals.len == 0) return self.source(d.expression, depth + 1);
            if (std.fmt.parseInt(i64, n.op, 10)) |_| return n.op else |_| {}
            if (n.op.len > 0 and (std.ascii.isDigit(n.op[0]) or n.op[0] == '\'')) return n.op;
            if (eq(n.op, "0") or eq(n.op, "1") or eq(n.op, "1'b0") or eq(n.op, "1'b1") or eq(n.op, "$")) return n.op;
            return error.UnresolvedContractSignal;
        }
        if (eq(n.kind, "member") and eq(n.op, ".")) return error.HierarchicalSignalRequiresAssumptionInput;
        if (eq(n.kind, "group")) {
            if (n.children.len != 1) return error.LocalMatchVariablesNeedAutomaton;
            return std.fmt.allocPrint(A, "({s})", .{try self.source(n.children[0], depth + 1)});
        }
        if (eq(n.kind, "binary")) return std.fmt.allocPrint(A, "({s} {s} {s})", .{ try self.source(n.children[0], depth + 1), n.op, try self.source(n.children[1], depth + 1) });
        if (eq(n.kind, "select")) return std.fmt.allocPrint(A, "{s}{s}", .{ try self.source(n.children[0], depth + 1), try self.tokenText(n.children[1].text) });
        if (eq(n.kind, "unary")) return std.fmt.allocPrint(A, "{s} ({s})", .{ n.op, try self.source(n.children[0], depth + 1) });
        if (eq(n.kind, "clocked")) {
            const clock = n.children[0];
            const tree = try syntax.lex(self.definition.source, clock.text);
            var words = List([]const u8).init(A);
            for (tree.tokens) |t| {
                if (eq(t.text, "<EOF>")) break;
                try words.append(self.names.get(t.text) orelse t.text);
            }
            const text = try std.mem.join(A, " ", words.items);
            if (!std.mem.eql(u8, text, "( posedge clk )")) return error.ClockDomainNeedsReduction;
            const body = try self.source(n.children[1], depth + 1);
            if (std.mem.startsWith(u8, body, "@(posedge clk)")) return body;
            return std.fmt.allocPrint(A, "@({s}) {s}", .{ "posedge clk", body });
        }
        if (eq(n.kind, "disable_iff")) {
            const condition = std.mem.trim(u8, n.children[0].text, " ()\t\r\n");
            if (eq(condition, "0") or eq(condition, "1'b0")) return self.source(n.children[1], depth + 1);
            return error.AsynchronousAbortNeedsEventModel;
        }
        if (eq(n.kind, "temporal") or eq(n.kind, "sequence_wrapper")) {
            if (n.children.len == 0) return error.InvalidAssertion;
            if (eq(n.kind, "sequence_wrapper")) {
                if (n.children.len != 1) return error.LocalMatchVariablesNeedAutomaton;
                return std.fmt.allocPrint(A, "{s} ({s})", .{ n.op, try self.source(n.children[0], depth + 1) });
            }
            const range = if (n.children.len == 2) try self.tokenText(n.children[0].text) else "";
            return std.fmt.allocPrint(A, "{s} {s} ({s})", .{ n.op, range, try self.source(n.children[n.children.len - 1], depth + 1) });
        }
        if (eq(n.kind, "sequence_concat")) return std.fmt.allocPrint(A, "({s} ##{s} {s})", .{ try self.source(n.children[0], depth + 1), try self.tokenText(n.children[1].text), try self.source(n.children[2], depth + 1) });
        if (eq(n.kind, "delayed_sequence")) return std.fmt.allocPrint(A, "##{s} ({s})", .{ try self.tokenText(n.children[0].text), try self.source(n.children[1], depth + 1) });
        if (eq(n.kind, "repetition")) return std.fmt.allocPrint(A, "({s}){s}", .{ try self.source(n.children[0], depth + 1), try self.tokenText(n.children[1].text) });
        if (eq(n.kind, "call")) {
            const callee = n.children[0];
            if (eq(callee.kind, "atom") and std.mem.startsWith(u8, callee.op, "$")) {
                var arguments = List([]const u8).init(A);
                for (n.children[1..]) |argument| try arguments.append(try self.source(argument, depth + 1));
                return std.fmt.allocPrint(A, "{s}({s})", .{ callee.op, try std.mem.join(A, ", ", arguments.items) });
            }
            for (self.definition.declarations) |d| if (eq(callee.op, d.name)) {
                if (d.locals.len > 0) return error.LocalAssertionStateNeedsAutomaton;
                // Typed assertion formals have their own width conversions;
                // textual expansion is only established for scalar contracts.
                if (d.formals.len > 0) for (try ports(self.definition.*)) |port| {
                    if (port.packed_range.len > 0) return error.VectorPropertyArgumentsNeedTypeModel;
                };
                if (d.formals.len > 0) for (try localPorts(self.definition.*)) |port| {
                    if (port.packed_range.len > 0) return error.VectorPropertyArgumentsNeedTypeModel;
                };
                // @type Formal : Formal representation used by full sva contract.
                const Formal = struct { name: []const u8, default: ?*syntax.Node };
                var formals = List(Formal).init(A);
                if (d.formals.len > 0) {
                    const tree = try syntax.lex(d.source, d.formals);
                    var p = syntax.Parser{ .tree = tree };
                    try p.expect("(");
                    while (!p.take(")")) {
                        var name: []const u8 = "";
                        while (!eq(p.peek(), "=") and !eq(p.peek(), ",") and !eq(p.peek(), ")")) {
                            if (eq(p.peek(), "<EOF>")) return error.FormalArgumentNeedsElaboration;
                            if (@import("sv_names.zig").plainName(p.peek())) name = p.peek();
                            p.pos += 1;
                        }
                        if (name.len == 0) return error.FormalArgumentNeedsElaboration;
                        const default = if (p.take("=")) try p.expression(1, .property) else null;
                        try formals.append(.{ .name = name, .default = default });
                        if (p.take(")")) break;
                        try p.expect(",");
                    }
                }
                var local = Render{ .definition = self.definition, .names = try self.names.clone(), .expansions = self.expansions };
                // Formal names shadow enclosing names, even before their defaults resolve.
                for (formals.items) |formal| _ = local.names.remove(formal.name);
                var named = false;
                var positional: usize = 0;
                for (n.children[1..]) |arg| {
                    if (eq(arg.kind, "named_argument")) {
                        named = true;
                        var found = false;
                        for (formals.items) |formal| if (eq(formal.name, arg.op)) {
                            found = true;
                            break;
                        };
                        if (!found) return error.UnknownAssertionArgument;
                    } else {
                        if (named) return error.PositionalArgumentAfterNamed;
                        positional += 1;
                    }
                }
                if (positional > formals.items.len) return error.ExtraAssertionArgument;
                for (formals.items, 0..) |formal, index| {
                    var argument: ?*syntax.Node = if (index < positional) n.children[index + 1] else null;
                    var seen_named = false;
                    for (n.children[1 + positional ..]) |arg| {
                        if (eq(arg.op, formal.name)) {
                            if (index < positional or seen_named) return error.DuplicateAssertionArgument;
                            seen_named = true;
                            const tree = try syntax.lex(d.source, arg.children[0].text);
                            var parser = syntax.Parser{ .tree = tree };
                            try parser.expect("(");
                            if (!parser.take(")")) {
                                argument = try parser.expression(1, .property);
                                try parser.expect(")");
                            }
                            if (!eq(parser.peek(), "<EOF>")) return error.FormalArgumentNeedsElaboration;
                        }
                    }
                    if (argument) |arg| if (eq(arg.kind, "empty_argument")) {
                        argument = null;
                    };
                    const mapped = if (argument) |arg| try self.source(arg, depth + 1) else if (formal.default) |default| try local.source(default, depth + 1) else return error.MissingAssertionArgument;
                    try local.names.put(formal.name, mapped);
                }
                return local.source(d.expression, depth + 1);
            };
            return error.FunctionCallRequiresAssumptionInput;
        }
        if (eq(n.kind, "conditional")) {
            const tree = try syntax.lex(self.definition.source, n.children[0].text);
            var parser = syntax.Parser{ .tree = tree };
            try parser.expect("(");
            const condition = try parser.expression(1, .expression);
            try parser.expect(")");
            const guard = try self.source(condition, depth + 1);
            const yes = try self.source(n.children[1], depth + 1);
            if (n.children.len < 3) return std.fmt.allocPrint(A, "({s} |-> {s})", .{ guard, yes });
            const no = try self.source(n.children[2], depth + 1);
            return std.fmt.allocPrint(A, "(({s} |-> {s}) and ((!({s})) |-> {s}))", .{ guard, yes, guard, no });
        }
        if (eq(n.kind, "abort")) return error.AbortPropertyNeedsEventModel;
        return error.NoEstablishedGr1Reduction;
    }
};
/// @brief : Find an elaborated instance by its full hierarchical path.
/// @param[in] report : Resolved project inventory or incremental-verification report.
/// @param[in] path : Source or artifact path.
/// @return : The computed result on success; optional results may be null.
fn findInstance(report: project.Report, path: []const u8) ?project.Instance {
    for (report.instances) |i| if (eq(i.path, path)) return i;
    return null;
}
/// @brief : Resolve a supported literal packed port width.
/// @param[in] port : Port used by this operation.
/// @return : The computed result on success.
/// @error : VectorRangeNeedsReduction. Propagates allocation and called-operation failures.
fn portWidth(port: Port) !usize {
    if (port.packed_range.len == 0) return 1;
    const tree = try syntax.lex("port", port.packed_range);
    const t = tree.tokens;
    if (t.len != 6 or !eq(t[0].text, "[") or !eq(t[2].text, ":") or !eq(t[3].text, "0") or !eq(t[4].text, "]")) return error.VectorRangeNeedsReduction;
    const high = std.fmt.parseInt(usize, t[1].text, 10) catch return error.VectorRangeNeedsReduction;
    if (high >= 8) return error.VectorRangeNeedsReduction;
    return high + 1;
}
/// @brief : Bind checker formals through supported static port connections.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @param[in] report : Resolved project inventory or incremental-verification report.
/// @param[in] current : Current encoded controller valuation.
/// @param[in] target : Selected hierarchical interface or target value.
/// @param[in] base : Base used by this operation.
/// @param[in] depth : Depth used by this operation.
/// @return : The computed result on success.
/// @error : BoundPortWidthMismatch, ConnectionExpansionLimit, ConnectionExpressionNeedsReduction,
/// DuplicateLocalSignal, FourStatePortNeedsModel, InternalImplementationNeedsModel,
/// UnconnectedBoundPort, UnresolvedInstance, VectorConnectionNeedsWidthModel. Propagates allocation
/// and called-operation failures.
fn environment(p: *project.Project, report: project.Report, current: project.Instance, target: []const u8, base: Map, depth: usize) anyerror!Map {
    if (depth > 64) return error.ConnectionExpansionLimit;
    if (eq(current.path, target)) return base.clone();
    if (!current.bound) return error.InternalImplementationNeedsModel;
    const parent = findInstance(report, current.parent) orelse return error.UnresolvedInstance;
    var parent_names = try environment(p, report, parent, target, base, depth + 1);
    const formals = try ports(p.definition(current.definition).?.*);
    const parent_definition = p.definition(parent.definition).?;
    var parent_signals = List(Port).init(A);
    try parent_signals.appendSlice(try ports(parent_definition.*));
    try parent_signals.appendSlice(try localPorts(parent_definition.*));
    const parent_ports = parent_signals.items;
    var result = Map.init(A);
    for (formals, 0..) |formal, index| {
        if (!eq(formal.name, "clk") and !formal.two_state) return error.FourStatePortNeedsModel;
        var actual: ?[]const u8 = null;
        for (current.connections) |connection| {
            if (eq(connection.formal, formal.name) or eq(connection.formal, try std.fmt.allocPrint(A, "{d}", .{index}))) actual = connection.actual;
            if (eq(connection.formal, "*") and parent_names.contains(formal.name)) actual = formal.name;
        }
        const text = actual orelse return error.UnconnectedBoundPort;
        if (parent_names.get(std.mem.trim(u8, text, " \t\n\r"))) |simple| {
            for (parent_ports) |parent_port| if (eq(parent_port.name, std.mem.trim(u8, text, " \t\n\r"))) {
                if (try portWidth(parent_port) != try portWidth(formal)) return error.BoundPortWidthMismatch;
            };
            try result.put(formal.name, simple);
            continue;
        }
        const tree = try syntax.lex(current.definition, text);
        // Preserve SVA widths: substituting a connection without its port
        // conversion is safe here only for Boolean expressions. Exact-width
        // vector names above are supported; vector casts need elaboration.
        if (try portWidth(formal) != 1) return error.VectorConnectionNeedsWidthModel;
        if (tree.tokens.len == 2 and (eq(tree.tokens[0].text, "0") or eq(tree.tokens[0].text, "1"))) {
            try result.put(formal.name, if (eq(tree.tokens[0].text, "0")) "1'b0" else "1'b1");
            continue;
        }
        for (tree.tokens) |token| {
            for (parent_ports) |parent_port| if (eq(token.text, parent_port.name) and try portWidth(parent_port) != 1) return error.VectorConnectionNeedsWidthModel;
            if (eq(token.text, "+") or eq(token.text, "-")) return error.VectorConnectionNeedsWidthModel;
            if (token.text.len > 0 and std.ascii.isDigit(token.text[0]) and !eq(token.text, "1'b0") and !eq(token.text, "1'b1")) return error.VectorConnectionNeedsWidthModel;
        }
        var parser = syntax.Parser{ .tree = tree };
        const expression = try parser.expression(1, .expression);
        if (!eq(parser.peek(), "<EOF>")) return error.ConnectionExpressionNeedsReduction;
        var renderer = Render{ .definition = p.definition(parent.definition).?, .names = parent_names };
        try result.put(formal.name, try std.fmt.allocPrint(A, "({s})", .{try renderer.source(expression, 0)}));
    }
    for (try localPorts(p.definition(current.definition).?.*)) |local| {
        if (result.contains(local.name)) return error.DuplicateLocalSignal;
        try result.put(local.name, try scopedLocal(report, current, target, local.name));
    }
    return result;
}
/// @brief : Project resolved assertions onto a selected controller interface.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @param[in] report : Resolved project inventory or incremental-verification report.
/// @param[in] target : Selected hierarchical interface or target value.
/// @return : The computed result on success.
/// @error : ClockDomainNeedsReduction, DefaultAbortNeedsEventModel, DuplicateLocalSignal,
/// FourStatePortNeedsModel, ImplementationRtlRequiresAssumptionInput, IncompleteHierarchy,
/// InternalImplementationNeedsModel, NoContractAssertions, NonContractAssertionRole,
/// PortOwnershipNeedsModel, ProceduralAssertionNeedsExecutionModel,
/// SuccessActionNeedsExecutionModel, UnresolvedInstance. Propagates allocation and called-operation
/// failures.
pub fn projectContract(p: *project.Project, report: project.Report, target: []const u8) ![]const u8 {
    if (!report.hierarchy_complete) return error.IncompleteHierarchy;
    const instance = findInstance(report, target) orelse return error.UnresolvedInstance;
    const definition = p.definition(instance.definition).?;
    if (definition.implementation_rtl) return error.ImplementationRtlRequiresAssumptionInput;
    const target_prefix = try std.fmt.allocPrint(A, "{s}.", .{target});
    for (report.instances) |child| {
        if (!child.bound and std.mem.startsWith(u8, child.path, target_prefix)) return error.InternalImplementationNeedsModel;
    }
    var names = Map.init(A);
    var source = List(u8).init(A);
    try append(&source, "module SvaContract(");
    const interface = try ports(definition.*);
    var found_clock = false;
    for (interface, 0..) |port, i| {
        if (!eq(port.direction, "input") and !eq(port.direction, "output")) return error.PortOwnershipNeedsModel;
        if (!eq(port.name, "clk") and !port.two_state) return error.FourStatePortNeedsModel;
        if (i > 0) try append(&source, ", ");
        try append(&source, try std.fmt.allocPrint(A, "{s} {s} {s} {s}", .{ port.direction, if (port.two_state) "bit" else "logic", port.packed_range, port.name }));
        try names.put(port.name, port.name);
        if (eq(port.name, "clk")) found_clock = true;
    }
    if (!found_clock) return error.ClockDomainNeedsReduction;
    try append(&source, ");\n");
    // Locals are hidden system choices in their declaring module, not inputs
    // inferred from the assume/assert role of a property that mentions them.
    var declared = try names.clone();
    for (report.instances) |scope| {
        if (!eq(scope.path, target) and !(scope.bound and std.mem.startsWith(u8, scope.path, target_prefix))) continue;
        const scope_definition = p.definition(scope.definition).?;
        for (try localPorts(scope_definition.*)) |local| {
            const name = try scopedLocal(report, scope, target, local.name);
            if (declared.contains(name)) return error.DuplicateLocalSignal;
            try append(&source, try std.fmt.allocPrint(A, "{s} {s} {s};\n", .{ if (local.two_state) "bit" else "logic", local.packed_range, name }));
            try declared.put(name, name);
            if (eq(scope.path, target)) try names.put(local.name, name);
        }
    }
    var count: usize = 0;
    for (report.assertions) |assertion| {
        const prefix = try std.fmt.allocPrint(A, "{s}.", .{target});
        if (!eq(assertion.instance, target) and !std.mem.startsWith(u8, assertion.instance, prefix)) continue;
        if (eq(assertion.role, "cover")) continue;
        if (!eq(assertion.role, "assert") and !eq(assertion.role, "assume")) return error.NonContractAssertionRole;
        if ((assertion.immediate or assertion.procedural) and !assertion.initial) return error.ProceduralAssertionNeedsExecutionModel;
        const action = std.mem.trim(u8, assertion.action, " \t\r\n");
        if (!eq(action, ";") and !std.mem.startsWith(u8, action, "else")) return error.SuccessActionNeedsExecutionModel;
        const owner = findInstance(report, assertion.instance).?;
        const assertion_definition = p.definition(owner.definition).?;
        if (assertion_definition.implementation_rtl) return error.ImplementationRtlRequiresAssumptionInput;
        if (assertion_definition.default_disable) |condition| {
            const value = std.mem.trim(u8, condition.text, " ()\t\r\n");
            if (!eq(value, "0") and !eq(value, "1'b0")) return error.DefaultAbortNeedsEventModel;
        }
        var renderer = Render{ .definition = p.definition(owner.definition).?, .names = try environment(p, report, owner, target, names, 0) };
        const expression = renderer.source(assertion.expression, 0) catch |err| {
            std.debug.print("{s}:{d}: {s} property in {s}: reduction attempt failed ({s})\n", .{ assertion.source, assertion.line, assertion.role, assertion.instance, @errorName(err) });
            return err;
        };
        if (assertion.initial) {
            try append(&source, try std.fmt.allocPrint(A, "initial {s} ({s});\n", .{ assertion.role, expression }));
        } else try append(&source, try std.fmt.allocPrint(A, "{s} property ({s});\n", .{ assertion.role, expression }));
        count += 1;
    }
    if (count == 0) return error.NoContractAssertions;
    try append(&source, "endmodule\n");
    return source.toOwnedSlice();
}
