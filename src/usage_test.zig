// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The example of README.md, as a test: one page into a pixel buffer.

const std = @import("std");
const render = @import("pdfrender");
const canvas = @import("canvas");
const imgcodec = @import("imgcodec");

/// A one-page PDF, 200 by 100 points, with a red square in the middle.
fn onePage(a: std.mem.Allocator) ![]u8 {
    const content = "1 0 0 rg 80 30 40 40 re f";
    const objects = [_][]const u8{
        "<</Type/Catalog/Pages 2 0 R>>",
        "<</Type/Pages/Kids[3 0 R]/Count 1>>",
        "<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 100]/Contents 4 0 R>>",
        std.fmt.comptimePrint("<</Length {d}>>\nstream\n{s}\nendstream", .{ content.len, content }),
    };
    var out: std.ArrayList(u8) = .empty;
    var offsets: [objects.len]usize = undefined;
    try out.appendSlice(a, "%PDF-1.7\n");
    for (objects, 0..) |o, i| {
        offsets[i] = out.items.len;
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, o });
    }
    const xref = out.items.len;
    try out.print(a, "xref\n0 {d}\n0000000000 65535 f \n", .{objects.len + 1});
    for (offsets) |o| try out.print(a, "{d:0>10} 00000 n \n", .{o});
    try out.print(a, "trailer\n<</Size {d}/Root 1 0 R>>\nstartxref\n{d}\n%%EOF\n", .{ objects.len + 1, xref });
    return out.toOwnedSlice(a);
}

test "one page into a pixel buffer" {
    const gpa = std.testing.allocator;
    const bytes = try onePage(gpa);
    defer gpa.free(bytes);
    // In a child of your own that may be lost, decode in place instead of forking again.
    imgcodec.isolate_decoding = false;
    defer imgcodec.isolate_decoding = true;

    const doc = try render.Document.openFromMemory(gpa, bytes);
    defer doc.close();
    const size = render.pageSize(doc, 0) orelse return error.NoSuchPage;
    const scale = 2.0; // pixels per PDF point
    const w: c_int = @intFromFloat(@ceil(size.w * scale));
    const h: c_int = @intFromFloat(@ceil(size.h * scale));

    const surface = canvas.Surface.imageCreate(.argb32, w, h); // no size if out of memory
    defer surface.destroy();
    const cr = canvas.Context.create(surface);
    defer cr.destroy();
    cr.setSourceRgb(1, 1, 1); // the paper; leave out for a transparent page
    cr.paint();
    var diag = render.Diag.init(gpa);
    defer diag.deinit();
    try render.renderPage(gpa, doc, 0, cr, scale, &diag);

    // surface.w by surface.h pixels, rows top down, no padding: premultiplied
    // 0xAARRGGBB in a u32 (bytes B, G, R, A on little-endian machines).
    try std.testing.expectEqual(@as(usize, 400), surface.w);
    try std.testing.expectEqual(@as(usize, 200), surface.h);
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), surface.pixels[100 * surface.w + 200]);
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), surface.pixels[10 * surface.w + 10]);
}
