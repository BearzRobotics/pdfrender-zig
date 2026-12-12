// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Lays out and draws ebooks. ebook-zig reads the book and gives each content
//! document as blocks with computed styles; this breaks them into lines and
//! pages of a size the caller chooses, and draws a page on a canvas (cairo, or
//! this package's own).
//!
//!     var blocks = try book.blocks(gpa, resource, &diag);
//!     var pages = try layout(gpa, cr, &book, &blocks, .{ .width = 480, .height = 720 });
//!     pages.draw(cr, 0);
//!
//! Positions are byte offsets into `Blocks.text`, so a place in the book stays
//! put when the page size or type size changes.
//!
//! Hebrew and Arabic lines are put in right-to-left order. The letters inside a
//! word, and fonts that have them, are the business of `Options.shaper`: without
//! one the canvas's own text calls are used, which do neither.
//!
//! Limits: one font for a run (the reader's serif, sans or fixed face: a book's
//! own fonts are not used), no hyphenation, and table cells are only spaced
//! apart. SVG pictures show their description. Upper and lower casing reaches the ASCII and Latin-1 letters.
//!
//! Notes the book hides are left off the pages: show one when its `noteref`
//! link is followed (`Blocks.note`).
//!
//! Pictures are decoded as their page is drawn, in this process (zigimg's in a
//! child of it except on Windows, stb_image's not): draw hostile books in a
//! process you can afford to lose.

const std = @import("std");
const ebook = @import("ebook");
const cairo = @import("canvas");
const imgcodec = @import("imgcodec");
const stb = @import("stb");
const bidi = @import("bidi.zig");

pub const Blocks = ebook.blocks.Blocks;
pub const Block = ebook.blocks.Block;
pub const Run = ebook.blocks.Run;
pub const Link = ebook.blocks.Link;
const Length = ebook.style.Length;
const Transform = ebook.style.Transform;

pub const Family = enum { serif, sans };

pub const Options = struct {
    /// The page, in the units the canvas is drawn in.
    width: f64,
    height: f64,
    /// Blank edge on all four sides.
    margin: f64 = 32,
    /// The reader's base size (the book's 1em).
    font_size: f64 = 16,
    line_height: f64 = 1.4,
    /// Used where the book asks for no family.
    family: Family = .serif,
    text: [3]f64 = .{ 0, 0, 0 },
    link: [3]f64 = .{ 0.05, 0.27, 0.68 },
    /// Off for dark or tinted pages, where the book's colours could vanish.
    book_colors: bool = true,
    /// Pictures are scaled up as well as down to fill the page's content box
    /// (a comic page), not only down to fit it.
    fill_pictures: bool = false,
    /// Pixels the screen has for each unit of the page: pictures are kept no
    /// sharper than that needs.
    pixel_scale: f64 = 2,
    /// Draws and measures text outside Latin, Greek and Cyrillic, which needs
    /// shaping or a fallback font. It must outlive the layout.
    shaper: ?*const Shaper = null,
};

/// A text engine of the caller's (Pango, say) for the scripts that need one.
pub const Shaper = struct {
    context: ?*anyopaque = null,
    /// How far `text` moves along in `face`.
    measure: *const fn (context: ?*anyopaque, cr: *cairo.Context, face: Face, text: [*:0]const u8) f64,
    /// `text` with its baseline starting at the origin, in the current source.
    show: *const fn (context: ?*anyopaque, cr: *cairo.Context, face: Face, text: [*:0]const u8) void,
};

pub const Rect = struct { x: f64, y: f64, w: f64, h: f64 };

/// A larger picture is not decoded.
const max_picture_pixels = 48 * 1000 * 1000;
/// Decoded pictures kept for drawing again, together; the page being drawn may
/// need more.
const max_kept_pixels = 8 * 1000 * 1000;
/// A stretch measured and drawn in one call.
const max_piece = 240;

pub const Face = struct { mono: bool, sans: bool, bold: bool, italic: bool, size: f64, transform: Transform = .none, shaper: ?*const Shaper = null };

/// A stretch of text on a line.
const Piece = struct { x: f64, w: f64, start: u32, end: u32, block: u32, run: u32, rtl: bool = false };

/// A picture's own size, from its header.
const Size = struct { w: u32, h: u32 };

/// A decoded picture, kept for drawing again.
const Kept = struct { resource: u32, pixels: []u32, w: u32, h: u32 };

const Item = struct {
    y: f64,
    h: f64,
    /// The position in the text where the item begins.
    start: u32,
    what: union(enum) {
        line: struct { first: u32, count: u32, baseline: f64, end: u32 },
        /// A list item's bullet or number, ending at `x`.
        marker: struct { x: f64, baseline: f64, face: Face, ordinal: ?u32 },
        picture: struct { x: f64, w: f64, resource: u32, alt: []const u8 },
        /// Words that are not part of the text: a missing picture's description.
        note: struct { x: f64, baseline: f64, face: Face, text: []const u8 },
        rule: struct { x: f64, w: f64 },
    },
};

const Page = struct { first: u32, count: u32, start: u32 };

