// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Image decoding shared by dkde-view and the PDF renderer, in Zig, on the
//! vendored zigimg (third_party/zigimg): PNG, JPEG (baseline and progressive),
//! GIF, BMP, TGA, QOI, TIFF, PCX, netpbm and a few older formats. It does not
//! need GTK, so its tests always run. Formats zigimg cannot read (WebP, SVG,
//! ICO, AVIF, JPEG XL, CMYK JPEG) report `error.Unsupported` and the caller
//! may fall back to something else.

const std = @import("std");
const builtin = @import("builtin");
const pcx = @import("pcx.zig");
const zigimg = @import("zigimg");

pub const Error = error{ Unsupported, TooBig, OutOfMemory };

/// 8-bit RGBA, straight (not premultiplied) alpha, rows top to bottom.
pub const Decoded = struct {
    width: usize,
    height: usize,
    rgba: []u8,

    pub fn deinit(self: Decoded, allocator: std.mem.Allocator) void {
        allocator.free(self.rgba);
    }
};

pub const max_pixels: usize = 200 * 1000 * 1000;

/// Whether zigimg's decoding runs in a child process (see `decodeIsolated`).
/// A program that already runs the decoding in a process it can afford to lose,
/// like the PDF page helper, may turn it off.
pub var isolate_decoding: bool = true;

/// Windows has no `fork`: there the decoding is always in this process, and a
/// damaged file that makes zigimg panic ends the program.
const can_isolate = builtin.os.tag != .windows;

/// Decodes any format zigimg reads. For animated files this is the first frame.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    // zigimg panics, ending the whole program, on some malformed TIFF, TGA and
    // PCX files, and it picks the format by looking at the data. Only the
    // formats that stood up to mutation testing reach it; the viewer reads the
    // others with gdk-pixbuf.
    if (pcx.is(bytes)) {
        const out = try pcx.decode(allocator, bytes, max_pixels);
        return .{ .width = out.width, .height = out.height, .rgba = out.rgba };
    }
    if (!trusted(bytes)) return error.Unsupported;
    // zigimg takes its memory as the header asks, so the header is read first:
    // a file of a few bytes can claim a picture of gigabytes.
    const claimed = headerPixels(bytes) orelse return error.Unsupported;
    if (claimed > max_pixels) return error.TooBig;
    if (can_isolate) {
        if (isolate_decoding) return decodeIsolated(allocator, bytes, claimed);
    }
    return decodeInProcess(allocator, bytes, null);
}

/// zigimg's decoding, with its memory from a pool of its own, thrown away
/// whole: on some damaged files (a PNG cut short) it does not free what it took.
/// The pixels are written to `dest` when that is given and large enough
/// (`error.TooBig` otherwise), else to memory from `allocator`.
fn decodeInProcess(allocator: std.mem.Allocator, bytes: []const u8, dest: ?[]u8) Error!Decoded {
    var pool: std.heap.ArenaAllocator = .init(allocator);
    defer pool.deinit();
    const scratch = pool.allocator();
    var img = zigimg.Image.fromMemory(scratch, bytes) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unsupported,
    };
    if (img.width * img.height > max_pixels) return error.TooBig;
    img.convert(scratch, .rgba32) catch return error.Unsupported;
    const px = img.pixels.rgba32;
    const out = if (dest) |d| blk: {
        if (d.len < px.len * 4) return error.TooBig;
        break :blk d[0 .. px.len * 4];
    } else try allocator.alloc(u8, px.len * 4);
    for (px, 0..) |p, i| {
        out[i * 4] = p.r;
        out[i * 4 + 1] = p.g;
        out[i * 4 + 2] = p.b;
        out[i * 4 + 3] = p.a;
    }
    return .{ .width = img.width, .height = img.height, .rgba = out };
}

extern fn fork() c_int;
extern fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern fn _exit(code: c_int) noreturn;
extern fn alarm(seconds: c_uint) c_uint;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn dup2(old: c_int, new: c_int) c_int;
extern fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) ?*anyopaque;
extern fn munmap(addr: *anyopaque, len: usize) c_int;

