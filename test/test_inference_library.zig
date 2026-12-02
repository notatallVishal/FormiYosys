//! @file : test/test_inference_library.zig
//! @brief : Run: zig test --dep inference_library -Mroot=test/test_inference_library.zig
//! -Minference_library=src/inference_library.zig
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const lib = @import("inference_library");

/// @brief : Atom value for test inference library.
/// @param[in] atom : Atom used by this operation.
/// @param[in] inputs : Environment input bindings or values.
/// @param[in] registers : Register bindings used by the template.
/// @return : True when the documented condition holds; false otherwise.
fn atomValue(atom: lib.Atom, inputs: u64, registers: u64) bool {
    const value = switch (atom.kind) {
        .constant => atom.index != 0,
        .input => (inputs >> @as(u6, @intCast(atom.index))) & 1 != 0,
        .register => (registers >> @as(u6, @intCast(atom.index))) & 1 != 0,
    };
    return value != atom.invert;
}
/// @brief : Evaluate a word-expression graph with modular unsigned arithmetic.
/// @param[in] expression : Expression to evaluate or render.
/// @param[in] inputs : Environment input bindings or values.
/// @param[in] registers : Register bindings used by the template.
/// @return : True when the documented condition holds; false otherwise.
fn evaluate(expression: lib.Expression, inputs: u64, registers: u64) bool {
    if (expression.condition) |condition| return atomValue(if (atomValue(condition, inputs, registers)) expression.then_value else expression.else_value.?, inputs, registers);
    return atomValue(expression.then_value, inputs, registers);
}

test "word pipeline truth tables preserve shifts, stalls, and output alignment" {
    for ([_]lib.Kind{ .delay_line, .enabled_delay_line }) |kind| {
        const structure = try lib.build(.{ .kind = kind, .width = 2, .stages = 3 });
        for (0..64) |state| for (0..8) |input| {
            var next: u64 = 0;
            var output: u64 = 0;
            for (structure.updates, 0..) |expression, i| next |= @as(u64, @intFromBool(evaluate(expression, input, state))) << @intCast(i);
            for (structure.outputs, 0..) |expression, i| output |= @as(u64, @intFromBool(evaluate(expression, input, state))) << @intCast(i);
            const enabled = kind == .enabled_delay_line;
            const data = (if (enabled) input >> 1 else input) & 3;
            const expected = if (enabled and input & 1 == 0) state else ((state << 2) | data) & 63;
            try std.testing.expectEqual(@as(u64, expected), next);
            try std.testing.expectEqual(@as(u64, state >> 4), output);
        };
    }
}

test "full cache still builds valid uncached structures" {
    var cache = lib.StructureCache{};
    for (1..9) |width| for (1..17) |stages| {
        if (width * stages > 64) continue;
        const structure = try cache.get(.{ .kind = .delay_line, .width = width, .stages = stages });
        try std.testing.expectEqual(width * stages, structure.updates.len);
        try std.testing.expect(cache.entries.items.len <= 64);
    };
    try std.testing.expectEqual(@as(usize, 64), cache.entries.items.len);
}

test "primitive structures encode constants, dataflow, mux, and hold-load" {
    const zero = try lib.build(.{ .kind = .zero });
    try std.testing.expectEqualDeep(lib.Expression{ .then_value = .{ .kind = .constant } }, zero.updates[0]);
    const one = try lib.build(.{ .kind = .one });
    try std.testing.expect(one.updates[0].then_value.invert);

    const copy = try lib.build(.{ .kind = .copy });
    try std.testing.expectEqualDeep(lib.Expression{ .then_value = .{ .kind = .input } }, copy.updates[0]);
    const invert = try lib.build(.{ .kind = .invert });
    try std.testing.expect(invert.updates[0].then_value.invert);

    const mux = try lib.build(.{ .kind = .mux, .width = 2 });
    try std.testing.expectEqualDeep(lib.Expression{
        .condition = .{ .kind = .input },
        .then_value = .{ .kind = .input, .index = 2 },
        .else_value = .{ .kind = .input, .index = 4 },
    }, mux.updates[1]);
    const hold = try lib.build(.{ .kind = .hold_load, .width = 2 });
    try std.testing.expectEqualDeep(lib.Expression{
        .condition = .{ .kind = .input },
        .then_value = .{ .kind = .input, .index = 2 },
        .else_value = .{ .kind = .register, .index = 1 },
    }, hold.updates[1]);
}

