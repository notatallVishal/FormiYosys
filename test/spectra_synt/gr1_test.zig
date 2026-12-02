const std = @import("std");
const gr1 = @import("gr1");
const bdd = gr1.bdd;

test "Mealy choices, impossible safety, and alternating justice" {
    const a = std.testing.allocator;
    var m = bdd.Manager.init(a, 4);
    defer m.deinit();
    const env = try m.variable(0);
    const sys = try m.variable(2);
    const env_next = try m.variable(1);
    const sys_next = try m.variable(3);
    var game = gr1.Game{
        .state_bits = 2,
        .env_bits = &.{0},
        .sys_bits = &.{1},
        .env_init = 1,
        .sys_init = try m.iff(env, sys),
        .env_trans = 1,
        .sys_trans = try m.iff(env_next, sys_next),
        .env_justice = &.{},
        .sys_justice = &.{},
    };
    var result = try gr1.solve(&m, a, game);
    defer result.deinit(a);
    try std.testing.expect(result.realizable);
    var strategy = try gr1.extract(&m, a, game, result);
    defer strategy.deinit(a);
    for (strategy.edges) |edge| {
        const target = strategy.states[edge.target].valuation;
        try std.testing.expectEqual((edge.input & 1) != 0, (target & 2) != 0);
    }
    game.sys_init = 0;
    var impossible = try gr1.solve(&m, a, game);
    defer impossible.deinit(a);
    try std.testing.expect(!impossible.realizable);

    game.sys_init = 1;
    game.sys_trans = 1;
    const not_sys = try m.neg(sys);
    game.sys_justice = &.{ sys, not_sys };
    var fair = try gr1.solve(&m, a, game);
    defer fair.deinit(a);
    try std.testing.expect(fair.realizable);
    var controller = try gr1.extract(&m, a, game, fair);
    defer controller.deinit(a);
    var state = controller.initial[0].state;
    var seen: u8 = 0;
    for (0..12) |_| {
        const val = controller.states[state].valuation;
        seen |= if (val & 2 != 0) @as(u8, 1) else 2;
        for (controller.edges) |edge| if (edge.source == state and edge.input == 0) {
            state = edge.target;
            break;
        };
    }
    try std.testing.expectEqual(@as(u8, 3), seen);
}

test "environment fairness and safety assumption violations" {
    const a = std.testing.allocator;
    var m = bdd.Manager.init(a, 4);
    defer m.deinit();
    const env = try m.variable(0);
    const sys = try m.variable(2);
    const sys_next = try m.variable(3);
    var game = gr1.Game{
        .state_bits = 2,
        .env_bits = &.{0},
        .sys_bits = &.{1},
        .env_init = 1,
        .sys_init = 1,
        .env_trans = 1,
        .sys_trans = try m.iff(sys_next, env),
        .env_justice = &.{env},
        .sys_justice = &.{sys},
    };
    var result = try gr1.solve(&m, a, game);
    defer result.deinit(a);
    try std.testing.expect(result.realizable);
    var strategy = try gr1.extract(&m, a, game, result);
    defer strategy.deinit(a);
    var state = strategy.initial[0].state;
    for (0..5) |_| {
        for (strategy.edges) |edge| if (edge.source == state and edge.input == 0) {
            state = edge.target;
            break;
        };
    }
    for (0..3) |_| {
        for (strategy.edges) |edge| if (edge.source == state and edge.input == 1) {
            state = edge.target;
            break;
        };
    }
    try std.testing.expect(strategy.states[state].valuation & 2 != 0);
    game.sys_trans = 0;
    var deadlock = try gr1.solve(&m, a, game);
    defer deadlock.deinit(a);
    try std.testing.expect(!deadlock.realizable);
    game.env_trans = 0;
    var vacuous = try gr1.solve(&m, a, game);
    defer vacuous.deinit(a);
    try std.testing.expect(vacuous.realizable);
    var sink = try gr1.extract(&m, a, game, vacuous);
    defer sink.deinit(a);
    try std.testing.expect(sink.states[sink.edges[0].target].sink);
}