/// What a decoding child leaves for its parent, in memory they share, ahead of
/// the pixels.
const Shared = extern struct { state: u32, width: u64, height: u64 };
const shared_ok: u32 = 1;
const shared_big: u32 = 2;
const shared_oom: u32 = 3;

/// Longest a decoding child may run, in seconds.
const child_seconds = 120;

/// zigimg ends the program (a panic) on some damaged files: a chunk length near
/// 2^32 in a PNG, an ASCII PPM whose largest value is 0, and in JPEG
/// coefficients or run lengths that run past the block (R2-IMG-001). None of
/// that can be seen from the header, and the library is not ours to change, so
/// the decoding runs in a child process of its own: if it dies, the file is
/// `error.Unsupported` (the viewer then gives it to gdk-pixbuf) and the caller
/// goes on. The pixels come back through memory the two share. Where no child
/// can be made (a sandbox that forbids it, no memory) the decoding is done here.
fn decodeIsolated(allocator: std.mem.Allocator, bytes: []const u8, claimed: u64) Error!Decoded {
    const pixel_bytes = std.math.mul(usize, @intCast(claimed), 4) catch return error.TooBig;
    const total = std.math.add(usize, @sizeOf(Shared), pixel_bytes) catch return error.TooBig;
    const prot_rw = 3;
    const map_shared_anon_noreserve = 0x01 | 0x20 | 0x4000;
    const raw = mmap(null, total, prot_rw, map_shared_anon_noreserve, -1, 0);
    if (raw == null or @intFromPtr(raw.?) == std.math.maxInt(usize)) return decodeInProcess(allocator, bytes, null);
    defer _ = munmap(raw.?, total);
    const base: [*]u8 = @ptrCast(raw.?);
    const shared: *volatile Shared = @ptrCast(@alignCast(base));
    shared.state = 0;
    const pid = fork();
    if (pid < 0) return decodeInProcess(allocator, bytes, null);
    if (pid == 0) {
        // The child: nothing here returns, or runs the parent's exit handlers.
        _ = alarm(child_seconds);
        // A panic's stack trace is not for the user; the parent says what happened.
        const null_fd = open("/dev/null", 1);
        if (null_fd >= 0) _ = dup2(null_fd, 2);
        const result = decodeInProcess(std.heap.c_allocator, bytes, base[@sizeOf(Shared)..total]);
        if (result) |d| {
            shared.width = d.width;
            shared.height = d.height;
            shared.state = shared_ok;
        } else |e| shared.state = switch (e) {
            error.TooBig => shared_big,
            error.OutOfMemory => shared_oom,
            error.Unsupported => 0,
        };
        _exit(0);
    }
    var status: c_int = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (std.c._errno().* != @intFromEnum(std.c.E.INTR)) return error.Unsupported;
    }
    if (status != 0) {
        // It panicked or was killed: the file is damaged in a way the decoder cannot take.
        std.log.warn("an image decoder crashed on a damaged file; leaving it to another reader", .{});
        return error.Unsupported;
    }
    switch (shared.state) {
        shared_ok => {},
        shared_big => return error.TooBig,
        shared_oom => return error.OutOfMemory,
        else => return error.Unsupported,
    }
    const width: usize = @intCast(shared.width);
    const height: usize = @intCast(shared.height);
    const len = std.math.mul(usize, std.math.mul(usize, width, height) catch return error.Unsupported, 4) catch return error.Unsupported;
    if (len > pixel_bytes) return error.Unsupported;
    const out = try allocator.alloc(u8, len);
    @memcpy(out, base[@sizeOf(Shared)..][0..len]);
    return .{ .width = width, .height = height, .rgba = out };
}

