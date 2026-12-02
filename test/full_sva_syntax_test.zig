//! @file : test/full_sva_syntax_test.zig
//! @brief : Full sva syntax test regression checks.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const syntax = @import("syntax");

test "assertion operand categories and scalar literals" {
    const cases = [_]struct { text: []const u8, mode: syntax.Mode, valid: bool }{
        .{ .text = "a throughout (b ##1 c)", .mode = .property, .valid = true },
        .{ .text = "'hff == 1.0e-3", .mode = .expression, .valid = true },
        .{ .text = "(not a) |-> b", .mode = .property, .valid = false },
        .{ .text = "(a ##1 b) throughout c", .mode = .property, .valid = false },
        .{ .text = "(a ##1 b)[ = 2]", .mode = .property, .valid = false },
        .{ .text = "strong(a)", .mode = .sequence, .valid = false },
        .{ .text = "not a", .mode = .expression, .valid = false },
        .{ .text = "case(a) endcase", .mode = .property, .valid = false },
    };
    for (cases) |case| {
        var parser = syntax.Parser{ .tree = try syntax.lex("test.sv", case.text) };
        if (case.valid) {
            _ = try parser.expression(1, case.mode);
            try std.testing.expectEqualStrings("<EOF>", parser.peek());
        } else {
            try std.testing.expectError(error.SyntaxError, parser.expression(1, case.mode));
        }
    }
}
