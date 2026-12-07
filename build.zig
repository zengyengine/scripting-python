const std = @import("std");

pub fn build(b: *std.Build) void {
    if (b.option(bool, "source-only", "Expose source files without resolving SDK dependencies") orelse false) return;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.lazyDependency("zengy", .{ .target = target, .optimize = optimize, .@"sdk-only" = true }) orelse return;
    const module = b.addModule("scripting_python", .{ .root_source_file = b.path("src/scripting_python.zig"), .target = target, .optimize = optimize, .link_libc = true });
    module.addImport("engine", sdk.module("engine"));
    module.addImport("scripting_host", sdk.module("scripting_host"));
    const translate = b.addTranslateC(.{ .root_source_file = b.path("src/pocketpy_bundle.h"), .target = target, .optimize = optimize });
    translate.addIncludePath(b.path("third_party/pocketpy"));
    const pocketpy_c = translate.createModule();
    pocketpy_c.addIncludePath(b.path("third_party/pocketpy"));
    pocketpy_c.addCSourceFile(.{ .file = b.path("third_party/pocketpy/pocketpy.c"), .flags = &.{ "-std=c11", "-DPK_ENABLE_OS=0" } });
    if (target.result.os.tag == .windows) pocketpy_c.linkSystemLibrary("ws2_32", .{});
    module.addImport("pocketpy_c", pocketpy_c);
    const test_mod = b.createModule(.{ .root_source_file = b.path("tests/scripting_python_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    test_mod.addImport("scripting_python", module);
    test_mod.addImport("engine", sdk.module("engine"));
    test_mod.addImport("scripting_host", sdk.module("scripting_host"));
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const test_step = b.step("test", "Run package tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}

/// Consumer-owned composition uses one shared SDK module graph.
pub fn createZengyModule(b: *std.Build, package: *std.Build.Dependency, sdk: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, selected: *const std.StringHashMapUnmanaged(*std.Build.Module)) *std.Build.Module {
    _ = selected;
    const module = b.createModule(.{ .root_source_file = package.path("src/scripting_python.zig"), .target = target, .optimize = optimize, .link_libc = true });
    module.addImport("engine", sdk.module("engine"));
    module.addImport("scripting_host", sdk.module("scripting_host"));
    const translate = b.addTranslateC(.{ .root_source_file = package.path("src/pocketpy_bundle.h"), .target = target, .optimize = optimize });
    translate.addIncludePath(package.path("third_party/pocketpy"));
    const pocketpy_c = translate.createModule();
    pocketpy_c.addIncludePath(package.path("third_party/pocketpy"));
    pocketpy_c.addCSourceFile(.{ .file = package.path("third_party/pocketpy/pocketpy.c"), .flags = &.{ "-std=c11", "-DPK_ENABLE_OS=0" } });
    if (target.result.os.tag == .windows) pocketpy_c.linkSystemLibrary("ws2_32", .{});
    module.addImport("pocketpy_c", pocketpy_c);
    return module;
}