test "delay structures shift each bit and enabled stages retain state" {
    const delay = try lib.build(.{ .kind = .delay_line, .width = 2, .stages = 3 });
    try std.testing.expectEqual(@as(usize, 6), delay.updates.len);
    try std.testing.expectEqualDeep(lib.Expression{ .then_value = .{ .kind = .input, .index = 1 } }, delay.updates[1]);
    try std.testing.expectEqualDeep(lib.Expression{ .then_value = .{ .kind = .register, .index = 1 } }, delay.updates[3]);
    try std.testing.expectEqualDeep(lib.Expression{ .then_value = .{ .kind = .register, .index = 5 } }, delay.outputs[1]);

    const enabled = try lib.build(.{ .kind = .enabled_delay_line, .width = 2, .stages = 3 });
    try std.testing.expectEqualDeep(lib.Expression{
        .condition = .{ .kind = .input },
        .then_value = .{ .kind = .register, .index = 1 },
        .else_value = .{ .kind = .register, .index = 3 },
    }, enabled.updates[3]);
    try std.testing.expectEqualDeep(lib.Expression{
        .condition = .{ .kind = .input },
        .then_value = .{ .kind = .input, .index = 2 },
        .else_value = .{ .kind = .register, .index = 1 },
    }, enabled.updates[1]);
}

test "binding substitutes real atoms and combines inversion flags" {
    const inputs = [_]lib.Atom{
        .{ .kind = .input, .index = 9, .invert = true },
        .{ .kind = .input, .index = 17 },
    };
    const inverted = try lib.build(.{ .kind = .invert });
    const bound = try lib.bindPrimitive(inverted, &inputs, &.{});
    try std.testing.expectEqualDeep(lib.Atom{ .kind = .input, .index = 9 }, bound.then_value);

    const hold = try lib.build(.{ .kind = .hold_load });
    const regs = [_]lib.Atom{.{ .kind = .register, .index = 42 }};
    const hold_bound = try lib.bindPrimitive(hold, &inputs, &regs);
    try std.testing.expectEqualDeep(lib.Atom{ .kind = .input, .index = 9, .invert = true }, hold_bound.condition.?);
    try std.testing.expectEqualDeep(lib.Atom{ .kind = .register, .index = 42 }, hold_bound.else_value.?);
}

test "dimensions are bounded and binding rejects missing references" {
    try std.testing.expectError(error.InvalidStructureTemplate, lib.build(.{ .kind = .copy, .width = 0 }));
    try std.testing.expectError(error.InvalidStructureTemplate, lib.build(.{ .kind = .copy, .width = 9 }));
    try std.testing.expectError(error.InvalidStructureTemplate, lib.build(.{ .kind = .delay_line, .stages = 17 }));
    try std.testing.expectError(error.InvalidStructureTemplate, lib.build(.{ .kind = .delay_line, .width = 8, .stages = 9 }));
    try std.testing.expectError(error.InvalidStructureBinding, lib.bindPrimitive(try lib.build(.{ .kind = .copy }), &.{}, &.{}));
}

test "seeded cache is stable, counts gets, and rejects altered canonical payloads" {
    var cache = lib.StructureCache{};
    try cache.seed();
    try std.testing.expectEqual(@as(usize, 8), cache.entries.items.len);
    try cache.seed();
    try std.testing.expectEqual(@as(usize, 8), cache.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), cache.hits);
    try std.testing.expectEqual(@as(usize, 0), cache.misses);
    _ = try cache.get(.{ .kind = .copy });
    _ = try cache.get(.{ .kind = .delay_line, .stages = 4 });
    _ = try cache.get(.{ .kind = .delay_line, .stages = 4 });
    try std.testing.expectEqual(@as(usize, 2), cache.hits);
    try std.testing.expectEqual(@as(usize, 1), cache.misses);

    var altered_updates = try lib.build(.{ .kind = .delay_line, .stages = 2 });
    const updates = try std.testing.allocator.dupe(lib.Expression, altered_updates.updates);
    defer std.testing.allocator.free(updates);
    updates[0].then_value.index = 4;
    altered_updates.updates = updates;
    try std.testing.expectError(error.InvalidStructureCache, lib.StructureCache.fromEntries(&.{altered_updates}));

    var altered_outputs = try lib.build(.{ .kind = .delay_line, .width = 2, .stages = 2 });
    const outputs = try std.testing.allocator.dupe(lib.Expression, altered_outputs.outputs);
    defer std.testing.allocator.free(outputs);
    outputs[0] = outputs[1];
    altered_outputs.outputs = outputs;
    try std.testing.expectError(error.InvalidStructureCache, lib.StructureCache.fromEntries(&.{altered_outputs}));
}
