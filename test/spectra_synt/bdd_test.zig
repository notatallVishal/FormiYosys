const std = @import("std");
const bdd = @import("bdd");

test "exhaustive Boolean operations, quantification and renaming" {
    var m = bdd.Manager.init(std.testing.allocator, 4);
    defer m.deinit();
    var x: [4]bdd.Id = undefined;
    for (&x, 0..) |*id, i| id.* = try m.variable(@intCast(i));
    const f = try m.ite(x[0], try m.exclusiveOr(x[1], x[2]), x[3]);
    const nf = try m.neg(f);
    const both = try m.conjunction(f, x[0]);
    const either = try m.disjunction(f, x[0]);
    const xor_result = try m.exclusiveOr(f, x[0]);
    const imp = try m.implies(f, x[0]);
    const eq = try m.iff(f, x[0]);
    const ex = try m.exists(f, &.{ 0, 2 });
    const all = try m.forall(f, &.{ 0, 2 });
    const swapped = try m.replace(f, &.{ 3, 2, 1, 0 });
    const merged = try m.replace(f, &.{ 1, 1, 2, 3 });
    const r = try m.restrict(f, 1, true);
    try std.testing.expectEqual(bdd.zero, try m.conjunction(f, nf));
    try std.testing.expectEqual(bdd.one, try m.disjunction(f, nf));
    for (0..16) |i| {
        const a: u64 = @intCast(i);
        const fv = m.eval(f, a);
        const xv = m.eval(x[0], a);
        try std.testing.expectEqual(!fv, m.eval(nf, a));
        try std.testing.expectEqual(fv and xv, m.eval(both, a));
        try std.testing.expectEqual(fv or xv, m.eval(either, a));
        try std.testing.expectEqual(fv != xv, m.eval(xor_result, a));
        try std.testing.expectEqual(!fv or xv, m.eval(imp, a));
        try std.testing.expectEqual(fv == xv, m.eval(eq, a));
        var any = false;
        var every = true;
        for (0..4) |q| {
            const val = (a & ~@as(u64, 5)) | ((@as(u64, @intCast(q)) & 1)) | ((@as(u64, @intCast(q)) & 2) << 1);
            any = any or m.eval(f, val);
            every = every and m.eval(f, val);
        }
        try std.testing.expectEqual(any, m.eval(ex, a));
        try std.testing.expectEqual(every, m.eval(all, a));
        const reversed = ((a & 1) << 3) | ((a & 2) << 1) | ((a & 4) >> 1) | ((a & 8) >> 3);
        try std.testing.expectEqual(m.eval(f, reversed), m.eval(swapped, a));
        const merged_assignment = (a & ~@as(u64, 1)) | ((a >> 1) & 1);
        try std.testing.expectEqual(m.eval(f, merged_assignment), m.eval(merged, a));
        try std.testing.expectEqual(m.eval(f, a | 2), m.eval(r, a));
    }
    try std.testing.expectEqual(x[0], try m.variable(0));
    try std.testing.expectError(error.InvalidVariable, m.variable(4));
    try std.testing.expectError(error.InvalidMapping, m.replace(f, &.{0}));
}