fn big16(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

/// How many pixels a file of a trusted format will take to decode, by its own
/// account; null when that cannot be read. For a GIF, every frame's.
pub fn headerPixels(b: []const u8) ?u64 {
    if (std.mem.startsWith(u8, b, "\x89PNG")) {
        if (b.len < 24 or !std.mem.eql(u8, b[12..16], "IHDR")) return null;
        return @as(u64, std.mem.readInt(u32, b[16..20], .big)) *| std.mem.readInt(u32, b[20..24], .big);
    }
    if (std.mem.startsWith(u8, b, "\xff\xd8")) {
        var i: usize = 2;
        while (i + 4 <= b.len) {
            if (b[i] != 0xFF) return null;
            const marker = b[i + 1];
            if (marker == 0xFF) {
                i += 1;
                continue;
            }
            if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
                if (i + 9 > b.len) return null;
                return big16(b, i + 5) * big16(b, i + 7);
            }
            if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
                i += 2;
                continue;
            }
            i += 2 + @as(usize, @intCast(big16(b, i + 2)));
        }
        return null;
    }
    if (std.mem.startsWith(u8, b, "GIF8")) return gifPixels(b);
    if (std.mem.startsWith(u8, b, "BM")) {
        if (b.len < 26) return null;
        const header = std.mem.readInt(u32, b[14..18], .little);
        if (header == 12) return @as(u64, std.mem.readInt(u16, b[18..20], .little)) * std.mem.readInt(u16, b[20..22], .little);
        const width = std.mem.readInt(i32, b[18..22], .little);
        const height = std.mem.readInt(i32, b[22..26], .little);
        return @as(u64, @abs(width)) *| @abs(height);
    }
    if (std.mem.startsWith(u8, b, "qoif")) {
        if (b.len < 12) return null;
        return @as(u64, std.mem.readInt(u32, b[4..8], .big)) *| std.mem.readInt(u32, b[8..12], .big);
    }
    return netpbmPixels(b);
}

/// The screen times the number of frames: all of them are decoded.
fn gifPixels(b: []const u8) ?u64 {
    if (b.len < 13) return null;
    const screen = @as(u64, std.mem.readInt(u16, b[6..8], .little)) * std.mem.readInt(u16, b[8..10], .little);
    var largest = screen;
    var frames: u64 = 0;
    var i: usize = 13;
    if (b[10] & 0x80 != 0) i += @as(usize, 3) << @intCast((b[10] & 7) + 1);
    while (i < b.len) {
        const kind = b[i];
        i += 1;
        if (kind == 0x21) {
            i += 1; // the extension's label
        } else if (kind == 0x2C) {
            if (i + 9 > b.len) break;
            largest = @max(largest, @as(u64, std.mem.readInt(u16, b[i + 4 ..][0..2], .little)) * std.mem.readInt(u16, b[i + 6 ..][0..2], .little));
            frames += 1;
            const flags = b[i + 8];
            i += 9;
            if (flags & 0x80 != 0) i += @as(usize, 3) << @intCast((flags & 7) + 1);
            i += 1; // the smallest code size
        } else break;
        // Data in blocks, ended by an empty one.
        while (i < b.len and b[i] != 0) i += @as(usize, b[i]) + 1;
        i += 1;
    }
    return largest *| @max(frames, 1);
}