const Small = struct { env: u16, sys: u16, env_init: u2, sys_init: u4, ass: [2]u4, goals: [2]u4 };
fn bit(mask: anytype, index: usize) bool {
    return (mask & (@as(@TypeOf(mask), 1) << @intCast(index))) != 0;
}
fn explicitPre(g: Small, set: u4) u4 {
    var result: u4 = 0;
    for (0..4) |s| {
        var all = true;
        for (0..2) |e| {
            if (!bit(g.env, s * 2 + e)) continue;
            var exists = false;
            for (0..2) |o| {
                const n = e | (o << 1);
                if (bit(g.sys, s * 4 + n) and bit(set, n)) exists = true;
            }
            all = all and exists;
        }
        if (all) result |= @as(u4, 1) << @intCast(s);
    }
    return result;
}
fn explicitWin(g: Small) u4 {
    var z: u4 = 15;
    while (true) {
        const before = z;
        for (g.goals) |goal| {
            var y: u4 = 0;
            while (true) {
                const old = y;
                const start = (goal & explicitPre(g, z)) | explicitPre(g, y);
                y = 0;
                for (g.ass) |ass| {
                    var x = z;
                    while (true) {
                        const next = start | (~ass & explicitPre(g, x));
                        if (next == x) break;
                        x = next;
                    }
                    y |= x;
                }
                if (y == old) break;
            }
            z = y;
        }
        if (z == before) return z;
    }
}
fn truthBdd(m: *bdd.Manager, table: u16) !bdd.Id {
    var result: bdd.Id = 0;
    for (0..16) |assignment| {
        if (!bit(table, assignment)) continue;
        var cube: bdd.Id = 1;
        for (0..4) |v| {
            const variable = try m.variable(@intCast(v));
            cube = try m.conjunction(cube, if (bit(assignment, v)) variable else try m.neg(variable));
        }
        result = try m.disjunction(result, cube);
    }
    return result;
}
fn stateBdd(m: *bdd.Manager, table: u4) !bdd.Id {
    var expanded: u16 = 0;
    for (0..16) |v| if (bit(table, (v & 1) | ((v >> 1) & 2))) {
        expanded |= @as(u16, 1) << @intCast(v);
    };
    return truthBdd(m, expanded);
}
fn nextRandom(seed: *u64) u64 {
    seed.* ^= seed.* << 13;
    seed.* ^= seed.* >> 7;
    seed.* ^= seed.* << 17;
    return seed.*;
}
fn checkController(a: std.mem.Allocator, g: Small, strategy: gr1.Strategy) !void {
    const n = strategy.states.len;
    const reach = try a.alloc(bool, n * n);
    defer a.free(reach);
    const reachable = try a.alloc(bool, n);
    defer a.free(reachable);
    @memset(reachable, false);
    for (strategy.initial) |init| {
        reachable[init.state] = true;
        const state = strategy.states[init.state];
        try std.testing.expectEqual(init.input, state.valuation & 1);
        if (bit(g.env_init, @intCast(init.input))) {
            try std.testing.expect(!state.sink);
            try std.testing.expect(bit(g.sys_init, @intCast(state.valuation)));
        } else try std.testing.expect(state.sink);
    }
    for (0..n) |_| for (strategy.edges) |edge| {
        if (reachable[edge.source]) reachable[edge.target] = true;
    };
    for (strategy.edges) |edge| {
        const state = strategy.states[edge.source];
        const target = strategy.states[edge.target];
        try std.testing.expectEqual(edge.input, target.valuation & 1);
        if (!state.sink and bit(g.env, @as(usize, @intCast(state.valuation)) * 2 + @as(usize, @intCast(edge.input)))) {
            try std.testing.expect(!target.sink);
            try std.testing.expect(bit(g.sys, @as(usize, @intCast(state.valuation)) * 4 + @as(usize, @intCast(target.valuation))));
        }
    }
    for (g.goals) |goal| {
        @memset(reach, false);
        for (strategy.edges) |edge| {
            const src = strategy.states[edge.source];
            const dst = strategy.states[edge.target];
            if (!src.sink and !dst.sink and !bit(goal, @intCast(src.valuation)) and !bit(goal, @intCast(dst.valuation))) reach[edge.source * n + edge.target] = true;
        }
        for (0..n) |k| for (0..n) |i| for (0..n) |j| {
            reach[i * n + j] = reach[i * n + j] or (reach[i * n + k] and reach[k * n + j]);
        };
        for (0..n) |i| {
            if (!reachable[i] or !reach[i * n + i]) continue;
            var all = true;
            for (g.ass) |ass| {
                var visits = false;
                for (0..n) |j| if (reach[i * n + j] and reach[j * n + i] and bit(ass, @intCast(strategy.states[j].valuation))) {
                    visits = true;
                };
                all = all and visits;
            }
            try std.testing.expect(!all);
        }
    }
}
test "small games agree with explicit oracle and controllers satisfy fairness" {
    const a = std.testing.allocator;
    var seed: u64 = 0x5f3759df;
    for (0..512) |_| {
        const g = Small{ .env = @intCast(nextRandom(&seed) & 255), .sys = @truncate(nextRandom(&seed)), .env_init = @truncate(nextRandom(&seed)), .sys_init = @truncate(nextRandom(&seed)), .ass = .{ @truncate(nextRandom(&seed)), @truncate(nextRandom(&seed)) }, .goals = .{ @truncate(nextRandom(&seed)), @truncate(nextRandom(&seed)) } };
        var m = bdd.Manager.init(a, 4);
        defer m.deinit();
        var env_table: u16 = 0;
        var sys_table: u16 = 0;
        for (0..16) |v| {
            const current = (v & 1) | ((v >> 1) & 2);
            const next = ((v >> 1) & 1) | ((v >> 2) & 2);
            if (bit(g.env, current * 2 + (next & 1))) env_table |= @as(u16, 1) << @intCast(v);
            if (bit(g.sys, current * 4 + next)) sys_table |= @as(u16, 1) << @intCast(v);
        }
        const ass = [_]bdd.Id{ try stateBdd(&m, g.ass[0]), try stateBdd(&m, g.ass[1]) };
        const goals = [_]bdd.Id{ try stateBdd(&m, g.goals[0]), try stateBdd(&m, g.goals[1]) };
        const init_env_mask: u4 = @as(u4, g.env_init) | (@as(u4, g.env_init) << 2);
        const game = gr1.Game{ .state_bits = 2, .env_bits = &.{0}, .sys_bits = &.{1}, .env_init = try stateBdd(&m, init_env_mask), .sys_init = try stateBdd(&m, g.sys_init), .env_trans = try truthBdd(&m, env_table), .sys_trans = try truthBdd(&m, sys_table), .env_justice = &ass, .sys_justice = &goals };
        var result = try gr1.solve(&m, a, game);
        defer result.deinit(a);
        const expected = explicitWin(g);
        for (0..4) |state| {
            const current_assignment = (state & 1) | ((state & 2) << 1);
            try std.testing.expectEqual(bit(expected, state), m.eval(result.winning, current_assignment));
        }
        const initial_winning = expected & g.sys_init;
        const realizable = (!bit(g.env_init, 0) or initial_winning & 5 != 0) and (!bit(g.env_init, 1) or initial_winning & 10 != 0);
        try std.testing.expectEqual(realizable, result.realizable);
        if (realizable) {
            var strategy = try gr1.extract(&m, a, game, result);
            defer strategy.deinit(a);
            try checkController(a, g, strategy);
        }
    }
}
