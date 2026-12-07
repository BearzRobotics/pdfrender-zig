// SPDX-License-Identifier: GPL-2.0-or-later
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
//! Limits: text runs left to right, one font for a run (the reader's serif,
//! sans or fixed face: a book's own fonts are not used), no kerning, shaping or
//! hyphenation, and table cells are only spaced apart. SVG pictures show their description.
//!
//! Pictures are decoded in this process (zigimg's in a child of it, stb_image's
//! not): draw hostile books in a process you can afford to lose.

const std = @import("std");
const ebook = @import("ebook");
const cairo = @import("canvas");
const imgcodec = @import("imgcodec");
const stb = @import("stb");

pub const Blocks = ebook.blocks.Blocks;
pub const Block = ebook.blocks.Block;
pub const Run = ebook.blocks.Run;
pub const Link = ebook.blocks.Link;
const Length = ebook.style.Length;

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
};

pub const Rect = struct { x: f64, y: f64, w: f64, h: f64 };

/// Pictures of one document kept decoded, together.
const max_picture_pixels = 48 * 1000 * 1000;
/// A stretch measured and drawn in one call.
const max_piece = 240;

const Face = struct { mono: bool, sans: bool, bold: bool, italic: bool, size: f64 };

/// A stretch of text on a line.
const Piece = struct { x: f64, w: f64, start: u32, end: u32, block: u32, run: u32 };

const Picture = struct { pixels: []u32, w: u32, h: u32 };

