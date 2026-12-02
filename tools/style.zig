//! @file : tools/style.zig
//! @brief : Project style diagnostics adapted from ~/.ai/style.md.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");
const ALLOCATOR = std.heap.page_allocator;

/// @type StyleChecker : Style checker representation used by style.
const StyleChecker = struct {
    comments_only: bool,
    failures: usize = 0,
    emit_diagnostics: bool = true,

    /// @brief : Emit a source-located project-style diagnostic.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] path : Source or artifact path.
    /// @param[in] source : Input source text or syntax representation.
    /// @param[in] offset : Encoded bit or source-byte offset.
    /// @param[in] message : Message used by this operation.
    /// @param[in] documentation : Documentation used by this operation.
    /// @return : Completes the operation on success.
    fn report(self: *StyleChecker, path: []const u8, source: []const u8, offset: usize, message: []const u8, documentation: bool) void {
        if (self.comments_only and !documentation) return;
        const line = 1 + std.mem.count(u8, source[0..offset], "\n");
        const start = if (std.mem.lastIndexOfScalar(u8, source[0..offset], '\n')) |at| at + 1 else 0;
        if (self.emit_diagnostics) std.debug.print("{s}:{d}:{d}: {s}: {s}\n", .{
            path,                                           line,    offset - start + 1,
            if (self.comments_only) "error" else "warning", message,
        });
        if (documentation) self.failures += 1;
    }

    /// @brief : Find the documentation attached to a declaration.
    /// @param[in] tree : Tree used by this operation.
    /// @param[in] index : Index used by this operation.
    /// @return : The computed result on success.
    fn docBefore(tree: std.zig.Ast, index: usize) []const u8 {
        var end = index;
        while (end > 0) {
            const tag = tree.tokenTag(@intCast(end - 1));
            if (tag != .keyword_pub and tag != .keyword_inline and
                tag != .keyword_const and tag != .keyword_extern and
                tag != .keyword_export and tag != .keyword_packed) break;
            end -= 1;
        }
        var start = end;
        while (start > 0 and tree.tokenTag(@intCast(start - 1)) == .doc_comment) start -= 1;
        if (start == end) return "";
        return tree.source[tree.tokenStart(@intCast(start))..tree.tokenStart(@intCast(end))];
    }

    /// @brief : Check file headers, declaration documentation, and advisory style rules.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] path : Source or artifact path.
    /// @param[in] source : Input source text or syntax representation.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn check(self: *StyleChecker, path: []const u8, source: [:0]const u8) !void {
        var tree = try std.zig.Ast.parse(ALLOCATOR, source, .{});
        defer tree.deinit(ALLOCATOR);
        const header_end = @min(source.len, 2000);
        for ([_][]const u8{ "@file :", "@brief :", "@author : vishal.", "@see" }) |tag| {
            if (std.mem.indexOf(u8, source[0..header_end], tag) == null)
                self.report(path, source, 0, "file header is missing a required style tag", true);
        }
        var lines = std.mem.splitScalar(u8, source, '\n');
        var offset: usize = 0;
        while (lines.next()) |line| {
            if (line.len > 100) self.report(path, source, offset, "line exceeds 100 columns", false);
            if (std.mem.indexOfScalar(u8, line, '\t') != null)
                self.report(path, source, offset, "use two spaces instead of tabs", false);
            offset += line.len + 1;
        }
        for (0..tree.tokens.len) |index| {
            const token: std.zig.Ast.TokenIndex = @intCast(index);
            const tag = tree.tokenTag(token);
            if (tag == .keyword_fn and index + 1 < tree.tokens.len and
                tree.tokenTag(token + 1) == .identifier)
            {
                const name = tree.tokenSlice(token + 1);
                const docs = docBefore(tree, index);
                if (std.mem.indexOf(u8, docs, "@brief :") == null or
                    std.mem.indexOf(u8, docs, "@return") == null)
                    self.report(path, source, tree.tokenStart(token), "function needs /// @brief : and /// @return documentation", true);
                var depth: usize = 0;
                var cursor = token + 2;
                while (cursor < tree.tokens.len) : (cursor += 1) {
                    const parameter_tag = tree.tokenTag(cursor);
                    if (parameter_tag == .l_paren) depth += 1;
                    if (parameter_tag == .r_paren) {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                    if (depth == 1 and parameter_tag == .identifier and
                        tree.tokenTag(cursor + 1) == .colon)
                    {
                        const parameter = tree.tokenSlice(cursor);
                        const marker = try std.fmt.allocPrint(ALLOCATOR, "] {s} :", .{parameter});
                        defer ALLOCATOR.free(marker);
                        if (!std.mem.eql(u8, parameter, "_") and
                            std.mem.indexOf(u8, docs, marker) == null)
                            self.report(path, source, tree.tokenStart(cursor), "document each named parameter with @param[in] or @param[in,out]", true);
                    }
                }
                if (!std.mem.eql(u8, name, "main") and !std.mem.eql(u8, name, "build") and
                    std.mem.indexOfScalar(u8, name, '_') == null)
                    self.report(path, source, tree.tokenStart(token + 1), "use a library prefix and underscore in function names", false);
            }
            if (tag == .keyword_const and index + 3 < tree.tokens.len and
                tree.tokenTag(token + 1) == .identifier and tree.tokenTag(token + 2) == .equal)
            {
                const value_tag = tree.tokenTag(token + 3);
                if (value_tag == .number_literal) {
                    const name = tree.tokenSlice(token + 1);
                    var lower = false;
                    for (name) |byte| lower = lower or std.ascii.isLower(byte);
                    if (lower) self.report(path, source, tree.tokenStart(token + 1), "literal constants should use ALL_CAPS_WITH_UNDERSCORES", false);
                }
                if (value_tag == .keyword_struct or value_tag == .keyword_enum or value_tag == .keyword_union) {
                    const docs = docBefore(tree, index);
                    const at = tree.tokenStart(token);
                    const preceding = source[at -| 250..at];
                    // Zig permits regular comments, rather than doc comments, on local types.
                    if (std.mem.indexOf(u8, docs, "@type ") == null and
                        std.mem.indexOf(u8, preceding, "// @type ") == null)
                        self.report(path, source, tree.tokenStart(token), "custom type needs /// @type documentation", true);
                    if (!std.mem.endsWith(u8, tree.tokenSlice(token + 1), "_t"))
                        self.report(path, source, tree.tokenStart(token + 1), "custom type names should end in _t", false);
                }
            }
            if ((tag == .keyword_var or tag == .keyword_const) and index + 1 < tree.tokens.len) {
                const name = tree.tokenSlice(token + 1);
                var has_upper = false;
                var has_lower = false;
                for (name) |byte| {
                    has_upper = has_upper or std.ascii.isUpper(byte);
                    has_lower = has_lower or std.ascii.isLower(byte);
                }
                // Types/constants are diagnosed separately; mixed-case bindings are variables.
                if (has_upper and has_lower and tag == .keyword_var)
                    self.report(path, source, tree.tokenStart(token + 1), "use lowercase_with_underscores for variables", false);
            }
            if (tag == .number_literal) {
                const number = tree.tokenSlice(token);
                if (std.mem.startsWith(u8, number, "0x") and number.len > 6 and
                    std.mem.indexOfScalar(u8, number, '_') == null)
                    self.report(path, source, tree.tokenStart(token), "group hexadecimal digits with underscores", false);
            }
        }
    }

    /// @brief : Read and check one Zig source file.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] io : I/O implementation used for filesystem and child-process work.
    /// @param[in] path : Source or artifact path.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn file(self: *StyleChecker, io: std.Io, path: []const u8) !void {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, ALLOCATOR, .limited(4 * 1024 * 1024));
        defer ALLOCATOR.free(bytes);
        const source = try ALLOCATOR.dupeSentinel(u8, bytes, 0);
        defer ALLOCATOR.free(source);
        try self.check(path, source);
    }

    /// @brief : Check a source file or recursively visit a source directory.
    /// @param[in,out] self : Current instance; mutable pointers may update its state.
    /// @param[in] io : I/O implementation used for filesystem and child-process work.
    /// @param[in] path : Source or artifact path.
    /// @return : Completes the operation on success.
    /// @error : Propagates allocation and called-operation failures.
    fn scan(self: *StyleChecker, io: std.Io, path: []const u8) !void {
        if (std.mem.endsWith(u8, path, ".zig")) return self.file(io, path);
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(ALLOCATOR);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            if (std.mem.startsWith(u8, entry.path, "spectra_synt/")) continue;
            const name = try std.fs.path.join(ALLOCATOR, &.{ path, entry.path });
            defer ALLOCATOR.free(name);
            try self.file(io, name);
        }
    }
};

/// @brief : Run the command-line entry point and report failures.
/// @param[in] init : Process I/O, argument access, and arena lifetime.
/// @return : Completes the operation on success.
/// @error : Propagates allocation and called-operation failures.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(ALLOCATOR);
    var checker = StyleChecker{ .comments_only = args.len > 1 and std.mem.eql(u8, args[1], "--comments-only") };
    const start: usize = if (checker.comments_only) 2 else 1;
    if (args.len == start) {
        try checker.scan(init.io, "src");
        try checker.scan(init.io, "tools");
        try checker.file(init.io, "build.zig");
    } else for (args[start..]) |path| try checker.scan(init.io, path);
    if (checker.comments_only and checker.failures != 0) std.process.exit(1);
}

test "missing documentation is diagnosed without mistaking string literals for declarations" {
    var checker = StyleChecker{ .comments_only = true, .emit_diagnostics = false };
    const source =
        \\//! @file : fixture.zig
        \\//! @brief : Style-checker fixture.
        \\//! @author : vishal.
        \\//! @see tools/style.zig
        \\const TEXT = "fn pretend() void {}";
        \\pub fn actual() void {}
    ;
    try checker.check("fixture.zig", source);
    try std.testing.expectEqual(@as(usize, 1), checker.failures);
}