fn netpbmPixels(b: []const u8) ?u64 {
    if (b.len < 3 or b[0] != 'P') return null;
    const pam = b[1] == '7';
    var words = std.mem.tokenizeAny(u8, b[2..@min(b.len, 4096)], " \t\r\n");
    var width: ?u64 = null;
    var height: ?u64 = null;
    while (words.next()) |word| {
        if (word[0] == '#') {
            // A comment runs to the end of its line.
            const rest = words.buffer[words.index - word.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
            words.index = words.index - word.len + end;
            continue;
        }
        if (pam) {
            if (std.mem.eql(u8, word, "WIDTH")) width = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
            if (std.mem.eql(u8, word, "HEIGHT")) height = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
            if (std.mem.eql(u8, word, "ENDHDR")) break;
        } else {
            const n = std.fmt.parseInt(u64, word, 10) catch return null;
            if (width == null) width = n else {
                height = n;
                break;
            }
        }
    }
    return (width orelse return null) *| (height orelse return null);
}

test "a picture too large is refused from its header, before anything is taken for it" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const huge = [_][]const u8{
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\xff\xff\x00\x00\xff\xff\x08\x06\x00\x00\x00",
        "\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\xff\xff\xff\xff\x03",
        "GIF89a\xff\xff\xff\xff\x00\x00\x00",
        "BM\x00\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00\x00\x00\x00\x01\x00\x00\x00\xff\xff",
        "qoif\x00\x00\xff\xff\x00\x00\xff\xff\x04\x00",
        "P6\n# 5 5\n65535 65535\n255\n",
        "P7\nWIDTH 65535\nHEIGHT 65535\nDEPTH 4\nENDHDR\n",
    };
    for (huge) |bytes| try std.testing.expectError(error.TooBig, decode(failing.allocator(), bytes));
    // Sizes that cannot be read are not handed on.
    try std.testing.expectError(error.Unsupported, decode(failing.allocator(), "P6\n"));
    try std.testing.expectError(error.Unsupported, decode(failing.allocator(), "\xff\xd8\xff\xd9"));
    try std.testing.expectEqual(@as(?u64, 6), headerPixels("P5\n# note\n3 2\n255\n"));
    // Three frames of a 10 by 10 screen are 300 pixels.
    const frame = "\x2c\x00\x00\x00\x00\x0a\x00\x0a\x00\x00\x02\x01\x00\x00";
    try std.testing.expectEqual(@as(?u64, 300), headerPixels("GIF89a\x0a\x00\x0a\x00\x00\x00\x00" ++ frame ++ frame ++ frame ++ "\x3b"));
}

/// Whether `bytes` start as a format zigimg may be given.
fn trusted(bytes: []const u8) bool {
    const starts = [_][]const u8{ "\x89PNG\r\n\x1a\n", "\xff\xd8\xff", "GIF87a", "GIF89a", "BM", "qoif" };
    for (starts) |s| if (std.mem.startsWith(u8, bytes, s)) return true;
    // PBM, PGM, PPM and PAM: "P1" to "P7" and white space.
    return bytes.len > 2 and bytes[0] == 'P' and bytes[1] >= '1' and bytes[1] <= '7' and std.ascii.isWhitespace(bytes[2]);
}