const Item = struct {
    y: f64,
    h: f64,
    /// The position in the text where the item begins.
    start: u32,
    what: union(enum) {
        line: struct { first: u32, count: u32, baseline: f64, end: u32 },
        /// A list item's bullet or number, ending at `x`.
        marker: struct { x: f64, baseline: f64, face: Face, ordinal: ?u32 },
        picture: struct { x: f64, w: f64, picture: Picture },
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

    pub fn deinit(l: *Layout) void {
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

    /// Draws a page's contents. The background is the caller's to paint.
    pub fn draw(l: *const Layout, cr: *cairo.Context, page: usize) void {
        for (l.itemsOf(page)) |item| switch (item.what) {
            .line => |line| for (l.pieces[line.first..][0..line.count], 0..) |piece, i| {
                const run = l.blocks.blocks[piece.block].runs[piece.run];
                const face = faceOf(l.options, run);
                const color = l.colorOf(run);
                cr.setSourceRgb(color[0], color[1], color[2]);
                showAt(cr, face, l.blocks.text[piece.start..piece.end], piece.x, line.baseline);
                if (run.link != null) {
                    // On to the next word of the same link, so the line is unbroken.
                    var right = piece.x + piece.w;
                    if (i + 1 < line.count) {
                        const next = l.pieces[line.first + i + 1];
                        if (next.block == piece.block and next.run == piece.run) right = next.x;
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
                const surface = cairo.Surface.imageCreateForData(@ptrCast(p.picture.pixels.ptr), .argb32, @intCast(p.picture.w), @intCast(p.picture.h), @intCast(p.picture.w * 4));
                defer surface.destroy();
                surface.markDirty();
                cr.save();
                defer cr.restore();
                cr.translate(p.x, item.y);
                cr.scale(p.w / @as(f64, @floatFromInt(p.picture.w)), item.h / @as(f64, @floatFromInt(p.picture.h)));
                cr.setSourceSurface(surface, 0, 0);
                cr.getSource().setFilter(.good);
                cr.getSource().setExtend(.pad);
                cr.rectangle(0, 0, @floatFromInt(p.picture.w), @floatFromInt(p.picture.h));
                cr.fill();
            },
        };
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
        for (l.pieces[line.first..][0..line.count]) |piece| {
            if (x >= piece.x + piece.w) continue;
            if (x <= piece.x) return piece.start;
            const face = faceOf(l.options, l.blocks.blocks[piece.block].runs[piece.run]);
            var at = piece.start;
            var left = piece.x;
            while (at < piece.end) {
                const next = at + charLength(l.blocks.text, at, piece.end);
                const right = piece.x + measure(cr, face, l.blocks.text[piece.start..next]);
                if (x < (left + right) / 2) return at;
                left = right;
                at = next;
            }
            return piece.end;
        }
        return line.end;
    }

    /// The boxes covering `text[start..end]` on a page, one per line, for a
    /// selection or a search hit. Returns how many were written to `out`.
    pub fn rects(l: *const Layout, cr: *cairo.Context, page: usize, start: u32, end: u32, out: []Rect) usize {
        var n: usize = 0;
        for (l.itemsOf(page)) |item| {
            if (item.what != .line) continue;
            const line = item.what.line;
            var from: ?f64 = null;
            var to: f64 = 0;
            for (l.pieces[line.first..][0..line.count]) |piece| {
                if (piece.end <= start or piece.start >= end) continue;
                const face = faceOf(l.options, l.blocks.blocks[piece.block].runs[piece.run]);
                const a = if (start > piece.start) piece.x + measure(cr, face, l.blocks.text[piece.start..start]) else piece.x;
                const b = if (end < piece.end) piece.x + measure(cr, face, l.blocks.text[piece.start..end]) else piece.x + piece.w;
                if (from == null) from = a;
                to = b;
            }
            const a = from orelse continue;
            if (n == out.len) break;
            out[n] = .{ .x = a, .y = item.y, .w = to - a, .h = item.h };
            n += 1;
        }
        return n;
    }
};

// ---- measuring and drawing text ----------------------------------------------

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
    return .{ .mono = mono, .sans = sans, .bold = run.bold, .italic = run.italic, .size = options.font_size * emSize(run.font_size) };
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

/// `text` as a C string: tabs and other controls become spaces.
fn cString(buf: *[max_piece + 5]u8, text: []const u8) [*:0]const u8 {
    var n = @min(text.len, max_piece + 4);
    // Not in the middle of a character.
    while (n < text.len and n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    for (text[0..n], 0..) |c, i| buf[i] = if (c < 0x20) ' ' else c;
    buf[n] = 0;
    return @ptrCast(buf);
}

fn measure(cr: *cairo.Context, face: Face, text: []const u8) f64 {
    setFace(cr, face);
    var buf: [max_piece + 5]u8 = undefined;
    var extents: cairo.TextExtents = undefined;
    cr.textExtents(cString(&buf, text), &extents);
    return extents.x_advance;
}

fn showAt(cr: *cairo.Context, face: Face, text: []const u8, x: f64, baseline: f64) void {
    setFace(cr, face);
    var buf: [max_piece + 5]u8 = undefined;
    cr.save();
    defer cr.restore();
    cr.translate(x, baseline);
    cr.moveTo(0, 0);
    cr.showText(cString(&buf, text));
    cr.newPath();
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
    pictures: std.AutoHashMapUnmanaged(u32, ?Picture) = .empty,
    picture_pixels: u64 = 0,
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
        var at = whole.start;
        while (at < whole.end) {
            const next = at + charLength(b.blocks.text, at, whole.end);
            try parts.append(b.gpa, .{ .start = at, .end = next, .run = whole.run, .kind = .word, .may_break = true, .w = measure(b.cr, face, b.blocks.text[at..next]) });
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

    const Shape = struct { left: f64, width: f64, block: u32, align_: ebook.style.Align, pre: bool };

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
            .start, .left => {},
        }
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
                        u.w = measure(b.cr, faceOf(b.options, block.runs[u.run]), b.blocks.text[u.start..u.end]);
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
                                try b.split(k, faceOf(b.options, block.runs[u.run]));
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
                .x = shape.left - block_size * 0.4,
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

    /// zigimg's formats; progressive and CMYK JPEG, which it refuses, by
    /// stb_image. The caller has checked the size the header claims.
    fn decodeImage(gpa: std.mem.Allocator, bytes: []const u8) ?imgcodec.Decoded {
        if (imgcodec.decode(gpa, bytes)) |image| return image else |_| {}
        if (!std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return null;
        const len = std.math.cast(c_int, bytes.len) orelse return null;
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const raw = stb.stbi_load_from_memory(bytes.ptr, len, &w, &h, &n, 4) orelse return null;
        defer stb.stbi_image_free(raw);
        const size = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        return .{ .width = @intCast(w), .height = @intCast(h), .rgba = gpa.dupe(u8, raw[0..size]) catch return null };
    }

    fn picture(b: *Builder, resource: u32) Oom!?Picture {
        if (b.pictures.get(resource)) |p| return p;
        const found: ?Picture = decoded: {
            const book = b.book orelse break :decoded null;
            const bytes = book.read(b.gpa, resource, null) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break :decoded null,
            };
            defer b.gpa.free(bytes);
            const pixels = imgcodec.headerPixels(bytes) orelse break :decoded null;
            if (pixels > max_picture_pixels - b.picture_pixels) break :decoded null;
            const image = decodeImage(b.gpa, bytes) orelse break :decoded null;
            defer image.deinit(b.gpa);
            if (image.width == 0 or image.height == 0) break :decoded null;
            const argb = imgcodec.toCairoArgb(b.a, image) catch break :decoded null;
            b.picture_pixels += image.width * image.height;
            break :decoded .{ .pixels = argb, .w = @intCast(image.width), .h = @intCast(image.height) };
        };
        try b.pictures.put(b.a, resource, found);
        return found;
    }

    fn imageBlock(b: *Builder, block: Block) Oom!void {
        const image = block.image orelse return;
        const found: ?Picture = if (image.resource) |r| try b.picture(r) else null;
        const p = found orelse {
            if (image.alt.len == 0) return;
            const face: Face = .{ .mono = false, .sans = b.options.family == .sans, .bold = false, .italic = true, .size = b.options.font_size };
            const h = face.size * b.options.line_height;
            const top = try b.place(h);
            var n = @min(image.alt.len, max_piece);
            while (n < image.alt.len and n > 0 and image.alt[n] & 0xc0 == 0x80) n -= 1;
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
        const fit = @min(1, @min(b.contentWidth() / w, (b.bottom() - b.options.margin) / h));
        w *= fit;
        h *= fit;
        const top = try b.place(h);
        try b.items.append(b.a, .{ .y = top, .h = h, .start = block.start, .what = .{ .picture = .{
            .x = b.options.margin + (b.contentWidth() - w) / 2,
            .w = w,
            .picture = p,
        } } });
    }

    fn all(b: *Builder) Oom!void {
        const most = (b.bottom() - b.options.margin) / 2;
        for (b.blocks.blocks, 0..) |block, i| {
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
/// their descriptions stand in. `blocks` must outlive the result.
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
    return .{ .arena = arena, .blocks = blocks, .options = options, .items = b.items.items, .pieces = b.pieces.items, .pages = b.pages.items };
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
        return .{ .blocks = .{ .arena = arena, .text = text.items, .blocks = list, .anchors = &.{} } };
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

test "a progressive JPEG is decoded" {
    // 8x8, one red.
    const jpeg = "\xff\xd8\xff\xe0\x00\x10\x4a\x46\x49\x46\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xdb\x00\x43\x00\x02\x01\x01\x01\x01\x01\x02\x01\x01\x01\x02\x02\x02\x02\x02\x04\x03\x02\x02\x02\x02\x05\x04\x04\x03\x04\x06\x05\x06\x06\x06\x05\x06\x06\x06\x07\x09\x08\x06\x07\x09\x07\x06\x06\x08\x0b\x08\x09\x0a\x0a\x0a\x0a\x0a\x06\x08\x0b\x0c\x0b\x0a\x0c\x09\x0a\x0a\x0a\xff\xdb\x00\x43\x01\x02\x02\x02\x02\x02\x02\x05\x03\x03\x05\x0a\x07\x06\x07\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\x0a\xff\xc2\x00\x11\x08\x00\x08\x00\x08\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01\xff\xc4\x00\x15\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07\xff\xc4\x00\x15\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x06\x08\xff\xda\x00\x0c\x03\x01\x00\x02\x10\x03\x10\x00\x00\x01\x90\x80\xb5\x57\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x01\x05\x02\x7f\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x03\x01\x01\x3f\x01\x7f\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x02\x01\x01\x3f\x01\x7f\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x06\x3f\x02\x7f\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x21\x7f\xff\xda\x00\x0c\x03\x01\x00\x02\x00\x03\x00\x00\x00\x10\x03\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x03\x01\x01\x3f\x10\x7f\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x02\x01\x01\x3f\x10\x7f\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x10\x7f\xff\xd9";
    const image = Builder.decodeImage(testing.allocator, jpeg).?;
    defer image.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 8), image.width);
    try testing.expect(image.rgba[0] > 190 and image.rgba[1] < 50);
}
