//! @file : src/full_sva_to_spectra.zig
//! @brief : GR(1) reduction stage for contracts projected by the full-language frontend.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const sva = @import("full_sva_gr1.zig");
/// @brief : Run the command-line entry point and report failures.
/// @param[in] init : Process I/O, argument access, and arena lifetime.
/// @return : Completes the operation on success.
/// @error : InvalidArguments. Propagates allocation and called-operation failures.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 and !(args.len == 5 and std.mem.eql(u8, args[3], "--metadata"))) {
        std.debug.print("Usage: full_sva_to_spectra INPUT.sva OUTPUT.spectra [--metadata PATH]\n", .{});
        return error.InvalidArguments;
    }
    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAlloc(init.io, args[1], init.arena.allocator(), .limited(1024 * 1024));
    const detailed = sva.compileDetailed(source) catch |err| {
        std.debug.print("SVA translation failed: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = detailed.spectra });
    if (args.len == 5) {
        const json = try std.json.Stringify.valueAlloc(init.arena.allocator(), detailed.semantics, .{ .whitespace = .indent_2 });
        try cwd.writeFile(init.io, .{ .sub_path = args[4], .data = json });
    }
}
