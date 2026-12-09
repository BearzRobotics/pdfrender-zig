// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `zig build test` runs the tests. See README.md for how to use the modules.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const pdf = b.dependency("pdf", .{ .target = target, .optimize = optimize }).module("pdf");
    const z2d = b.dependency("z2d", .{ .target = target, .optimize = optimize }).module("z2d");

    // JPEG 2000: Linux and the like load the system's OpenJPEG at run time (the
    // distribution keeps it patched); Windows has none, so it is built in.
    const bundle = b.option(bool, "bundle-openjpeg", "Build OpenJPEG in instead of loading the system's (default: on Windows)") orelse
        (target.result.os.tag == .windows);
    const openjpeg = openJpegModule(b, target, optimize, bundle);

    // Exported under the dependency's own names, so a program can share them.
    const zigimg = b.dependency("zigimg", .{ .target = target, .optimize = optimize }).module("zigimg");
    b.modules.put(b.graph.arena, "zigimg", zigimg) catch @panic("OOM");
    const truetype = b.addModule("truetype", .{ .root_source_file = b.path("src/truetype.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const imgcodec = b.addModule("imgcodec", .{ .root_source_file = b.path("src/imgcodec/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    imgcodec.addImport("zigimg", zigimg);
    const canvas = b.addModule("canvas", .{ .root_source_file = b.path("src/canvas.zig"), .target = target, .optimize = optimize, .link_libc = true });
    canvas.addImport("z2d", z2d);
    canvas.addImport("truetype", truetype);

    // JPEG for what zigimg refuses: stb_image, built by Zig's own C compiler.
    const stb = b.addModule("stb", .{ .root_source_file = b.path("src/stb.zig"), .target = target, .optimize = optimize, .link_libc = true });
    stb.addCSourceFile(.{ .file = b.path("third_party/stb/stb_impl.c"), .flags = &.{"-O2"} });
    stb.addIncludePath(b.path("third_party/stb"));

    const render = b.addModule("pdfrender", .{ .root_source_file = b.path("src/render.zig"), .target = target, .optimize = optimize, .link_libc = true });
    render.addImport("pdf", pdf);
    render.addImport("truetype", truetype);
    render.addImport("imgcodec", imgcodec);
    render.addImport("canvas", canvas);
    render.addImport("openjpeg", openjpeg);
    render.addImport("stb", stb);

    // Ebook pages, from ebook-zig's blocks. Opt in with -Debook=true (or
    // `.ebook = true` on the dependency), so that others do not fetch ebook-zig.
    const with_ebook = b.option(bool, "ebook", "Provide the ebookrender module (fetches ebook-zig)") orelse false;
    const ebookrender: ?*std.Build.Module = if (!with_ebook) null else if (b.lazyDependency("ebook", .{ .target = target, .optimize = optimize })) |dep| m: {
        const m = b.addModule("ebookrender", .{ .root_source_file = b.path("src/ebook.zig"), .target = target, .optimize = optimize, .link_libc = true });
        m.addImport("ebook", dep.module("ebook"));
        m.addImport("canvas", canvas);
        m.addImport("imgcodec", imgcodec);
        m.addImport("stb", stb);
        break :m m;
    } else null;

    const usage = b.createModule(.{ .root_source_file = b.path("src/usage_test.zig"), .target = target, .optimize = optimize });
    usage.addImport("pdfrender", render);
    usage.addImport("canvas", canvas);
    usage.addImport("imgcodec", imgcodec);

    const test_step = b.step("test", "Run the tests");
    for ([_]*std.Build.Module{ truetype, imgcodec, canvas, render, usage }) |m| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
    }
    if (ebookrender) |m| test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
}

/// The module "openjpeg": `bundled` says whether the library's C code is part of
/// it (see src/codecs.zig). Exported for programs that build the renderer's
/// module themselves.
fn openJpegModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, bundle: bool) *std.Build.Module {
    const files = b.addWriteFiles();
    const root = files.add("openjpeg.zig", if (bundle) "pub const bundled = true;\n" else "pub const bundled = false;\n");
    const m = b.addModule("openjpeg", .{ .root_source_file = root, .target = target, .optimize = optimize, .link_libc = true });
    if (!bundle) return m;
    const dep = b.lazyDependency("openjpeg", .{}) orelse return m;

    // What OpenJPEG's CMake would write.
    const windows = target.result.os.tag == .windows;
    _ = files.add("include/opj_config.h",
        \\#define OPJ_VERSION_MAJOR 2
        \\#define OPJ_VERSION_MINOR 5
        \\#define OPJ_VERSION_BUILD 4
        \\
    );
    _ = files.add("include/opj_config_private.h", b.fmt(
        \\#define OPJ_PACKAGE_VERSION "2.5.4"
        \\#define OPJ_HAVE_MALLOC_H
        \\{s}
        \\
    , .{if (windows) "#define OPJ_HAVE__ALIGNED_MALLOC" else "#define OPJ_HAVE_POSIX_MEMALIGN\n#define _POSIX_C_SOURCE 200112L"}));
    m.addIncludePath(files.getDirectory().path(b, "include"));
    m.addIncludePath(dep.path("src/lib/openjp2"));
    // The library's own list, without the encoder's index writers. No threads:
    // thread.c then builds as plain calls.
    m.addCSourceFiles(.{
        .root = dep.path("src/lib/openjp2"),
        .files = &.{
            "bio.c",      "cio.c",       "dwt.c",        "event.c",  "function_list.c", "ht_dec.c",
            "image.c",    "invert.c",    "j2k.c",        "jp2.c",    "mct.c",           "mqc.c",
            "openjpeg.c", "opj_clock.c", "opj_malloc.c", "pi.c",     "sparse_array.c",  "t1.c",
            "t2.c",       "tcd.c",       "tgt.c",        "thread.c",
        },
        .flags = &.{"-DOPJ_STATIC"},
    });
    return m;
}
