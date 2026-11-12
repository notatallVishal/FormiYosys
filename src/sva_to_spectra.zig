//! Translate the supported standard SVA subset, rejecting unsupported GR(1) forms.
const std = @import("std");
const sva = @import("sva.zig");
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("Usage: sva_to_spectra INPUT.sva OUTPUT.spectra\n", .{});
        return error.InvalidArguments;
    }
    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAlloc(init.io, args[1], init.arena.allocator(), .limited(1024 * 1024));
    const translated = sva.compile(source) catch |err| {
        std.debug.print("SVA translation failed: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = translated });
}
