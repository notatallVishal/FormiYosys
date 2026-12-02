//! @file : src/full_sva_syntax.zig
//! @brief : Native SystemVerilog assertion grammar and source-preserving syntax tree.
//! Shared syntax inventory for the default full-language synthesis frontend.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
pub const A = std.heap.page_allocator;
const List = std.array_list.Managed;
/// @brief : Compare text without allocating.
/// @param[in] a : Allocator owning newly created data.
/// @param[in] b : B used by this operation.
/// @return : True when the documented condition holds; false otherwise.
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
/// @type Token : Token representation used by full sva syntax.
pub const Token = struct { source: []const u8, text: []const u8, offset: usize, end: usize, line: usize, column: usize };
/// @type Node : Node representation used by full sva syntax.
pub const Node = struct {
    source: []const u8,
    kind: []const u8,
    op: []const u8,
    text: []const u8,
    line: usize,
    column: usize,
    children: []*Node,
};
/// @type Mode : Mode representation used by full sva syntax.
pub const Mode = enum { property, sequence, expression };
/// @type Tree : Tree representation used by full sva syntax.
pub const Tree = struct { path: []const u8, source: []const u8, tokens: []Token };
/// @brief : Tokenize source while retaining source locations.
/// @param[in] path : Source or artifact path.
/// @param[in] source : Input source text or syntax representation.
/// @return : The computed result on success.
/// @error : InvalidCharacter, InvalidLineDirective, SyntaxError, UnterminatedString. Propagates
/// allocation and called-operation failures.
pub fn lex(path: []const u8, source: []const u8) !Tree {
    var tokens = List(Token).init(A);
    var pos: usize = 0;
    var line: usize = 1;
    var column: usize = 1;
    var current_source = path;
    while (pos < source.len) {
        if (std.mem.startsWith(u8, source[pos..], "`line ")) {
            pos += 6;
            while (pos < source.len and source[pos] == ' ') pos += 1;
            const first = pos;
            while (pos < source.len and std.ascii.isDigit(source[pos])) pos += 1;
            const next_line = std.fmt.parseInt(usize, source[first..pos], 10) catch return error.InvalidLineDirective;
            while (pos < source.len and source[pos] == ' ') pos += 1;
            if (pos >= source.len or source[pos] != '"') return error.InvalidLineDirective;
            pos += 1;
            const filename = pos;
            while (pos < source.len and source[pos] != '"') pos += 1;
            if (pos >= source.len) return error.InvalidLineDirective;
            current_source = source[filename..pos];
            while (pos < source.len and source[pos] != '\n') pos += 1;
            if (pos < source.len) pos += 1;
            line = next_line;
            column = 1;
            continue;
        }
        if (std.ascii.isWhitespace(source[pos])) {
            if (source[pos] == '\n') {
                line += 1;
                column = 1;
            } else column += 1;
            pos += 1;
            continue;
        }
        if (std.mem.startsWith(u8, source[pos..], "//")) {
            while (pos < source.len and source[pos] != '\n') : (pos += 1) column += 1;
            continue;
        }
        if (std.mem.startsWith(u8, source[pos..], "/*")) {
            pos += 2;
            column += 2;
            while (pos + 1 < source.len and !std.mem.startsWith(u8, source[pos..], "*/")) : (pos += 1) {
                if (source[pos] == '\n') {
                    line += 1;
                    column = 1;
                } else column += 1;
            }
            if (pos + 1 >= source.len) {
                std.debug.print("{s}:{d}: unterminated comment\n", .{ path, line });
                return error.SyntaxError;
            }
            pos += 2;
            column += 2;
            continue;
        }
        const start = pos;
        const token_line = line;
        const token_column = column;
        if (source[pos] == '"') {
            pos += 1;
            while (pos < source.len and source[pos] != '"') : (pos += 1) {
                if (source[pos] == '\\') {
                    pos += 1;
                    if (pos >= source.len) return error.SyntaxError;
                }
                if (source[pos] == '\n') {
                    line += 1;
                    column = 1;
                }
            }
            if (pos == source.len) return error.UnterminatedString;
            pos += 1;
        } else if (source[pos] == '\\') {
            pos += 1;
            while (pos < source.len and !std.ascii.isWhitespace(source[pos])) : (pos += 1) {}
        } else if (std.ascii.isAlphabetic(source[pos]) or source[pos] == '_' or source[pos] == '$' or source[pos] == '`') {
            pos += 1;
            while (pos < source.len and (std.ascii.isAlphanumeric(source[pos]) or source[pos] == '_' or source[pos] == '$')) : (pos += 1) {}
        } else if (std.ascii.isDigit(source[pos])) {
            pos += 1;
            while (pos < source.len and (std.ascii.isAlphanumeric(source[pos]) or source[pos] == '_' or source[pos] == '\'' or source[pos] == '?' or source[pos] == '.' or ((source[pos] == '+' or source[pos] == '-') and pos > start and (source[pos - 1] == 'e' or source[pos - 1] == 'E')))) : (pos += 1) {}
        } else if (source[pos] == '\'' and pos + 1 < source.len and std.mem.indexOfScalar(u8, "01xXzZsSbBoOdDhH", source[pos + 1]) != null) {
            pos += 2;
            while (pos < source.len and (std.ascii.isAlphanumeric(source[pos]) or source[pos] == '_' or source[pos] == '?')) : (pos += 1) {}
        } else {
            var found = false;
            for ([_][]const u8{ "<<<=", ">>>=", "<<=", ">>=", "<<<", ">>>", "|->", "|=>", "#-#", "#=#", "===", "!==", "==?", "!=?", "<->", "->>", "**", "&&", "||", "==", "!=", "<=", ">=", "<<", ">>", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "~&", "~|", "~^", "^~", "##", "::", "+:", "-:", "->", "=>", "(*", "*)" }) |op| {
                if (std.mem.startsWith(u8, source[pos..], op)) {
                    pos += op.len;
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (source[pos] < 32 or source[pos] > 126) return error.InvalidCharacter;
                pos += 1;
            }
        }
        try tokens.append(.{ .source = current_source, .text = source[start..pos], .offset = start, .end = pos, .line = token_line, .column = token_column });
        column += pos - start;
    }
    try tokens.append(.{ .source = current_source, .text = "<EOF>", .offset = source.len, .end = source.len, .line = line, .column = column });
    return .{ .path = path, .source = source, .tokens = try tokens.toOwnedSlice() };
}
/// @type Parser : Parser representation used by full sva syntax.
pub const Parser = struct {
    tree: Tree,
    pos: usize = 0,
    disable_allowed: bool = false,
    /// @brief : Inspect the next token without consuming it.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    pub fn peek(self: *Parser) []const u8 {
        return self.tree.tokens[self.pos].text;
    }
    /// @brief : Consume the next token only when it matches the requested text.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] word : Packed-word index or expected token.
    /// @return : True when the documented condition holds; false otherwise.
    pub fn take(self: *Parser, word: []const u8) bool {
        if (!eq(self.peek(), word)) return false;
        self.pos += 1;
        return true;
    }
    /// @brief : Report a source-located parse failure.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] message : Message used by this operation.
    /// @return : The computed result on success.
    pub fn fail(self: *Parser, message: []const u8) error{SyntaxError} {
        const t = self.tree.tokens[self.pos];
        std.debug.print("{s}:{d}:{d}: {s}; near '{s}'\n", .{ t.source, t.line, t.column, message, t.text });
        return error.SyntaxError;
    }
    /// @brief : Require and consume the expected token.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] word : Packed-word index or expected token.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn expect(self: *Parser, word: []const u8) !void {
        if (!self.take(word)) return self.fail(try std.fmt.allocPrint(A, "expected '{s}'", .{word}));
    }
    /// @brief : Read and validate an identifier.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn identifier(self: *Parser) ![]const u8 {
        const t = self.peek();
        if (t.len == 0 or !(std.ascii.isAlphabetic(t[0]) or t[0] == '_' or t[0] == '\\')) return self.fail("expected identifier");
        if (t[0] != '\\' and !@import("sv_names.zig").plainName(t)) return self.fail("reserved keyword is not an identifier");
        self.pos += 1;
        return t;
    }
    /// @brief : Make for full sva syntax.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] kind : Kind used by this operation.
    /// @param[in] op : Op used by this operation.
    /// @param[in] start : Start used by this operation.
    /// @param[in] children : Children used by this operation.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn make(self: *Parser, kind: []const u8, op: []const u8, start: usize, children: []const *Node) !*Node {
        const n = try A.create(Node);
        const first = self.tree.tokens[start];
        const end = if (self.pos > start) self.tree.tokens[self.pos - 1].end else first.end;
        n.* = .{ .source = first.source, .kind = kind, .op = op, .text = self.tree.source[first.offset..end], .line = first.line, .column = first.column, .children = try A.dupe(*Node, children) };
        return n;
    }
    /// @brief : Balanced for full sva syntax.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] open : Open used by this operation.
    /// @param[in] close : Close used by this operation.
    /// @param[in] kind : Kind used by this operation.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn balanced(self: *Parser, open: []const u8, close: []const u8, kind: []const u8) anyerror!*Node {
        const start = self.pos;
        try self.expect(open);
        var parts = List(*Node).init(A);
        while (!self.take(close)) {
            if (eq(self.peek(), "<EOF>")) return self.fail("unclosed delimiter");
            if (eq(self.peek(), "(")) try parts.append(try self.balanced("(", ")", "group")) else if (eq(self.peek(), "[")) try parts.append(try self.balanced("[", "]", "range")) else if (eq(self.peek(), "{")) try parts.append(try self.balanced("{", "}", "concatenation")) else {
                if (eq(self.peek(), ")") or eq(self.peek(), "]") or eq(self.peek(), "}")) return self.fail("mismatched delimiter");
                const token = self.pos;
                self.pos += 1;
                try parts.append(try self.make("token", self.tree.tokens[token].text, token, &.{}));
            }
        }
        return self.make(kind, open, start, parts.items);
    }
    /// @brief : Scalar group for full sva syntax.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] kind : Kind used by this operation.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn scalarGroup(self: *Parser, kind: []const u8) anyerror!*Node {
        const start = self.pos;
        try self.expect("(");
        const expression_node = try self.expression(1, .expression);
        try self.expect(")");
        return self.make(kind, "()", start, &.{expression_node});
    }
    /// @brief : Event group for full sva syntax.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn eventGroup(self: *Parser) anyerror!*Node {
        const start = self.pos;
        try self.expect("(");
        var events = List(*Node).init(A);
        while (true) {
            const first = self.pos;
            const edge = if (self.take("posedge")) "posedge" else if (self.take("negedge")) "negedge" else if (self.take("edge")) "edge" else "";
            var expression_node = if (eq(self.peek(), "(")) try self.eventGroup() else try self.expression(1, .expression);
            if (self.take("iff")) expression_node = try self.make("event_iff", "iff", first, &.{ expression_node, try self.expression(1, .expression) });
            if (edge.len > 0) expression_node = try self.make("edge", edge, first, &.{expression_node});
            try events.append(expression_node);
            if (self.take(")")) break;
            if (!self.take("or")) try self.expect(",");
        }
        return self.make("clock_event", "()", start, events.items);
    }
    /// @brief : Return the binding strength of an operator.
    /// @param[in] op : Op used by this operation.
    /// @return : The computed result on success.
    fn precedence(op: []const u8) u8 {
        // IEEE 1800 sequence/property precedence, low to high.
        if (eq(op, "|->") or eq(op, "|=>") or eq(op, "#-#") or eq(op, "#=#")) return 1;
        if (eq(op, "until") or eq(op, "s_until") or eq(op, "until_with") or eq(op, "s_until_with") or eq(op, "implies")) return 2;
        if (eq(op, "iff")) return 3;
        if (eq(op, "or")) return 4;
        if (eq(op, "and")) return 5;
        if (eq(op, "intersect")) return 6;
        if (eq(op, "within")) return 7;
        if (eq(op, "throughout")) return 8;
        if (eq(op, "##")) return 10;
        if (eq(op, "?")) return 11;
        if (eq(op, "||")) return 12;
        if (eq(op, "&&")) return 13;
        if (eq(op, "|")) return 14;
        if (eq(op, "^") or eq(op, "~^") or eq(op, "^~")) return 15;
        if (eq(op, "&")) return 16;
        if (eq(op, "==") or eq(op, "!=") or eq(op, "===") or eq(op, "!==") or eq(op, "==?") or eq(op, "!=?")) return 17;
        if (eq(op, "<") or eq(op, ">") or eq(op, "<=") or eq(op, ">=") or eq(op, "inside") or eq(op, "dist")) return 18;
        if (eq(op, "<<") or eq(op, ">>") or eq(op, "<<<") or eq(op, ">>>")) return 19;
        if (eq(op, "+") or eq(op, "-")) return 20;
        if (eq(op, "*") or eq(op, "/") or eq(op, "%")) return 21;
        if (eq(op, "**")) return 22;
        return 0;
    }
    // Syntax categories overlap: every scalar is also a sequence, and every
    // sequence is also a property. Calls remain ambiguous until name resolution.
    /// @brief : Scalar for full sva syntax.
    /// @param[in,out] n : Expression node or requested element count.
    /// @return : True when the documented condition holds; false otherwise.
    fn scalar(n: *Node) bool {
        if (eq(n.kind, "atom") or eq(n.kind, "call") or eq(n.kind, "member") or eq(n.kind, "select") or eq(n.kind, "cast") or eq(n.kind, "concatenation") or eq(n.kind, "assignment_pattern") or eq(n.kind, "with")) return true;
        if (eq(n.kind, "group")) return n.children.len == 1 and scalar(n.children[0]);
        if (eq(n.kind, "unary")) return !eq(n.op, "not") and scalar(n.children[0]);
        if (eq(n.kind, "binary")) return precedence(n.op) >= 11 and scalar(n.children[0]) and scalar(n.children[1]);
        if (eq(n.kind, "ternary")) return scalar(n.children[0]) and scalar(n.children[1]) and scalar(n.children[2]);
        return false;
    }
    /// @brief : Expand a supported finite sequence into its possible matches.
    /// @param[in,out] n : Expression node or requested element count.
    /// @return : True when the documented condition holds; false otherwise.
    fn sequence(n: *Node) bool {
        if (scalar(n)) return true;
        if (eq(n.kind, "group")) return sequence(n.children[0]);
        if (eq(n.kind, "sequence_wrapper")) return eq(n.op, "first_match");
        if (eq(n.kind, "repetition") or eq(n.kind, "sequence_concat") or eq(n.kind, "delayed_sequence")) return true;
        if (eq(n.kind, "clocked")) return sequence(n.children[1]);
        if (eq(n.kind, "binary")) return precedence(n.op) >= 4 and precedence(n.op) <= 8 and sequence(n.children[0]) and sequence(n.children[1]);
        return false;
    }
    /// @brief : Validate range for full sva syntax.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in,out] range : Range used by this operation.
    /// @param[in] kind : Kind used by this operation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn validateRange(self: *Parser, range: *Node, kind: []const u8) !void {
        const tree = try lex(self.tree.path, range.text);
        const tokens = tree.tokens;
        if (tokens.len < 4) return self.fail("empty temporal/repetition range");
        const end = tokens.len - 2;
        if (eq(kind, "repetition_range")) {
            const op = tokens[1].text;
            if (eq(op, "+")) {
                if (end != 2) return self.fail("[+] takes no count");
                return;
            }
            if (eq(op, "*") and end == 2) return;
            if (end <= 2) return self.fail("repetition requires a count");
            if (eq(tokens[2].text, ":")) return self.fail("missing repetition lower bound");
        } else if (eq(kind, "delay_range")) {
            if (end == 2 and (eq(tokens[1].text, "*") or eq(tokens[1].text, "+"))) return;
            var colon = false;
            for (tokens[1..end]) |t| if (eq(t.text, ":")) {
                colon = true;
            };
            if (!colon) return self.fail("cycle delay range requires lower:upper bounds");
        }
        if (eq(tokens[end - 1].text, ":")) return self.fail("missing range upper bound");
    }
    /// @brief : Delay for full sva syntax.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn delay(self: *Parser) !*Node {
        const start = self.pos;
        if (eq(self.peek(), "[")) {
            const range = try self.balanced("[", "]", "delay_range");
            try self.validateRange(range, "delay_range");
            return range;
        }
        if (eq(self.peek(), "(")) return self.balanced("(", ")", "delay_constant");
        const word = self.peek();
        if (eq(word, "<EOF>") or eq(word, ")") or eq(word, ";")) return self.fail("expected cycle delay");
        self.pos += 1;
        return self.make("delay_constant", word, start, &.{});
    }
    /// @brief : Parse an expression using precedence climbing.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] minimum : Minimum accepted operator precedence.
    /// @param[in] mode : Requested synthesis or reset mode.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    pub fn expression(self: *Parser, minimum: u8, mode: Mode) anyerror!*Node {
        const start = self.pos;
        const word = self.peek();
        const allow_disable = self.disable_allowed;
        self.disable_allowed = false;
        var lhs: *Node = undefined;
        if (eq(word, "<EOF>")) return self.fail("expected assertion expression");
        if (self.take("++") or self.take("--")) {
            lhs = try self.make("increment", word, start, &.{try self.expression(23, .expression)});
        } else if (eq(word, "not") and mode != .property) {
            return self.fail("not requires a property context");
        } else if (self.take("not") or self.take("!") or self.take("~") or self.take("+") or self.take("-") or self.take("&") or self.take("|") or self.take("^") or self.take("~&") or self.take("~|")) {
            const operand = try self.expression(if (eq(word, "not")) 6 else 23, mode);
            if (!eq(word, "not") and !scalar(operand)) return self.fail("scalar unary operator requires a scalar operand");
            lhs = try self.make("unary", word, start, &.{operand});
        } else if (self.take("@")) {
            if (mode == .expression) return self.fail("clocking requires a sequence or property context");
            const event = if (eq(self.peek(), "(")) try self.eventGroup() else blk: {
                const at = self.pos;
                _ = try self.identifier();
                break :blk try self.make("clock_event", "@", at, &.{});
            };
            self.disable_allowed = allow_disable;
            lhs = try self.make("clocked", "@", start, &.{ event, try self.expression(1, mode) });
        } else if (self.take("disable")) {
            if (!allow_disable or mode == .sequence or mode == .expression) return self.fail("disable iff is allowed only in a property specification");
            try self.expect("iff");
            const condition = try self.scalarGroup("disable_condition");
            lhs = try self.make("disable_iff", "disable iff", start, &.{ condition, try self.expression(1, mode) });
        } else if (self.take("if")) {
            if (mode != .property) return self.fail("if requires a property context");
            var parts = List(*Node).init(A);
            try parts.append(try self.scalarGroup("condition"));
            try parts.append(try self.expression(1, mode));
            if (self.take("else")) try parts.append(try self.expression(1, mode));
            lhs = try self.make("conditional", "if", start, parts.items);
        } else if (self.take("case")) {
            if (mode != .property) return self.fail("case requires a property context");
            var parts = List(*Node).init(A);
            try parts.append(try self.scalarGroup("selector"));
            while (!self.take("endcase")) {
                const item_start = self.pos;
                var item = List(*Node).init(A);
                if (!self.take("default")) {
                    try item.append(try self.expression(11, .expression));
                    while (self.take(",")) try item.append(try self.expression(11, .expression));
                    try self.expect(":");
                } else _ = self.take(":");
                try item.append(try self.expression(1, .property));
                try self.expect(";");
                try parts.append(try self.make("case_item", "case", item_start, item.items));
            }
            if (parts.items.len == 1) return self.fail("property case requires an item");
            lhs = try self.make("case", "case", start, parts.items);
        } else if (self.take("accept_on") or self.take("reject_on") or self.take("sync_accept_on") or self.take("sync_reject_on")) {
            if (mode != .property) return self.fail("accept/reject requires a property");
            const condition = try self.scalarGroup("condition");
            lhs = try self.make("abort", word, start, &.{ condition, try self.expression(1, mode) });
        } else if (self.take("nexttime") or self.take("s_nexttime") or self.take("always") or self.take("s_always") or self.take("eventually") or self.take("s_eventually")) {
            if (mode != .property) return self.fail("future temporal operator requires a property");
            var parts = List(*Node).init(A);
            if (eq(self.peek(), "[")) {
                const range = try self.balanced("[", "]", "temporal_range");
                try self.validateRange(range, "temporal_range");
                if ((eq(word, "nexttime") or eq(word, "s_nexttime")) and std.mem.indexOfScalar(u8, range.text, ':') != null) return self.fail("nexttime takes a fixed count, not a range");
                if (!(eq(word, "nexttime") or eq(word, "s_nexttime")) and std.mem.indexOfScalar(u8, range.text, ':') == null) return self.fail("temporal interval requires lower:upper bounds");
                if ((eq(word, "s_always") or eq(word, "eventually")) and std.mem.indexOfScalar(u8, range.text, '$') != null) return self.fail("this temporal form requires a bounded upper limit");
                try parts.append(range);
            }
            if ((eq(word, "s_always") or eq(word, "eventually")) and parts.items.len == 0) return self.fail("temporal operator requires a range");
            try parts.append(try self.expression(if (eq(word, "nexttime") or eq(word, "s_nexttime")) 6 else 1, mode));
            lhs = try self.make("temporal", word, start, parts.items);
        } else if (self.take("first_match") or self.take("strong") or self.take("weak")) {
            if (eq(word, "first_match") and mode == .expression) return self.fail("first_match requires a sequence context");
            if (!eq(word, "first_match") and mode != .property) return self.fail("strong/weak requires a property context");
            try self.expect("(");
            var parts = List(*Node).init(A);
            try parts.append(try self.expression(1, .sequence));
            if (!eq(word, "first_match") and eq(self.peek(), ",")) return self.fail("match items require first_match or a sequence group");
            while (self.take(",")) try parts.append(try self.matchItem());
            try self.expect(")");
            lhs = try self.make("sequence_wrapper", word, start, parts.items);
        } else if (self.take("##")) {
            if (mode == .expression) return self.fail("cycle delay requires a sequence context");
            const range = try self.delay();
            lhs = try self.make("delayed_sequence", "##", start, &.{ range, try self.expression(11, .sequence) });
        } else if (self.take("(")) {
            var parts = List(*Node).init(A);
            try parts.append(try self.expression(1, mode));
            while (self.take(",")) try parts.append(try self.matchItem());
            try self.expect(")");
            lhs = try self.make("group", "()", start, parts.items);
        } else if (self.take("'")) {
            lhs = try self.balanced("{", "}", "assignment_pattern");
        } else if (eq(word, "{")) {
            lhs = try self.balanced("{", "}", "concatenation");
        } else {
            if (eq(word, ")") or eq(word, "]") or eq(word, ";") or eq(word, "else") or eq(word, "endcase") or eq(word, ":")) return self.fail("expected expression operand");
            if (!(std.ascii.isAlphanumeric(word[0]) or word[0] == '_' or word[0] == '$' or word[0] == '\\' or word[0] == '\'' or word[0] == '`' or word[0] == '"')) return self.fail("invalid expression operand");
            self.pos += 1;
            lhs = try self.make("atom", word, start, &.{});
        }
        while (true) {
            if (eq(self.peek(), "(") and minimum <= 24) {
                self.pos += 1;
                var arguments = List(*Node).init(A);
                try arguments.append(lhs);
                while (!self.take(")")) {
                    if (self.take(",")) {
                        try arguments.append(try self.make("empty_argument", "", self.pos - 1, &.{}));
                        continue;
                    }
                    if (self.take(".")) {
                        const named = self.pos;
                        const name = try self.identifier();
                        const arg = try self.balanced("(", ")", "named_argument");
                        try arguments.append(try self.make("named_argument", name, named, &.{arg}));
                    } else if (self.take("@")) {
                        const at = self.pos - 1;
                        const event = if (eq(self.peek(), "(")) try self.eventGroup() else blk: {
                            const position = self.pos;
                            _ = try self.identifier();
                            break :blk try self.make("clock_event", "@", position, &.{});
                        };
                        try arguments.append(try self.make("clock_argument", "@", at, &.{event}));
                    } else try arguments.append(try self.expression(1, .property));
                    if (self.take(")")) break;
                    try self.expect(",");
                }
                lhs = try self.make("call", "()", start, arguments.items);
                continue;
            }
            if ((eq(self.peek(), ".") or eq(self.peek(), "::")) and minimum <= 24) {
                const member = self.peek();
                self.pos += 1;
                const at = self.pos;
                const name = try self.identifier();
                const rhs = try self.make("atom", name, at, &.{});
                lhs = try self.make("member", member, start, &.{ lhs, rhs });
                continue;
            }
            if (self.take("with")) {
                const clause = try self.balanced("(", ")", "with_expression");
                lhs = try self.make("with", "with", start, &.{ lhs, clause });
                continue;
            }
            if (eq(self.peek(), "'") and minimum <= 24) {
                self.pos += 1;
                const target = if (eq(self.peek(), "(")) try self.balanced("(", ")", "cast_operand") else try self.balanced("{", "}", "assignment_pattern");
                lhs = try self.make("cast", "'", start, &.{ lhs, target });
                continue;
            }
            if (eq(self.peek(), "[")) {
                const repeat = self.pos + 1 < self.tree.tokens.len and (eq(self.tree.tokens[self.pos + 1].text, "*") or eq(self.tree.tokens[self.pos + 1].text, "+") or eq(self.tree.tokens[self.pos + 1].text, "=") or eq(self.tree.tokens[self.pos + 1].text, "->"));
                const repeat_op = self.tree.tokens[self.pos + 1].text;
                const range = try self.balanced("[", "]", if (repeat) "repetition_range" else "selection");
                if (repeat) {
                    if (mode == .expression or !sequence(lhs)) return self.fail("repetition requires a sequence");
                    if ((eq(repeat_op, "=") or eq(repeat_op, "->")) and !scalar(lhs)) return self.fail("nonconsecutive repetition requires a scalar expression");
                    try self.validateRange(range, "repetition_range");
                }
                lhs = try self.make(if (repeat) "repetition" else "select", if (repeat) range.text else "[]", start, &.{ lhs, range });
                continue;
            }
            const op = self.peek();
            const p = precedence(op);
            if (p == 0 or p < minimum) break;
            if (mode == .expression and p <= 10) break;
            if (mode == .sequence and (p <= 3)) return self.fail("property-only operator in sequence");
            if (p >= 11 and !scalar(lhs)) return self.fail("scalar operator requires scalar operands");
            if ((eq(op, "|->") or eq(op, "|=>") or eq(op, "#-#") or eq(op, "#=#") or eq(op, "##") or eq(op, "intersect") or eq(op, "within")) and !sequence(lhs)) return self.fail("operator requires a sequence on the left");
            if (eq(op, "throughout") and !scalar(lhs)) return self.fail("throughout requires a scalar expression on the left");
            self.pos += 1;
            if (eq(op, "?")) {
                const yes = try self.expression(1, .expression);
                try self.expect(":");
                const no = try self.expression(p, .expression);
                if (!scalar(yes) or !scalar(no)) return self.fail("conditional expression requires scalar operands");
                lhs = try self.make("ternary", op, start, &.{ lhs, yes, no });
            } else if (eq(op, "##")) {
                const range = try self.delay();
                const rhs = try self.expression(p + 1, .sequence);
                lhs = try self.make("sequence_concat", op, start, &.{ lhs, range, rhs });
            } else {
                const rhs = if (eq(op, "inside") or eq(op, "dist")) try self.balanced("{", "}", "set") else try self.expression(if (p <= 3 or eq(op, "throughout")) p else p + 1, mode);
                if (p >= 11 and !eq(op, "inside") and !eq(op, "dist") and !scalar(rhs)) return self.fail("scalar operator requires scalar operands");
                if ((eq(op, "intersect") or eq(op, "within") or eq(op, "throughout")) and !sequence(rhs)) return self.fail("operator requires a sequence on the right");
                lhs = try self.make("binary", op, start, &.{ lhs, rhs });
            }
        }
        return lhs;
    }
    /// @brief : Match item for full sva syntax.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @return : The computed result on success.
    /// @error : Propagates allocation and called-operation failures.
    fn matchItem(self: *Parser) !*Node {
        const start = self.pos;
        var result = try self.expression(11, .expression);
        if (self.take("++") or self.take("--")) result = try self.make("increment", self.tree.tokens[self.pos - 1].text, start, &.{result});
        if (self.take("=") or self.take("+=") or self.take("-=") or self.take("*=") or self.take("/=") or self.take("%=") or self.take("&=") or self.take("|=") or self.take("^=") or self.take("<<=") or self.take(">>=") or self.take("<<<=") or self.take(">>>=")) {
            const op = self.tree.tokens[self.pos - 1].text;
            const rhs = try self.expression(11, .expression);
            result = try self.make("assignment", op, start, &.{ result, rhs });
        }
        return result;
    }
};