/// `decode` for data that has to be a JPEG, as a PDF's DCTDecode stream does.
pub fn decodeJpeg(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    if (!std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return error.Unsupported;
    return decode(allocator, bytes);
}

/// The EXIF orientation (1 to 8) of a JPEG, or 1 when absent or not a JPEG.
pub fn exifOrientation(bytes: []const u8) u8 {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return 1;
    var i: usize = 2;
    while (i + 4 <= bytes.len) {
        if (bytes[i] != 0xFF) return 1;
        const marker = bytes[i + 1];
        if (marker == 0xFF) {
            i += 1;
            continue;
        }
        if (marker == 0xDA or marker == 0xD9) return 1; // image data starts: no EXIF
        const len = (@as(usize, bytes[i + 2]) << 8) | bytes[i + 3];
        if (len < 2 or i + 2 + len > bytes.len) return 1;
        const seg = bytes[i + 4 .. i + 2 + len];
        if (marker == 0xE1 and seg.len >= 14 and std.mem.eql(u8, seg[0..6], "Exif\x00\x00")) return tiffOrientation(seg[6..]);
        i += 2 + len;
    }
    return 1;
}

fn tiffOrientation(t: []const u8) u8 {
    if (t.len < 8) return 1;
    const big = t[0] == 'M';
    if (!big and t[0] != 'I') return 1;
    const rd16 = struct {
        fn f(b: []const u8, off: usize, be: bool) ?u16 {
            if (off + 2 > b.len) return null;
            return std.mem.readInt(u16, b[off..][0..2], if (be) .big else .little);
        }
    }.f;
    const rd32 = struct {
        fn f(b: []const u8, off: usize, be: bool) ?u32 {
            if (off + 4 > b.len) return null;
            return std.mem.readInt(u32, b[off..][0..4], if (be) .big else .little);
        }
    }.f;
    const ifd = rd32(t, 4, big) orelse return 1;
    const count = rd16(t, ifd, big) orelse return 1;
    var k: usize = 0;
    while (k < count) : (k += 1) {
        const e = ifd + 2 + k * 12;
        const tag = rd16(t, e, big) orelse return 1;
        if (tag == 0x0112) {
            const v = rd16(t, e + 8, big) orelse return 1;
            return if (v >= 1 and v <= 8) @intCast(v) else 1;
        }
    }
    return 1;
}

/// Turns the image upright for EXIF orientation `o` (1 to 8; 1 is a no-op).
/// The result replaces `d`.
pub fn orient(allocator: std.mem.Allocator, d: Decoded, o: u8) Error!Decoded {
    if (o <= 1 or o > 8) return d;
    const swap = o >= 5;
    const w = d.width;
    const h = d.height;
    const nw = if (swap) h else w;
    const nh = if (swap) w else h;
    const out = try allocator.alloc(u8, d.rgba.len);
    for (0..h) |y| {
        for (0..w) |x| {
            // Where this source pixel lands in the upright image.
            const dx: usize, const dy: usize = switch (o) {
                2 => .{ w - 1 - x, y }, // mirrored horizontally
                3 => .{ w - 1 - x, h - 1 - y }, // rotated 180
                4 => .{ x, h - 1 - y }, // mirrored vertically
                5 => .{ y, x }, // transposed
                6 => .{ h - 1 - y, x }, // rotate 90 clockwise
                7 => .{ h - 1 - y, w - 1 - x }, // transversed
                8 => .{ y, w - 1 - x }, // rotate 90 counter-clockwise
                else => .{ x, y },
            };
            @memcpy(out[(dy * nw + dx) * 4 ..][0..4], d.rgba[(y * w + x) * 4 ..][0..4]);
        }
    }
    allocator.free(d.rgba);
    return .{ .width = nw, .height = nh, .rgba = out };
}

/// cairo's pixel format: premultiplied, one native-endian u32 (0xAARRGGBB) each.
pub fn toCairoArgb(allocator: std.mem.Allocator, d: Decoded) Error![]u32 {
    const out = try allocator.alloc(u32, d.width * d.height);
    for (out, 0..) |*o, i| {
        const r: u32 = d.rgba[i * 4];
        const g: u32 = d.rgba[i * 4 + 1];
        const b: u32 = d.rgba[i * 4 + 2];
        const a: u32 = d.rgba[i * 4 + 3];
        o.* = (a << 24) | (((r * a + 127) / 255) << 16) | (((g * a + 127) / 255) << 8) | ((b * a + 127) / 255);
    }
    return out;
}

fn ppm2x2() []const u8 {
    return "P6\n2 2\n255\n" ++ "\xff\x00\x00" ++ "\x00\xff\x00" ++ "\x00\x00\xff" ++ "\xff\xff\xff";
}

test "a PPM decodes to RGBA" {
    const a = std.testing.allocator;
    const d = try decode(a, ppm2x2());
    defer d.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), d.width);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 }, d.rgba);
}

/// A 2x2 picture in each format: red, green; blue, white. Made with Pillow.
const small_pictures = [_]struct { name: []const u8, base64: []const u8 }{
    .{ .name = "PNG", .base64 = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP4z8DA8J+BkYHh////DAAe9gT9Ce00PgAAAABJRU5ErkJggg==" },
    .{ .name = "GIF", .base64 = "R0lGODdhAgACAIEAAP///wD/AP8AAAAA/ywAAAAAAgACAAAIBwAFBBgAICAAOw==" },
    .{ .name = "QOI", .base64 = "cW9pZgAAAAIAAAACAwFadm1WAAAAAAAAAAE=" },
};

fn fromBase64(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(text));
    errdefer a.free(out);
    try std.base64.standard.Decoder.decode(out, text);
    return out;
}