pub const Layout = struct {
    arena: std.heap.ArenaAllocator,
    /// Borrowed: must outlive the layout.
    blocks: *const Blocks,
    options: Options,
    items: []const Item,
    pieces: []const Piece,
    pages: []const Page,
    gpa: std.mem.Allocator,
    /// Borrowed, for the pictures.
    book: ?*ebook.Publication,
    kept: std.ArrayList(Kept) = .empty,
    /// Pictures that had a size but could not be decoded, so far.
    failed_pictures: usize = 0,

    pub fn deinit(l: *Layout) void {
        for (l.kept.items) |k| l.gpa.free(k.pixels);
        l.kept.deinit(l.gpa);
        l.arena.deinit();
        l.* = undefined;
    }

    /// At least 1: an empty document is one blank page.
    pub fn pageCount(l: *const Layout) usize {
        return l.pages.len;
    }

    /// Where a page's text begins: what to keep to find the page again.
    pub fn pageStart(l: *const Layout, page: usize) u32 {
        return l.pages[page].start;
    }

    /// The page that shows `offset`.
    pub fn pageOf(l: *const Layout, offset: u32) usize {
        var found: usize = 0;
        for (l.pages, 0..) |p, i| {
            if (p.start > offset) break;
            found = i;
        }
        return found;
    }

    fn itemsOf(l: *const Layout, page: usize) []const Item {
        const p = l.pages[page];
        return l.items[p.first..][0..p.count];
    }

    /// Draws a page's contents. The background is the caller's to paint. A
    /// page's pictures are decoded here, so one thread at a time per layout.
    pub fn draw(l: *Layout, cr: *cairo.Context, page: usize) void {
        for (l.itemsOf(page)) |item| switch (item.what) {
            .line => |line| for (l.pieces[line.first..][0..line.count], 0..) |piece, i| {
                const run = l.blocks.blocks[piece.block].runs[piece.run];
                const face = pieceFace(l.options, run, l.blocks.text, piece.start);
                const color = l.colorOf(run);
                cr.setSourceRgb(color[0], color[1], color[2]);
                showAt(cr, face, l.blocks.text[piece.start..piece.end], piece.x, line.baseline);
                if (run.link != null) {
                    // On to the next word of the same link, so the line is unbroken.
                    var right = piece.x + piece.w;
                    if (i + 1 < line.count) {
                        const next = l.pieces[line.first + i + 1];
                        if (next.block == piece.block and next.run == piece.run and next.x > piece.x) right = next.x;
                    }
                    cr.rectangle(piece.x, line.baseline + face.size * 0.12, right - piece.x, @max(1, face.size / 16));
                    cr.fill();
                }
            },
            .marker => |m| {
                var buf: [16]u8 = undefined;
                const text = if (m.ordinal) |n| std.fmt.bufPrint(&buf, "{d}.", .{n}) catch "" else "\u{2022}";
                const color = l.options.text;
                cr.setSourceRgb(color[0], color[1], color[2]);
                showAt(cr, m.face, text, m.x - measure(cr, m.face, text), m.baseline);
            },
            .note => |n| {
                const color = l.options.text;
                cr.setSourceRgba(color[0], color[1], color[2], 0.6);
                showAt(cr, n.face, n.text, n.x, n.baseline);
            },
            .rule => |r| {
                const color = l.options.text;
                cr.setSourceRgba(color[0], color[1], color[2], 0.4);
                cr.rectangle(r.x, item.y + item.h / 2, r.w, 1);
                cr.fill();
            },
            .picture => |p| {
                const kept = l.pixelsOf(p.resource, p.w, item.h) orelse {
                    l.failed_pictures += 1;
                    const color = l.options.text;
                    cr.setSourceRgba(color[0], color[1], color[2], 0.6);
                    const face: Face = .{ .mono = false, .sans = l.options.family == .sans, .bold = false, .italic = true, .size = l.options.font_size };
                    showAt(cr, face, if (p.alt.len > 0) p.alt else "[picture]", p.x, item.y + face.size);
                    continue;
                };
                const surface = cairo.Surface.imageCreateForData(@ptrCast(kept.pixels.ptr), .argb32, @intCast(kept.w), @intCast(kept.h), @intCast(kept.w * 4));
                defer surface.destroy();
                surface.markDirty();
                cr.save();
                defer cr.restore();
                cr.translate(p.x, item.y);
                cr.scale(p.w / @as(f64, @floatFromInt(kept.w)), item.h / @as(f64, @floatFromInt(kept.h)));
                cr.setSourceSurface(surface, 0, 0);
                cr.getSource().setFilter(.good);
                cr.getSource().setExtend(.pad);
                cr.rectangle(0, 0, @floatFromInt(kept.w), @floatFromInt(kept.h));
                cr.fill();
            },
        };
    }

    /// The picture decoded, no larger than a `w` by `h` box on screen needs.
    fn pixelsOf(l: *Layout, resource: u32, w: f64, h: f64) ?Kept {
        for (l.kept.items) |k| if (k.resource == resource) return k;
        const book = l.book orelse return null;
        const bytes = book.read(l.gpa, resource, null) catch return null;
        defer l.gpa.free(bytes);
        const size = imageSize(bytes) orelse return null;
        if (@as(u64, size.w) * size.h > max_picture_pixels) return null;
        const image = decodeImage(l.gpa, bytes) orelse return null;
        defer image.deinit(l.gpa);
        if (image.width == 0 or image.height == 0) return null;
        const full = imgcodec.toCairoArgb(l.gpa, image) catch return null;
        const wanted_w = @max(1, w * l.options.pixel_scale);
        const wanted_h = @max(1, h * l.options.pixel_scale);
        const ratio = @min(@as(f64, @floatFromInt(image.width)) / wanted_w, @as(f64, @floatFromInt(image.height)) / wanted_h);
        const factor: usize = if (ratio >= 2) @intFromFloat(@min(ratio, 64)) else 1;
        var kept: Kept = .{ .resource = resource, .pixels = full, .w = @intCast(image.width), .h = @intCast(image.height) };
        if (factor > 1) {
            kept.w = @intCast(@max(1, image.width / factor));
            kept.h = @intCast(@max(1, image.height / factor));
            kept.pixels = shrink(l.gpa, full, image.width, image.height, kept.w, kept.h) orelse {
                l.gpa.free(full);
                return null;
            };
            l.gpa.free(full);
        }
        var total: usize = kept.pixels.len;
        for (l.kept.items) |k| total += k.pixels.len;
        while (total > max_kept_pixels and l.kept.items.len > 0) {
            const old = l.kept.orderedRemove(0);
            total -= old.pixels.len;
            l.gpa.free(old.pixels);
        }
        l.kept.append(l.gpa, kept) catch {
            l.gpa.free(kept.pixels);
            return null;
        };
        return kept;
    }

    fn colorOf(l: *const Layout, run: Run) [3]f64 {
        if (run.link != null) return l.options.link;
        if (l.options.book_colors) if (run.color) |c| if (c.a != 0) {
            return .{ @as(f64, @floatFromInt(c.r)) / 255, @as(f64, @floatFromInt(c.g)) / 255, @as(f64, @floatFromInt(c.b)) / 255 };
        };
        return l.options.text;
    }

    /// Where a link under the point leads.
    pub fn linkAt(l: *const Layout, page: usize, x: f64, y: f64) ?Link {
        for (l.itemsOf(page)) |item| switch (item.what) {
            .line => |line| {
                if (y < item.y or y >= item.y + item.h) continue;
                for (l.pieces[line.first..][0..line.count]) |piece| {
                    if (x >= piece.x and x < piece.x + piece.w) return l.blocks.blocks[piece.block].runs[piece.run].link;
                }
            },
            else => {},
        };
        return null;
    }

    /// The position in the text nearest the point, for selecting; null on a
    /// page with no text.
    pub fn offsetAt(l: *const Layout, cr: *cairo.Context, page: usize, x: f64, y: f64) ?u32 {
        var best: ?Item = null;
        var distance = std.math.inf(f64);
        for (l.itemsOf(page)) |item| {
            if (item.what != .line or item.what.line.count == 0) continue;
            const d = if (y < item.y) item.y - y else @max(0, y - (item.y + item.h));
            if (d < distance) {
                distance = d;
                best = item;
            }
        }
        const item = best orelse return null;
        const line = item.what.line;
        const pieces = l.pieces[line.first..][0..line.count];
        if (pieces.len == 0) return line.end;
        // The piece under the point, or the nearest: they need not run left to right.
        var piece = pieces[0];
        var away = std.math.inf(f64);
        for (pieces) |p| {
            const d = if (x < p.x) p.x - x else @max(0, x - (p.x + p.w));
            if (d < away) {
                away = d;
                piece = p;
            }
        }
        // How far into the piece, from the side it is read from.
        const along = if (piece.rtl) piece.x + piece.w - x else x - piece.x;
        if (along <= 0) return piece.start;
        if (along >= piece.w) return piece.end;
        const face = pieceFace(l.options, l.blocks.blocks[piece.block].runs[piece.run], l.blocks.text, piece.start);
        var at = piece.start;
        var before: f64 = 0;
        while (at < piece.end) {
            const next = at + charLength(l.blocks.text, at, piece.end);
            const through = measure(cr, face, l.blocks.text[piece.start..next]);
            if (along < (before + through) / 2) return at;
            before = through;
            at = next;
        }
        return piece.end;
    }

    /// The boxes covering `text[start..end]` on a page, one per line, for a
    /// selection or a search hit. Returns how many were written to `out`.
    pub fn rects(l: *const Layout, cr: *cairo.Context, page: usize, start: u32, end: u32, out: []Rect) usize {
        var n: usize = 0;
        for (l.itemsOf(page)) |item| {
            if (item.what != .line) continue;
            const line = item.what.line;
            var from: f64 = std.math.inf(f64);
            var to: f64 = -std.math.inf(f64);
            for (l.pieces[line.first..][0..line.count]) |piece| {
                if (piece.end <= start or piece.start >= end) continue;
                const face = pieceFace(l.options, l.blocks.blocks[piece.block].runs[piece.run], l.blocks.text, piece.start);
                const a = if (start > piece.start) measure(cr, face, l.blocks.text[piece.start..start]) else 0;
                const b = if (end < piece.end) measure(cr, face, l.blocks.text[piece.start..end]) else piece.w;
                from = @min(from, if (piece.rtl) piece.x + piece.w - b else piece.x + a);
                to = @max(to, if (piece.rtl) piece.x + piece.w - a else piece.x + b);
            }
            if (to < from) continue;
            if (n == out.len) break;
            out[n] = .{ .x = from, .y = item.y, .w = to - from, .h = item.h };
            n += 1;
        }
        return n;
    }
};

// ---- measuring and drawing text ----------------------------------------------

