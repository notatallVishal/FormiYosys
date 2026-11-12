//! Parser and verified GR(1) templates for a strict SystemVerilog/SVA subset.
const std = @import("std");
const A = std.heap.page_allocator;
const List = std.array_list.Managed;
const Token = struct { text: []const u8, line: usize };
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn fmt(comptime pattern: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(A, pattern, args);
}
fn lex(source: []const u8) ![]Token {
    var tokens = List(Token).init(A);
    var i: usize = 0;
    var line: usize = 1;
    while (i < source.len) {
        if (std.ascii.isWhitespace(source[i])) {
            if (source[i] == '\n') line += 1;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, source[i..], "//")) {
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }
        if (std.mem.startsWith(u8, source[i..], "/*")) {
            i += 2;
            while (i + 1 < source.len and !std.mem.startsWith(u8, source[i..], "*/")) : (i += 1) {
                if (source[i] == '\n') line += 1;
            }
            if (i + 1 >= source.len) return error.UnterminatedComment;
            i += 2;
            continue;
        }
        const start = i;
        if (std.ascii.isAlphabetic(source[i]) or source[i] == '_' or source[i] == '$') {
            i += 1;
            while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_' or source[i] == '$')) : (i += 1) {}
        } else if (std.ascii.isDigit(source[i])) {
            i += 1;
            while (i < source.len and std.ascii.isDigit(source[i])) : (i += 1) {}
            if (i < source.len and source[i] == '\'') {
                i += 1;
                while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) : (i += 1) {}
            }
        } else {
            var found = false;
            for ([_][]const u8{ "|->", "|=>", "(*", "*)", "&&", "||", "==", "!=", "##", "<=", ">=" }) |op| {
                if (std.mem.startsWith(u8, source[i..], op)) {
                    i += op.len;
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (source[i] == '.') {
                    std.debug.print("line {d}: hierarchical references require an input constrained by assume property; internal instance signals are not executed\n", .{line});
                    return error.UnsupportedSva;
                }
                if (std.mem.indexOfScalar(u8, "01();,:@!~&|^[]*=+$-<>#", source[i]) == null) {
                    std.debug.print("line {d}: unsupported SVA character '{c}'\n", .{ line, source[i] });
                    return error.UnsupportedSva;
                }
                i += 1;
            }
        }
        try tokens.append(.{ .text = source[start..i], .line = line });
    }
    try tokens.append(.{ .text = "<EOF>", .line = line });
    return tokens.toOwnedSlice();
}
const Node = struct {
    op: []const u8,
    lhs: ?*Node = null,
    rhs: ?*Node = null,
    low: usize = 0,
    high: ?usize = 0,
};
fn node(op: []const u8, lhs: ?*Node, rhs: ?*Node) !*Node {
    const n = try A.create(Node);
    n.* = .{ .op = op, .lhs = lhs, .rhs = rhs };
    return n;
}
const Signal = struct { name: []const u8, input: bool, bit: bool, helper: bool = false, local: bool = false, wire: bool = false, initial: ?bool = null, next: ?*Node = null, width: usize = 1, vector: bool = false };
const Alias = struct { name: []const u8, body: *Node, property: bool };
const Match = struct { length: usize, text: []const u8 };
const State = struct { text: []const u8, system: bool = false, bit: bool = true };
const Role = enum { assumption, guarantee };
const Parser = struct {
    tokens: []Token,
    pos: usize = 0,
    signals: List(Signal) = List(Signal).init(A),
    aliases: List(Alias) = List(Alias).init(A),
    text: List(u8) = List(u8).init(A),
    guarantees: usize = 0,
    safety: usize = 0,
    justice: usize = 0,
    properties: List(Property) = List(Property).init(A),
    fn peek(self: *Parser) []const u8 {
        return self.tokens[self.pos].text;
    }
    fn take(self: *Parser, word: []const u8) bool {
        if (!eq(self.peek(), word)) return false;
        self.pos += 1;
        return true;
    }
    fn fail(self: *Parser, message: []const u8) error{InvalidSva} {
        std.debug.print("line {d}, near '{s}': {s}\n", .{ self.tokens[self.pos].line, self.peek(), message });
        return error.InvalidSva;
    }
    fn expect(self: *Parser, word: []const u8) !void {
        if (!self.take(word)) return self.fail(try fmt("expected '{s}'", .{word}));
    }
    fn identifier(self: *Parser) ![]const u8 {
        const name = self.peek();
        if (!@import("sv_names.zig").plainName(name)) return self.fail("expected a non-keyword SystemVerilog identifier");
        for (name) |c| if (c == '$') return self.fail("dollar signs in identifiers are outside the Spectra-targeted MVP subset");
        self.pos += 1;
        return name;
    }
    fn findSignal(self: *Parser, name: []const u8) ?*Signal {
        for (self.signals.items) |*signal| if (eq(signal.name, name)) return signal;
        return null;
    }
    fn addSignal(self: *Parser, signal: Signal) !void {
        if (self.findSignal(signal.name) != null) return self.fail("duplicate signal");
        if (eq(signal.name, "Zn") or std.mem.startsWith(u8, signal.name, "__sva_") or std.mem.startsWith(u8, signal.name, "__spectra_") or std.mem.startsWith(u8, signal.name, "__bv_")) return self.fail("reserved controller variable name");
        try self.signals.append(signal);
    }
    fn write(self: *Parser, comptime pattern: []const u8, args: anytype) !void {
        try self.text.appendSlice(try fmt(pattern, args));
    }
    fn integer(self: *Parser) !usize {
        const v = std.fmt.parseInt(usize, self.peek(), 10) catch return self.fail("expected a nonnegative integer constant");
        if (v > 8) return self.fail("MVP temporal/repetition bound is at most 8");
        self.pos += 1;
        return v;
    }
    fn range(self: *Parser, n: *Node, default: usize) !void {
        n.low = default;
        n.high = default;
        if (self.take("[")) {
            n.low = try self.integer();
            n.high = n.low;
            if (self.take(":")) n.high = if (self.take("$")) null else try self.integer();
            try self.expect("]");
        } else if (eq(n.op, "##")) {
            n.low = try self.integer();
            n.high = n.low;
        }
        if (n.high) |hi| if (hi < n.low) return self.fail("range upper bound is below its lower bound");
    }
    fn precedence(op: []const u8) u8 {
        if (eq(op, "|->") or eq(op, "|=>")) return 1;
        if (eq(op, "s_until") or eq(op, "until")) return 2;
        if (eq(op, "or")) return 3;
        if (eq(op, "and")) return 4;
        if (eq(op, "intersect") or eq(op, "within")) return 5;
        if (eq(op, "throughout")) return 6;
        if (eq(op, "##")) return 7;
        if (eq(op, "||")) return 8;
        if (eq(op, "&&")) return 9;
        if (eq(op, "|")) return 10;
        if (eq(op, "^")) return 11;
        if (eq(op, "&")) return 12;
        if (eq(op, "==") or eq(op, "!=")) return 13;
        if (eq(op, "<") or eq(op, "<=") or eq(op, ">") or eq(op, ">=")) return 14;
        if (eq(op, "+") or eq(op, "-")) return 15;
        return 0;
    }
    fn expression(self: *Parser, minimum: u8) anyerror!*Node {
        var lhs: *Node = undefined;
        const op = self.peek();
        if (eq(op, "<EOF>")) return self.fail("unexpected end of expression");
        if (self.take("!") or self.take("~") or self.take("not")) {
            lhs = try node(if (eq(op, "~")) "~" else "!", try self.expression(16), null);
        } else if (self.take("(")) {
            lhs = try self.expression(1);
            try self.expect(")");
        } else if (self.take("##")) {
            lhs = try node("##", try node("1", null, null), null);
            try self.range(lhs, 1);
            lhs.rhs = try self.expression(8);
        } else if (self.take("nexttime") or self.take("s_nexttime") or self.take("always") or self.take("s_eventually")) {
            lhs = try node(op, null, null);
            const explicit_range = eq(self.peek(), "[");
            try self.range(lhs, if (eq(op, "s_eventually") or eq(op, "always")) 0 else 1);
            if (!explicit_range and (eq(op, "s_eventually") or eq(op, "always"))) lhs.high = null;
            lhs.lhs = try self.expression(8);
        } else if (self.take("first_match") or self.take("strong") or self.take("weak")) {
            try self.expect("(");
            lhs = try node(op, try self.expression(1), null);
            try self.expect(")");
        } else if (std.mem.startsWith(u8, op, "$")) {
            self.pos += 1;
            if (!eq(op, "$past") and !eq(op, "$rose") and !eq(op, "$fell") and !eq(op, "$stable") and !eq(op, "$changed") and !eq(op, "$sampled")) return self.fail("unsupported sampled-value function");
            try self.expect("(");
            lhs = try node(op, try self.expression(1), null);
            lhs.low = 1;
            if (self.take(",")) {
                if (!eq(op, "$past")) return self.fail("only $past accepts a sample count in this MVP");
                lhs.low = try self.integer();
                if (lhs.low == 0) return self.fail("$past sample count must be positive");
            }
            try self.expect(")");
        } else {
            self.pos += 1;
            if (op.len > 0 and std.ascii.isDigit(op[0])) lhs = try node(op, null, null) else {
                if (self.findSignal(op) == null) {
                    if (eq(self.peek(), "(")) return self.fail("function calls are not executed; expose the result as an input and constrain it with assume property");
                    for (self.aliases.items) |alias| if (eq(alias.name, op)) {
                        lhs = try node(if (alias.property) "@property" else "@sequence", alias.body, null);
                        break;
                    } else {} else return self.fail("expected a declared Boolean signal, sequence or property");
                } else lhs = try node(op, null, null);
            }
        }
        while (true) {
            if (eq(self.peek(), "[") and minimum <= 16) {
                self.pos += 1;
                if (!eq(self.peek(), "*") and !eq(self.peek(), "=")) {
                    const selected = try node("@select", lhs, null);
                    selected.high = try self.integer();
                    selected.low = selected.high.?;
                    if (self.take(":")) selected.low = try self.integer();
                    if (selected.low > selected.high.?) return self.fail("slice must descend");
                    try self.expect("]");
                    lhs = selected;
                    continue;
                }
                const repeat_op = if (self.take("*")) "[*]" else if (self.take("=")) "[=]" else return self.fail("unsupported repetition operator");
                const repeated = try node(repeat_op, lhs, null);
                repeated.low = try self.integer();
                repeated.high = repeated.low;
                if (self.take(":")) repeated.high = if (self.take("$")) null else try self.integer();
                try self.expect("]");
                if (repeated.low == 0) return self.fail("empty repetitions are outside the MVP GR(1) templates");
                if (repeated.high == null or repeated.high.? < repeated.low) return self.fail("repetition requires an ordered finite count range");
                lhs = repeated;
                continue;
            }
            const prec = precedence(self.peek());
            if (prec == 0 or prec < minimum) break;
            const binary = self.peek();
            self.pos += 1;
            const n = try node(binary, lhs, null);
            if (eq(binary, "##")) try self.range(n, 1);
            n.rhs = try self.expression(if (prec == 1) prec else prec + 1);
            lhs = n;
        }
        return lhs;
    }
    fn pure(n: *Node) bool {
        if (n.lhs == null and n.rhs == null) return true;
        if (eq(n.op, "!") or eq(n.op, "~") or eq(n.op, "@select") or std.mem.startsWith(u8, n.op, "$")) return pure(n.lhs.?);
        if (eq(n.op, "&&") or eq(n.op, "||") or eq(n.op, "&") or eq(n.op, "|") or eq(n.op, "^") or eq(n.op, "==") or eq(n.op, "!=") or eq(n.op, "and") or eq(n.op, "or") or eq(n.op, "+") or eq(n.op, "-") or eq(n.op, "<") or eq(n.op, "<=") or eq(n.op, ">") or eq(n.op, ">=")) return pure(n.lhs.?) and pure(n.rhs.?);
        return false;
    }
    fn past(text: []const u8, ticks: usize) anyerror![]const u8 {
        var result = text;
        for (0..ticks) |_| {
            if (!eq(result, "false")) result = try fmt("Y ({s})", .{result});
        }
        return result;
    }
    // Ports are at most 8 bits; unsized decimal operands require 32 bits.
    const Bits = struct { values: [32][]const u8 = undefined, width: usize, system: bool = false, bit: bool = true };
    fn negate(a: []const u8) ![]const u8 {
        if (eq(a, "true")) return "false";
        if (eq(a, "false")) return "true";
        return fmt("!({s})", .{a});
    }
    fn gate(op: []const u8, a: []const u8, b: []const u8) ![]const u8 {
        if (eq(op, "<->")) {
            if (eq(a, b)) return "true";
            if (eq(a, "true")) return b;
            if (eq(b, "true")) return a;
            if (eq(a, "false")) return negate(b);
            if (eq(b, "false")) return negate(a);
        }
        if (eq(op, "&")) {
            if (eq(a, "false") or eq(b, "false")) return "false";
            if (eq(a, "true")) return b;
            if (eq(b, "true")) return a;
        }
        if (eq(op, "|")) {
            if (eq(a, "true") or eq(b, "true")) return "true";
            if (eq(a, "false")) return b;
            if (eq(b, "false")) return a;
        }
        if (eq(op, "xor")) {
            if (eq(a, "false")) return b;
            if (eq(b, "false")) return a;
            if (eq(a, "true")) return negate(b);
            if (eq(b, "true")) return negate(a);
            return fmt("!({s} <-> {s})", .{ a, b });
        }
        return fmt("({s} {s} {s})", .{ a, op, b });
    }
    fn truth(b: Bits) ![]const u8 {
        var result: []const u8 = "false";
        for (b.values[0..b.width]) |v| result = try gate("|", result, v);
        return result;
    }
    fn literal(self: *Parser, text: []const u8) !struct { width: usize, value: u32 } {
        const quote = std.mem.indexOfScalar(u8, text, '\'');
        var width: usize = 32;
        var digits = text;
        var base: u8 = 10;
        if (quote) |q| {
            width = std.fmt.parseInt(usize, text[0..q], 10) catch return self.fail("invalid literal width");
            if (width == 0 or width > 32 or q + 2 >= text.len) return self.fail("literal width must be 1 through 32");
            base = switch (text[q + 1]) {
                'b', 'B' => 2,
                'd', 'D' => 10,
                'h', 'H' => 16,
                else => return self.fail("only unsigned binary, decimal and hexadecimal literals are supported"),
            };
            digits = text[q + 2 ..];
        }
        const clean = try A.alloc(u8, digits.len);
        var count: usize = 0;
        for (digits) |c| if (c != '_') {
            clean[count] = c;
            count += 1;
        };
        const value = std.fmt.parseInt(u32, clean[0..count], base) catch return self.fail("invalid or unknown-valued integer literal");
        return .{ .width = width, .value = value };
    }
    fn bitWidth(self: *Parser, n: *Node) anyerror!usize {
        if (n.lhs == null) {
            if (n.op.len > 0 and std.ascii.isDigit(n.op[0])) return (try self.literal(n.op)).width;
            const signal = self.findSignal(n.op) orelse return self.fail("undeclared signal");
            return signal.width;
        }
        if (eq(n.op, "@select")) {
            const w = try self.bitWidth(n.lhs.?);
            if (n.high.? >= w) return self.fail("select exceeds operand width");
            return n.high.? - n.low + 1;
        }
        if (eq(n.op, "!") or eq(n.op, "&&") or eq(n.op, "||") or eq(n.op, "and") or eq(n.op, "or") or eq(n.op, "==") or eq(n.op, "!=") or eq(n.op, "<") or eq(n.op, "<=") or eq(n.op, ">") or eq(n.op, ">=") or eq(n.op, "$stable") or eq(n.op, "$changed") or eq(n.op, "$rose") or eq(n.op, "$fell")) return 1;
        const left = try self.bitWidth(n.lhs.?);
        return if (n.rhs) |right| @max(left, try self.bitWidth(right)) else left;
    }
    fn signed(self: *Parser, n: *Node) bool {
        if (n.lhs == null) return n.op.len > 0 and std.ascii.isDigit(n.op[0]) and std.mem.indexOfScalar(u8, n.op, '\'') == null;
        if (eq(n.op, "@select") or eq(n.op, "!") or eq(n.op, "&&") or eq(n.op, "||") or eq(n.op, "and") or eq(n.op, "or") or eq(n.op, "==") or eq(n.op, "!=") or eq(n.op, "<") or eq(n.op, "<=") or eq(n.op, ">") or eq(n.op, ">=") or eq(n.op, "$stable") or eq(n.op, "$changed") or eq(n.op, "$rose") or eq(n.op, "$fell")) return false;
        return self.signed(n.lhs.?) and (if (n.rhs) |right| self.signed(right) else true);
    }
    fn bits(self: *Parser, n: *Node, context: usize) anyerror!Bits {
        const width = @max(context, try self.bitWidth(n));
        var result = Bits{ .width = width };
        @memset(&result.values, "false");
        if (n.lhs == null) {
            if (n.op.len > 0 and std.ascii.isDigit(n.op[0])) {
                const lit = try self.literal(n.op);
                for (0..lit.width) |i| result.values[i] = if ((lit.value >> @as(u5, @intCast(i))) & 1 != 0) "true" else "false";
            } else {
                const signal = self.findSignal(n.op) orelse return self.fail("undeclared signal");
                if (eq(signal.name, "clk")) return self.fail("clk is a sampling clock, not a synthesis input");
                result.system = !signal.input and !signal.helper;
                result.bit = signal.bit;
                for (0..signal.width) |i| result.values[i] = if (signal.vector) try fmt("__bv_{s}_{d}", .{ signal.name, i }) else if (signal.helper) try fmt("__sva_{s}", .{signal.name}) else signal.name;
            }
            return result;
        }
        if (eq(n.op, "@select")) {
            const a = try self.bits(n.lhs.?, 0);
            result.system = a.system;
            result.bit = a.bit;
            for (0..n.high.? - n.low + 1) |i| result.values[i] = a.values[n.low + i];
            return result;
        }
        if (eq(n.op, "!") or eq(n.op, "&&") or eq(n.op, "||") or eq(n.op, "and") or eq(n.op, "or")) {
            const a = try self.bits(n.lhs.?, 0);
            result.system = a.system;
            result.bit = a.bit;
            if (eq(n.op, "!")) result.values[0] = try fmt("!({s})", .{try truth(a)}) else {
                const b = try self.bits(n.rhs.?, 0);
                result.system = result.system or b.system;
                result.bit = result.bit and b.bit;
                result.values[0] = try gate(if (eq(n.op, "&&") or eq(n.op, "and")) "&" else "|", try truth(a), try truth(b));
            }
            return result;
        }
        if (std.mem.startsWith(u8, n.op, "$")) {
            // Sampled-value function arguments are self-determined before widening.
            const a = try self.bits(n.lhs.?, 0);
            result.system = a.system;
            result.bit = a.bit;
            if (eq(n.op, "$sampled")) {
                for (0..a.width) |i| result.values[i] = a.values[i];
                return result;
            }
            if (!a.bit) return self.fail("MVP sampled history requires bit operands for defined zero-valued prehistory; use bit signals or an initialized helper register");
            if (eq(n.op, "$past")) {
                for (0..a.width) |i| result.values[i] = try past(a.values[i], n.low);
                return result;
            }
            if (eq(n.op, "$rose") or eq(n.op, "$fell")) {
                const previous = try past(a.values[0], 1);
                result.values[0] = if (eq(n.op, "$rose")) try fmt("({s} & !({s}))", .{ a.values[0], previous }) else try fmt("(!({s}) & {s})", .{ a.values[0], previous });
                return result;
            }
            var same: []const u8 = "true";
            for (0..a.width) |i| same = try gate("&", same, try gate("<->", a.values[i], try past(a.values[i], 1)));
            result.values[0] = if (eq(n.op, "$stable")) same else try negate(same);
            return result;
        }
        if (eq(n.op, "~")) {
            const a = try self.bits(n.lhs.?, width);
            result.system = a.system;
            result.bit = a.bit;
            for (0..width) |i| result.values[i] = try negate(a.values[i]);
            return result;
        }
        const comparison = eq(n.op, "==") or eq(n.op, "!=") or eq(n.op, "<") or eq(n.op, "<=") or eq(n.op, ">") or eq(n.op, ">=");
        // Equality and relational operands share their maximum width; propagate it
        // into arithmetic before evaluating, except across self-determined nodes.
        const operand_width = if (comparison) @max(try self.bitWidth(n.lhs.?), try self.bitWidth(n.rhs.?)) else width;
        const a = try self.bits(n.lhs.?, operand_width);
        const b = try self.bits(n.rhs.?, operand_width);
        result.system = a.system or b.system;
        result.bit = a.bit and b.bit;
        if (comparison) {
            var same: []const u8 = "true";
            var less: []const u8 = "false";
            for (0..operand_width) |i| {
                var ai = if (eq(n.op, ">") or eq(n.op, ">=")) b.values[i] else a.values[i];
                var bi = if (eq(n.op, ">") or eq(n.op, ">=")) a.values[i] else b.values[i];
                if (i + 1 == operand_width and self.signed(n.lhs.?) and self.signed(n.rhs.?)) {
                    ai = try gate("xor", ai, "true");
                    bi = try gate("xor", bi, "true");
                }
                less = try gate("|", try gate("&", try negate(ai), bi), try gate("&", try gate("<->", ai, bi), less));
                same = try gate("&", same, try gate("<->", a.values[i], b.values[i]));
            }
            result.values[0] = if (eq(n.op, "==")) same else if (eq(n.op, "!=")) try negate(same) else if (eq(n.op, "<=") or eq(n.op, ">=")) try gate("|", less, same) else less;
            return result;
        }
        if (eq(n.op, "+") or eq(n.op, "-")) {
            var carry: []const u8 = if (eq(n.op, "-")) "true" else "false";
            for (0..width) |i| {
                const bv = if (eq(n.op, "-")) try gate("xor", b.values[i], "true") else b.values[i];
                const axb = try gate("xor", a.values[i], bv);
                result.values[i] = try gate("xor", axb, carry);
                carry = try gate("|", try gate("&", a.values[i], bv), try gate("&", axb, carry));
            }
            return result;
        }
        for (0..width) |i| result.values[i] = try gate(if (eq(n.op, "^")) "xor" else n.op, a.values[i], b.values[i]);
        return result;
    }
    fn state(self: *Parser, n: *Node) anyerror!State {
        if (!pure(n)) return self.fail("GR(1) template requires a Boolean/past expression here");
        const b = try self.bits(n, 0);
        return .{ .text = try truth(b), .system = b.system, .bit = b.bit };
    }
    fn appendMatch(self: *Parser, list: *List(Match), length: usize, text: []const u8) !void {
        if (length == 0 or length > 16 or list.items.len >= 256) return self.fail("bounded sequence exceeds the MVP match/horizon limit");
        // Merge alternatives of equal duration before composing them.
        for (list.items) |*m| if (m.length == length) {
            m.text = try fmt("({s} | {s})", .{ m.text, text });
            return;
        };
        try list.append(.{ .length = length, .text = text });
    }
    fn concat(self: *Parser, a: []Match, b: []Match, low: usize, high: usize) ![]Match {
        var out = List(Match).init(A);
        for (a) |left| for (b) |right| {
            for (low..high + 1) |delay| {
                const shift = right.length - 1 + delay;
                try self.appendMatch(&out, left.length + shift, try fmt("({s} & {s})", .{ try past(left.text, shift), right.text }));
            }
        };
        return out.toOwnedSlice();
    }
    fn sequence(self: *Parser, n: *Node) anyerror![]Match {
        if (eq(n.op, "@sequence")) return self.sequence(n.lhs.?);
        if (pure(n)) {
            const out = try A.alloc(Match, 1);
            out[0] = .{ .length = 1, .text = (try self.state(n)).text };
            return out;
        }
        if (eq(n.op, "[*]")) {
            const body = try self.sequence(n.lhs.?);
            var result = List(Match).init(A);
            var repeated = body;
            for (1..n.high.? + 1) |count| {
                if (count >= n.low) for (repeated) |m| try self.appendMatch(&result, m.length, m.text);
                if (count < n.high.?) repeated = try self.concat(repeated, body, 1, 1);
            }
            return result.toOwnedSlice();
        }
        if (eq(n.op, "first_match")) {
            const body = try self.sequence(n.lhs.?);
            var result = List(Match).init(A);
            for (body) |m| {
                var text = m.text;
                for (body) |earlier| if (earlier.length < m.length) {
                    text = try fmt("({s} & !({s}))", .{ text, try past(earlier.text, m.length - earlier.length) });
                };
                try self.appendMatch(&result, m.length, text);
            }
            return result.toOwnedSlice();
        }
        if (eq(n.op, "throughout")) {
            const invariant = try self.state(n.lhs.?);
            const body = try self.sequence(n.rhs.?);
            var result = List(Match).init(A);
            for (body) |m| {
                var text = m.text;
                for (0..m.length) |j| text = try fmt("({s} & {s})", .{ text, try past(invariant.text, j) });
                try self.appendMatch(&result, m.length, text);
            }
            return result.toOwnedSlice();
        }
        if (eq(n.op, "##") and n.high == null) return self.fail("unbounded delay is supported as a direct antecedent or a strong response consequent, not inside a bounded sequence operator");
        if (eq(n.op, "[=]")) return self.fail("non-consecutive repetition is supported as a direct antecedent; this placement needs a more general sequence automaton");
        if (n.rhs == null) return self.fail("temporal property is not a bounded sequence");
        const a = try self.sequence(n.lhs.?);
        const b = try self.sequence(n.rhs.?);
        if (eq(n.op, "##")) return self.concat(a, b, n.low, n.high.?);
        var result = List(Match).init(A);
        if (eq(n.op, "or")) {
            for (a) |m| try self.appendMatch(&result, m.length, m.text);
            for (b) |m| try self.appendMatch(&result, m.length, m.text);
        } else if (eq(n.op, "and") or eq(n.op, "intersect")) {
            for (a) |left| for (b) |right| {
                if (eq(n.op, "intersect") and left.length != right.length) continue;
                const length = @max(left.length, right.length);
                try self.appendMatch(&result, length, try fmt("({s} & {s})", .{ try past(left.text, length - left.length), try past(right.text, length - right.length) }));
            };
        } else if (eq(n.op, "within")) {
            for (a) |inner| for (b) |outer| {
                if (inner.length > outer.length) continue;
                for (0..outer.length - inner.length + 1) |offset| try self.appendMatch(&result, outer.length, try fmt("({s} & {s})", .{ outer.text, try past(inner.text, offset) }));
            };
        } else return self.fail("unsupported combination outside the MVP GR(1) templates");
        return result.toOwnedSlice();
    }
    fn suffix(self: *Parser, n: *Node) anyerror![]const u8 {
        if (eq(n.op, "@sequence")) return self.suffix(n.lhs.?);
        if (pure(n)) return (try self.state(n)).text;
        if (eq(n.op, "[=]")) {
            const body = try self.state(n.lhs.?);
            // A sequence cannot start before step zero. Count the first event
            // without requiring a previous sample when n == 1.
            var count = try fmt("O ({s})", .{body.text});
            for (1..n.low) |_| count = try fmt("O ({s} & {s})", .{ body.text, try past(count, 1) });
            return count;
        }
        if (eq(n.op, "##") and n.high == null) {
            const left = try self.suffix(n.lhs.?);
            const right = try self.sequence(n.rhs.?);
            var result: []const u8 = "false";
            for (right) |m| result = try fmt("({s} | ({s} & {s}))", .{ result, m.text, try past(try fmt("O ({s})", .{left}), m.length - 1 + n.low) });
            return result;
        }
        const matches = try self.sequence(n);
        var result: []const u8 = "false";
        for (matches) |m| result = try fmt("({s} | ({s} & {s}))", .{ result, try past("true", m.length - 1), m.text });
        return result;
    }
    fn constraint(self: *Parser, role: Role, justice: bool, expression_text: []const u8) !void {
        if (justice) self.justice += 1 else self.safety += 1;
        try self.write("{s} {s} {s};\n", .{ if (role == .assumption) "asm" else "gar", if (justice) "GF" else "always", expression_text });
    }
    fn lower(self: *Parser, n: *Node, trigger: []const u8, role: Role) anyerror!void {
        if (eq(n.op, "@property")) return self.lower(n.lhs.?, trigger, role);
        if (eq(n.op, "|->") or eq(n.op, "|=>")) {
            if (!eq(trigger, "true")) return self.fail("nested property implications are outside the MVP GR(1) templates");
            const condition = try self.suffix(n.lhs.?);
            return self.lower(n.rhs.?, if (eq(n.op, "|=>")) try past(condition, 1) else condition, role);
        }
        if (eq(n.op, "nexttime") or eq(n.op, "s_nexttime")) {
            if (n.high == null or n.high.? != n.low) return self.fail("nexttime requires one fixed sample count");
            return self.lower(n.lhs.?, try past(trigger, n.low), role);
        }
        if (eq(n.op, "always")) {
            const body = try self.state(n.lhs.?);
            if (n.high) |high| {
                for (n.low..high + 1) |offset| try self.constraint(role, false, try fmt("({s} -> {s})", .{ try past(trigger, offset), body.text }));
                return;
            }
            const start = try past(trigger, n.low);
            return self.constraint(role, false, if (eq(start, "true")) body.text else try fmt("((O ({s})) -> {s})", .{ start, body.text }));
        }
        if (eq(n.op, "s_eventually")) {
            const body = try self.state(n.lhs.?);
            if (n.high) |high| {
                var window: []const u8 = "false";
                for (0..high - n.low + 1) |j| window = try fmt("({s} | {s})", .{ window, try past(body.text, j) });
                return self.constraint(role, false, try fmt("({s} -> {s})", .{ try past(trigger, high), window }));
            }
            if (eq(trigger, "true")) return self.constraint(role, true, body.text);
            const start = try past(trigger, n.low);
            const pending = try fmt("(!({s}) & ((!({s})) S ({s})))", .{ body.text, body.text, start });
            return self.constraint(role, true, try fmt("!({s})", .{pending}));
        }
        if (eq(n.op, "s_until") or eq(n.op, "until")) {
            const p = try self.state(n.lhs.?);
            const q = try self.state(n.rhs.?);
            const pending = try fmt("(!({s}) & ((!({s})) S ({s})))", .{ q.text, q.text, trigger });
            try self.constraint(role, false, try fmt("({s} -> {s})", .{ pending, p.text }));
            if (eq(n.op, "s_until")) try self.constraint(role, true, try fmt("!({s})", .{pending}));
            return;
        }
        if (eq(n.op, "strong") or eq(n.op, "weak")) {
            const body = n.lhs.?;
            if (eq(body.op, "##") and body.high == null and pure(body.lhs.?)) {
                if (eq(n.op, "weak")) return self.fail("weak unbounded sequence completion is outside the MVP templates; use s_eventually or strong when eventual completion is intended");
                const first = try self.state(body.lhs.?);
                try self.constraint(role, false, try fmt("({s} -> {s})", .{ trigger, first.text }));
                const f = try node("s_eventually", body.rhs, null);
                f.low = body.low;
                f.high = null;
                return self.lower(f, trigger, role);
            }
            _ = try self.sequence(body);
            return self.lower(body, trigger, role);
        }
        if (pure(n)) {
            const body = try self.state(n);
            return self.constraint(role, false, if (eq(trigger, "true")) body.text else try fmt("({s} -> {s})", .{ trigger, body.text }));
        }
        const matches = try self.sequence(n);
        var horizon: usize = 0;
        for (matches) |m| horizon = @max(horizon, m.length - 1);
        var condition: []const u8 = "false";
        for (matches) |m| condition = try fmt("({s} | {s})", .{ condition, try past(m.text, horizon - (m.length - 1)) });
        try self.constraint(role, false, try fmt("({s} -> {s})", .{ try past(trigger, horizon), condition }));
    }
    const Property = struct { body: *Node, role: Role, initial: bool, attribute: ?[]const u8, location: usize };
    fn clock(self: *Parser) !void {
        try self.expect("@");
        try self.expect("(");
        try self.expect("posedge");
        try self.expect("clk");
        try self.expect(")");
    }
    fn property(self: *Parser, initial: bool) !void {
        const location = self.pos;
        var attribute: ?[]const u8 = null;
        if (!initial and self.take("(*")) {
            attribute = try self.identifier();
            if (!eq(attribute.?, "safety") and !eq(attribute.?, "justice")) return self.fail("MVP recognizes only safety/justice classification attributes");
            try self.expect("*)");
        }
        if (self.pos + 1 < self.tokens.len and eq(self.tokens[self.pos + 1].text, ":")) {
            _ = try self.identifier();
            try self.expect(":");
        }
        const role: Role = if (self.take("assume")) .assumption else if (self.take("assert")) .guarantee else return self.fail("an explicit assume or assert statement is required; property roles cannot be inferred from dependencies");
        if (!initial) try self.expect("property");
        try self.expect("(");
        if (!initial) {
            if (eq(self.peek(), "@")) try self.clock() else {
                var clocked_alias = false;
                for (self.aliases.items) |alias| if (alias.property and eq(alias.name, self.peek())) {
                    clocked_alias = true;
                };
                if (!clocked_alias) return self.fail("inline properties require @(posedge clk)");
            }
        }
        // An inline clock is mandatory unless this is a named property with its own clock.
        // The named-property declaration parser checks that clock separately.
        const body = try self.expression(1);
        try self.expect(")");
        try self.expect(";");
        try self.properties.append(.{ .body = body, .role = role, .initial = initial, .attribute = attribute, .location = location });
        if (role == .guarantee) self.guarantees += 1;
    }
    fn helperUpdate(self: *Parser) !void {
        if (!@import("sv_names.zig").plainName(self.peek())) return self.fail("always_ff only supports unconditional history-helper updates; expose other RTL values as inputs constrained by assume property");
        const name = try self.identifier();
        const signal = self.findSignal(name) orelse return self.fail("always_ff only supports initialized history helpers; expose other RTL values as inputs constrained by assume property");
        if (!signal.local or signal.wire or signal.vector or signal.next != null) return self.fail("always_ff only supports one update per initialized history helper; expose other RTL values as inputs constrained by assume property");
        signal.helper = true;
        try self.expect("<=");
        const body = try self.expression(1);
        if (!pure(body)) return self.fail("helper next state must be Boolean/past logic");
        signal.next = body;
        try self.expect(";");
    }
    fn dependsSystem(self: *Parser, n: *Node, visited: u64) anyerror!bool {
        if (n.lhs == null and n.rhs == null) {
            for (self.signals.items, 0..) |signal, i| if (eq(signal.name, n.op)) {
                if (!signal.helper) return !signal.input;
                if (i >= 64) return self.fail("too many helper registers");
                const mask = @as(u64, 1) << @intCast(i);
                if (visited & mask != 0) return false;
                return self.dependsSystem(signal.next.?, visited | mask);
            };
            return false;
        }
        return (if (n.lhs) |left| try self.dependsSystem(left, visited) else false) or (if (n.rhs) |right| try self.dependsSystem(right, visited) else false);
    }
    fn parse(self: *Parser) ![]const u8 {
        try self.expect("module");
        const module = try self.identifier();
        try self.write("module {s}\n", .{module});
        try self.expect("(");
        var direction: ?bool = null;
        var bit = false;
        var width: usize = 1;
        var vector = false;
        var clock_found = false;
        var output_found = false;
        while (true) {
            if (self.take("input")) {
                direction = true;
                bit = self.take("bit");
                if (!bit) try self.expect("logic");
                _ = self.take("unsigned");
                width = 1;
                vector = false;
                if (self.take("[")) {
                    const high = try self.integer();
                    try self.expect(":");
                    try self.expect("0");
                    try self.expect("]");
                    width = high + 1;
                    vector = true;
                    if (width > 8) return self.fail("vector width must be 1 through 8");
                }
            } else if (self.take("output")) {
                direction = false;
                bit = self.take("bit");
                if (!bit) try self.expect("logic");
                _ = self.take("unsigned");
                width = 1;
                vector = false;
                if (self.take("[")) {
                    const high = try self.integer();
                    try self.expect(":");
                    try self.expect("0");
                    try self.expect("]");
                    width = high + 1;
                    vector = true;
                    if (width > 8) return self.fail("vector width must be 1 through 8");
                }
            }
            const input = direction orelse return self.fail("ports require input/output bit or logic");
            const name = try self.identifier();
            try self.addSignal(.{ .name = name, .input = input, .bit = bit, .width = width, .vector = vector });
            if (eq(name, "clk")) {
                if (!input or vector) return self.fail("clk must be a scalar input");
                clock_found = true;
            } else {
                output_found = output_found or !input;
                if (vector) {
                    try self.write("// sva-vector {s} {s} {d}\n", .{ if (input) "input" else "output", name, width });
                    for (0..width) |i| try self.write("{s} boolean __bv_{s}_{d};\n", .{ if (input) "env" else "sys", name, i });
                } else try self.write("{s} boolean {s};\n", .{ if (input) "env" else "sys", name });
            }
            if (self.take(")")) break;
            try self.expect(",");
        }
        if (!clock_found or !output_found) return self.fail("a module needs input clk and at least one Boolean output");
        try self.expect(";");
        while (!self.take("endmodule")) {
            if (eq(self.peek(), "<EOF>")) return self.fail("missing endmodule");
            if (eq(self.peek(), "wire") or eq(self.peek(), "bit") or eq(self.peek(), "logic")) {
                const wire = self.take("wire");
                const local_bit = self.take("bit");
                if (wire and local_bit) return self.fail("wire requires a four-state net type; use wire logic or a bit variable");
                if (!local_bit and !self.take("logic") and !wire) return self.fail("expected bit or logic");
                _ = self.take("unsigned");
                var local_width: usize = 1;
                var local_vector = false;
                if (self.take("[")) {
                    const high = try self.integer();
                    try self.expect(":");
                    try self.expect("0");
                    try self.expect("]");
                    local_width = high + 1;
                    local_vector = true;
                    if (local_width > 8) return self.fail("vector width must be 1 through 8");
                }
                while (true) {
                    const name = try self.identifier();
                    var initial: ?bool = null;
                    if (self.take("=")) {
                        if (wire or local_vector) return self.fail("initialization only supports scalar history helpers");
                        const v = try self.expression(1);
                        if (!eq(v.op, "0") and !eq(v.op, "1") and !eq(v.op, "1'b0") and !eq(v.op, "1'b1")) return self.fail("helper initialization requires 0 or 1");
                        initial = eq(v.op, "1") or eq(v.op, "1'b1");
                    }
                    try self.addSignal(.{ .name = name, .input = false, .bit = local_bit, .local = true, .wire = wire, .helper = initial != null, .initial = initial, .width = local_width, .vector = local_vector });
                    if (!self.take(",")) break;
                }
                try self.expect(";");
            } else if (self.take("initial")) {
                if (eq(self.peek(), "assert") or eq(self.peek(), "assume")) {
                    try self.property(true);
                } else {
                    if (!@import("sv_names.zig").plainName(self.peek())) return self.fail("initial RTL is not executed; expose its value as an input and constrain it with assume property");
                    const name = try self.identifier();
                    const signal = self.findSignal(name) orelse return self.fail("initial RTL is not executed; expose its value as an input and constrain it with assume property");
                    if (!signal.local or signal.wire or signal.vector or signal.initial != null) return self.fail("initial RTL only supports one constant initialization per history helper; expose other values as inputs constrained by assume property");
                    signal.helper = true;
                    try self.expect("=");
                    const v = try self.expression(1);
                    if (!eq(v.op, "0") and !eq(v.op, "1") and !eq(v.op, "1'b0") and !eq(v.op, "1'b1")) return self.fail("helper initialization requires 0 or 1");
                    signal.initial = eq(v.op, "1") or eq(v.op, "1'b1");
                    try self.expect(";");
                }
            } else if (self.take("always_ff")) {
                if (self.pos + 4 >= self.tokens.len or !eq(self.tokens[self.pos].text, "@") or !eq(self.tokens[self.pos + 1].text, "(") or !eq(self.tokens[self.pos + 2].text, "posedge") or !eq(self.tokens[self.pos + 3].text, "clk") or !eq(self.tokens[self.pos + 4].text, ")")) return self.fail("always_ff only supports history helpers clocked by posedge clk; expose other RTL values as inputs constrained by assume property");
                try self.clock();
                if (self.take("begin")) {
                    while (!self.take("end")) try self.helperUpdate();
                } else try self.helperUpdate();
            } else if (eq(self.peek(), "sequence") or eq(self.peek(), "property")) {
                const is_property = self.take("property");
                if (!is_property) try self.expect("sequence");
                const name = try self.identifier();
                try self.expect(";");
                if (eq(self.peek(), "@")) try self.clock() else if (is_property) return self.fail("named properties require @(posedge clk)");
                const body = try self.expression(1);
                try self.expect(";");
                try self.expect(if (is_property) "endproperty" else "endsequence");
                if (self.findSignal(name) != null) return self.fail("alias name collides with a signal");
                for (self.aliases.items) |alias| if (eq(alias.name, name)) return self.fail("duplicate sequence/property name");
                try self.aliases.append(.{ .name = name, .body = body, .property = is_property });
            } else if (eq(self.peek(), "assign") or eq(self.peek(), "always") or eq(self.peek(), "always_comb") or eq(self.peek(), "always_latch") or eq(self.peek(), "final") or eq(self.peek(), "reg") or eq(self.peek(), "tri")) {
                // Assumptions constrain modeled inputs; they do not execute RTL.
                return self.fail("procedural RTL is not executed; expose the value as an input and constrain it with assume property");
            } else if (eq(self.peek(), "function") or eq(self.peek(), "task")) {
                return self.fail("functions and tasks are not executed; expose the result as an input and constrain it with assume property");
            } else if (@import("sv_names.zig").plainName(self.peek()) and self.pos + 1 < self.tokens.len and (@import("sv_names.zig").plainName(self.tokens[self.pos + 1].text) or eq(self.tokens[self.pos + 1].text, "#"))) {
                return self.fail("module instances are not executed; expose internal values as inputs and constrain them with assume property");
            } else if (@import("sv_names.zig").plainName(self.peek()) and self.pos + 1 < self.tokens.len and eq(self.tokens[self.pos + 1].text, "(")) {
                return self.fail("function and task calls are not executed; expose the result as an input and constrain it with assume property");
            } else try self.property(false);
        }
        if (!eq(self.peek(), "<EOF>")) return self.fail("only one module is supported");
        if (self.guarantees == 0) return self.fail("at least one guarantee is required");
        // Module-local nets are system-owned; properties never infer their ownership.
        for (self.signals.items) |signal| if (signal.local and !signal.helper) {
            if (signal.vector) {
                try self.write("// sva-vector internal {s} {d}\n", .{ signal.name, signal.width });
                for (0..signal.width) |i| {
                    try self.write("// sva-internal __bv_{s}_{d}\nsys boolean __bv_{s}_{d};\n", .{ signal.name, i, signal.name, i });
                }
            } else try self.write("// sva-internal {s}\nsys boolean {s};\n", .{ signal.name, signal.name });
        };
        for (self.signals.items) |signal| if (signal.helper) {
            if (signal.initial == null or signal.next == null) return self.fail("every helper register requires an initial value and an always_ff update");
            // Assignment to a scalar keeps the least significant RHS bit.
            const next = try self.bits(signal.next.?, 1);
            try self.write("monitor boolean __sva_{s} {{\n initially (__sva_{s} = {s});\n G (next(__sva_{s}) <-> {s});\n}}\n", .{ signal.name, signal.name, if (signal.initial.?) "true" else "false", signal.name, next.values[0] });
        };
        for (self.properties.items, 0..) |p, i| {
            const end_position = self.pos;
            self.pos = p.location;
            // Conservative contract discipline for the MVP. A role is never guessed.
            if (p.role == .assumption and try self.dependsSystem(p.body, 0)) return self.fail("MVP GR(1) assumptions must depend on inputs/input history only; cannot constrain next-cycle outputs");
            const safety_before = self.safety;
            const justice_before = self.justice;
            if (p.initial) {
                const body = try self.state(p.body);
                try self.write("{s} initially {s};\n", .{ if (p.role == .assumption) "asm" else "gar", body.text });
            } else try self.lower(p.body, "true", p.role);
            if (p.attribute) |attribute| {
                if (eq(attribute, "safety") and self.justice != justice_before) return self.fail("safety attribute conflicts with a liveness/justice requirement");
                if (eq(attribute, "justice") and self.justice == justice_before) return self.fail("justice attribute conflicts with a safety-only requirement");
            }
            self.pos = end_position;
            std.debug.print("property {d}: {s}, {s}\n", .{ i + 1, if (p.role == .assumption) "assumption" else "guarantee", if (p.initial) "initial" else if (self.justice != justice_before and self.safety != safety_before) "safety + justice" else if (self.justice != justice_before) "justice" else "safety" });
        }
        return self.text.toOwnedSlice();
    }
};
pub fn compile(source: []const u8) ![]const u8 {
    var parser = Parser{ .tokens = try lex(source) };
    return parser.parse();
}
