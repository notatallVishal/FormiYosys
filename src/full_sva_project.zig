//! @file : src/full_sva_project.zig
//! @brief : Source project, assertion declarations and module/checker bind resolution.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const syntax = @import("full_sva_syntax.zig");
const A = syntax.A;
const eq = syntax.eq;
const List = std.array_list.Managed;
/// @type Assertion : Assertion representation used by full sva project.
pub const Assertion = struct { role: []const u8, label: []const u8, expression: *syntax.Node, source: []const u8, line: usize, immediate: bool, form: []const u8 = "", deferred: []const u8 = "none", procedural: bool = false, initial: bool = false, action: []const u8 };
/// @type Declaration : Declaration representation used by full sva project.
pub const Declaration = struct { kind: []const u8, name: []const u8, formals: []const u8, locals: []const u8, expression: *syntax.Node, source: []const u8 };
/// @type LocalDeclaration : Local declaration representation used by full sva project.
pub const LocalDeclaration = struct { text: []const u8, source: []const u8, line: usize };
/// @type Connection : Connection representation used by full sva project.
pub const Connection = struct { formal: []const u8, actual: []const u8 };
/// @type Instantiation : Instantiation representation used by full sva project.
pub const Instantiation = struct { type: []const u8, name: []const u8, parameters: []const u8, connections: []Connection, source: []const u8, line: usize, array_ranges: [][]const u8 = &.{} };
/// @type Bind : Bind representation used by full sva project.
pub const Bind = struct { target: []const u8, instance_list: [][]const u8, instance: Instantiation, declared_in: []const u8, source: []const u8, line: usize };
/// @type Definition : Definition representation used by full sva project.
pub const Definition = struct {
    tree_path: []const u8,
    tree_index: usize,
    body_start: usize,
    kind: []const u8,
    name: []const u8,
    source: []const u8,
    header: []const u8,
    declarations: []Declaration,
    assertions: []Assertion,
    binds: []Bind,
    instances: []Instantiation,
    hierarchy_notes: [][]const u8,
    default_disable: ?*syntax.Node = null,
    implementation_rtl: bool = false,
    local_signals: []LocalDeclaration = &.{},
};
/// @type Instance : Instance representation used by full sva project.
pub const Instance = struct { path: []const u8, definition: []const u8, parent: []const u8, bound: bool, bind_source: ?[]const u8, bind_line: ?usize, connections: []Connection };
/// @type ResolvedAssertion : Resolved assertion representation used by full sva project.
pub const ResolvedAssertion = struct { instance: []const u8, definition: []const u8, role: []const u8, label: []const u8, expression: *syntax.Node, source: []const u8, line: usize, immediate: bool, form: []const u8 = "", deferred: []const u8 = "none", procedural: bool = false, initial: bool = false, action: []const u8, bound: bool };
/// @type Report : Report representation used by full sva project.
pub const Report = struct { language: []const u8 = "SystemVerilog Assertions", implementation: []const u8 = "native Zig", definitions: []Definition, binds: []Bind, instances: []Instance, assertions: []ResolvedAssertion, hierarchy_complete: bool, hierarchy_notes: [][]const u8, global_declarations: []Declaration = &.{} };
/// @brief : Slice for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @param[in] start : Start used by this operation.
/// @return : The computed result on success.
fn slice(p: *syntax.Parser, start: usize) []const u8 {
    return p.tree.source[p.tree.tokens[start].offset..p.tree.tokens[p.pos - 1].end];
}
/// @brief : Capture to for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @param[in] terminator : Terminator used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn captureTo(p: *syntax.Parser, terminator: []const u8) ![]const u8 {
    const start = p.pos;
    while (!eq(p.peek(), terminator)) {
        if (eq(p.peek(), "<EOF>")) return p.fail("unexpected end of declaration");
        if (eq(p.peek(), "(")) _ = try p.balanced("(", ")", "group") else if (eq(p.peek(), "[")) _ = try p.balanced("[", "]", "range") else if (eq(p.peek(), "{")) _ = try p.balanced("{", "}", "group") else p.pos += 1;
    }
    if (p.pos == start) return "";
    return slice(p, start);
}
/// @brief : Local declaration for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : True when the documented condition holds; false otherwise.
fn localDeclaration(p: *syntax.Parser) bool {
    var at = p.pos;
    if (eq(p.tree.tokens[at].text, "(*")) {
        while (at < p.tree.tokens.len and !eq(p.tree.tokens[at].text, "*)")) at += 1;
        if (at >= p.tree.tokens.len) return false;
        at += 1;
    }
    const word = p.tree.tokens[at].text;
    for ([_][]const u8{ "local", "var", "const", "automatic", "static", "bit", "logic", "reg", "int", "integer", "byte", "shortint", "longint", "time", "real", "shortreal", "realtime", "string", "chandle", "event", "struct", "union", "enum", "signed", "unsigned" }) |kind| if (eq(kind, word)) return true;
    if (!validName(word)) return false;
    at += 1;
    while (at + 1 < p.tree.tokens.len and eq(p.tree.tokens[at].text, "::")) at += 2;
    while (at < p.tree.tokens.len and eq(p.tree.tokens[at].text, "[")) {
        var depth: usize = 1;
        at += 1;
        while (at < p.tree.tokens.len and depth > 0) : (at += 1) {
            if (eq(p.tree.tokens[at].text, "[")) depth += 1;
            if (eq(p.tree.tokens[at].text, "]")) depth -= 1;
        }
    }
    return at < p.tree.tokens.len and validName(p.tree.tokens[at].text);
}
/// @brief : Declaration for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn declaration(p: *syntax.Parser) !Declaration {
    const start = p.pos;
    const kind = p.peek();
    p.pos += 1;
    const name = try p.identifier();
    var formals: []const u8 = "";
    if (eq(p.peek(), "(")) formals = (try p.balanced("(", ")", "formal_arguments")).text;
    if (eq(kind, "let")) {
        try p.expect("=");
        const expression = try p.expression(1, .expression);
        try p.expect(";");
        return .{ .kind = kind, .name = name, .formals = formals, .locals = "", .expression = expression, .source = p.tree.tokens[start].source };
    }
    try p.expect(";");
    const locals_start = p.pos;
    // Assertion variable declarations precede the property/sequence expression.
    while (localDeclaration(p)) {
        _ = try captureTo(p, ";");
        try p.expect(";");
    }
    const locals = if (p.pos == locals_start) "" else slice(p, locals_start);
    p.disable_allowed = eq(kind, "property");
    const expression = try p.expression(1, if (eq(kind, "property")) .property else .sequence);
    if (eq(kind, "property")) try p.expect(";") else _ = p.take(";");
    try p.expect(if (eq(kind, "property")) "endproperty" else "endsequence");
    if (p.take(":")) {
        const ending = try p.identifier();
        if (!eq(ending, name)) return p.fail("mismatched assertion declaration end label");
    }
    return .{ .kind = kind, .name = name, .formals = formals, .locals = locals, .expression = expression, .source = p.tree.tokens[start].source };
}
/// @brief : Action statement for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
fn actionStatement(p: *syntax.Parser) anyerror!void {
    if (p.take(";")) return;
    if (p.take("begin")) {
        if (p.take(":")) _ = try p.identifier();
        while (!p.take("end")) {
            if (eq(p.peek(), "<EOF>")) return p.fail("unterminated assertion action block");
            try actionStatement(p);
        }
        if (p.take(":")) _ = try p.identifier();
        return;
    }
    if (p.take("if")) {
        _ = try p.balanced("(", ")", "condition");
        try actionStatement(p);
        if (p.take("else")) try actionStatement(p);
        return;
    }
    _ = try captureTo(p, ";");
    try p.expect(";");
}
/// @brief : Assertion for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn assertion(p: *syntax.Parser) !Assertion {
    const start = p.pos;
    const role = p.peek();
    const line = p.tree.tokens[p.pos].line;
    const label = if (p.pos >= 2 and eq(p.tree.tokens[p.pos - 1].text, ":")) p.tree.tokens[p.pos - 2].text else "";
    p.pos += 1;
    var immediate = true;
    const property_form = p.take("property");
    const sequence_form = if (!property_form) p.take("sequence") else false;
    if (property_form or sequence_form) immediate = false;
    if (eq(role, "restrict") or eq(role, "expect")) immediate = false;
    var deferred: []const u8 = "none";
    if (p.take("#")) {
        if (!p.take("0")) return p.fail("deferred immediate assertion requires #0");
        deferred = "#0";
    }
    if (p.take("final")) deferred = "final";
    if (!immediate and !eq(deferred, "none")) return p.fail("deferred controls are only valid for immediate assertions");
    try p.expect("(");
    p.disable_allowed = !immediate and !sequence_form;
    const expression = try p.expression(1, if (immediate) .expression else if (sequence_form) .sequence else .property);
    try p.expect(")");
    const action_start = p.pos;
    if (eq(role, "restrict")) {
        try p.expect(";");
    } else if (p.take("else")) try actionStatement(p) else {
        try actionStatement(p);
        if (p.take("else")) try actionStatement(p);
    }
    const action = if (p.pos > action_start) slice(p, action_start) else "";
    return .{ .role = role, .label = label, .expression = expression, .source = p.tree.tokens[start].source, .line = line, .immediate = immediate, .form = if (immediate) "immediate" else if (sequence_form) "sequence" else if (eq(role, "expect")) "expect" else "property", .deferred = deferred, .action = action };
}
/// @brief : Connections for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn connections(p: *syntax.Parser) ![]Connection {
    try p.expect("(");
    var list = List(Connection).init(A);
    var index: usize = 0;
    while (!p.take(")")) {
        if (p.take(".")) {
            if (p.take("*")) {
                try list.append(.{ .formal = "*", .actual = "*" });
            } else {
                const formal = try p.identifier();
                var actual: []const u8 = formal;
                if (p.take("(")) {
                    actual = try captureTo(p, ")");
                    try p.expect(")");
                }
                try list.append(.{ .formal = formal, .actual = actual });
            }
        } else {
            const start = p.pos;
            var nested: usize = 0;
            while (!(nested == 0 and (eq(p.peek(), ",") or eq(p.peek(), ")")))) {
                if (eq(p.peek(), "<EOF>")) return p.fail("unclosed connection list");
                if (eq(p.peek(), "(") or eq(p.peek(), "[") or eq(p.peek(), "{")) nested += 1;
                if (eq(p.peek(), ")") or eq(p.peek(), "]") or eq(p.peek(), "}")) {
                    if (nested == 0) return p.fail("invalid connection delimiter");
                    nested -= 1;
                }
                p.pos += 1;
            }
            try list.append(.{ .formal = try std.fmt.allocPrint(A, "{d}", .{index}), .actual = if (start == p.pos) "" else slice(p, start) });
        }
        index += 1;
        if (p.take(")")) break;
        try p.expect(",");
    }
    return list.toOwnedSlice();
}
/// @brief : Scoped name for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn scopedName(p: *syntax.Parser) ![]const u8 {
    var name = try p.identifier();
    while (p.take("::")) name = try std.fmt.allocPrint(A, "{s}::{s}", .{ name, try p.identifier() });
    return name;
}
/// @brief : Instance path for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn instancePath(p: *syntax.Parser) ![]const u8 {
    var result = List(u8).init(A);
    if (p.take("$root")) try p.expect(".");
    try result.appendSlice(try p.identifier());
    while (true) {
        while (eq(p.peek(), "[")) {
            const range = try p.balanced("[", "]", "instance_index");
            const tree = try syntax.lex(p.tree.path, range.text);
            for (tree.tokens) |t| if (!eq(t.text, "<EOF>")) try result.appendSlice(t.text);
        }
        if (!p.take(".")) break;
        try result.append('.');
        try result.appendSlice(try p.identifier());
    }
    return result.toOwnedSlice();
}
/// @brief : Instantiation for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn instantiation(p: *syntax.Parser) !Instantiation {
    const line = p.tree.tokens[p.pos].line;
    const origin = p.tree.tokens[p.pos].source;
    const typ = try scopedName(p);
    var parameters: []const u8 = "";
    if (p.take("#")) parameters = (try p.balanced("(", ")", "parameters")).text;
    return instantiationTail(p, typ, parameters, origin, line);
}
/// @brief : Instantiation tail for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @param[in] typ : Typ used by this operation.
/// @param[in] parameters : Parameters used by this operation.
/// @param[in] origin : Origin used by this operation.
/// @param[in] line : Line used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn instantiationTail(p: *syntax.Parser, typ: []const u8, parameters: []const u8, origin: []const u8, line: usize) !Instantiation {
    const name = try p.identifier();
    var ranges = List([]const u8).init(A);
    while (eq(p.peek(), "[")) try ranges.append((try p.balanced("[", "]", "instance_array")).text);
    const ports = try connections(p);
    return .{ .type = typ, .name = name, .parameters = parameters, .connections = ports, .source = origin, .line = line, .array_ranges = try ranges.toOwnedSlice() };
}