/// The longest start of `text` of at most `most` bytes that ends a character.
fn charBoundary(text: []const u8, most: usize) usize {
    var n = @min(text.len, most);
    while (n < text.len and n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    return n;
}

fn faceOf(options: Options, run: Run) Face {
    var buf: [128]u8 = undefined;
    const family = std.ascii.lowerString(&buf, run.font_family[0..@min(run.font_family.len, buf.len)]);
    const has = struct {
        fn f(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.f;
    const mono = run.code or has(family, "mono") or has(family, "courier");
    const sans = if (has(family, "sans") or has(family, "arial") or has(family, "helvetica") or has(family, "verdana"))
        true
    else if (has(family, "serif") or has(family, "times") or has(family, "georgia") or has(family, "garamond"))
        false
    else
        options.family == .sans;
    return .{ .mono = mono, .sans = sans, .bold = run.bold, .italic = run.italic, .size = options.font_size * emSize(run.font_size), .transform = run.transform, .shaper = options.shaper };
}

/// The face of a stretch that begins at `start`: `capitalize` is only for a
/// stretch that begins a word.
fn pieceFace(options: Options, run: Run, text: []const u8, start: u32) Face {
    var face = faceOf(options, run);
    if (face.transform == .capitalize and start > 0 and !std.ascii.isWhitespace(text[start - 1])) face.transform = .none;
    return face;
}

/// Changes the case of `text` where it lies. Only letters whose other case takes
/// as many bytes: ASCII and Latin-1.
fn recase(text: []u8, transform: Transform) void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const upper = transform == .uppercase or (transform == .capitalize and i == 0);
        if (!upper and transform != .lowercase) continue;
        const c = text[i];
        if (c < 0x80) {
            text[i] = if (upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
        } else if (c == 0xc3 and i + 1 < text.len) {
            // U+00C0 to U+00FE, less the multiplication and division signs.
            const d = text[i + 1];
            if (upper and d >= 0xa0 and d <= 0xbe and d != 0xb7) text[i + 1] = d - 0x20;
            if (!upper and d >= 0x80 and d <= 0x9e and d != 0x97) text[i + 1] = d + 0x20;
            i += 1;
        }
    }
}

/// A book may ask for any size; keep it readable and on the page.
fn emSize(v: f32) f64 {
    if (!std.math.isFinite(v)) return 1;
    return std.math.clamp(v, 0.6, 3);
}

fn setFace(cr: *cairo.Context, face: Face) void {
    cr.selectFontFace(if (face.mono) "monospace" else if (face.sans) "sans-serif" else "serif", if (face.italic) .italic else .normal, if (face.bold) .bold else .normal);
    cr.setFontSize(face.size);
}

/// `text` as a C string: tabs and other controls become spaces, and soft hyphens
/// go (no word is broken at one, so none shows).
fn cString(buf: *[max_piece + 5]u8, text: []const u8, transform: Transform) [*:0]const u8 {
    var n = @min(text.len, max_piece + 4);
    // Not in the middle of a character.
    while (n < text.len and n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    var len: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const c = text[i];
        if (c == 0xc2 and i + 1 < n and text[i + 1] == 0xad) {
            i += 1;
            continue;
        }
        buf[len] = if (c < 0x20) ' ' else c;
        len += 1;
    }
    recase(buf[0..len], transform);
    buf[len] = 0;
    return @ptrCast(buf);
}

/// The caller's shaper, for text that has anything past the Latin, Greek and
/// Cyrillic letters and the general punctuation.
fn shaperFor(face: Face, text: []const u8) ?*const Shaper {
    const shaper = face.shaper orelse return null;
    var it = (std.unicode.Utf8View.init(text) catch return null).iterator();
    while (it.nextCodepoint()) |cp| {
        if ((cp >= 0x0590 and cp < 0x1e00) or cp >= 0x2c00) return shaper;
    }
    return null;
}

fn measure(cr: *cairo.Context, face: Face, text: []const u8) f64 {
    var buf: [max_piece + 5]u8 = undefined;
    const z = cString(&buf, text, face.transform);
    if (shaperFor(face, text)) |shaper| return shaper.measure(shaper.context, cr, face, z);
    setFace(cr, face);
    var extents: cairo.TextExtents = undefined;
    cr.textExtents(z, &extents);
    return extents.x_advance;
}

fn showAt(cr: *cairo.Context, face: Face, text: []const u8, x: f64, baseline: f64) void {
    var buf: [max_piece + 5]u8 = undefined;
    const z = cString(&buf, text, face.transform);
    cr.save();
    defer cr.restore();
    cr.translate(x, baseline);
    cr.moveTo(0, 0);
    if (shaperFor(face, text)) |shaper| {
        shaper.show(shaper.context, cr, face, z);
    } else {
        setFace(cr, face);
        cr.showText(z);
    }
    cr.newPath();
}

// ---- pictures -----------------------------------------------------------------

/// Width and height from a PNG, JPEG, GIF or BMP header.
fn imageSize(b: []const u8) ?Size {
    const size: Size = size: {
        if (b.len >= 24 and std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) {
            break :size .{ .w = std.mem.readInt(u32, b[16..20], .big), .h = std.mem.readInt(u32, b[20..24], .big) };
        }
        if (b.len >= 10 and std.mem.startsWith(u8, b, "GIF8")) {
            break :size .{ .w = std.mem.readInt(u16, b[6..8], .little), .h = std.mem.readInt(u16, b[8..10], .little) };
        }
        if (b.len >= 26 and std.mem.startsWith(u8, b, "BM")) {
            break :size .{ .w = @abs(std.mem.readInt(i32, b[18..22], .little)), .h = @abs(std.mem.readInt(i32, b[22..26], .little)) };
        }
        if (!std.mem.startsWith(u8, b, "\xff\xd8")) return null;
        var i: usize = 2;
        while (i + 9 <= b.len) {
            if (b[i] != 0xff) return null;
            const marker = b[i + 1];
            if (marker == 0xff) {
                i += 1;
            } else if (marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
                break :size .{ .w = std.mem.readInt(u16, b[i + 7 ..][0..2], .big), .h = std.mem.readInt(u16, b[i + 5 ..][0..2], .big) };
            } else if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd8)) {
                i += 2;
            } else {
                i += 2 + @as(usize, std.mem.readInt(u16, b[i + 2 ..][0..2], .big));
            }
        }
        return null;
    };
    return if (size.w == 0 or size.h == 0) null else size;
}

/// zigimg's formats; progressive and CMYK JPEG, which it refuses, by
/// stb_image. The caller has checked the size the header claims.
fn decodeImage(gpa: std.mem.Allocator, bytes: []const u8) ?imgcodec.Decoded {
    const jpeg = std.mem.startsWith(u8, bytes, "\xff\xd8\xff");
    // On Windows zigimg cannot be run apart, and stb_image returns an error
    // where zigimg can panic on a damaged JPEG.
    if (!jpeg or @import("builtin").os.tag != .windows) {
        if (imgcodec.decode(gpa, bytes)) |image| return image else |_| {}
    }
    if (!jpeg) return null;
    const len = std.math.cast(c_int, bytes.len) orelse return null;
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    const raw = stb.stbi_load_from_memory(bytes.ptr, len, &w, &h, &n, 4) orelse return null;
    defer stb.stbi_image_free(raw);
    const size = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
    return .{ .width = @intCast(w), .height = @intCast(h), .rgba = gpa.dupe(u8, raw[0..size]) catch return null };
}

/// Each pixel of the result is the average of the square of `from` it covers.
fn shrink(gpa: std.mem.Allocator, from: []const u32, fw: usize, fh: usize, w: usize, h: usize) ?[]u32 {
    const out = gpa.alloc(u32, w * h) catch return null;
    for (0..h) |y| for (0..w) |x| {
        var sum: [4]u64 = @splat(0);
        var n: u64 = 0;
        for (y * fh / h..(y + 1) * fh / h) |sy| for (x * fw / w..(x + 1) * fw / w) |sx| {
            const px = from[sy * fw + sx];
            inline for (0..4) |i| sum[i] += (px >> (i * 8)) & 255;
            n += 1;
        };
        var px: u32 = 0;
        inline for (0..4) |i| px |= @as(u32, @intCast(sum[i] / @max(1, n))) << (i * 8);
        out[y * w + x] = px;
    };
    return out;
}

// ---- layout -------------------------------------------------------------------

fn charLength(text: []const u8, at: u32, end: u32) u32 {
    const n: u32 = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
    return @min(n, end - at);
}

/// Characters of scripts written without spaces: a line may break at any of them.
fn breaksAnywhere(cp: u21) bool {
    return switch (cp) {
        0x2e80...0x9fff, 0xf900...0xfaff, 0xff00...0xffef, 0x20000...0x3ffff => true,
        else => false,
    };
}

const Token = struct {
    start: u32,
    end: u32,
    run: u32,
    kind: enum { word, space, newline },
    /// A line may end after this word although no space follows.
    may_break: bool = false,
    w: f64 = 0,
};

