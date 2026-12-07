// SPDX-License-Identifier: GPL-2.0-or-later
//! `zig build test` runs the tests. See README.md for how to use the modules.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const pdf = b.dependency("pdf", .{ .target = target, .optimize = optimize }).module("pdf");
    const z2d = b.dependency("z2d", .{ .target = target, .optimize = optimize }).module("z2d");

    // Exported under the dependency's own names, so a program can share them.
    const zigimg = b.dependency("zigimg", .{ .target = target, .optimize = optimize }).module("zigimg");
    b.modules.put(b.graph.arena, "zigimg", zigimg) catch @panic("OOM");
    const truetype = b.addModule("truetype", .{ .root_source_file = b.path("src/truetype.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const imgcodec = b.addModule("imgcodec", .{ .root_source_file = b.path("src/imgcodec/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    imgcodec.addImport("zigimg", zigimg);
    const canvas = b.addModule("canvas", .{ .root_source_file = b.path("src/canvas.zig"), .target = target, .optimize = optimize, .link_libc = true });
    canvas.addImport("z2d", z2d);
    canvas.addImport("truetype", truetype);

    const render = b.addModule("pdfrender", .{ .root_source_file = b.path("src/render.zig"), .target = target, .optimize = optimize, .link_libc = true });
    render.addImport("pdf", pdf);
    render.addImport("truetype", truetype);
    render.addImport("imgcodec", imgcodec);
    render.addImport("canvas", canvas);
    // JPEG for what zigimg refuses: stb_image, built by Zig's own C compiler.
    render.addCSourceFile(.{ .file = b.path("third_party/stb/stb_impl.c"), .flags = &.{"-O2"} });
    render.addIncludePath(b.path("third_party/stb"));

    const usage = b.createModule(.{ .root_source_file = b.path("src/usage_test.zig"), .target = target, .optimize = optimize });
    usage.addImport("pdfrender", render);
    usage.addImport("canvas", canvas);
    usage.addImport("imgcodec", imgcodec);

    const test_step = b.step("test", "Run the tests");
    for ([_]*std.Build.Module{ truetype, imgcodec, canvas, render, usage }) |m| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
    }
}