/// @brief : Bind directive for full sva project.
/// @param[in,out] p : Source project containing declarations and instance definitions.
/// @param[in] scope : Scope used by this operation.
/// @return : The computed result on success.
/// @error : Propagates allocation and called-operation failures.
fn bindDirective(p: *syntax.Parser, scope: []const u8) !Bind {
    const line = p.tree.tokens[p.pos].line;
    const origin = p.tree.tokens[p.pos].source;
    try p.expect("bind");
    const target = if (eq(p.peek(), "$root")) try instancePath(p) else blk: {
        // Scoped names identify package members; dotted names identify paths.
        const start = p.pos;
        const scoped = try scopedName(p);
        if (eq(p.peek(), "[") or eq(p.peek(), ".")) {
            p.pos = start;
            break :blk try instancePath(p);
        }
        break :blk scoped;
    };
    var paths = List([]const u8).init(A);
    if (p.take(":")) {
        while (true) {
            try paths.append(try instancePath(p));
            if (!p.take(",")) break;
        }
    }
    const inst = try instantiation(p);
    try p.expect(";");
    return .{ .target = target, .instance_list = try paths.toOwnedSlice(), .instance = inst, .declared_in = scope, .source = origin, .line = line };
}
/// @type Project : Project representation used by full sva project.
pub const Project = struct {
    trees: List(syntax.Tree) = List(syntax.Tree).init(A),
    definitions: List(Definition) = List(Definition).init(A),
    binds: List(Bind) = List(Bind).init(A),
    global_declarations: List(Declaration) = List(Declaration).init(A),
    /// @brief : Add source for full sva project.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] path : Source or artifact path.
    /// @param[in] source : Input source text or syntax representation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn addSource(self: *Project, path: []const u8, source: []const u8) !void {
        try self.trees.append(try syntax.lex(path, source));
    }
    /// @brief : Parse the input and validate supported declarations and properties.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn parse(self: *Project) !void {
        for (self.trees.items, 0..) |tree, tree_index| {
            var p = syntax.Parser{ .tree = tree };
            var package: []const u8 = "";
            while (!eq(p.peek(), "<EOF>")) {
                if (p.take("package")) {
                    _ = p.take("automatic");
                    _ = p.take("static");
                    package = try p.identifier();
                    _ = try captureTo(&p, ";");
                    try p.expect(";");
                    continue;
                }
                if (p.take("endpackage")) {
                    package = "";
                    if (p.take(":")) _ = try p.identifier();
                    continue;
                }
                if (eq(p.peek(), "property") or eq(p.peek(), "sequence") or eq(p.peek(), "let")) {
                    var global = try declaration(&p);
                    if (package.len > 0) global.name = try std.fmt.allocPrint(A, "{s}::{s}", .{ package, global.name });
                    try self.global_declarations.append(global);
                    continue;
                }
                if (eq(p.peek(), "bind")) {
                    try self.binds.append(try bindDirective(&p, ""));
                    continue;
                }
                if (eq(p.peek(), "module") or eq(p.peek(), "checker") or eq(p.peek(), "interface") or eq(p.peek(), "program")) {
                    const start = p.pos;
                    const kind = p.peek();
                    p.pos += 1;
                    _ = p.take("automatic");
                    _ = p.take("static");
                    const local_name = try p.identifier();
                    const name = if (package.len > 0 and eq(kind, "checker")) try std.fmt.allocPrint(A, "{s}::{s}", .{ package, local_name }) else local_name;
                    for (self.definitions.items) |d| if (eq(d.name, name)) return p.fail("duplicate module/checker definition");
                    _ = try captureTo(&p, ";");
                    try p.expect(";");
                    const header = slice(&p, start);
                    const body_start = p.pos;
                    var declarations = List(Declaration).init(A);
                    var local_signals = List(LocalDeclaration).init(A);
                    var assertions = List(Assertion).init(A);
                    var binds = List(Bind).init(A);
                    var notes = List([]const u8).init(A);
                    var default_disable: ?*syntax.Node = null;
                    var procedural = false;
                    var implementation_rtl = false;
                    var procedure_blocks: usize = 0;
                    const finish = if (eq(kind, "module")) "endmodule" else if (eq(kind, "checker")) "endchecker" else if (eq(kind, "interface")) "endinterface" else "endprogram";
                    while (!p.take(finish)) {
                        if (eq(p.peek(), "<EOF>")) return p.fail("unterminated design definition");
                        if (p.take("default")) {
                            if (p.take("disable")) {
                                try p.expect("iff");
                                default_disable = try p.balanced("(", ")", "default_disable");
                                try p.expect(";");
                            }
                            continue;
                        }
                        if (eq(p.peek(), "property") or eq(p.peek(), "sequence") or eq(p.peek(), "let")) {
                            try declarations.append(try declaration(&p));
                            continue;
                        }
                        if (!procedural and (eq(p.peek(), "wire") or eq(p.peek(), "bit") or eq(p.peek(), "logic"))) {
                            const local_start = p.pos;
                            _ = try captureTo(&p, ";");
                            try p.expect(";");
                            try local_signals.append(.{ .text = slice(&p, local_start), .source = p.tree.tokens[local_start].source, .line = p.tree.tokens[local_start].line });
                            continue;
                        }
                        if (eq(p.peek(), "assert") or eq(p.peek(), "assume") or eq(p.peek(), "cover") or eq(p.peek(), "restrict") or eq(p.peek(), "expect")) {
                            const direct_initial = procedure_blocks == 0 and p.pos > 0 and eq(p.tree.tokens[p.pos - 1].text, "initial");
                            var parsed_assertion = try assertion(&p);
                            parsed_assertion.procedural = procedural;
                            parsed_assertion.initial = direct_initial and parsed_assertion.immediate and eq(parsed_assertion.deferred, "none");
                            try assertions.append(parsed_assertion);
                            if (procedural and procedure_blocks == 0) procedural = false;
                            continue;
                        }
                        if (eq(p.peek(), "bind")) {
                            const b = try bindDirective(&p, name);
                            try binds.append(b);
                            try self.binds.append(b);
                            continue;
                        }
                        if (eq(p.peek(), "assign") or eq(p.peek(), "always") or eq(p.peek(), "always_ff") or eq(p.peek(), "always_comb") or eq(p.peek(), "always_latch") or eq(p.peek(), "final") or eq(p.peek(), "function") or eq(p.peek(), "task")) implementation_rtl = true;
                        if (eq(p.peek(), "initial") and !eq(p.tree.tokens[p.pos + 1].text, "assert") and !eq(p.tree.tokens[p.pos + 1].text, "assume")) implementation_rtl = true;
                        if (eq(p.peek(), "always") or eq(p.peek(), "always_ff") or eq(p.peek(), "always_comb") or eq(p.peek(), "always_latch") or eq(p.peek(), "initial") or eq(p.peek(), "final") or eq(p.peek(), "function") or eq(p.peek(), "task")) procedural = true;
                        if (procedural and eq(p.peek(), "begin")) procedure_blocks += 1;
                        if (procedural and eq(p.peek(), "end")) {
                            if (procedure_blocks > 0) procedure_blocks -= 1;
                            if (procedure_blocks == 0) procedural = false;
                        }
                        if (procedural and procedure_blocks == 0 and (eq(p.peek(), ";") or eq(p.peek(), "endfunction") or eq(p.peek(), "endtask"))) procedural = false;
                        if (eq(p.peek(), "generate") or eq(p.peek(), "genvar") or (!procedural and (eq(p.peek(), "if") or eq(p.peek(), "for") or eq(p.peek(), "case")))) try notes.append("Generate hierarchy requires elaboration; bind trace is marked incomplete.");
                        p.pos += 1;
                    }
                    if (p.take(":")) {
                        const ending = try p.identifier();
                        if (!eq(ending, local_name)) return p.fail("mismatched definition end label");
                    }
                    try self.definitions.append(.{ .kind = kind, .name = name, .source = tree.tokens[start].source, .tree_path = tree.path, .tree_index = tree_index, .body_start = body_start, .header = header, .declarations = try declarations.toOwnedSlice(), .assertions = try assertions.toOwnedSlice(), .binds = try binds.toOwnedSlice(), .instances = &.{}, .hierarchy_notes = try notes.toOwnedSlice(), .default_disable = default_disable, .implementation_rtl = implementation_rtl, .local_signals = try local_signals.toOwnedSlice() });
                } else p.pos += 1;
            }
        }
        // A second pass knows all module/checker names, including forward references.
        for (self.definitions.items) |*d| {
            var list = List(Instantiation).init(A);
            {
                const tree = self.trees.items[d.tree_index];
                var p = syntax.Parser{ .tree = tree, .pos = d.body_start };
                while (!eq(p.peek(), "<EOF>")) {
                    if (eq(p.peek(), "endmodule") or eq(p.peek(), "endchecker") or eq(p.peek(), "endinterface") or eq(p.peek(), "endprogram")) break;
                    if (eq(p.peek(), "bind")) {
                        _ = try bindDirective(&p, d.name);
                        continue;
                    }
                    var known = false;
                    const start = p.pos;
                    if (validName(p.peek())) {
                        const name = try scopedName(&p);
                        known = self.definition(name) != null and (eq(p.peek(), "#") or validName(p.peek()));
                        p.pos = start;
                    }
                    if (known) {
                        const first_instance = try instantiation(&p);
                        try list.append(first_instance);
                        while (p.take(",")) try list.append(try instantiationTail(&p, first_instance.type, first_instance.parameters, first_instance.source, first_instance.line));
                        try p.expect(";");
                    } else p.pos += 1;
                }
            }
            d.instances = try list.toOwnedSlice();
        }
    }
    /// @brief : Definition for full sva project.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] name : Identifier to look up or render.
    /// @return : The computed result on success; optional results may be null.
    pub fn definition(self: *Project, name: []const u8) ?*Definition {
        for (self.definitions.items) |*d| if (eq(d.name, name)) return d;
        return null;
    }
    /// @brief : Populate for full sva project.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in,out] instances : Instances used by this operation.
    /// @param[in] path : Source or artifact path.
    /// @param[in] typ : Typ used by this operation.
    /// @param[in] parent : Parent used by this operation.
    /// @param[in] bound : Bound used by this operation.
    /// @param[in] b : B used by this operation.
    /// @param[in] ports : Ports used by this operation.
    /// @param[in] depth : Depth used by this operation.
    /// @return : Completes the operation on success.
    /// @error : HierarchyLimit, InstanceNameCollision, UnresolvedDefinition. Propagates allocation
    /// and called-operation failures.
    fn populate(self: *Project, instances: *List(Instance), path: []const u8, typ: []const u8, parent: []const u8, bound: bool, b: ?Bind, ports: []Connection, depth: usize) anyerror!void {
        if (depth > 64 or instances.items.len >= 4096) return error.HierarchyLimit;
        const d = self.definition(typ) orelse {
            std.debug.print("unresolved bound definition '{s}'\n", .{typ});
            return error.UnresolvedDefinition;
        };
        for (instances.items) |existing| if (eq(existing.path, path)) return error.InstanceNameCollision;
        try instances.append(.{ .path = path, .definition = typ, .parent = parent, .bound = bound, .bind_source = if (b) |value| value.source else null, .bind_line = if (b) |value| value.line else null, .connections = ports });
        for (d.instances) |child| try self.populateRecord(instances, path, child, bound, b, depth + 1, 0, try std.fmt.allocPrint(A, "{s}.{s}", .{ path, child.name }));
    }
    /// @brief : Populate record for full sva project.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in,out] instances : Instances used by this operation.
    /// @param[in] parent : Parent used by this operation.
    /// @param[in] inst : Inst used by this operation.
    /// @param[in] bound : Bound used by this operation.
    /// @param[in] b : B used by this operation.
    /// @param[in] depth : Depth used by this operation.
    /// @param[in] dimension : Dimension used by this operation.
    /// @param[in] path : Source or artifact path.
    /// @return : Completes the operation on success.
    /// @error : ArrayBoundsNeedConstantElaboration, HierarchyLimit, InvalidArrayRange. Propagates
    /// allocation and called-operation failures.
    fn populateRecord(self: *Project, instances: *List(Instance), parent: []const u8, inst: Instantiation, bound: bool, b: ?Bind, depth: usize, dimension: usize, path: []const u8) anyerror!void {
        if (dimension == inst.array_ranges.len) return self.populate(instances, path, inst.type, parent, bound, b, inst.connections, depth);
        const range = std.mem.trim(u8, inst.array_ranges[dimension], " []\t\r\n");
        var split = std.mem.splitScalar(u8, range, ':');
        const left = std.fmt.parseInt(i64, std.mem.trim(u8, split.next().?, " \t"), 10) catch return error.ArrayBoundsNeedConstantElaboration;
        const rhs = split.next();
        if (split.next() != null) return error.InvalidArrayRange;
        const first = if (rhs == null) 0 else left;
        const last = if (rhs) |text| std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t"), 10) catch return error.ArrayBoundsNeedConstantElaboration else left - 1;
        if (rhs == null and left <= 0) return error.InvalidArrayRange;
        if (@abs(first - last) > 4096) return error.HierarchyLimit;
        var index = first;
        while (true) {
            try self.populateRecord(instances, parent, inst, bound, b, depth, dimension + 1, try std.fmt.allocPrint(A, "{s}[{d}]", .{ path, index }));
            if (index == last) break;
            index += if (first < last) @as(i64, 1) else -1;
        }
    }
    /// @brief : Resolve for full sva project.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] top : Top used by this operation.
    /// @return : The computed result on success.
    /// @error : UnresolvedBindTarget. Propagates allocation and called-operation failures.
    pub fn resolve(self: *Project, top: []const u8) !Report {
        var instances = List(Instance).init(A);
        try self.populate(&instances, top, top, "", false, null, &.{}, 0);
        var applied = std.StringHashMap(void).init(A);
        var changed = true;
        while (changed) {
            changed = false;
            const count = instances.items.len;
            for (self.binds.items, 0..) |b, index| {
                if (b.declared_in.len > 0) {
                    var declared = false;
                    for (instances.items) |i| if (eq(i.definition, b.declared_in)) {
                        declared = true;
                        break;
                    };
                    if (!declared) continue;
                }
                for (0..count) |i| {
                    const target = instances.items[i];
                    var matches = eq(b.target, target.definition) or eq(b.target, target.path);
                    if (b.instance_list.len > 0) {
                        matches = false;
                        for (b.instance_list) |path| if (eq(path, target.path) and eq(b.target, target.definition)) {
                            matches = true;
                            break;
                        };
                    }
                    if (!matches and b.instance_list.len == 0 and b.declared_in.len > 0) for (instances.items[0..count]) |origin| {
                        if (!eq(origin.definition, b.declared_in)) continue;
                        const relative = try std.fmt.allocPrint(A, "{s}.{s}", .{ origin.path, b.target });
                        if (eq(relative, target.path)) {
                            matches = true;
                            break;
                        }
                    };
                    if (!matches) continue;
                    const key = try std.fmt.allocPrint(A, "{d}:{s}", .{ index, target.path });
                    if (applied.contains(key)) continue;
                    try applied.put(key, {});
                    try self.populateRecord(&instances, target.path, b.instance, true, b, 1, 0, try std.fmt.allocPrint(A, "{s}.{s}", .{ target.path, b.instance.name }));
                    changed = true;
                }
            }
        }
        for (self.binds.items, 0..) |b, index| {
            if (b.declared_in.len > 0) {
                var active = false;
                for (instances.items) |inst| if (eq(inst.definition, b.declared_in)) {
                    active = true;
                    break;
                };
                if (!active) continue;
            }
            var matched = false;
            var it = applied.keyIterator();
            const prefix = try std.fmt.allocPrint(A, "{d}:", .{index});
            while (it.next()) |key| if (std.mem.startsWith(u8, key.*, prefix)) {
                matched = true;
                break;
            };
            if (!matched) {
                std.debug.print("{s}:{d}: unresolved bind target '{s}'\n", .{ b.source, b.line, b.target });
                return error.UnresolvedBindTarget;
            }
            for (b.instance_list) |path| {
                const key = try std.fmt.allocPrint(A, "{d}:{s}", .{ index, path });
                if (!applied.contains(key)) {
                    std.debug.print("{s}:{d}: unresolved bind instance '{s}'\n", .{ b.source, b.line, path });
                    return error.UnresolvedBindTarget;
                }
            }
        }
        var assertions = List(ResolvedAssertion).init(A);
        var notes = List([]const u8).init(A);
        for (instances.items) |instance| {
            const d = self.definition(instance.definition).?;
            for (d.hierarchy_notes) |note| try notes.append(try std.fmt.allocPrint(A, "{s}: {s}", .{ instance.path, note }));
            for (d.assertions) |a| try assertions.append(.{ .instance = instance.path, .definition = d.name, .role = a.role, .label = a.label, .expression = a.expression, .source = a.source, .line = a.line, .immediate = a.immediate, .form = a.form, .deferred = a.deferred, .procedural = a.procedural, .initial = a.initial, .action = a.action, .bound = instance.bound });
        }
        return .{ .definitions = self.definitions.items, .binds = self.binds.items, .instances = instances.items, .assertions = try assertions.toOwnedSlice(), .hierarchy_complete = notes.items.len == 0, .hierarchy_notes = try notes.toOwnedSlice(), .global_declarations = self.global_declarations.items };
    }
};
/// @brief : Valid name for full sva project.
/// @param[in] word : Packed-word index or expected token.
/// @return : True when the documented condition holds; false otherwise.
fn validName(word: []const u8) bool {
    if (word.len > 1 and word[0] == '\\') return true;
    return word.len > 0 and (std.ascii.isAlphabetic(word[0]) or word[0] == '_') and @import("sv_names.zig").plainName(word);
}