const Builder = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    cr: *cairo.Context,
    book: ?*ebook.Publication,
    blocks: *const Blocks,
    options: Options,
    items: std.ArrayList(Item) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    pages: std.ArrayList(Page) = .empty,
    tokens: std.ArrayList(Token) = .empty,
    sizes: std.AutoHashMapUnmanaged(u32, ?Size) = .empty,
    /// Where the next item goes.
    y: f64,
    page_first: u32 = 0,
    /// The space owed before the next item: adjoining margins overlap.
    gap: f64 = 0,

    const Oom = std.mem.Allocator.Error;

    fn contentWidth(b: *const Builder) f64 {
        return @max(1, b.options.width - 2 * b.options.margin);
    }

    fn bottom(b: *const Builder) f64 {
        return @max(b.options.margin + 1, b.options.height - b.options.margin);
    }

    fn length(b: *const Builder, v: Length) f64 {
        const x: f64 = switch (v) {
            .em => |e| e * b.options.font_size,
            .percent => |p| p / 100 * b.contentWidth(),
            .mixed => |m| m.percent / 100 * b.contentWidth() + m.em * b.options.font_size,
        };
        return if (std.math.isFinite(x)) x else 0;
    }

    fn pageEmpty(b: *const Builder) bool {
        return b.items.items.len == b.page_first;
    }

    fn newPage(b: *Builder) Oom!void {
        if (b.pageEmpty()) return;
        try b.pages.append(b.a, .{
            .first = b.page_first,
            .count = @intCast(b.items.items.len - b.page_first),
            .start = b.items.items[b.page_first].start,
        });
        b.page_first = @intCast(b.items.items.len);
        b.y = b.options.margin;
        b.gap = 0;
    }

    /// Makes room for something `h` high and returns its top.
    fn place(b: *Builder, h: f64) Oom!f64 {
        if (!b.pageEmpty() and b.y + b.gap + h > b.bottom()) try b.newPage();
        // No space above the first thing on a page.
        if (!b.pageEmpty()) b.y += b.gap;
        b.gap = 0;
        const top = b.y;
        b.y += h;
        return top;
    }

    fn tokenize(b: *Builder, block: Block) Oom!void {
        b.tokens.clearRetainingCapacity();
        const text = b.blocks.text;
        for (block.runs, 0..) |run, r| {
            const end: u32 = @min(run.end, @as(u32, @intCast(text.len)));
            var at = run.start;
            while (at < end) {
                const c = text[at];
                var next = at + 1;
                var token: Token = .{ .start = at, .end = next, .run = @intCast(r), .kind = .word };
                if (c == '\n') {
                    token.kind = .newline;
                } else if (c == ' ' or c == '\t') {
                    token.kind = .space;
                    while (next < end and next - at < max_piece and (text[next] == ' ' or text[next] == '\t')) next += 1;
                } else {
                    next = at;
                    while (next < end and next - at < max_piece) {
                        const d = text[next];
                        if (d == ' ' or d == '\t' or d == '\n') break;
                        const n = charLength(text, next, end);
                        const cp = std.unicode.utf8Decode(text[next..][0..n]) catch d;
                        if (breaksAnywhere(cp)) {
                            if (next == at) next += n;
                            token.may_break = true;
                            break;
                        }
                        next += n;
                        // A hyphen or dash inside a word.
                        if (cp == '-' or cp == 0x2014 or cp == 0x2013) {
                            token.may_break = true;
                            break;
                        }
                    }
                    if (next - at >= max_piece) token.may_break = true;
                }
                token.end = next;
                try b.tokens.append(b.a, token);
                at = next;
            }
        }
    }

    /// Cuts a word wider than the line into single characters.
    fn split(b: *Builder, i: usize, face: Face) Oom!void {
        const whole = b.tokens.items[i];
        var parts: std.ArrayList(Token) = .empty;
        defer parts.deinit(b.gpa);
        var plain = face;
        if (plain.transform == .capitalize) plain.transform = .none;
        var at = whole.start;
        while (at < whole.end) {
            const next = at + charLength(b.blocks.text, at, whole.end);
            try parts.append(b.gpa, .{ .start = at, .end = next, .run = whole.run, .kind = .word, .may_break = true, .w = measure(b.cr, if (at == whole.start) face else plain, b.blocks.text[at..next]) });
            at = next;
        }
        try b.tokens.replaceRange(b.a, i, 1, parts.items);
    }

    const Line = struct {
        first: u32,
        /// Where the next piece goes, from the left of the line.
        x: f64 = 0,
        size: f64 = 0,
        start: u32,
        end: u32,
    };

    const Shape = struct { left: f64, width: f64, block: u32, align_: ebook.style.Align, pre: bool, rtl: bool };

    /// Moves right-to-left words (and numbers among them) to where they are read.
    /// The pieces stay in the book's order; only their places change.
    fn reorder(b: *Builder, pieces: []Piece, rtl: bool, indent: f64) void {
        const n = pieces.len;
        if (n == 0 or n > bidi.max_words) return;
        var kinds: [bidi.max_words]bidi.Kind = undefined;
        var any = rtl;
        for (pieces, 0..) |*p, i| {
            kinds[i] = bidi.kindOf(b.blocks.text[p.start..p.end]);
            p.rtl = kinds[i] == .rtl or (rtl and kinds[i] == .neutral);
            any = any or p.rtl;
        }
        if (!any) return;
        var gaps: [bidi.max_words]f64 = undefined;
        var space: f64 = 0;
        for (0..n - 1) |i| {
            gaps[i] = @max(0, pieces[i + 1].x - (pieces[i].x + pieces[i].w));
            space = @max(space, gaps[i]);
        }
        var shown: [bidi.max_words]u16 = undefined;
        bidi.order(kinds[0..n], rtl, shown[0..n]);
        // A right-to-left line leaves its indent at the right.
        var x: f64 = if (rtl) 0 else indent;
        for (shown[0..n], 0..) |at, k| {
            pieces[at].x = x;
            x += pieces[at].w;
            if (k + 1 == n) break;
            const next = shown[k + 1];
            const low = @min(at, next);
            x += if (@max(at, next) - low == 1) gaps[low] else space;
        }
    }

    /// Ends a line: aligns its pieces and places it.
    fn finish(b: *Builder, line: *Line, shape: Shape, indent: f64, wrapped: bool, block_size: f64) Oom!void {
        const pieces = b.pieces.items[line.first..];
        var used = indent;
        if (pieces.len > 0) used = pieces[pieces.len - 1].x + pieces[pieces.len - 1].w;
        const spare = @max(0, shape.width - used);
        var shift: f64 = 0;
        switch (shape.align_) {
            .right => shift = spare,
            .center => shift = spare / 2,
            .justify => if (wrapped and !shape.pre and used > shape.width * 0.6) {
                var gaps: usize = 0;
                for (pieces[0..pieces.len -| 1], 0..) |p, i| {
                    if (pieces[i + 1].x > p.x + p.w + 0.01) gaps += 1;
                }
                if (gaps > 0) {
                    const each = spare / @as(f64, @floatFromInt(gaps));
                    var added: f64 = 0;
                    var before = if (pieces.len > 0) pieces[0].x + pieces[0].w else 0;
                    for (pieces, 0..) |*p, i| {
                        const at = p.x;
                        if (i > 0 and at > before + 0.01) added += each;
                        before = at + p.w;
                        p.x += added;
                    }
                }
            },
            .left => {},
            .start => if (shape.rtl) {
                shift = spare;
            },
        }
        // A last or unstretched justified line of a right-to-left paragraph ends at the right.
        if (shape.rtl and shape.align_ == .justify) shift = @max(0, shape.width - used);
        b.reorder(pieces, shape.rtl, indent);
        for (pieces) |*p| p.x += shape.left + shift;

        const size = if (line.size > 0) line.size else block_size;
        const h = size * b.options.line_height;
        const top = try b.place(h);
        try b.items.append(b.a, .{ .y = top, .h = h, .start = line.start, .what = .{ .line = .{
            .first = line.first,
            .count = @intCast(pieces.len),
            .baseline = top + (h - size) / 2 + size * 0.8,
            .end = line.end,
        } } });
        line.* = .{ .first = @intCast(b.pieces.items.len), .start = line.end, .end = line.end };
    }

    fn textBlock(b: *Builder, block: Block, index: u32) Oom!void {
        const pre = block.kind == .pre or block.style.preformatted;
        const margin_left = std.math.clamp(b.length(block.style.margin_left), 0, b.contentWidth() * 0.4);
        const margin_right = std.math.clamp(b.length(block.style.margin_right), 0, b.contentWidth() * 0.2);
        const shape: Shape = .{
            .left = b.options.margin + margin_left,
            .width = @max(1, b.contentWidth() - margin_left - margin_right),
            .block = index,
            .align_ = block.style.text_align,
            .pre = pre,
            .rtl = blk: {
                for (block.runs) |run| if (run.direction == .rtl) break :blk true;
                // A paragraph that says nothing reads the way its first letter does.
                const text = b.blocks.text;
                const from = @min(block.start, text.len);
                const to = @min(text.len, from + 256);
                break :blk bidi.kindOf(text[from..charBoundary(text, to)]) == .rtl;
            },
        };
        const block_size = b.options.font_size * emSize(block.style.font_size);
        try b.tokenize(block);
        var indent: f64 = 0;
        if (!block.continued and !pre and (shape.align_ == .start or shape.align_ == .left or shape.align_ == .justify)) {
            indent = std.math.clamp(b.length(block.style.text_indent), -margin_left, shape.width / 2);
        }
        const first_item = b.items.items.len;
        var line: Line = .{ .first = @intCast(b.pieces.items.len), .x = indent, .start = block.start, .end = block.start };
        var space: f64 = 0;
        var i: usize = 0;
        while (i < b.tokens.items.len) {
            const t = b.tokens.items[i];
            const face = faceOf(b.options, block.runs[t.run]);
            switch (t.kind) {
                .newline => {
                    line.end = t.end;
                    if (line.size == 0) line.size = face.size;
                    try b.finish(&line, shape, indent, false, block_size);
                    indent = 0;
                    space = 0;
                    i += 1;
                },
                .space => {
                    var w = measure(b.cr, face, " ");
                    var columns: usize = 0;
                    for (b.blocks.text[t.start..t.end]) |c| columns += if (c == '\t') 4 else 1;
                    // Outside preformatted text only tabs (table cells) are wider than a space.
                    if (pre or std.mem.indexOfScalar(u8, b.blocks.text[t.start..t.end], '\t') != null) w *= @floatFromInt(columns);
                    space += w;
                    i += 1;
                },
                .word => {
                    // The words up to the next place a line may end go together.
                    var j = i;
                    var width: f64 = 0;
                    while (j < b.tokens.items.len and b.tokens.items[j].kind == .word) {
                        const u = &b.tokens.items[j];
                        u.w = measure(b.cr, pieceFace(b.options, block.runs[u.run], b.blocks.text, u.start), b.blocks.text[u.start..u.end]);
                        width += u.w;
                        j += 1;
                        if (u.may_break) break;
                    }
                    const has_words = b.pieces.items.len > line.first;
                    const at_start = if (has_words or pre) line.x + space else line.x;
                    if (has_words and at_start + width > shape.width + 0.01) {
                        try b.finish(&line, shape, indent, true, block_size);
                        indent = 0;
                        space = 0;
                        continue;
                    }
                    if (!has_words and at_start + width > shape.width + 0.01) {
                        // Too wide for any line: break it wherever it must.
                        var cut = false;
                        var k = j;
                        while (k > i) {
                            k -= 1;
                            const u = b.tokens.items[k];
                            if (u.end - u.start > charLength(b.blocks.text, u.start, u.end)) {
                                try b.split(k, pieceFace(b.options, block.runs[u.run], b.blocks.text, u.start));
                                cut = true;
                            }
                        }
                        if (cut) continue;
                        // Single characters already: as many as fit, at least one.
                        j = i + 1;
                    }
                    line.x = at_start;
                    space = 0;
                    for (b.tokens.items[i..j]) |u| {
                        if (b.pieces.items.len == line.first) line.start = u.start;
                        try b.pieces.append(b.a, .{ .x = line.x, .w = u.w, .start = u.start, .end = u.end, .block = index, .run = u.run });
                        line.x += u.w;
                        line.end = u.end;
                        line.size = @max(line.size, faceOf(b.options, block.runs[u.run]).size);
                    }
                    i = j;
                },
            }
        }
        if (b.pieces.items.len > line.first) try b.finish(&line, shape, indent, false, block_size);

        if (block.kind == .list_item and !block.continued and b.items.items.len > first_item) {
            // Beside the first line, and on its page.
            const first = b.items.items[first_item];
            const face: Face = .{ .mono = false, .sans = b.options.family == .sans, .bold = false, .italic = false, .size = block_size };
            const marker: Item = .{ .y = first.y, .h = first.h, .start = first.start, .what = .{ .marker = .{
                // `x` is where the marker ends.
                .x = if (shape.rtl) shape.left + shape.width + block_size * 1.2 else shape.left - block_size * 0.4,
                .baseline = first.what.line.baseline,
                .face = face,
                .ordinal = block.ordinal,
            } } };
            try b.items.insert(b.a, first_item + 1, marker);
            // Pages already closed after that line now end one item later.
            for (b.pages.items) |*p| {
                if (p.first > first_item) p.first += 1 else if (p.first + p.count > first_item) p.count += 1;
            }
            if (b.page_first > first_item) b.page_first += 1;
        }
    }

    /// Only the header is read here: pictures are decoded when drawn.
    fn sizeOf(b: *Builder, resource: u32) Oom!?Size {
        if (b.sizes.get(resource)) |s| return s;
        const found: ?Size = size: {
            const book = b.book orelse break :size null;
            const bytes = book.read(b.gpa, resource, null) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break :size null,
            };
            defer b.gpa.free(bytes);
            const s = imageSize(bytes) orelse break :size null;
            break :size if (@as(u64, s.w) * s.h > max_picture_pixels) null else s;
        };
        try b.sizes.put(b.a, resource, found);
        return found;
    }

    fn imageBlock(b: *Builder, block: Block) Oom!void {
        const image = block.image orelse return;
        const found: ?Size = if (image.resource) |r| try b.sizeOf(r) else null;
        const p = found orelse {
            if (image.alt.len == 0) return;
            const face: Face = .{ .mono = false, .sans = b.options.family == .sans, .bold = false, .italic = true, .size = b.options.font_size };
            const h = face.size * b.options.line_height;
            const top = try b.place(h);
            const n = charBoundary(image.alt, max_piece);
            try b.items.append(b.a, .{ .y = top, .h = h, .start = block.start, .what = .{ .note = .{
                .x = b.options.margin,
                .baseline = top + face.size,
                .face = face,
                .text = try std.fmt.allocPrint(b.a, "[{s}]", .{image.alt[0..n]}),
            } } });
            return;
        };
        const pw: f64 = @floatFromInt(p.w);
        const ph: f64 = @floatFromInt(p.h);
        // The size the markup asks for, else the picture's own; a pixel is 1/16 em.
        var w: f64 = pw;
        var h: f64 = ph;
        if (image.width) |iw| {
            w = @floatFromInt(iw);
            h = if (image.height) |ih| @floatFromInt(ih) else w * ph / pw;
        } else if (image.height) |ih| {
            h = @floatFromInt(ih);
            w = h * pw / ph;
        }
        w = @max(1, w * b.options.font_size / 16);
        h = @max(1, h * b.options.font_size / 16);
        const room = @min(b.contentWidth() / w, (b.bottom() - b.options.margin) / h);
        const fit = if (b.options.fill_pictures) room else @min(1, room);
        w *= fit;
        h *= fit;
        const top = try b.place(h);
        try b.items.append(b.a, .{ .y = top, .h = h, .start = block.start, .what = .{ .picture = .{
            .x = b.options.margin + (b.contentWidth() - w) / 2,
            .w = w,
            .resource = image.resource.?,
            .alt = try b.a.dupe(u8, image.alt[0..charBoundary(image.alt, max_piece)]),
        } } });
    }

    fn all(b: *Builder) Oom!void {
        const most = (b.bottom() - b.options.margin) / 2;
        for (b.blocks.blocks, 0..) |block, i| {
            if (block.note) |n| if (b.blocks.notes[n].hidden) continue;
            if (block.style.break_before == .page) try b.newPage();
            b.gap = @max(b.gap, std.math.clamp(b.length(block.style.margin_top), 0, most));
            // A heading is not left at the foot of a page: with less than
            // about four lines left it starts the next one.
            if (block.kind == .heading or block.style.break_after == .avoid) {
                const need = b.options.font_size * (emSize(block.style.font_size) + 3) * b.options.line_height;
                if (b.y + b.gap + need > b.bottom()) try b.newPage();
            }
            switch (block.kind) {
                .image => try b.imageBlock(block),
                .rule => {
                    const h = b.options.font_size;
                    const top = try b.place(h);
                    try b.items.append(b.a, .{ .y = top, .h = h, .start = block.start, .what = .{ .rule = .{
                        .x = b.options.margin + b.contentWidth() / 4,
                        .w = b.contentWidth() / 2,
                    } } });
                },
                .paragraph, .heading, .list_item, .pre, .table_row => try b.textBlock(block, @intCast(i)),
            }
            b.gap = @max(b.gap, std.math.clamp(b.length(block.style.margin_bottom), 0, most));
            if (block.style.break_after == .page) try b.newPage();
        }
        try b.newPage();
        if (b.pages.items.len == 0) try b.pages.append(b.a, .{ .first = 0, .count = 0, .start = 0 });
    }
};

