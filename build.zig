//! @file : build.zig
//! @brief : Build, lint, test, and document Formiyosys.
//! @author : vishal.
//! File styled by GPT-6.
//! @source https://ziglang.org/documentation/0.17.0/#Comments
//! @see README.md, src/root.zig

const std = @import("std");

/// @brief : Configure build artifacts and developer checks.
/// @param[in,out] b : B used by this operation.
/// @return : Completes the operation on success.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const exe = b.addExecutable(.{
        .name = "formiyosys",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = b.standardOptimizeOption(.{}),
        }),
    });
    b.installArtifact(exe);
    const style = b.addExecutable(.{
        .name = "formiyosys-style",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/style.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(style);
    const lint = b.addRunArtifact(style);
    lint.addArgs(&.{ "--comments-only", "src", "tools", "build.zig" });
    b.step("lint", "Check project documentation conventions").dependOn(&lint.step);
    const compile_check = b.addExecutable(.{
        .name = "formiyosys-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    const editor_check = b.step("check", "Check compilation and documentation for ZLS");
    editor_check.dependOn(&compile_check.step);
    editor_check.dependOn(&lint.step);
    const docs_object = b.addObject(.{
        .name = "formiyosys-docs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    const docs = b.addInstallDirectory(.{
        .source_dir = docs_object.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate API documentation in zig-out/docs")
        .dependOn(&docs.step);
    const check = b.step("test", "Check CLI parsing, controller audits, and PPA metrics");
    for ([_][]const u8{ "src/main.zig", "src/controller_audit.zig", "src/symbolic_controller.zig", "src/ppa.zig", "tools/style.zig" }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = .Debug,
        }) });
        check.dependOn(&b.addRunArtifact(tests).step);
    }
}