test "each format dkde-view opens decodes to the right pixels" {
    const a = std.testing.allocator;
    for (small_pictures) |picture| {
        errdefer std.debug.print("{s}\n", .{picture.name});
        const file = try fromBase64(a, picture.base64);
        defer a.free(file);
        const d = try decode(a, file);
        defer d.deinit(a);
        try std.testing.expectEqual(@as(usize, 2), d.width);
        try std.testing.expectEqual(@as(usize, 2), d.height);
        try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 }, d.rgba);
    }
}

test "the common kind of BMP is left to gdk-pixbuf" {
    // zigimg reads only the newer BMP headers; this is the original 40-byte one,
    // which Pillow and most programs write. The viewer's loader goes on to
    // gdk-pixbuf when this says Unsupported. When a later zigimg reads it, this
    // test says so, and it belongs in the list above.
    const a = std.testing.allocator;
    const file = try fromBase64(a, "Qk1GAAAAAAAAADYAAAAoAAAAAgAAAAIAAAABABgAAAAAABAAAADEDgAAxA4AAAAAAAAAAAAA/wAA////AAAAAP8A/wAAAA==");
    defer a.free(file);
    try std.testing.expectError(error.Unsupported, decode(a, file));
}

test "TIFF is never given to zigimg" {
    // Some damaged ones end the program inside it; gdk-pixbuf reads TIFF.
    const a = std.testing.allocator;
    const file = try fromBase64(a, "SUkqAAgAAAAKAAABBAABAAAAAgAAAAEBBAABAAAAAgAAAAIBAwADAAAAhgAAAAMBAwABAAAAAQAAAAYBAwABAAAAAgAAABEBBAABAAAAjAAAABUBAwABAAAAAwAAABYBBAABAAAAAgAAABcBBAABAAAADAAAABwBAwABAAAAAQAAAAAAAAAIAAgACAD/AAAA/wAAAP////8=");
    defer a.free(file);
    try std.testing.expectError(error.Unsupported, decode(a, file));
}

test "baseline JPEGs decode, grey and in colour" {
    const a = std.testing.allocator;
    const cases = [_]struct { base64: []const u8, side: usize, rgb: [3]u8 }{
        .{ .base64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAALCAAIAAgBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/ACv/2Q==", .side = 8, .rgb = .{ 128, 128, 128 } },
        .{ .base64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAAQABADAREAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwD8z6/nc/6cAoAKACgD/9k=", .side = 16, .rgb = .{ 200, 40, 60 } },
    };
    for (cases) |case| {
        const file = try fromBase64(a, case.base64);
        defer a.free(file);
        const d = try decode(a, file);
        defer d.deinit(a);
        try std.testing.expectEqual(case.side, d.width);
        try std.testing.expectEqual(case.side, d.height);
        // JPEG is lossy: near, not equal.
        for (0..d.width * d.height) |i| {
            for (case.rgb, d.rgba[i * 4 ..][0..3]) |want, got| try std.testing.expect(@abs(@as(i16, want) - @as(i16, got)) <= 3);
            try std.testing.expectEqual(@as(u8, 255), d.rgba[i * 4 + 3]);
        }
    }
}

test "a picture cut short is refused or decoded, never a crash" {
    const a = std.testing.allocator;
    for (small_pictures) |picture| {
        const file = try fromBase64(a, picture.base64);
        defer a.free(file);
        var n: usize = 0;
        while (n < file.len) : (n += 1) {
            const d = decode(a, file[0..n]) catch continue;
            d.deinit(a);
        }
    }
}

test "garbage is refused, not crashed on" {
    try std.testing.expectError(error.Unsupported, decode(std.testing.allocator, "not an image at all"));
}

test "orientation turns pixels upright" {
    const a = std.testing.allocator;
    // 2x1: A B. Rotated 90 clockwise (EXIF 6) it becomes 1x2: A over B.
    const src = try a.dupe(u8, &.{ 1, 1, 1, 255, 2, 2, 2, 255 });
    const r = try orient(a, .{ .width = 2, .height = 1, .rgba = src }, 6);
    defer r.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r.width);
    try std.testing.expectEqual(@as(usize, 2), r.height);
    try std.testing.expectEqual(@as(u8, 1), r.rgba[0]);
    try std.testing.expectEqual(@as(u8, 2), r.rgba[4]);
}

test "EXIF orientation is read from a JPEG header" {
    // SOI, APP1 "Exif" with a little-endian TIFF whose only tag is Orientation = 6.
    const jpeg = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x22, 'E', 'x', 'i', 'f', 0, 0, 'I', 'I', 0x2A, 0, 8, 0, 0, 0, 1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0xFF, 0xD9 };
    try std.testing.expectEqual(@as(u8, 6), exifOrientation(&jpeg));
    try std.testing.expectEqual(@as(u8, 1), exifOrientation("plain"));
}