/// Breaks a content document into pages. `cr` is used only to measure text; use
/// one like the one that will draw. `book` supplies the pictures: without it
/// their descriptions stand in. `blocks` and `book` must outlive the result.
pub fn layout(gpa: std.mem.Allocator, cr: *cairo.Context, book: ?*ebook.Publication, blocks: *const Blocks, options: Options) std.mem.Allocator.Error!Layout {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var b: Builder = .{
        .a = arena.allocator(),
        .gpa = gpa,
        .cr = cr,
        .book = book,
        .blocks = blocks,
        .options = options,
        .y = options.margin,
    };
    cr.save();
    defer cr.restore();
    try b.all();
    return .{ .arena = arena, .blocks = blocks, .options = options, .items = b.items.items, .pieces = b.pieces.items, .pages = b.pages.items, .gpa = gpa, .book = book };
}

// ---- tests --------------------------------------------------------------------

const testing = std.testing;

/// Blocks as ebook-zig would give them, one run each.
const TestDoc = struct {
    blocks: Blocks,

    const Spec = struct { text: []const u8, kind: ebook.blocks.Kind = .paragraph, style: ebook.style.Computed = .{}, link: ?Link = null };

    fn init(specs: []const Spec) !TestDoc {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        const a = arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        const list = try a.alloc(Block, specs.len);
        for (specs, list) |spec, *block| {
            const start: u32 = @intCast(text.items.len);
            try text.appendSlice(a, spec.text);
            const end: u32 = @intCast(text.items.len);
            try text.append(a, '\n');
            const runs = try a.dupe(Run, &.{.{ .start = start, .end = end, .bold = false, .italic = false, .code = false, .font_size = 1, .font_family = "", .color = null, .link = spec.link }});
            block.* = .{ .kind = spec.kind, .start = start, .end = end, .level = 0, .ordinal = null, .quote_depth = 0, .continued = false, .style = spec.style, .image = null, .runs = runs };
        }
        return .{ .blocks = .{ .arena = arena, .text = text.items, .blocks = list, .anchors = &.{}, .notes = &.{} } };
    }

    fn lay(d: *TestDoc, cr: *cairo.Context, options: Options) !Layout {
        return layout(testing.allocator, cr, null, &d.blocks, options);
    }
};

