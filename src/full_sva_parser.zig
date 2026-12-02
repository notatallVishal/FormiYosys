//! @file : src/full_sva_parser.zig
//! @brief : Native Zig full-SVA syntax inventory and module/checker bind tracer.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const project = @import("full_sva_project.zig");
/// @brief : Run the command-line entry point and report failures.
/// @param[in] init : Process I/O, argument access, and arena lifetime.
/// @return : Completes the operation on success.
/// @error : FunctionCallRequiresAssumptionInput, HierarchicalSignalRequiresAssumptionInput,
/// ImplementationRtlRequiresAssumptionInput, InternalImplementationNeedsModel, InvalidArguments,
/// ProceduralAssertionNeedsExecutionModel. Propagates allocation and called-operation failures.
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var top: ?[]const u8 = null;
    var json_path: ?[]const u8 = null;
    var spectra_path: ?[]const u8 = null;
    var instance: ?[]const u8 = null;
    var preprocess = false;
    var preprocessor_args = std.array_list.Managed([]const u8).init(a);
    var files = std.array_list.Managed([]const u8).init(a);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--preprocess")) {
            preprocess = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            if (std.mem.eql(u8, arg, "--top")) top = args[i] else if (std.mem.eql(u8, arg, "--json")) json_path = args[i] else if (std.mem.eql(u8, arg, "--spectra")) spectra_path = args[i] else if (std.mem.eql(u8, arg, "--instance")) instance = args[i] else if (std.mem.eql(u8, arg, "--include-dir")) {
                preprocess = true;
                try preprocessor_args.append(try std.fmt.allocPrint(a, "-I{s}", .{args[i]}));
            } else if (std.mem.eql(u8, arg, "--define")) {
                preprocess = true;
                try preprocessor_args.append(try std.fmt.allocPrint(a, "-D{s}", .{args[i]}));
            } else return error.InvalidArguments;
        } else try files.append(arg);
    }
    if (top == null or json_path == null or files.items.len == 0) {
        std.debug.print("Usage: full_sva_parser --top MODULE --json OUTPUT.json [--spectra OUTPUT.spectra] [--instance top.dut] FILE.sv ...\n", .{});
        std.process.exit(2);
    }
    var p = project.Project{};
    var sources = std.array_list.Managed([]const u8).init(a);
    for (files.items) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(16 * 1024 * 1024));
        try sources.append(source);
        if (std.mem.indexOfScalar(u8, source, '`') != null) preprocess = true;
    }
    if (preprocess) {
        var command = std.array_list.Managed([]const u8).init(a);
        try command.appendSlice(&.{ "verilator", "-E", "--language", "1800-2017", "--relative-includes" });
        try command.appendSlice(preprocessor_args.items);
        try command.appendSlice(files.items);
        const result = try std.process.run(a, init.io, .{ .argv = command.items, .stdout_limit = .limited(64 * 1024 * 1024), .stderr_limit = .limited(4 * 1024 * 1024) });
        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("Preprocessing failed:\n{s}", .{result.stderr});
            std.process.exit(2);
        }
        try p.addSource("<preprocessed>", result.stdout);
    } else for (files.items, sources.items) |path, source| try p.addSource(path, source);
    p.parse() catch |err| {
        std.debug.print("SVA parse failed: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    const report = p.resolve(top.?) catch |err| {
        std.debug.print("Bind resolution failed: {s}\n", .{@errorName(err)});
        const incomplete = project.Report{ .definitions = p.definitions.items, .binds = p.binds.items, .instances = &.{}, .assertions = &.{}, .hierarchy_complete = false, .hierarchy_notes = try a.dupe([]const u8, &.{@errorName(err)}) };
        const partial = try std.json.Stringify.valueAlloc(a, incomplete, .{ .whitespace = .indent_2 });
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = json_path.?, .data = partial });
        std.process.exit(3);
    };
    const json = try std.json.Stringify.valueAlloc(a, report, .{ .whitespace = .indent_2 });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = json_path.?, .data = json });
    std.debug.print("Parsed {d} definitions, {d} binds, {d} instances and {d} assertion instances.\n", .{ report.definitions.len, report.binds.len, report.instances.len, report.assertions.len });
    if (spectra_path) |output| {
        const contract = @import("full_sva_contract.zig").projectContract(&p, report, instance orelse top.?) catch |err| {
            std.debug.print("No established GR(1) reduction: {s}. Parsed syntax remains in {s}.\n", .{ @errorName(err), json_path.? });
            switch (err) {
                error.ImplementationRtlRequiresAssumptionInput, error.HierarchicalSignalRequiresAssumptionInput, error.FunctionCallRequiresAssumptionInput, error.InternalImplementationNeedsModel, error.ProceduralAssertionNeedsExecutionModel => std.debug.print("Contract projection does not execute arbitrary implementation RTL or functions, or follow child-module hierarchical references. Module-local declared nets are supported. Expose the required value as a specification input and constrain its behavior with assume property; use assert property for controller obligations.\n", .{}),
                else => {},
            }
            std.process.exit(4);
        };
        const spectra = @import("full_sva_gr1.zig").compile(contract) catch |err| {
            std.debug.print("GR(1) reduction failed: {s}\n", .{@errorName(err)});
            std.process.exit(4);
        };
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output, .data = spectra });
    }
}
