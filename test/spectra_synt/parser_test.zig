const std = @import("std");
const parser = @import("parser");
test "compile bounded arithmetic and past memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = "module Test env boolean req; sys boolean grant; env Int(-1..2) count; gar initially !grant; gar G (next(grant) <-> Y(req)); asm G (count + 1 <= 3); gar GF (O(req) | grant);";
    var spec = try parser.compile(arena.allocator(), source);
    defer spec.manager.deinit();
    try std.testing.expectEqual(@as(u16, 6), spec.game.state_bits);
    try std.testing.expectEqual(@as(usize, 1), spec.game.sys_justice.len);
}
test "reject future inputs in justice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidDependency, parser.compile(arena.allocator(), "module TestModule env boolean x; gar GF next(x);"));
}
test "environment justice can depend on current system state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var spec = try parser.compile(a, "module TestModule env boolean req; sys boolean grant; asm GF grant; gar GF req;");
    defer spec.manager.deinit();
    try std.testing.expectEqual(@as(usize, 1), spec.game.env_justice.len);
    try std.testing.expect(!spec.manager.eval(spec.game.env_justice[0], 0));
    try std.testing.expect(spec.manager.eval(spec.game.env_justice[0], 1 << 2));
    try std.testing.expectError(error.InvalidDependency, parser.compile(a, "module TestModule sys boolean grant; asm initially grant;"));
    try std.testing.expectError(error.InvalidDependency, parser.compile(a, "module TestModule sys boolean grant; asm G next(grant);"));
}
test "past operators use correct initial values and recurrence" {
    for ([_][]const u8{ "Y(p)", "Z(p)", "O(p)", "H(p)", "(p S q)", "(p T q)" }, 0..) |expression, op| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try std.fmt.allocPrint(a, "module TestModule env boolean p; env boolean q; gar G {s};", .{expression});
        var s = try parser.compile(a, source);
        defer s.manager.deinit();
        for (0..8) |i| {
            const p = (i & 1) != 0;
            const q = (i & 2) != 0;
            const memory = (i & 4) != 0;
            const current: u64 = (@as(u64, @intFromBool(p)) << 0) | (@as(u64, @intFromBool(q)) << 2) | (@as(u64, @intFromBool(memory)) << 4);
            try std.testing.expectEqual(if (op == 1 or op == 3 or op == 5) memory else !memory, s.manager.eval(s.aux_env_init, current));
            const update = switch (op) {
                0, 1 => p,
                2 => p or memory,
                3 => p and memory,
                4 => q or (p and memory),
                5 => q and (p or memory),
                else => unreachable,
            };
            for (0..2) |next| try std.testing.expectEqual(update == (next == 1), s.manager.eval(s.aux_env_trans, current | (@as(u64, @intCast(next)) << 5)));
        }
    }
}
test "signed bounds and arithmetic overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var spec = try parser.compile(a, "module TestModule env Int(-2147483648..-2147483647) x; gar G (x >= -2147483648);");
    defer spec.manager.deinit();
    try std.testing.expectEqual(@as(i32, -2147483648), spec.variables[0].lower);
    try std.testing.expectError(error.InvalidSpectra, parser.compile(a, "module TestModule gar initially 2147483648 > 0;"));
    try std.testing.expectError(error.ArithmeticOverflow, parser.compile(a, "module TestModule gar initially 2147483647 + 1 > 0;"));
    try std.testing.expectError(error.ArithmeticOverflow, parser.compile(a, "module TestModule gar initially -(-2147483648) > 0;"));
}
test "identical past expressions share memory and malformed input fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var spec = try parser.compile(a, "module TestModule env boolean p; gar G (Y(p) <-> Y(p)); gar GF Y(Y(p));");
    defer spec.manager.deinit();
    try std.testing.expectEqual(@as(u16, 3), spec.game.state_bits);
    try std.testing.expectError(error.InvalidSpectra, parser.compile(a, "module TestModule env boolean p; gar G (p & );"));
    try std.testing.expectError(error.InvalidSpectra, parser.compile(a, "module TestModule env boolean p; gar G p"));
    try std.testing.expectError(error.UnterminatedComment, parser.compile(a, "module TestModule /* incomplete"));
}
test "reserved words cannot name declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "true", "false", "next", "G", "GF", "Y", "Z", "O", "H", "S", "T", "module", "env", "sys", "monitor", "boolean", "Int", "asm", "assumption", "gar", "guarantee", "initially", "always", "alwEv", "xor" }) |name| {
        const source = try std.fmt.allocPrint(a, "module Example\nsys boolean {s};\n", .{name});
        try std.testing.expectError(error.InvalidSpectra, parser.compile(a, source));
    }
}

test "symbolic checking supports more bits than explicit extraction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(a, "module Many\n");
    for (0..20) |i| try source.appendSlice(a, try std.fmt.allocPrint(a, "env boolean signal{d};\n", .{i}));
    try source.appendSlice(a, "gar G true;\n");
    var spec = try parser.compile(a, source.items);
    defer spec.manager.deinit();
    var result = try parser.gr1.solve(&spec.manager, a, spec.game);
    defer result.deinit(a);
    try std.testing.expect(result.realizable);
    try std.testing.expectError(error.ControllerTooLarge, parser.gr1.extract(&spec.manager, a, spec.game, result));

    for (20..33) |i| try source.appendSlice(a, try std.fmt.allocPrint(a, "env boolean signal{d};\n", .{i}));
    try std.testing.expectError(error.ResourceLimit, parser.compile(a, source.items));
}