const words = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon ";

test "lines stay inside the page, pages follow one another, and positions go there and back" {
    const surface = cairo.Surface.imageCreate(.argb32, 200, 120);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    var doc = try TestDoc.init(&.{ .{ .text = words ++ words ++ words ++ words, .style = .{ .text_align = .justify } }, .{ .text = &@as([600]u8, @splat('A')) }, .{ .text = "last", .style = .{ .break_before = .page }, .link = .{ .url = "https://example.org" } } });
    defer doc.blocks.deinit();
    var l = try doc.lay(cr, .{ .width = 200, .height = 120, .margin = 10, .font_size = 10 });
    defer l.deinit();

    try testing.expect(l.pageCount() > 3);
    for (l.pieces) |p| {
        try testing.expect(p.x >= 9.9 and p.x + p.w <= 190.1);
    }
    for (l.items) |item| try testing.expect(item.y >= 9.9 and item.y + item.h <= 110.1);
    for (1..l.pageCount()) |i| try testing.expect(l.pageStart(i) > l.pageStart(i - 1));
    // Every character of the words is on some line.
    var covered: usize = 0;
    for (l.pieces) |p| covered += p.end - p.start;
    var spaces: usize = 0;
    for (doc.blocks.text) |c| {
        if (c == ' ' or c == '\n') spaces += 1;
    }
    try testing.expectEqual(doc.blocks.text.len - spaces, covered);

    // The forced break puts "last" alone on the final page.
    const last = l.pageCount() - 1;
    const at = doc.blocks.blocks[2].start;
    try testing.expectEqual(last, l.pageOf(at));
    try testing.expectEqual(at, l.pageStart(last));
    var boxes: [4]Rect = undefined;
    try testing.expectEqual(@as(usize, 1), l.rects(cr, last, at, at + 4, &boxes));
    const box = boxes[0];
    try testing.expect(box.w > 0);
    try testing.expectEqual(at, l.offsetAt(cr, last, box.x, box.y + box.h / 2).?);
    try testing.expectEqual(at + 4, l.offsetAt(cr, last, box.x + box.w + 5, box.y + box.h / 2).?);
    try testing.expectEqualStrings("https://example.org", l.linkAt(last, box.x + 1, box.y + 1).?.url);
    try testing.expectEqual(null, l.linkAt(last, box.x + box.w + 5, box.y + 1));
    l.draw(cr, last);
}

test "an empty document is one blank page, and a page too small still holds the text" {
    const surface = cairo.Surface.imageCreate(.argb32, 8, 8);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    var empty = try TestDoc.init(&.{});
    defer empty.blocks.deinit();
    var one = try empty.lay(cr, .{ .width = 100, .height = 100 });
    defer one.deinit();
    try testing.expectEqual(@as(usize, 1), one.pageCount());

    var doc = try TestDoc.init(&.{ .{ .text = "word word", .kind = .list_item }, .{ .text = "", .kind = .rule }, .{ .text = "x\ty", .kind = .table_row } });
    defer doc.blocks.deinit();
    var tiny = try doc.lay(cr, .{ .width = 8, .height = 8, .margin = 32 });
    defer tiny.deinit();
    for (0..tiny.pageCount()) |i| tiny.draw(cr, i);
    var on_pages: usize = 0;
    for (tiny.pages) |p| on_pages += p.count;
    try testing.expectEqual(tiny.items.len, on_pages);
}

test "a Hebrew line starts at the right and selects from the right" {
    const surface = cairo.Surface.imageCreate(.argb32, 400, 100);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    // A stand-in shaper: ten units a byte, so that widths are known.
    const Fake = struct {
        fn measure(_: ?*anyopaque, _: *cairo.Context, _: Face, text: [*:0]const u8) f64 {
            return 10 * @as(f64, @floatFromInt(std.mem.len(text)));
        }
        fn show(_: ?*anyopaque, _: *cairo.Context, _: Face, _: [*:0]const u8) void {}
    };
    const shaper: Shaper = .{ .measure = Fake.measure, .show = Fake.show };
    // Two words of two letters (four bytes each).
    var doc = try TestDoc.init(&.{.{ .text = "\u{5d0}\u{5d1} \u{5d2}\u{5d3}" }});
    defer doc.blocks.deinit();
    var l = try doc.lay(cr, .{ .width = 400, .height = 100, .margin = 10, .shaper = &shaper });
    defer l.deinit();
    try testing.expectEqual(2, l.pieces.len);
    const first = l.pieces[0];
    const second = l.pieces[1];
    try testing.expect(first.rtl and second.rtl);
    try testing.expectApproxEqAbs(390, first.x + first.w, 0.01);
    try testing.expect(second.x + second.w <= first.x);
    // The right edge of the first word is its start.
    const y = l.items[0].y + 1;
    try testing.expectEqual(first.start, l.offsetAt(cr, 0, first.x + first.w - 1, y).?);
    try testing.expectEqual(first.end, l.offsetAt(cr, 0, first.x + 1, y).?);
    var boxes: [2]Rect = undefined;
    try testing.expectEqual(1, l.rects(cr, 0, first.start, second.end, &boxes));
    try testing.expectApproxEqAbs(second.x, boxes[0].x, 0.01);
    try testing.expectApproxEqAbs(390, boxes[0].x + boxes[0].w, 0.01);
}