test "premultiplying for cairo" {
    const a = std.testing.allocator;
    const px = try toCairoArgb(a, .{ .width = 1, .height = 1, .rgba = @constCast(&[_]u8{ 255, 255, 255, 128 }) });
    defer a.free(px);
    try std.testing.expectEqual(@as(u32, 0x80808080), px[0]);
}

extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fread(buf: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
extern fn fclose(f: *anyopaque) c_int;

// Decodes the file named by $DKDE_TEST_IMAGE, if set: a way to try real files.
test "a real file, if one is named" {
    const path = std.c.getenv("DKDE_TEST_IMAGE") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const f = fopen(path, "rb") orelse return error.CannotOpen;
    defer _ = fclose(f);
    const buf = try a.alloc(u8, 64 << 20);
    defer a.free(buf);
    const n = fread(buf.ptr, 1, buf.len, f);
    const d = try decode(a, buf[0..n]);
    defer d.deinit(a);
    std.debug.print("decoded {d}x{d}, EXIF orientation {d}\n", .{ d.width, d.height, exifOrientation(buf[0..n]) });
}

test "formats that can end the program are not given to zigimg" {
    const a = std.testing.allocator;
    // A TIFF header, a PCX header, a TGA header, and nothing.
    const refused = [_][]const u8{ "II*\x00\x08\x00\x00\x00\xff\xff", "MM\x00*\x00\x00\x00\x08", "\x00\x00\x0a\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff\xff\xff\x20\x28", "", "P8 1 1" };
    for (refused) |bytes| try std.testing.expectError(error.Unsupported, decode(a, bytes));
    try std.testing.expectError(error.Unsupported, decodeJpeg(a, "P6\n1 1\n255\n\x01\x02\x03"));
}

test {
    _ = pcx;
}

// Files that make zigimg panic (R2-IMG-001). Without the child process these
// tests end the test program; with it they are `Unsupported`.
test "a PNG chunk of nearly 4 GiB does not end the program" {
    if (!can_isolate) return error.SkipZigTest;
    const a = std.testing.allocator;
    // A valid header for a 1 by 1 picture, then an unknown chunk whose length is 2^32 - 2.
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90\x77\x53\xde" ++
        "\xff\xff\xff\xfeteXt\x00\x00\x00\x00";
    try std.testing.expectError(error.Unsupported, decode(a, png));
}

test "an ASCII PPM whose largest value is 0 does not end the program" {
    if (!can_isolate) return error.SkipZigTest;
    const a = std.testing.allocator;
    try std.testing.expectError(error.Unsupported, decode(a, "P3\n1 1\n0\n0 0 0\n"));
}

test "a child that dies leaves the caller alive, and a good file still decodes" {
    const a = std.testing.allocator;
    const d = try decode(a, "P6\n1 1\n255\n\x01\x02\x03");
    defer d.deinit(a);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, d.rgba);
}

test "a JPEG that makes zigimg panic does not end the program" {
    if (!can_isolate) return error.SkipZigTest;
    // A progressive grayscale JPEG with a few bytes of its entropy data changed
    // (found by mutation testing): zigimg indexes past a block.
    const a = std.testing.allocator;
    try std.testing.expectError(error.Unsupported, decode(a, @embedFile("testdata/panic-progressive.jpg")));
}
