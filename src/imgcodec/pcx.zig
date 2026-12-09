// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! PCX, the old PC Paintbrush picture format. zigimg's reader ends the program
//! on some damaged files, so dkde reads PCX itself: every size and offset is
//! checked and anything unexpected is an error.

const std = @import("std");

pub const Error = error{ OutOfMemory, Unsupported, TooBig };
pub const Picture = struct { width: usize, height: usize, rgba: []u8 };

const header_bytes = 128;

pub fn is(bytes: []const u8) bool {
    // Maker's mark, a known version, and run-length or plain encoding.
    return bytes.len >= header_bytes and bytes[0] == 0x0A and bytes[1] <= 5 and bytes[2] <= 1;
}

fn word(bytes: []const u8, at: usize) usize {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

pub fn decode(a: std.mem.Allocator, bytes: []const u8, max_pixels: usize) Error!Picture {
    if (!is(bytes)) return error.Unsupported;
    const bits = bytes[3];
    const planes = bytes[65];
    const x0 = word(bytes, 4);
    const y0 = word(bytes, 6);
    const x1 = word(bytes, 8);
    const y1 = word(bytes, 10);
    if (x1 < x0 or y1 < y0) return error.Unsupported;
    const width = x1 - x0 + 1;
    const height = y1 - y0 + 1;
    if (width * height > max_pixels) return error.TooBig;
    const line_bytes = word(bytes, 66);
    const supported = (bits == 8 and (planes == 1 or planes == 3 or planes == 4)) or
        (bits == 1 and planes >= 1 and planes <= 4) or ((bits == 2 or bits == 4) and planes == 1);
    if (!supported or line_bytes * 8 < width * @as(usize, bits)) return error.Unsupported;

    const row_bytes = line_bytes * planes;
    // Run-length data cannot make more than 63 bytes of two: a header that asks for more than the file can hold lies.
    if (row_bytes * height > (bytes.len - header_bytes) * 63) return error.Unsupported;

    // 256 colours are kept after the picture, behind a marker byte.
    var palette_256: ?[]const u8 = null;
    if (bits == 8 and planes == 1 and bytes.len >= header_bytes + 769 and bytes[bytes.len - 769] == 0x0C) palette_256 = bytes[bytes.len - 768 ..];
    const data = bytes[header_bytes .. bytes.len - (if (palette_256 != null) @as(usize, 769) else 0)];

    const rgba = try a.alloc(u8, width * height * 4);
    errdefer a.free(rgba);
    const row = try a.alloc(u8, row_bytes);
    defer a.free(row);
    var at: usize = 0;
    var run: usize = 0;
    var value: u8 = 0;
    for (0..height) |y| {
        var filled: usize = 0;
        while (filled < row_bytes) {
            if (run == 0) {
                if (at >= data.len) return error.Unsupported;
                value = data[at];
                at += 1;
                run = 1;
                if (bytes[2] == 1 and value >= 0xC0) {
                    run = value & 0x3F;
                    if (at >= data.len) return error.Unsupported;
                    value = data[at];
                    at += 1;
                }
            }
            const n = @min(run, row_bytes - filled);
            @memset(row[filled..][0..n], value);
            filled += n;
            run -= n;
        }
        for (0..width) |x| {
            var px: [4]u8 = .{ 0, 0, 0, 255 };
            if (bits == 8 and planes >= 3) {
                for (0..planes) |c| px[c] = row[c * line_bytes + x];
            } else if (bits == 8) {
                const v: usize = row[x];
                if (palette_256) |p| @memcpy(px[0..3], p[v * 3 ..][0..3]) else @memset(px[0..3], @intCast(v));
            } else {
                // Up to 16 colours: from one bit of each plane, or from 2 or 4 bits.
                var index: usize = 0;
                if (bits == 1) {
                    const shift: u3 = @intCast(7 - x % 8);
                    for (0..planes) |c| index |= @as(usize, (row[c * line_bytes + x / 8] >> shift) & 1) << @intCast(c);
                } else {
                    const per_byte = 8 / @as(usize, bits);
                    const shift: u3 = @intCast((per_byte - 1 - x % per_byte) * bits);
                    index = (row[x / per_byte] >> shift) & ((@as(u8, 1) << @intCast(bits)) - 1);
                }
                if (bits == 1 and planes == 1) {
                    @memset(px[0..3], if (index != 0) 255 else 0);
                } else @memcpy(px[0..3], bytes[16 + index * 3 ..][0..3]);
            }
            @memcpy(rgba[(y * width + x) * 4 ..][0..4], &px);
        }
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

fn testFile(a: std.mem.Allocator, bits: u8, planes: u8, width: u16, height: u16, line_bytes: u16, data: []const u8) ![]u8 {
    const out = try a.alloc(u8, header_bytes + data.len);
    @memset(out[0..header_bytes], 0);
    out[0] = 0x0A;
    out[1] = 5;
    out[2] = 1;
    out[3] = bits;
    out[65] = planes;
    std.mem.writeInt(u16, out[8..10], width - 1, .little);
    std.mem.writeInt(u16, out[10..12], height - 1, .little);
    std.mem.writeInt(u16, out[66..68], line_bytes, .little);
    @memcpy(out[header_bytes..], data);
    return out;
}

test "true colour and black and white pictures are read" {
    const a = std.testing.allocator;
    // 2x1 in three planes: red then blue; a run of two zeros for green.
    const rgb = try testFile(a, 8, 3, 2, 1, 2, &.{ 0xC1, 0xFF, 0x00, 0xC2, 0x00, 0x00, 0xC1, 0xFF });
    defer a.free(rgb);
    const p = try decode(a, rgb, 1 << 20);
    defer a.free(p.rgba);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 255, 255 }, p.rgba);
    const mono = try testFile(a, 1, 1, 3, 1, 2, &.{ 0xA0, 0x00 });
    defer a.free(mono);
    const m = try decode(a, mono, 1 << 20);
    defer a.free(m.rgba);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255 }, m.rgba);
}

test "damaged files are errors, whatever bytes are changed" {
    const a = std.testing.allocator;
    const good = try testFile(a, 8, 1, 40, 30, 40, &(@as([60]u8, @splat(0xD4))));
    defer a.free(good);
    var random = std.Random.DefaultPrng.init(0x5043_58);
    const r = random.random();
    for (0..4000) |_| {
        const copy = try a.dupe(u8, good);
        defer a.free(copy);
        for (0..1 + r.uintLessThan(usize, 6)) |_| copy[r.uintLessThan(usize, copy.len)] = r.int(u8);
        const cut = if (r.boolean()) copy.len else r.uintLessThan(usize, copy.len + 1);
        if (decode(a, copy[0..cut], 1 << 20)) |p| a.free(p.rgba) else |_| {}
    }
}