test "a soft hyphen is not shown" {
    var buf: [max_piece + 5]u8 = undefined;
    try testing.expectEqualStrings("Hyphenated words", std.mem.span(cString(&buf, "Hy\u{ad}phen\u{ad}at\u{ad}ed words", .none)));
    // Other characters that start with the same byte stay.
    try testing.expectEqualStrings("a\u{a0}b\u{ab}", std.mem.span(cString(&buf, "a\u{a0}b\u{ab}", .none)));
}

test "case is changed in place" {
    var up = "\xc3\xa9cole \xc3\xb7 x".*;
    recase(&up, .uppercase);
    try testing.expectEqualStrings("\xc3\x89COLE \xc3\xb7 X", &up);
    recase(&up, .lowercase);
    try testing.expectEqualStrings("\xc3\xa9cole \xc3\xb7 x", &up);
    recase(&up, .capitalize);
    try testing.expectEqualStrings("\xc3\x89cole \xc3\xb7 x", &up);
}

test "a hidden note is left off the pages" {
    const surface = cairo.Surface.imageCreate(.argb32, 200, 200);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    var doc = try TestDoc.init(&.{ .{ .text = "body" }, .{ .text = "note" } });
    defer doc.blocks.deinit();
    const a = doc.blocks.arena.allocator();
    const list = try a.dupe(Block, doc.blocks.blocks);
    list[1].note = 0;
    doc.blocks.blocks = list;
    doc.blocks.notes = try a.dupe(ebook.blocks.Note, &.{.{ .id = "n", .kind = .footnote, .first = 1, .end = 2, .hidden = true }});
    var l = try doc.lay(cr, .{ .width = 200, .height = 200 });
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.pieces.len);
    try testing.expectEqual(@as(u32, 0), l.pieces[0].block);
}

test "a progressive JPEG is decoded" {
    // 8x8, one red.
    const jpeg = "\xff\xd8\xff\xe0\x00\x10\x4a\x46\x49\x46\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xdb\x00\x43\x00\x02\x01\x01\x01\x01\x01\x02\x01\x01\x01\x02\x02\x02\x02\x02\x04\x03\x02\x02\x02\x02\x05\x04\x04\x03\x04\x06\x05\x06\x06\x06\x05\x06\x06\x06\x07\x09\x08\x06\x07\x09\x07\x06\x06\x08\x0b\x08\x09\x0a\x0a\x0a\x0a\x0a\x06\x08\x0b\x0c\x0b\x0a\x0c\x09\x0a\x0a\x0a\xff\xdb\x00\x43\x01\x02\x02\x02\x02\x02\x02\x05\x03\x03\x05\x0a\x07\x06\x07\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\xff\xc2\x00\x11\x08\x00\x08\x00\x08\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01\xff\xc4\x00\x15\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07\xff\xc4\x00\x15\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x06\x08\xff\xda\x00\x0c\x03\x01\x00\x02\x10\x03\x10\x00\x00\x01\x90\x80\xb5\x57\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x01\x05\x02\x7f\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x03\x01\x01\x3f\x01\x7f\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x02\x01\x01\x3f\x01\x7f\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x06\x3f\x02\x7f\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x21\x7f\xff\xda\x00\x0c\x03\x01\x00\x02\x00\x03\x00\x00\x00\x10\x03\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x03\x01\x01\x3f\x10\x7f\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x02\x01\x01\x3f\x10\x7f\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x10\x7f\xff\xd9";
    try testing.expectEqual(Size{ .w = 8, .h = 8 }, imageSize(jpeg).?);
    const image = decodeImage(testing.allocator, jpeg).?;
    defer image.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 8), image.width);
    try testing.expect(image.rgba[0] > 190 and image.rgba[1] < 50);
}

/// A one-chapter EPUB holding a 400x300 progressive JPEG, all red.
const red_epub = "\x50\x4b\x03\x04\x14\x00\x00\x00\x00\x00\x00\x00\x21\x00\x6f\x61\xab\x2c\x14\x00\x00\x00\x14\x00\x00\x00\x08\x00\x00\x00\x6d\x69\x6d\x65\x74\x79\x70\x65\x61\x70\x70\x6c\x69\x63\x61\x74\x69\x6f\x6e\x2f\x65\x70\x75\x62\x2b\x7a\x69\x70\x50\x4b\x03\x04\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\x4a\xcb\xd0\x80\x8a\x00\x00\x00\xd1\x00\x00\x00\x16\x00\x00\x00\x4d\x45\x54\x41\x2d\x49\x4e\x46\x2f\x63\x6f\x6e\x74\x61\x69\x6e\x65\x72\x2e\x78\x6d\x6c\x55\x8d\x41\x0e\xc2\x20\x10\x45\xaf\x42\x66\x6b\x5a\x74\x4b\x00\xcf\x32\xd2\xa9\x12\x61\x86\x00\x35\x7a\x7b\x89\x8b\xaa\xbb\x9f\xfc\x97\xf7\xec\xf9\x99\x93\x7a\x50\x6d\x51\xd8\xc1\x69\x3e\xc2\xd9\xdb\x20\xdc\x31\x32\xd5\xff\x47\x0d\x96\x9b\x83\xad\xb2\x11\x6c\xb1\x19\xc6\x4c\xcd\xf4\x60\xa4\x10\x2f\x12\xb6\x4c\xdc\xcd\x07\x33\xbb\x04\xbc\xad\x22\x7d\x8d\x89\xda\x77\xaa\x75\x4b\x69\x2a\xd8\x6f\x0e\xca\x2c\x65\x05\x95\x69\x89\x38\xf5\x57\x21\x07\x58\x4a\x8a\x01\xfb\x88\x6b\xa1\x4b\x69\x03\x0d\x77\xbc\xd2\x61\xd8\x41\x7b\xab\x7f\x9c\x7a\x6f\xf9\x37\x50\x4b\x03\x04\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\x32\xca\x67\x4c\xf3\x00\x00\x00\xb7\x01\x00\x00\x05\x00\x00\x00\x70\x2e\x6f\x70\x66\x55\x91\xd1\x6e\x83\x30\x0c\x45\x7f\x25\xca\xeb\xd4\xb8\x6c\x0f\x93\x50\xa0\xdf\x12\x25\x06\xdc\x25\x21\x03\x33\xba\xbf\x5f\x1a\x68\x59\xdf\x1c\x5f\x9f\xeb\x6b\x45\x5f\x6e\xc1\x8b\x1f\x9c\x66\x1a\x63\x23\x2b\x75\x96\x97\x56\x27\x63\xbf\x4c\x8f\x22\x6b\x71\x6e\xe4\xc0\x9c\x6a\x80\x75\x5d\x15\xb9\xd4\xa9\x71\xea\xe1\xfd\x7c\xfe\x84\x31\x75\xf2\x80\x3f\x32\x2c\x96\x48\xdf\x0b\x9e\xc8\x61\x64\xea\x08\xa7\x46\x92\x6c\x75\x40\x36\xce\xb0\xd9\x2c\x6b\x67\x9f\xae\x69\x99\x7c\x71\x74\x16\xd0\x63\xc8\xdc\x0c\x95\xaa\x20\x53\xce\xd6\x87\x91\x20\x57\xbc\x58\xc3\x4b\xbf\x8c\x31\xb1\xc7\x5d\xda\xea\x7b\xd7\x9b\xd8\x2f\xf9\x90\x16\x63\x51\x9e\x6f\x0d\x8f\x40\x39\x9a\x89\xd4\xe1\xcc\xad\x26\xc6\x50\xb6\x58\x29\x86\x09\xbb\x5c\xa8\xdb\xc0\xc1\x4b\x11\xd0\x91\x39\xf1\x6f\xc2\x46\x9a\x94\x3c\x59\xc3\xf9\x68\x28\xf2\x5b\x3e\x4a\xc2\x3f\xde\x3c\x78\xa3\xae\xa9\x7f\xa5\x29\xe4\x00\x70\x4d\xd8\xdf\x11\x38\xb6\xcf\x89\x22\x6e\x26\x99\xcd\x3e\x5b\x82\x32\xb5\x6b\xb0\x7f\x4c\xfb\x07\x50\x4b\x03\x04\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\x78\xb8\x2d\x5b\x73\x00\x00\x00\x94\x00\x00\x00\x07\x00\x00\x00\x63\x2e\x78\x68\x74\x6d\x6c\x25\x8c\x51\x0a\xc3\x20\x10\x05\xaf\x22\x7b\x00\xb7\xa1\x5f\x96\xd5\x9c\xc5\x46\x31\x16\x13\x45\x97\x9a\xde\xbe\x06\xff\x1e\x33\xc3\xa3\xf5\x3a\x92\xf8\xfa\xda\x62\x3e\x35\x2c\xf2\x01\xab\xa1\x9d\x07\x1c\xe2\x6c\x1a\x76\xe6\xf2\x42\xec\xbd\xcb\xfe\x94\xb9\x06\x5c\x94\x52\x78\xdd\x0d\x8c\xd4\x5b\x67\x88\x23\x27\x6f\x98\x70\x0e\xc2\x89\xdf\xd9\xfd\x0c\x15\x43\xf1\x08\xa2\xd5\x4d\x83\x95\x9f\x12\x40\xd8\xc4\x1a\xaa\x77\x80\xa3\x1d\x1e\x67\x89\xf7\xa9\xf9\x03\x50\x4b\x03\x04\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\xae\xc3\xe4\x5d\xda\x00\x00\x00\xdf\x04\x00\x00\x05\x00\x00\x00\x61\x2e\x6a\x70\x67\xed\x92\x4b\x0a\xc2\x30\x10\x86\x67\x32\xcd\xc3\xb6\x60\x0a\xea\x5e\xd7\xde\xa1\x0b\x41\xd0\xbb\x78\x07\xb7\xae\xf4\x06\xf5\x2c\xe2\xc2\x23\xf8\x00\xf1\x26\x71\xa6\x76\xa1\x85\x5a\x44\xdc\xf9\x85\x0c\x79\xfc\xc9\x4c\xf8\x13\x8e\xe1\x06\x7e\x3e\x9d\x4d\x01\x11\x00\xb9\x41\xb8\xc0\x04\x14\x0a\x12\x95\x10\x91\x44\x1d\x45\x14\x19\x6d\x4c\xd9\x6d\xc7\x71\xb7\xc6\xb8\xc4\x75\x62\x81\x47\x69\x12\xa7\x32\x91\x4b\x1e\x47\x95\x26\xd2\xb1\x35\x36\xfe\x98\xb0\x83\xcc\xe1\x18\x37\x84\x23\x50\x19\x52\x86\x61\x0f\xfd\xb2\xd4\x17\x2c\x2f\x0f\xa4\xe0\xda\xb2\x0b\x67\x48\x09\x41\x79\xf2\xfc\xba\xf5\xea\x7a\x80\x3f\xbf\xa6\xcb\x6e\xf4\x7c\xdd\xa3\x2d\x7b\xe1\xd8\x21\xd4\x6a\x51\x88\x22\xab\x2b\x96\xa5\x82\x10\x73\x5c\x04\x78\x23\x51\x4f\x92\xc6\x3c\x26\xaf\xf2\x34\x57\x92\x0f\x59\x51\xfd\x10\x20\xde\xf1\xdf\x3e\xfd\x4f\x3b\x79\x8b\xf9\xbe\xdd\x7c\xdf\x66\xbe\x48\x8a\x70\xba\x03\x50\x4b\x01\x02\x14\x03\x14\x00\x00\x00\x00\x00\x00\x00\x21\x00\x6f\x61\xab\x2c\x14\x00\x00\x00\x14\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80\x01\x00\x00\x00\x00\x6d\x69\x6d\x65\x74\x79\x70\x65\x50\x4b\x01\x02\x14\x03\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\x4a\xcb\xd0\x80\x8a\x00\x00\x00\xd1\x00\x00\x00\x16\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80\x01\x3a\x00\x00\x00\x4d\x45\x54\x41\x2d\x49\x4e\x46\x2f\x63\x6f\x6e\x74\x61\x69\x6e\x65\x72\x2e\x78\x6d\x6c\x50\x4b\x01\x02\x14\x03\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\x32\xca\x67\x4c\xf3\x00\x00\x00\xb7\x01\x00\x00\x05\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80\x01\xf8\x00\x00\x00\x70\x2e\x6f\x70\x66\x50\x4b\x01\x02\x14\x03\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\x78\xb8\x2d\x5b\x73\x00\x00\x00\x94\x00\x00\x00\x07\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80\x01\x0e\x02\x00\x00\x63\x2e\x78\x68\x74\x6d\x6c\x50\x4b\x01\x02\x14\x03\x14\x00\x00\x00\x08\x00\x00\x00\x21\x00\xae\xc3\xe4\x5d\xda\x00\x00\x00\xdf\x04\x00\x00\x05\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80\x01\xa6\x02\x00\x00\x61\x2e\x6a\x70\x67\x50\x4b\x05\x06\x00\x00\x00\x00\x05\x00\x05\x00\x15\x01\x00\x00\xa3\x03\x00\x00\x00\x00";

test "a book's picture is sized at layout and decoded when drawn" {
    // A one-chapter EPUB holding a 400x300 progressive JPEG, all red.
    const epub = red_epub;
    var diag: ebook.Diagnostic = .{};
    var book = try ebook.Publication.open(testing.allocator, epub, .{}, &diag);
    defer book.deinit();
    var blocks = try book.blocks(testing.allocator, book.sections[0].document.?, &diag);
    defer blocks.deinit();
    const surface = cairo.Surface.imageCreate(.argb32, 120, 120);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    var l = try layout(testing.allocator, cr, &book, &blocks, .{ .width = 120, .height = 120, .margin = 10, .pixel_scale = 1 });
    defer l.deinit();
    try testing.expectEqual(@as(usize, 0), l.kept.items.len);
    l.draw(cr, 0);
    l.draw(cr, 0);
    try testing.expectEqual(@as(usize, 0), l.failed_pictures);
    // Kept once, at a quarter of its size: it is drawn 100 wide.
    try testing.expectEqual(@as(usize, 1), l.kept.items.len);
    try testing.expectEqual(@as(u32, 100), l.kept.items[0].w);
    try testing.expectEqual(@as(u32, 0xff), l.kept.items[0].pixels[0] >> 24);
    try testing.expect((l.kept.items[0].pixels[0] >> 16) & 255 > 200);
}

test "a comic page's picture is scaled up to fill the page" {
    var diag: ebook.Diagnostic = .{};
    var book = try ebook.Publication.open(testing.allocator, red_epub, .{}, &diag);
    defer book.deinit();
    var blocks = try book.blocks(testing.allocator, book.sections[0].document.?, &diag);
    defer blocks.deinit();
    const surface = cairo.Surface.imageCreate(.argb32, 8, 8);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    // 400x300 on a 1200x1200 page without a margin: three times as wide.
    var l = try layout(testing.allocator, cr, &book, &blocks, .{ .width = 1200, .height = 1200, .margin = 0, .font_size = 16, .pixel_scale = 1, .fill_pictures = true });
    defer l.deinit();
    var width: f64 = 0;
    for (l.items) |item| switch (item.what) {
        .picture => |p| width = p.w,
        else => {},
    };
    try testing.expectEqual(@as(f64, 1200), width);
    // Without the option the picture stays at its own size.
    var plain = try layout(testing.allocator, cr, &book, &blocks, .{ .width = 1200, .height = 1200, .margin = 0, .font_size = 16, .pixel_scale = 1 });
    defer plain.deinit();
    for (plain.items) |item| switch (item.what) {
        .picture => |p| width = p.w,
        else => {},
    };
    try testing.expectEqual(@as(f64, 400), width);
}

test {
    _ = bidi;
}
