// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Draws a PDF page with cairo from the display list that pdf-zig builds
//! (https://github.com/BearzRobotics/pdf-zig): pdf-zig reads the file and interprets the content
//! streams; this file only draws what it is told.
//!
//! Drawn: filled, stroked and clipped paths, dashes, colours, transparency and
//! blend modes, axial and radial gradients, tiling patterns, images (Flate and
//! friends through pdf-zig, JPEG through dkde's image codec), form XObjects
//! (already expanded by pdf-zig), and text. Text uses the embedded TrueType,
//! CFF or Type 1 outlines when they can be read, and a system font of the same
//! family and style otherwise, advancing by the widths pdf-zig resolved.
//!
//! What cannot be drawn is counted in a `Diag`.

const std = @import("std");
// canvas.zig, or cairo where the program that builds this puts it in canvas's place.
const cairo = @import("canvas");
const pdf = @import("pdf");
const truetype = @import("truetype");
/// Compact Font Format outlines, as in a .otf file: `cff.tableOfSfnt` finds the
/// table, `cff.Font.parse` reads it. Its character map and widths: `truetype`'s
/// `Font.parseMetrics`.
pub const cff = @import("cff.zig");
const type1 = @import("type1.zig");
const codecs = @import("codecs.zig");
const stb = @import("stb");
const imgcodec = @import("imgcodec");
pub const Diag = @import("diag.zig").Diag;
/// Loads the system's JPEG 2000 and JBIG2 libraries now: for a program that is
/// about to forbid itself to open files.
pub const preloadCodecs = @import("codecs.zig").preload;

const display = pdf.display;

pub const Error = error{ NoSuchPage, OutOfMemory };

fn has(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

// ---- documents ----------------------------------------------------------------------------

/// An open PDF file with what the renderer keeps for it between pages.
/// The most a file read here may be: pdf-zig takes no more (its own limit is 1 GiB).
pub const max_file_bytes: u64 = 1 << 30;

/// Which document is which, for the page helper: a number never used twice.
var next_serial: std.atomic.Value(u64) = .init(1);

pub const Document = struct {
    gpa: std.mem.Allocator,
    serial: u64 = 0,
    /// The password the file was opened with (the helper opens it again).
    password: []u8 = &.{},
    /// The file's bytes (the pdf-zig document borrows them).
    bytes: []u8,
    doc: pdf.Document,
    pages: pdf.pages.PageList,
    renderer: pdf.Renderer,
    /// Font programs and other per-font data, kept until `close`.
    arena: std.heap.ArenaAllocator,
    fonts: std.AutoHashMapUnmanaged(*const pdf.font.Font, *RFont) = .empty,
    /// The file was encrypted (and opened with the empty password).
    encrypted: bool = false,

    pub const OpenError = error{ OutOfMemory, FileUnreadable, NotPdf, PasswordRequired, Unsupported };

    /// Reads and opens the file at `path`.
    pub fn open(gpa: std.mem.Allocator, path: [:0]const u8) OpenError!*Document {
        return openWithPassword(gpa, path, "");
    }

    /// Like `open`, for an encrypted file with a user password.
    pub fn openWithPassword(gpa: std.mem.Allocator, path: [:0]const u8, password: []const u8) OpenError!*Document {
        const f = std.c.fopen(path.ptr, "rb") orelse return error.FileUnreadable;
        defer _ = std.c.fclose(f);
        // A regular file only: a device or a pipe named x.pdf has no end to read to.
        // (Reading stops at the limit anyway, whatever the file turns into.)
        const info = std.Io.Dir.cwd().statFile(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch return error.FileUnreadable;
        if (info.kind != .file) return error.FileUnreadable;
        if (info.size > max_file_bytes) return error.NotPdf;
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        var chunk: [65536]u8 = undefined;
        while (true) {
            const n = std.c.fread(&chunk, 1, chunk.len, f);
            if (n == 0) break;
            // The file may have grown since it was looked at.
            if (list.items.len + n > max_file_bytes) return error.NotPdf;
            try list.appendSlice(gpa, chunk[0..n]);
        }
        const buf = try list.toOwnedSlice(gpa);
        return fromOwned(gpa, buf, password);
    }

    /// Opens a PDF held in memory (copied).
    pub fn openFromMemory(gpa: std.mem.Allocator, bytes: []const u8) OpenError!*Document {
        return fromOwned(gpa, try gpa.dupe(u8, bytes), "");
    }

    pub fn openFromMemoryWithPassword(gpa: std.mem.Allocator, bytes: []const u8, password: []const u8) OpenError!*Document {
        return fromOwned(gpa, try gpa.dupe(u8, bytes), password);
    }

    fn fromOwned(gpa: std.mem.Allocator, buf: []u8, password: []const u8) OpenError!*Document {
        errdefer gpa.free(buf);
        const self = try gpa.create(Document);
        errdefer gpa.destroy(self);
        const kept_password = try gpa.dupe(u8, password);
        errdefer gpa.free(kept_password);
        self.* = .{
            .gpa = gpa,
            .serial = next_serial.fetchAdd(1, .monotonic),
            .password = kept_password,
            .bytes = buf,
            .doc = pdf.Document.open(gpa, buf, .{ .password = password }) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.PasswordRequired => error.PasswordRequired,
                error.UnsupportedEncryption => error.Unsupported,
                else => error.NotPdf,
            },
            .pages = undefined,
            .renderer = undefined,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        errdefer self.doc.deinit();
        self.pages = try pdf.pages.PageList.build(&self.doc);
        self.renderer = pdf.Renderer.init(&self.doc, .{});
        self.encrypted = self.doc.crypt != null;
        return self;
    }

    pub fn close(self: *Document) void {
        const gpa = self.gpa;
        self.renderer.deinit();
        self.arena.deinit();
        self.doc.deinit();
        gpa.free(self.password);
        gpa.free(self.bytes);
        gpa.destroy(self);
    }

    pub fn pageCount(self: *const Document) usize {
        return self.pages.entries.len;
    }
};

/// The size of page `index` as displayed, in points (crop box, rotation applied).
pub fn pageSize(doc: *Document, index: usize) ?struct { w: f64, h: f64 } {
    const p = pdf.pages.page(&doc.doc, doc.pages, index) orelse return null;
    const s = p.displaySize();
    return .{ .w = s.w, .h = s.h };
}

// ---- fonts --------------------------------------------------------------------------------

const Family = enum { sans, serif, mono };

/// The embedded font program: TrueType outlines (quadratic), CFF or Type 1 (cubic).
const Program = union(enum) {
    tt: truetype.Font,
    cff: cff.Font,
    t1: type1.Font,

    fn unitsPerEm(self: Program) f64 {
        return switch (self) {
            .tt => |t| @floatFromInt(t.units_per_em),
            .cff => |c| @floatFromInt(c.units_per_em),
            .t1 => |t| @floatFromInt(t.units_per_em),
        };
    }

    fn outline(self: Program, gid: u16, sink: *CairoSink) void {
        switch (self) {
            .tt => |t| t.outline(gid, sink) catch {},
            .cff => |c| c.outline(gid, sink) catch {},
            .t1 => |t| t.outline(gid, sink) catch {},
        }
    }
};

/// What the renderer knows about a font beyond pdf-zig's description of it.
const RFont = struct {
    family: Family = .sans,
    bold: bool = false,
    italic: bool = false,
    symbolic: bool = false,
    composite: bool = false,
    /// The glyph name of each code of a simple font, from the PDF's encoding.
    names: ?*const [256]?[]const u8 = null,
    prog: ?Program = null,
    /// `/CIDToGIDMap` of a CIDFontType2 font, decoded once (null: identity).
    cid_to_gid: ?[]const u8 = null,
};

fn rfont(d: *Draw, f: *const pdf.font.Font) *RFont {
    const doc = d.doc;
    if (doc.fonts.get(f)) |r| return r;
    const a = doc.arena.allocator();
    const r = a.create(RFont) catch return &fallback_font;
    r.* = .{};
    const base = f.base_font;
    r.bold = has(base, "bold") != null or has(base, "black") != null;
    r.italic = has(base, "italic") != null or has(base, "oblique") != null;
    if (has(base, "times") != null or has(base, "serif") != null or has(base, "georgia") != null or
        has(base, "garamond") != null or has(base, "palatino") != null or has(base, "roman") != null) r.family = .serif;
    if (has(base, "courier") != null or has(base, "mono") != null or has(base, "consolas") != null) r.family = .mono;
    r.symbolic = f.isSymbolic();
    r.composite = f.isComposite();
    r.names = &f.names;
    loadProgram(d, r, f);
    if (f.cid_to_gid) |st| r.cid_to_gid = doc.doc.streamData(st) catch null;
    doc.fonts.put(a, f, r) catch {};
    return r;
}

var fallback_font: RFont = .{};

fn loadProgram(d: *Draw, r: *RFont, f: *const pdf.font.Font) void {
    const st = f.program.stream orelse return;
    const doc = d.doc;
    const a = doc.arena.allocator();
    const kept = doc.doc.streamData(st) catch return;
    switch (f.program.kind) {
        .none => {},
        .type1 => {
            if (type1.Font.parse(a, kept)) |t| {
                r.prog = .{ .t1 = t };
            } else |_| d.diag.note("font-type1-damaged", f.base_font);
        },
        .truetype => {
            r.prog = if (truetype.Font.parse(kept)) |t| .{ .tt = t } else |e| blk: {
                d.diag.note(if (e == error.Unsupported) "font-cff-not-read" else "font-truetype-damaged", f.base_font);
                break :blk null;
            };
        },
        .cff, .opentype => {
            const tag: u32 = if (kept.len >= 4) (@as(u32, kept[0]) << 24) | (@as(u32, kept[1]) << 16) | (@as(u32, kept[2]) << 8) | kept[3] else 0;
            if (tag == 0x4F54544F) { // OTTO: OpenType with CFF outlines
                if (cff.tableOfSfnt(kept)) |table| {
                    loadCff(d, r, table, f.base_font);
                } else {
                    r.prog = if (truetype.Font.parse(kept)) |t| .{ .tt = t } else |_| null;
                    if (r.prog == null) d.diag.note("font-opentype-damaged", f.base_font);
                }
            } else if (tag == 0x00010000 or tag == 0x74727565 or tag == 0x74746366) {
                r.prog = if (truetype.Font.parse(kept)) |t| .{ .tt = t } else |_| null;
                if (r.prog == null) d.diag.note("font-truetype-damaged", f.base_font);
            } else if (kept.len > 4 and kept[0] == 1 and kept[1] == 0) {
                loadCff(d, r, kept, f.base_font);
            } else d.diag.note("font-program-unknown", f.base_font);
        },
    }
}

fn loadCff(d: *Draw, r: *RFont, data: []const u8, name: []const u8) void {
    r.prog = if (cff.Font.parse(d.doc.arena.allocator(), data)) |c| .{ .cff = c } else |_| blk: {
        d.diag.note("font-cff-damaged", name);
        break :blk null;
    };
}

/// Which glyph of the embedded program draws this character.
fn glyphFor(r: *const RFont, prog: Program, g: display.Glyph) ?u16 {
    if (r.composite) {
        switch (prog) {
            .tt => {
                if (r.cid_to_gid) |m| {
                    const at = @as(usize, g.cid) * 2;
                    if (at + 1 >= m.len) return 0;
                    return (@as(u16, m[at]) << 8) | m[at + 1];
                }
                return @intCast(@min(g.cid, 0xFFFF));
            },
            .cff => |c| return c.glyphForCid(g.cid),
            .t1 => return null,
        }
    }
    const code = g.code;
    // The name the PDF gives the code decides, in a font whose glyphs have names.
    if (r.names) |names| if (code < 256) if (names[code]) |name| switch (prog) {
        .tt => {},
        .cff => |c| if (c.glyphForName(name)) |x| return x,
        .t1 => |t| if (t.by_name.get(name)) |x| return x,
    };
    const cp = codePointOf(g.text);
    switch (prog) {
        .tt => |tt| {
            if (r.symbolic or cp == 0) {
                if (tt.glyphForCode(code)) |x| return x;
                if (cp != 0) if (tt.glyphForUnicode(cp)) |x| return x;
            } else {
                if (tt.glyphForUnicode(cp)) |x| return x;
                if (tt.glyphForCode(code)) |x| return x;
            }
            // A subset with no usable cmap usually numbers its glyphs by character code.
            if (!tt.hasCmap() and code < tt.num_glyphs) return @intCast(code);
        },
        .cff => |c| {
            if (r.symbolic or cp == 0) {
                if (c.glyphForCode(code)) |x| return x;
                if (cp != 0) if (c.glyphForUnicode(cp)) |x| return x;
            } else {
                if (c.glyphForUnicode(cp)) |x| return x;
                if (c.glyphForCode(code)) |x| return x;
            }
        },
        .t1 => |t| {
            if (r.symbolic or cp == 0) {
                if (t.glyphForCode(code)) |x| return x;
                if (cp != 0) if (t.glyphForUnicode(cp)) |x| return x;
            } else {
                if (t.glyphForUnicode(cp)) |x| return x;
                if (t.glyphForCode(code)) |x| return x;
            }
        },
    }
    return null;
}

/// The one character a glyph stands for, or 0. A ligature's text is several
/// letters: it has a code point of its own or none, and is never its first
/// letter (which drew "fi" as "f").
fn codePointOf(text: []const u8) u32 {
    if (text.len == 0) return 0;
    const n = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    if (n > text.len) return 0;
    if (n == text.len) return std.unicode.utf8Decode(text) catch 0;
    const ligatures = [_]struct { []const u8, u32 }{
        .{ "ff", 0xFB00 }, .{ "fi", 0xFB01 }, .{ "fl", 0xFB02 }, .{ "ffi", 0xFB03 }, .{ "ffl", 0xFB04 }, .{ "st", 0xFB06 },
    };
    for (ligatures) |l| if (std.mem.eql(u8, text, l[0])) return l[1];
    return 0;
}

/// Receives a glyph outline and draws it into cairo's current path.
const CairoSink = struct {
    cr: *cairo.Context,
    x: f64 = 0,
    y: f64 = 0,

    pub fn moveTo(self: *CairoSink, x: f64, y: f64) void {
        self.cr.moveTo(x, y);
        self.x = x;
        self.y = y;
    }
    pub fn lineTo(self: *CairoSink, x: f64, y: f64) void {
        self.cr.lineTo(x, y);
        self.x = x;
        self.y = y;
    }
    pub fn quadTo(self: *CairoSink, cx: f64, cy: f64, x: f64, y: f64) void {
        // A quadratic curve as the equivalent cubic.
        self.cr.curveTo(self.x + 2.0 / 3.0 * (cx - self.x), self.y + 2.0 / 3.0 * (cy - self.y), x + 2.0 / 3.0 * (cx - x), y + 2.0 / 3.0 * (cy - y), x, y);
        self.x = x;
        self.y = y;
    }
    pub fn curveTo(self: *CairoSink, x1: f64, y1: f64, x2: f64, y2: f64, x: f64, y: f64) void {
        self.cr.curveTo(x1, y1, x2, y2, x, y);
        self.x = x;
        self.y = y;
    }
    pub fn close(self: *CairoSink) void {
        self.cr.closePath();
    }
};

// ---- drawing ------------------------------------------------------------------------------

const max_nesting = 8;

/// Groups deeper than this are drawn without a layer.
const max_group_depth = 24;
/// What one page may spend on layers for groups, soft masks and mesh shadings,
/// and on filling mesh triangles.
const max_layer_pixels: u64 = 1 << 29;

const Draw = struct {
    doc: *Document,
    gpa: std.mem.Allocator,
    diag: *Diag,
    /// Pixels per point.
    scale: f64,
    /// Default user space to device pixels: `base` of the display list, then the scale.
    device: display.Matrix,
    nesting: u8 = 0,
    groups: u8 = 0,
    /// What the page has used, shared with the cells drawn inside it.
    work: *Work,
};

/// What one page may spend on pattern cells. Depth is limited, but a cell that
/// paints itself several times at each of eight levels is that number to the
/// eighth: a page of a few KB could take minutes.
const Work = struct {
    cells: u32 = 0,
    pixels: u64 = 0,
    layers: u64 = 0,

    /// Whether the page may use `n` more pixels of layers or mesh filling.
    fn spend(self: *Work, n: u64) bool {
        if (self.layers + n > max_layer_pixels) return false;
        self.layers += n;
        return true;
    }
};
const max_cells = 400;
const max_cell_pixels: u64 = 1 << 28;

fn cm(m: display.Matrix) cairo.Matrix {
    var r: cairo.Matrix = undefined;
    r.init(m.a, m.b, m.c, m.d, m.e, m.f);
    return r;
}

fn buildPath(cr: *cairo.Context, path: display.Path) void {
    cr.newPath();
    for (path) |s| switch (s) {
        .move => |p| cr.moveTo(p.x, p.y),
        .line => |p| cr.lineTo(p.x, p.y),
        .curve => |c| cr.curveTo(c.c1.x, c.c1.y, c.c2.x, c.c2.y, c.p.x, c.p.y),
        .close => cr.closePath(),
    };
}

fn operatorOf(blend: []const u8) cairo.Operator {
    const eq = std.mem.eql;
    if (eq(u8, blend, "Multiply")) return .multiply;
    if (eq(u8, blend, "Screen")) return .screen;
    if (eq(u8, blend, "Overlay")) return .overlay;
    if (eq(u8, blend, "Darken")) return .darken;
    if (eq(u8, blend, "Lighten")) return .lighten;
    if (eq(u8, blend, "ColorDodge")) return .color_dodge;
    if (eq(u8, blend, "ColorBurn")) return .color_burn;
    if (eq(u8, blend, "HardLight")) return .hard_light;
    if (eq(u8, blend, "SoftLight")) return .soft_light;
    if (eq(u8, blend, "Difference")) return .difference;
    if (eq(u8, blend, "Exclusion")) return .exclusion;
    return .over;
}

/// A line thinner than one device pixel (PDF's "0 w" asks for the thinnest line
/// there is) is drawn one pixel wide, as other viewers do, rather than fading away.
fn hairlineMinimum(cr: *cairo.Context) void {
    // The pixels one unit covers. Not the width's own size: a width of 0 has none.
    var dx: f64 = 1;
    var dy: f64 = 0;
    cr.userToDeviceDistance(&dx, &dy);
    const unit = @sqrt(dx * dx + dy * dy);
    if (unit > 0 and cr.getLineWidth() * unit < 1.0) cr.setLineWidth(1.0 / unit);
}

/// Makes `paint` the source of `cr`. Returns false if there is nothing to draw
/// with (an unsupported pattern). Patterns are anchored in the space they were
/// defined in, not in the space of the path they fill.
fn setPaint(d: *Draw, cr: *cairo.Context, paint: display.Paint, alpha: f64) bool {
    switch (paint) {
        .color => |c| {
            cr.setSourceRgba(c.r, c.g, c.b, alpha);
            return true;
        },
        .none => return false,
        .shading => |s| {
            if (s.shading.kind == .mesh) {
                // The mesh as a picture the size of what can be seen, as the source.
                const layer = meshLayer(d, cr, s.shading, s.matrix.mul(d.device), s.shading.background) orelse return false;
                defer layer.surface.destroy();
                var cur: cairo.Matrix = undefined;
                cr.getMatrix(&cur);
                setIdentity(cr);
                cr.setSourceSurface(layer.surface, layer.x, layer.y);
                cr.setMatrix(&cur);
                return true;
            }
            const pat = gradient(s.shading) orelse return false;
            defer pat.destroy();
            anchor(cr, pat, s.matrix.mul(d.device));
            return true;
        },
        .tiling => |t| return setTiling(d, cr, t),
    }
}

/// Sets `pat` as the source with `to_device` as the matrix from pattern space.
fn anchor(cr: *cairo.Context, pat: *cairo.Pattern, to_device: display.Matrix) void {
    var cur: cairo.Matrix = undefined;
    cr.getMatrix(&cur);
    var pm = cm(to_device);
    cr.setMatrix(&pm);
    cr.setSource(pat);
    cr.setMatrix(&cur);
}

fn gradient(sh: display.Shading) ?*cairo.Pattern {
    const c = sh.coords;
    const pat = switch (sh.kind) {
        .axial => cairo.Pattern.linearCreate(c[0], c[1], c[2], c[3]),
        .radial => cairo.Pattern.radialCreate(c[0], c[1], c[2], c[3], c[4], c[5]),
        .mesh => return null,
    };
    for (sh.stops) |s| pat.gradientAddColorStopRgba(s.offset, s.color.r, s.color.g, s.color.b, 1);
    pat.setExtend(if (sh.extend_start or sh.extend_end) .pad else .none);
    return pat;
}

/// A tiling pattern: its cell is drawn once into an image at device resolution
/// and repeated.
fn setTiling(d: *Draw, cr: *cairo.Context, t: display.Tiling) bool {
    if (d.nesting >= max_nesting) return false;
    const xs = if (t.xstep == 0) t.bbox[2] - t.bbox[0] else t.xstep;
    const ys = if (t.ystep == 0) t.bbox[3] - t.bbox[1] else t.ystep;
    if (xs == 0 or ys == 0) return false;
    // Pattern space to device pixels, and how many pixels one step covers.
    const dm = t.matrix.mul(d.device);
    const sx = @sqrt(dm.a * dm.a + dm.b * dm.b);
    const sy = @sqrt(dm.c * dm.c + dm.d * dm.d);
    const pw: c_int = @intFromFloat(std.math.clamp(@ceil(@abs(xs) * sx), 1, 2048));
    const ph: c_int = @intFromFloat(std.math.clamp(@ceil(@abs(ys) * sy), 1, 2048));
    d.work.cells += 1;
    d.work.pixels += @as(u64, @intCast(pw)) * @as(u64, @intCast(ph));
    if (d.work.cells > max_cells or d.work.pixels > max_cell_pixels) {
        d.diag.note("omit-work-limit", "");
        return false;
    }
    const surface = cairo.Surface.imageCreate(.argb32, pw, ph);
    defer surface.destroy();
    const cell = cairo.Context.create(surface);
    defer cell.destroy();
    // Image pixels to pattern space: the cell's lower-left corner is the bottom-left pixel.
    const fw: f64 = @floatFromInt(pw);
    const fh: f64 = @floatFromInt(ph);
    cell.translate(0, fh);
    cell.scale(fw / @abs(xs), -fh / @abs(ys));
    cell.translate(-t.bbox[0], -t.bbox[1]);
    var inner: Draw = .{ .doc = d.doc, .gpa = d.gpa, .diag = d.diag, .scale = 1, .device = deviceMatrix(cell), .nesting = d.nesting + 1, .work = d.work };
    drawCommands(&inner, cell, t.cell.commands);
    surface.flush();

    const pat = cairo.Pattern.surfaceCreate(surface);
    defer pat.destroy();
    pat.setExtend(.repeat);
    pat.setFilter(.good);
    // Pattern pixels to pattern space, then to the device.
    const img_to_pattern: display.Matrix = .{ .a = @abs(xs) / fw, .d = -@abs(ys) / fh, .e = t.bbox[0], .f = t.bbox[1] + @abs(ys) };
    anchor(cr, pat, img_to_pattern.mul(dm));
    return true;
}

fn drawCommands(d: *Draw, cr: *cairo.Context, cmds: []const display.Command) void {
    var saves: usize = 0;
    var i: usize = 0;
    while (i < cmds.len) : (i += 1) switch (cmds[i]) {
        .save => {
            cr.save();
            saves += 1;
        },
        .restore => if (saves > 0) {
            cr.restore();
            saves -= 1;
        },
        .clip => |c| {
            var old: cairo.Matrix = undefined;
            cr.getMatrix(&old);
            var m = cm(c.ctm);
            if (usable(m)) {
                cr.transform(&m);
                buildPath(cr, c.path);
                cr.setMatrix(&old);
                cr.setFillRule(if (c.rule == .even_odd) .even_odd else .winding);
            } else {
                // A clip with no area lets nothing through.
                d.diag.note("matrix-unusable", "");
                cr.newPath();
                cr.rectangle(0, 0, 0, 0);
            }
            cr.clip();
        },
        .clip_text => |c| clipText(d, cr, c),
        .begin_group => |g| {
            const end = groupEnd(cmds, i);
            drawGroup(d, cr, g, cmds[i + 1 .. end]);
            i = end;
        },
        // One with no beginning.
        .end_group => {},
        .fill => |f| drawFill(d, cr, f),
        .stroke => |s| drawStroke(d, cr, s),
        .text => |t| drawText(d, cr, t),
        .image => |im| drawImage(d, cr, im),
        .shading => |s| drawShading(d, cr, s),
    };
    while (saves > 0) : (saves -= 1) cr.restore();
}

fn drawShading(d: *Draw, cr: *cairo.Context, s: display.ShadingFill) void {
    cr.save();
    defer cr.restore();
    if (s.shading.kind == .mesh) {
        const layer = meshLayer(d, cr, s.shading, s.ctm.mul(d.device), null) orelse return;
        defer layer.surface.destroy();
        setIdentity(cr);
        cr.setSourceSurface(layer.surface, layer.x, layer.y);
    } else {
        const pat = gradient(s.shading) orelse return;
        defer pat.destroy();
        anchor(cr, pat, s.ctm.mul(d.device));
    }
    cr.setOperator(operatorOf(s.blend));
    cr.paintWithAlpha(s.alpha);
}

// ---- layers: groups, soft masks, mesh shadings --------------------------------------------

fn setIdentity(cr: *cairo.Context) void {
    var m: cairo.Matrix = undefined;
    m.init(1, 0, 0, 1, 0, 0);
    cr.setMatrix(&m);
}

fn deviceMatrix(cr: *cairo.Context) display.Matrix {
    var m: cairo.Matrix = undefined;
    cr.getMatrix(&m);
    return .{ .a = m.xx, .b = m.yx, .c = m.xy, .d = m.yy, .e = m.x0, .f = m.y0 };
}

/// A rectangle of the units a context draws in with no matrix set.
const Area = struct {
    x0: f64 = std.math.inf(f64),
    y0: f64 = std.math.inf(f64),
    x1: f64 = -std.math.inf(f64),
    y1: f64 = -std.math.inf(f64),

    fn add(self: *Area, m: display.Matrix, x: f64, y: f64) void {
        const px = m.a * x + m.c * y + m.e;
        const py = m.b * x + m.d * y + m.f;
        self.x0 = @min(self.x0, px);
        self.y0 = @min(self.y0, py);
        self.x1 = @max(self.x1, px);
        self.y1 = @max(self.y1, py);
    }

    fn rect(self: *Area, m: display.Matrix, x0: f64, y0: f64, x1: f64, y1: f64) void {
        self.add(m, x0, y0);
        self.add(m, x1, y0);
        self.add(m, x0, y1);
        self.add(m, x1, y1);
    }

    fn grow(self: *Area, other: Area, by: f64) void {
        if (other.x0 > other.x1) return;
        self.x0 = @min(self.x0, other.x0 - by);
        self.y0 = @min(self.y0, other.y0 - by);
        self.x1 = @max(self.x1, other.x1 + by);
        self.y1 = @max(self.y1, other.y1 + by);
    }
};

/// What the clip lets through.
fn clipArea(cr: *cairo.Context) Area {
    cr.save();
    defer cr.restore();
    setIdentity(cr);
    var a: Area = .{};
    cr.clipExtents(&a.x0, &a.y0, &a.x1, &a.y1);
    return a;
}

/// Roughly where `cmds` can paint: never smaller than the truth, as far as is
/// cheap to tell. Null when that is anywhere.
fn paintedArea(d: *const Draw, cmds: []const display.Command, depth: u8) ?Area {
    if (depth > max_group_depth) return null;
    var all: Area = .{};
    for (cmds) |cmd| switch (cmd) {
        .fill => |f| all.grow(pathArea(f.ctm.mul(d.device), f.path), 2),
        .stroke => |s| {
            const m = s.ctm.mul(d.device);
            const stretch = @sqrt(m.a * m.a + m.b * m.b + m.c * m.c + m.d * m.d);
            all.grow(pathArea(m, s.path), s.style.width * stretch * @max(1.5, s.style.miter_limit) + 2);
        },
        .image => |im| {
            var a: Area = .{};
            a.rect(im.ctm.mul(d.device), 0, 0, 1, 1);
            all.grow(a, 2);
        },
        .text => |t| {
            const m = t.tm.mul(t.ctm).mul(d.device);
            const em = @abs(t.size) * @max(1, @abs(t.h_scale)) * 2;
            var a: Area = .{};
            for (t.glyphs) |g| a.rect(m, g.x - em, g.y + t.rise - em, g.x + em, g.y + t.rise + em);
            all.grow(a, 2);
        },
        .shading => return null,
        else => {},
    };
    return all;
}

fn pathArea(m: display.Matrix, path: display.Path) Area {
    var a: Area = .{};
    for (path) |s| switch (s) {
        .move => |p| a.add(m, p.x, p.y),
        .line => |p| a.add(m, p.x, p.y),
        .curve => |c| {
            a.add(m, c.c1.x, c.c1.y);
            a.add(m, c.c2.x, c.c2.y);
            a.add(m, c.p.x, c.p.y);
        },
        .close => {},
    };
    return a;
}

/// An image covering part of what is being drawn on, at its resolution.
const Layer = struct {
    surface: *cairo.Surface,
    /// Where its top-left corner goes.
    x: f64,
    y: f64,
    /// Its size in pixels, and how many of them make one unit.
    w: usize,
    h: usize,
    sx: f64,
    sy: f64,

    /// Pixel rows; null when there is no image.
    fn row(self: Layer, y: usize) ?[]u32 {
        const data = self.surface.imageGetData() orelse return null;
        const stride: usize = @intCast(self.surface.imageGetStride());
        const bytes = data[y * stride ..][0 .. self.w * 4];
        return @alignCast(std.mem.bytesAsSlice(u32, bytes));
    }
};

/// A transparent layer over the part of `area` the clip lets through. Null
/// when that is nothing, or more than the page may spend.
fn newLayer(d: *Draw, cr: *cairo.Context, area: ?Area) ?Layer {
    var a = clipArea(cr);
    if (area) |w| a = .{ .x0 = @max(a.x0, w.x0), .y0 = @max(a.y0, w.y0), .x1 = @min(a.x1, w.x1), .y1 = @min(a.y1, w.y1) };
    var sx: f64 = 1;
    var sy: f64 = 1;
    cr.getTarget().getDeviceScale(&sx, &sy);
    // Whole pixels of the target.
    const x0 = @floor(a.x0 * sx);
    const y0 = @floor(a.y0 * sy);
    const w = @ceil(a.x1 * sx) - x0;
    const h = @ceil(a.y1 * sy) - y0;
    if (!(w >= 1) or !(h >= 1)) return null;
    if (w > 32767 or h > 32767 or !d.work.spend(@intFromFloat(w * h))) {
        d.diag.note("omit-work-limit", "");
        return null;
    }
    const surface = cairo.Surface.imageCreate(.argb32, @intFromFloat(w), @intFromFloat(h));
    surface.setDeviceScale(sx, sy);
    if (surface.imageGetData() == null) {
        surface.destroy();
        return null;
    }
    return .{ .surface = surface, .x = x0 / sx, .y = y0 / sy, .w = @intFromFloat(w), .h = @intFromFloat(h), .sx = sx, .sy = sy };
}

/// Draws `cmds` into `layer` where they would fall on `cr`.
fn drawIntoLayer(d: *Draw, cr: *cairo.Context, layer: Layer, cmds: []const display.Command) void {
    const inner_cr = cairo.Context.create(layer.surface);
    defer inner_cr.destroy();
    var m: cairo.Matrix = undefined;
    cr.getMatrix(&m);
    m.x0 -= layer.x;
    m.y0 -= layer.y;
    inner_cr.setMatrix(&m);
    var inner = d.*;
    inner.device.e -= layer.x;
    inner.device.f -= layer.y;
    inner.groups += 1;
    drawCommands(&inner, inner_cr, cmds);
    layer.surface.flush();
}

/// The index of the `end_group` that closes the group begun at `begin`, or the
/// end of the list.
fn groupEnd(cmds: []const display.Command, begin: usize) usize {
    var depth: usize = 0;
    var i = begin + 1;
    while (i < cmds.len) : (i += 1) switch (cmds[i]) {
        .begin_group => depth += 1,
        .end_group => {
            if (depth == 0) return i;
            depth -= 1;
        },
        else => {},
    };
    return cmds.len;
}

/// A transparency group (11.4): drawn apart, then painted once with its alpha,
/// blend mode and soft mask. Knockout is not followed.
fn drawGroup(d: *Draw, cr: *cairo.Context, g: display.Group, cmds: []const display.Command) void {
    const op = operatorOf(g.blend);
    // A group that is not isolated, painted as it is, is its contents.
    const plain = !g.isolated and g.alpha >= 1 and op == .over and g.mask == null;
    if (plain or d.groups >= max_group_depth) {
        cr.save();
        defer cr.restore();
        return drawCommands(d, cr, cmds);
    }
    const area = paintedArea(d, cmds, 0);
    const layer = newLayer(d, cr, area) orelse return;
    defer layer.surface.destroy();
    // Not isolated: it starts with what is below. Painted back with `over`,
    // that gives the right result where what is below is opaque, as a page is.
    if (!g.isolated and op == .over) copyBelow(cr, layer);
    drawIntoLayer(d, cr, layer, cmds);
    if (g.mask) |mask| applyMask(d, cr, layer, mask);

    cr.save();
    defer cr.restore();
    setIdentity(cr);
    cr.setSourceSurface(layer.surface, layer.x, layer.y);
    cr.setOperator(op);
    cr.paintWithAlpha(std.math.clamp(g.alpha, 0, 1));
}

/// Copies the pixels under `layer` into it, where the target is an image.
fn copyBelow(cr: *cairo.Context, layer: Layer) void {
    const target = cr.getTarget();
    target.flush();
    const data = target.imageGetData() orelse return;
    const stride: usize = @intCast(target.imageGetStride());
    const x0: i64 = @intFromFloat(@round(layer.x * layer.sx));
    const y0: i64 = @intFromFloat(@round(layer.y * layer.sy));
    // The target's size is not asked for: what the clip lets through is inside it.
    const clip = clipArea(cr);
    const right: i64 = @intFromFloat(@floor(clip.x1 * layer.sx));
    const bottom: i64 = @intFromFloat(@floor(clip.y1 * layer.sy));
    for (0..layer.h) |y| {
        const ty = y0 + @as(i64, @intCast(y));
        if (ty < 0 or ty >= bottom or x0 < 0 or x0 >= right) continue;
        const n: usize = @min(layer.w, @as(usize, @intCast(right - x0)));
        const out = layer.row(y) orelse return;
        const from = data[@as(usize, @intCast(ty)) * stride + @as(usize, @intCast(x0)) * 4 ..][0 .. n * 4];
        @memcpy(std.mem.sliceAsBytes(out[0..n]), from);
    }
    layer.surface.markDirty();
}

/// Multiplies `layer` by the values of a soft mask drawn over the same place.
fn applyMask(d: *Draw, cr: *cairo.Context, layer: Layer, mask: *const display.SoftMask) void {
    const drawn = newLayer(d, cr, .{ .x0 = layer.x, .y0 = layer.y, .x1 = layer.x + @as(f64, @floatFromInt(layer.w)) / layer.sx, .y1 = layer.y + @as(f64, @floatFromInt(layer.h)) / layer.sy }) orelse return;
    defer drawn.surface.destroy();
    if (mask.kind == .luminosity) {
        const fill = cairo.Context.create(drawn.surface);
        defer fill.destroy();
        fill.setSourceRgb(mask.backdrop.r, mask.backdrop.g, mask.backdrop.b);
        fill.paint();
    }
    drawIntoLayer(d, cr, drawn, mask.commands);

    var table: [256]u8 = undefined;
    for (&table, 0..) |*out, v| {
        const through: f64 = if (mask.transfer) |t| t[v] else @as(f64, @floatFromInt(v)) / 255.0;
        out.* = @intFromFloat(std.math.clamp(through, 0, 1) * 255 + 0.5);
    }
    layer.surface.flush();
    for (0..@min(layer.h, drawn.h)) |y| {
        const out = layer.row(y) orelse return;
        const values = drawn.row(y) orelse return;
        for (out[0..@min(layer.w, drawn.w)], values[0..@min(layer.w, drawn.w)]) |*px, m| {
            const v: u32 = switch (mask.kind) {
                .alpha => m >> 24,
                .luminosity => (((m >> 16) & 255) * 77 + ((m >> 8) & 255) * 151 + (m & 255) * 28) >> 8,
            };
            const k: u32 = table[@min(v, 255)];
            if (k == 255) continue;
            // Premultiplied: every channel by the same.
            var scaled: u32 = 0;
            inline for (.{ 24, 16, 8, 0 }) |shift| scaled |= ((((px.* >> shift) & 255) * k + 127) / 255) << shift;
            px.* = scaled;
        }
    }
    layer.surface.markDirty();
}

/// A mesh shading as a picture of what the clip lets through: `to_device`
/// takes its points to where they are drawn. Pixels are given by their
/// centres, without smoothing, so that neighbouring triangles leave no seam.
fn meshLayer(d: *Draw, cr: *cairo.Context, sh: display.Shading, to_device: display.Matrix, background: ?pdf.color.Rgb) ?Layer {
    var area: ?Area = null;
    if (background == null) {
        var a: Area = .{};
        for (sh.triangles) |t| for (t) |v| a.add(to_device, v.p.x, v.p.y);
        area = a;
    }
    const layer = newLayer(d, cr, area) orelse return null;
    if (background) |b| {
        const color = 0xFF000000 | (channel(b.r) << 16) | (channel(b.g) << 8) | channel(b.b);
        for (0..layer.h) |y| @memset(layer.row(y).?, color);
    }
    for (sh.triangles) |t| {
        if (!fillTriangle(d, layer, to_device, t)) {
            d.diag.note("omit-work-limit", "");
            break;
        }
    }
    layer.surface.markDirty();
    return layer;
}

fn channel(v: f64) u32 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
}

/// False when the page has no work left for it.
fn fillTriangle(d: *Draw, layer: Layer, m: display.Matrix, t: display.Triangle) bool {
    var x: [3]f64 = undefined;
    var y: [3]f64 = undefined;
    for (t, 0..) |v, i| {
        x[i] = (m.a * v.p.x + m.c * v.p.y + m.e - layer.x) * layer.sx;
        y[i] = (m.b * v.p.x + m.d * v.p.y + m.f - layer.y) * layer.sy;
        if (!std.math.isFinite(x[i]) or !std.math.isFinite(y[i])) return true;
    }
    const area = (x[1] - x[0]) * (y[2] - y[0]) - (x[2] - x[0]) * (y[1] - y[0]);
    if (@abs(area) < 1e-9) return true;
    const w: f64 = @floatFromInt(layer.w);
    const h: f64 = @floatFromInt(layer.h);
    const left: usize = @intFromFloat(std.math.clamp(@floor(@min(x[0], x[1], x[2])), 0, w));
    const right: usize = @intFromFloat(std.math.clamp(@ceil(@max(x[0], x[1], x[2])), 0, w));
    const top: usize = @intFromFloat(std.math.clamp(@floor(@min(y[0], y[1], y[2])), 0, h));
    const bottom: usize = @intFromFloat(std.math.clamp(@ceil(@max(y[0], y[1], y[2])), 0, h));
    // A little more than its box, so that triangles with none of it still cost.
    if (!d.work.spend(@as(u64, right - left) * (bottom - top) + 16)) return false;
    // A hair outside an edge still counts: the neighbour's rounding must not leave a gap.
    const slack = -1e-6;
    for (top..bottom) |py| {
        const row = layer.row(py) orelse return true;
        const cy = @as(f64, @floatFromInt(py)) + 0.5;
        for (left..right) |px| {
            const cx = @as(f64, @floatFromInt(px)) + 0.5;
            const w0 = ((x[1] - cx) * (y[2] - cy) - (x[2] - cx) * (y[1] - cy)) / area;
            const w1 = ((x[2] - cx) * (y[0] - cy) - (x[0] - cx) * (y[2] - cy)) / area;
            const w2 = 1 - w0 - w1;
            if (w0 < slack or w1 < slack or w2 < slack) continue;
            const r = channel(w0 * t[0].color.r + w1 * t[1].color.r + w2 * t[2].color.r);
            const g = channel(w0 * t[0].color.g + w1 * t[1].color.g + w2 * t[2].color.g);
            const b = channel(w0 * t[0].color.b + w1 * t[1].color.b + w2 * t[2].color.b);
            row[px] = 0xFF000000 | (r << 16) | (g << 8) | b;
        }
    }
    return true;
}

/// Whether cairo can use `m`. One it cannot (all zeros, not a number) puts the
/// whole context in an error state that `restore` does not clear, and every
/// later drawing on the page is lost: so such a thing is skipped, as it has no
/// area to show anyway.
fn usable(m: cairo.Matrix) bool {
    const vals = [_]f64{ m.xx, m.yx, m.xy, m.yy, m.x0, m.y0 };
    for (vals) |v| if (!std.math.isFinite(v) or @abs(v) > 1e15) return false;
    const det = m.xx * m.yy - m.yx * m.xy;
    return std.math.isFinite(det) and @abs(det) > 1e-12;
}

fn drawFill(d: *Draw, cr: *cairo.Context, f: display.Fill) void {
    var m = cm(f.ctm);
    if (!usable(m)) return d.diag.note("matrix-unusable", "");
    cr.save();
    defer cr.restore();
    cr.transform(&m);
    buildPath(cr, f.path);
    cr.setFillRule(if (f.rule == .even_odd) .even_odd else .winding);
    cr.setOperator(operatorOf(f.blend));
    if (!setPaint(d, cr, f.paint, f.alpha)) {
        cr.newPath();
        return;
    }
    switch (f.paint) {
        .color => cr.fill(),
        else => {
            // A pattern: fill through the path as a clip.
            cr.clip();
            cr.paintWithAlpha(f.alpha);
        },
    }
}

fn drawStroke(d: *Draw, cr: *cairo.Context, s: display.Stroke) void {
    var m = cm(s.ctm);
    if (!usable(m)) return d.diag.note("matrix-unusable", "");
    cr.save();
    defer cr.restore();
    cr.transform(&m);
    buildPath(cr, s.path);
    cr.setLineWidth(s.style.width);
    hairlineMinimum(cr);
    cr.setLineCap(switch (s.style.cap) {
        .butt => .butt,
        .round => .round,
        .square => .square,
    });
    cr.setLineJoin(switch (s.style.join) {
        .miter => .miter,
        .round => .round,
        .bevel => .bevel,
    });
    cr.setMiterLimit(s.style.miter_limit);
    if (s.style.dash.len > 0) cr.setDash(s.style.dash.ptr, @intCast(s.style.dash.len), s.style.dash_phase) else cr.setDash(undefined, 0, 0);
    cr.setOperator(operatorOf(s.blend));
    if (!setPaint(d, cr, s.paint, s.alpha)) {
        cr.newPath();
        return;
    }
    // Cairo strokes with a pattern source as it does with a colour.
    cr.stroke();
}

fn drawText(d: *Draw, cr: *cairo.Context, t: display.Text) void {
    // Mode 3 is invisible; so is 7 (clip only). Type 3 glyphs are drawn as paths already.
    if (t.mode == 3 or t.mode == 7) return;
    const r = rfont(d, t.font);
    var ctm = cm(t.ctm);
    var tm = cm(t.tm);
    if (!usable(ctm) or !usable(tm) or !std.math.isFinite(t.h_scale) or t.h_scale == 0 or !std.math.isFinite(t.size) or t.size == 0 or !std.math.isFinite(t.rise)) {
        return d.diag.note("matrix-unusable", "");
    }
    cr.save();
    defer cr.restore();
    cr.transform(&ctm);
    cr.transform(&tm);
    if (!setPaint(d, cr, t.fill, t.alpha)) {
        // A pattern fill on text: use plain black rather than nothing.
        cr.setSourceRgba(0, 0, 0, t.alpha);
    }
    const stroke_only = t.mode == 1 or t.mode == 5;
    for (t.glyphs) |g| {
        cr.save();
        defer cr.restore();
        placeGlyph(cr, t, r, g);
        var z: [64]u8 = undefined;
        if (r.prog) |prog| {
            if (glyphFor(r, prog, g)) |gid| {
                cr.newPath();
                const upm = outlineGlyph(cr, t, prog, gid);
                if (stroke_only) {
                    cr.setLineWidth(upm / 40.0);
                    cr.stroke();
                } else cr.fill();
                continue;
            }
        }
        if (substitute(&z, g)) |text| {
            cr.moveTo(0, 0);
            cr.showText(text);
        }
    }
}

/// From text space to the glyph's own, y down, with the stand-in font chosen.
fn placeGlyph(cr: *cairo.Context, t: display.Text, r: *const RFont, g: display.Glyph) void {
    cr.translate(g.x, g.y + t.rise);
    // Glyphs are drawn y-down, the page is y-up.
    cr.scale(t.h_scale, -1);
    cr.selectFontFace(switch (r.family) {
        .sans => "sans-serif",
        .serif => "serif",
        .mono => "monospace",
    }, if (r.italic) .italic else .normal, if (r.bold) .bold else .normal);
    cr.setFontSize(t.size);
}

/// Adds an embedded font's glyph to the path; returns its units per em.
fn outlineGlyph(cr: *cairo.Context, t: display.Text, prog: Program, gid: u16) f64 {
    const upm = prog.unitsPerEm();
    // Outlines are y up like text space: undo the flip, scale em to size.
    cr.scale(1, -1);
    cr.scale(t.size / upm, t.size / upm);
    var sink: CairoSink = .{ .cr = cr };
    prog.outline(gid, &sink);
    return upm;
}

/// The text to draw in a system font for a glyph the file has no outline for.
fn substitute(buf: *[64]u8, g: display.Glyph) ?[*:0]const u8 {
    if (g.text.len == 0 or g.text[0] <= 0x20) return null;
    const n = @min(g.text.len, buf.len - 1);
    @memcpy(buf[0..n], g.text[0..n]);
    buf[n] = 0;
    return @ptrCast(buf);
}

/// Clips to the shapes of the glyphs of a text object (modes 4 to 7), until
/// the state is restored. Nothing is clipped when none has a shape.
fn clipText(d: *Draw, cr: *cairo.Context, c: display.ClipText) void {
    var before: cairo.Matrix = undefined;
    cr.getMatrix(&before);
    cr.newPath();
    for (c.runs) |t| {
        if (t.font.subtype == .type3) continue;
        var ctm = cm(t.ctm);
        var tm = cm(t.tm);
        if (!usable(ctm) or !usable(tm) or !std.math.isFinite(t.h_scale) or t.h_scale == 0 or !std.math.isFinite(t.size) or t.size == 0 or !std.math.isFinite(t.rise)) continue;
        const r = rfont(d, t.font);
        for (t.glyphs) |g| {
            cr.setMatrix(&before);
            cr.transform(&ctm);
            cr.transform(&tm);
            placeGlyph(cr, t, r, g);
            var z: [64]u8 = undefined;
            if (r.prog) |prog| {
                if (glyphFor(r, prog, g)) |gid| {
                    _ = outlineGlyph(cr, t, prog, gid);
                    continue;
                }
            }
            if (substitute(&z, g)) |text| {
                cr.moveTo(0, 0);
                cr.textPath(text);
            }
        }
    }
    cr.setMatrix(&before);
    var x0: f64 = 0;
    var y0: f64 = 0;
    var x1: f64 = 0;
    var y1: f64 = 0;
    cr.fillExtents(&x0, &y0, &x1, &y1);
    if (!(x1 > x0 and y1 > y0)) return cr.newPath();
    cr.setFillRule(.winding);
    cr.clip();
}

// ---- images -------------------------------------------------------------------------------

fn drawImage(d: *Draw, cr: *cairo.Context, im: display.Image) void {
    var scratch = std.heap.ArenaAllocator.init(d.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const doc = &d.doc.doc;

    const res = pdf.image.decode(doc, a, im) catch |e| {
        d.diag.note(if (e == error.TooBig) "image-too-big" else "image-failed", "");
        return;
    };
    var px: pdf.image.Pixels = switch (res) {
        .pixels => |p| p,
        .codec => |k| codecPixels(d, a, cr, im, k) orelse return,
    };
    codecMask(d, a, im, &px);
    paintPixels(d, cr, im, px);
}

/// Applies a /SMask or stencil /Mask that the PDF library left out because it
/// needs a codec (JBIG2, JPEG 2000 or JPEG).
///
/// Scanned books from the Internet Archive and others are built this way: a
/// low-resolution background, then the full-resolution page drawn through a
/// JBIG2 stencil so only the ink shows. Without the mask the page's filler
/// pixels cover everything.
fn codecMask(d: *Draw, a: std.mem.Allocator, im: display.Image, px: *pdf.image.Pixels) void {
    const doc = &d.doc.doc;
    const dict = im.stream.dict;
    const sm = doc.get(dict, "SMask");
    const hm = doc.get(dict, "Mask");
    const obj = if (sm != null and sm.? == .stream) sm.? else if (hm != null and hm.? == .stream) hm.? else return;
    const mst = obj.stream;
    const dec = doc.decodeStreamIn(a, mst) catch return;
    if (dec.rest.len == 0) return; // the library applied it already
    const codec = dec.rest[0].name;
    const stencil = if (doc.get(mst.dict, "ImageMask")) |v| (v == .boolean and v.boolean) else false;

    // The mask as one 8-bit alpha value per mask pixel.
    var mw: u32 = 0;
    var mh: u32 = 0;
    var alpha: []u8 = &.{};
    if (std.mem.eql(u8, codec, "JBIG2Decode")) {
        const globals: ?[]const u8 = blk: {
            const g = doc.get(dec.rest[0].parms, "JBIG2Globals") orelse break :blk null;
            if (g != .stream) break :blk null;
            break :blk (doc.decodeStreamIn(a, g.stream) catch break :blk null).data;
        };
        const bm = codecs.decodeJbig2(a, dec.data, globals) catch |e| return noteCodec(d, "mask-jbig2", e);
        mw = bm.width;
        mh = bm.height;
        alpha = a.alloc(u8, @as(usize, mw) * mh) catch return;
        // A stencil paints where its sample is 0, which is the codec's black;
        // a soft mask's codec black is a sample of 0, fully transparent.
        const invert = if (doc.getArray(mst.dict, "Decode")) |arr|
            arr.len >= 2 and (doc.resolve(arr[0]).asNum() orelse 0) > (doc.resolve(arr[1]).asNum() orelse 1)
        else
            false;
        for (0..mh) |y| for (0..mw) |x| {
            const black = (bm.bits[y * bm.stride + x / 8] >> @intCast(7 - x % 8)) & 1 != 0;
            // Stencil: painted where the sample is 0 (the codec's black).
            // Soft mask: the sample (codec black = 0) is the opacity.
            // /Decode [1 0] swaps either.
            const opaque_px = if (stencil) black != invert else (!black) != invert;
            alpha[y * mw + x] = if (opaque_px) 255 else 0;
        };
    } else if (std.mem.eql(u8, codec, "JPXDecode")) {
        const j = codecs.decodeJpx(a, dec.data, false, 0) catch |e| return noteCodec(d, "mask-jpx", e);
        mw = j.width;
        mh = j.height;
        alpha = a.alloc(u8, @as(usize, mw) * mh) catch return;
        for (alpha, 0..) |*v, i| v.* = j.samples[i * j.channels];
    } else if (std.mem.eql(u8, codec, "DCTDecode")) {
        const j = jpeg(a, dec.data) catch return d.diag.note("mask-jpeg-failed", "");
        mw = @intCast(j.width);
        mh = @intCast(j.height);
        alpha = a.alloc(u8, @as(usize, mw) * mh) catch return;
        for (alpha, 0..) |*v, i| v.* = j.rgba[i * 4];
    } else return;
    if (mw == 0 or mh == 0) return;

    // Nearest mask pixel for each image pixel (the two may differ in size).
    for (0..px.height) |y| {
        const my = @min(y * mh / px.height, mh - 1);
        for (0..px.width) |x| {
            const mx = @min(x * mw / px.width, mw - 1);
            const o = (y * px.width + x) * 4 + 3;
            px.rgba[o] = @intCast(@as(u32, px.rgba[o]) * alpha[my * mw + mx] / 255);
        }
    }
}

/// A JPEG as RGBA. dkde's codec contains its decoder's crashes in a child
/// process, which Windows has no like of: there stb_image reads it.
fn jpeg(a: std.mem.Allocator, data: []const u8) imgcodec.Error!imgcodec.Decoded {
    if (@import("builtin").os.tag != .windows) return imgcodec.decodeJpeg(a, data);
    var x: c_int = 0;
    var y: c_int = 0;
    var n: c_int = 0;
    const len = std.math.cast(c_int, data.len) orelse return error.TooBig;
    const raw = stb.stbi_load_from_memory(data.ptr, len, &x, &y, &n, 4) orelse return error.Unsupported;
    defer stb.stbi_image_free(raw);
    const w: usize = @intCast(x);
    const h: usize = @intCast(y);
    return .{ .width = w, .height = h, .rgba = try a.dupe(u8, raw[0 .. w * h * 4]) };
}

/// A decoded JPEG whose colour space is calibrated or an ICC profile.
fn profiled(d: *Draw, a: std.mem.Allocator, im: display.Image, dec: imgcodec.Decoded) ?pdf.image.Pixels {
    const n: u8 = if (im.space.components() == 1) 1 else 3;
    const count = @as(usize, dec.width) * dec.height;
    const samples = a.alloc(u8, count * n) catch return null;
    for (0..count) |i| @memcpy(samples[i * n ..][0..n], dec.rgba[i * 4 ..][0..n]);
    return pdf.image.fromSamples(&d.doc.doc, a, im, samples, @intCast(dec.width), @intCast(dec.height), n) catch {
        d.diag.note("image-failed", "");
        return null;
    };
}

/// Pixels for a stream that needs a codec: JPEG through dkde's codec (stb_image
/// for what it refuses), the rest is marked with a pale box.
fn codecPixels(d: *Draw, a: std.mem.Allocator, cr: *cairo.Context, im: display.Image, k: pdf.image.Codec) ?pdf.image.Pixels {
    const doc = &d.doc.doc;
    const name = k.name;
    if (std.mem.eql(u8, name, "DCTDecode")) {
        // Four samples a pixel, whether DeviceCMYK or a profile for it.
        const four = im.space.components() == 4;
        if (!four) {
            if (jpeg(a, k.data)) |dec| {
                // A calibrated space or a profile has to see the samples: hand
                // them to the library, which also applies /Decode and masks.
                if (im.space == .icc) return profiled(d, a, im, dec);
                const base: pdf.image.Pixels = .{ .width = @intCast(dec.width), .height = @intCast(dec.height), .rgba = dec.rgba };
                return pdf.image.withMasks(doc, a, im.stream.dict, base) catch base;
            } else |_| {}
        }
        d.diag.note("jpeg-fallback-stb", "");
        if (four) {
            // A CMYK JPEG: take the four components raw and let the PDF's /Decode and colour space apply.
            var cx: c_int = 0;
            var cy: c_int = 0;
            var cn: c_int = 0;
            stb.stbi_jpeg_raw_cmyk = 1;
            const raw = stb.stbi_load_from_memory(k.data.ptr, @intCast(@min(k.data.len, std.math.maxInt(c_int))), &cx, &cy, &cn, 4);
            stb.stbi_jpeg_raw_cmyk = 0;
            const px4 = raw orelse {
                d.diag.note("image-jpeg-failed", "");
                return null;
            };
            defer stb.stbi_image_free(px4);
            const w: u32 = @intCast(cx);
            const h: u32 = @intCast(cy);
            return pdf.image.fromSamples(doc, a, im, px4[0 .. @as(usize, w) * h * 4], w, h, 4) catch {
                d.diag.note("image-failed", "");
                return null;
            };
        }
        var x: c_int = 0;
        var y: c_int = 0;
        var n: c_int = 0;
        const raw = stb.stbi_load_from_memory(k.data.ptr, @intCast(@min(k.data.len, std.math.maxInt(c_int))), &x, &y, &n, 3) orelse {
            d.diag.note("image-jpeg-failed", "");
            return null;
        };
        defer stb.stbi_image_free(raw);
        const w: u32 = @intCast(x);
        const h: u32 = @intCast(y);
        return pdf.image.fromSamples(doc, a, im, raw[0 .. @as(usize, w) * h * 3], w, h, 3) catch {
            d.diag.note("image-failed", "");
            return null;
        };
    }
    if (std.mem.eql(u8, name, "JPXDecode")) {
        if (jpxPixels(d, a, cr, im, k)) |px| return px;
    } else if (std.mem.eql(u8, name, "JBIG2Decode")) {
        if (jbig2Pixels(d, a, im, k)) |px| return px;
    } else d.diag.note("image-ccitt", "");
    // A pale box where the image goes, so the layout is still readable.
    return pale(a);
}

/// The longest side, in device pixels, the image will be drawn at: a JPEG 2000
/// scan can be decoded at a lower resolution level when it is shown smaller.
fn deviceSide(cr: *cairo.Context, im: display.Image) u32 {
    var m: cairo.Matrix = undefined;
    cr.getMatrix(&m);
    const c = cm(im.ctm);
    // The image's unit square edges, through the image matrix and then the page's.
    const ux = m.xx * c.xx + m.xy * c.yx;
    const uy = m.yx * c.xx + m.yy * c.yx;
    const vx = m.xx * c.xy + m.xy * c.yy;
    const vy = m.yx * c.xy + m.yy * c.yy;
    const side = @max(@sqrt(ux * ux + uy * uy), @sqrt(vx * vx + vy * vy));
    // Twice the size shown, so a rescaled page still looks sharp.
    return @intFromFloat(std.math.clamp(side * 2, 1, 1 << 20));
}

fn noteCodec(d: *Draw, kind: []const u8, e: codecs.Error) void {
    var buf: [48]u8 = undefined;
    const suffix = switch (e) {
        error.Unavailable => "nolib",
        error.TooBig => "too-big",
        else => "failed",
    };
    d.diag.note(std.fmt.bufPrint(&buf, "{s}-{s}", .{ kind, suffix }) catch kind, "");
}

/// A JPEG 2000 image. With a /ColorSpace in the image dictionary its samples
/// are in that space (and /Decode, masks apply as for any image); without one
/// the file's own colour data is used (7.4.9).
fn jpxPixels(d: *Draw, a: std.mem.Allocator, cr: *cairo.Context, im: display.Image, k: pdf.image.Codec) ?pdf.image.Pixels {
    const doc = &d.doc.doc;
    const dict = im.stream.dict;
    const has_space = doc.get(dict, "ColorSpace") != null or doc.get(dict, "CS") != null;
    const raw = has_space and im.space == .indexed;
    const j = codecs.decodeJpx(a, k.data, raw, if (raw) 0 else deviceSide(cr, im)) catch |e| {
        noteCodec(d, "image-jpx", e);
        return null;
    };
    const colour: usize = j.channels - @intFromBool(j.alpha);

    if (has_space and !im.is_mask and im.space.components() == colour) {
        // Samples in the dictionary's space: drop the alpha channel (if any)
        // and let the library apply the space, /Decode and masks.
        const samples = if (!j.alpha) j.samples else blk: {
            const out = a.alloc(u8, @as(usize, j.width) * j.height * colour) catch return null;
            for (0..@as(usize, j.width) * j.height) |i| @memcpy(out[i * colour ..][0..colour], j.samples[i * j.channels ..][0..colour]);
            break :blk out;
        };
        var px = pdf.image.fromSamples(doc, a, im, samples, j.width, j.height, @intCast(colour)) catch {
            d.diag.note("image-failed", "");
            return null;
        };
        if (j.alpha and doc.get(dict, "SMask") == null) {
            for (0..@as(usize, j.width) * j.height) |i| px.rgba[i * 4 + 3] = j.samples[i * j.channels + colour];
        }
        return px;
    }

    // The file's own colours.
    const n = @as(usize, j.width) * j.height;
    const rgba = a.alloc(u8, n * 4) catch return null;
    for (0..n) |i| {
        const s = j.samples[i * j.channels ..][0..j.channels];
        const o = rgba[i * 4 ..][0..4];
        switch (j.space) {
            .gray, .other => @memset(o[0..3], s[0]),
            .rgb => @memcpy(o[0..3], s[0..3]),
            .cmyk => {
                const kk: u32 = 255 - @as(u32, s[3]);
                o[0] = @intCast((255 - @as(u32, s[0])) * kk / 255);
                o[1] = @intCast((255 - @as(u32, s[1])) * kk / 255);
                o[2] = @intCast((255 - @as(u32, s[2])) * kk / 255);
            },
        }
        o[3] = if (j.alpha) s[colour] else 255;
    }
    const base: pdf.image.Pixels = .{ .width = j.width, .height = j.height, .rgba = rgba };
    return pdf.image.withMasks(doc, a, dict, base) catch base;
}

/// A JBIG2 image: 1 bit per pixel where the codec's 1 is black, so the PDF
/// sample (0 = black in DeviceGray, "paint" in a stencil) is the inverse.
fn jbig2Pixels(d: *Draw, a: std.mem.Allocator, im: display.Image, k: pdf.image.Codec) ?pdf.image.Pixels {
    const doc = &d.doc.doc;
    const globals: ?[]const u8 = blk: {
        const g = doc.get(k.parms, "JBIG2Globals") orelse break :blk null;
        if (g != .stream) break :blk null;
        const dec = doc.decodeStreamIn(a, g.stream) catch break :blk null;
        break :blk dec.data;
    };
    const bm = codecs.decodeJbig2(a, k.data, globals) catch |e| {
        noteCodec(d, "image-jbig2", e);
        return null;
    };
    const w: usize = bm.width;
    const h: usize = bm.height;
    const black = struct {
        fn at(b: codecs.Bitmap, x: usize, y: usize) bool {
            return (b.bits[y * b.stride + x / 8] >> @intCast(7 - x % 8)) & 1 != 0;
        }
    }.at;

    if (im.is_mask) {
        // A stencil: paint the fill colour where the codec's bit is black
        // (/Decode [1 0] swaps that).
        const invert = if (doc.getArray(im.stream.dict, "Decode")) |arr|
            arr.len >= 2 and (doc.resolve(arr[0]).asNum() orelse 0) > (doc.resolve(arr[1]).asNum() orelse 1)
        else
            false;
        const rgb = switch (im.fill) {
            .color => |c| c,
            else => pdf.color.Rgb.black,
        };
        const rgba = a.alloc(u8, w * h * 4) catch return null;
        for (0..h) |y| for (0..w) |x| {
            const o = rgba[(y * w + x) * 4 ..][0..4];
            o[0] = @intFromFloat(rgb.r * 255 + 0.5);
            o[1] = @intFromFloat(rgb.g * 255 + 0.5);
            o[2] = @intFromFloat(rgb.b * 255 + 0.5);
            o[3] = if (black(bm, x, y) != invert) 255 else 0;
        };
        return .{ .width = bm.width, .height = bm.height, .rgba = rgba };
    }

    // An image: 8-bit gray samples, 0 where the codec says black.
    const samples = a.alloc(u8, w * h) catch return null;
    for (0..h) |y| for (0..w) |x| {
        samples[y * w + x] = if (black(bm, x, y)) 0 else 255;
    };
    return pdf.image.fromSamples(doc, a, im, samples, bm.width, bm.height, 1) catch {
        d.diag.note("image-failed", "");
        return null;
    };
}

/// A 1x1 light grey pixel, stretched over the image's place.
fn pale(a: std.mem.Allocator) ?pdf.image.Pixels {
    const px = a.alloc(u8, 4) catch return null;
    @memcpy(px, &[4]u8{ 217, 217, 217, 255 });
    return .{ .width = 1, .height = 1, .rgba = px };
}

fn paintPixels(d: *Draw, cr: *cairo.Context, im: display.Image, px: pdf.image.Pixels) void {
    const w: usize = px.width;
    const h: usize = px.height;
    if (w == 0 or h == 0) return;
    // Cairo wants premultiplied ARGB32 in native byte order.
    const argb = d.gpa.alloc(u32, w * h) catch return d.diag.note("image-failed", "");
    defer d.gpa.free(argb);
    for (0..w * h) |i| {
        const r: u32 = px.rgba[i * 4];
        const g: u32 = px.rgba[i * 4 + 1];
        const b: u32 = px.rgba[i * 4 + 2];
        const al: u32 = px.rgba[i * 4 + 3];
        argb[i] = (al << 24) | (((r * al + 127) / 255) << 16) | (((g * al + 127) / 255) << 8) | ((b * al + 127) / 255);
    }
    const surface = cairo.Surface.imageCreateForData(@ptrCast(argb.ptr), .argb32, @intCast(w), @intCast(h), @intCast(w * 4));
    defer surface.destroy();
    surface.markDirty();
    cr.save();
    defer cr.restore();
    var m = cm(im.ctm);
    cr.transform(&m);
    // Image space is the unit square with y up; the image's first row is its top.
    cr.translate(0, 1);
    cr.scale(1.0 / @as(f64, @floatFromInt(w)), -1.0 / @as(f64, @floatFromInt(h)));
    cr.setSourceSurface(surface, 0, 0);
    // Smoothing must not fade the edges into transparency: repeat the edge pixels, then clip to the image.
    // Enlarged two times or more, keep the pixels crisp (small bitmaps, barcodes); otherwise smooth.
    const dm = im.ctm.mul(d.device);
    const px_w = @sqrt(dm.a * dm.a + dm.b * dm.b) / @as(f64, @floatFromInt(w));
    const px_h = @sqrt(dm.c * dm.c + dm.d * dm.d) / @as(f64, @floatFromInt(h));
    cr.getSource().setFilter(if (px_w >= 2 and px_h >= 2) .nearest else .good);
    cr.getSource().setExtend(.pad);
    cr.rectangle(0, 0, @floatFromInt(w), @floatFromInt(h));
    cr.clip();
    cr.setOperator(operatorOf(im.blend));
    cr.paintWithAlpha(im.alpha);
}

// ---- pages --------------------------------------------------------------------------------

/// The text of page `index` (0-based) in reading order, allocated from `allocator`.
pub fn pageText(allocator: std.mem.Allocator, doc: *Document, index: usize) (Error || error{Unreadable})![]u8 {
    const page = pdf.pages.page(&doc.doc, doc.pages, index) orelse return error.NoSuchPage;
    var dl = doc.renderer.render(allocator, page) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    };
    defer dl.deinit();
    return pdf.text.extract(allocator, &dl, .reading) catch error.OutOfMemory;
}

/// Draws page `index` (0-based) onto `cr`, scaled by `scale` device pixels per
/// PDF point, with the page's top-left at the origin of `cr`. What could not
/// be drawn is recorded in `diag`.
/// Records what the library says a page uses that it left out or only
/// approximated, one `omit-...` event each. JBIG2 is not one of ours: the
/// library cannot decode it, this renderer can, and reports its own failures.
fn noteOmissions(omissions: display.Omissions, diag: *Diag) void {
    inline for (@typeInfo(display.Omissions).@"struct".field_names) |name| {
        if (@TypeOf(@field(omissions, name)) == bool and !comptime std.mem.eql(u8, name, "jbig2")) {
            if (@field(omissions, name)) diag.note("omit-" ++ name, "");
        }
    }
    diag.incomplete = omissions.contentMissing();
}

pub const Options = struct {
    /// Draw what is on top of the page: highlights, notes, stamps and the
    /// contents of form fields. Off for a viewer that draws these itself.
    annotations: bool = true,
};

pub fn renderPage(allocator: std.mem.Allocator, doc: *Document, index: usize, cr: *cairo.Context, scale: f64, diag: *Diag) Error!void {
    return renderPageWith(allocator, doc, index, cr, scale, diag, .{});
}

pub fn renderPageWith(allocator: std.mem.Allocator, doc: *Document, index: usize, cr: *cairo.Context, scale: f64, diag: *Diag, options: Options) Error!void {
    var page = pdf.pages.page(&doc.doc, doc.pages, index) orelse return error.NoSuchPage;
    // The library draws whatever the page lists: without them, hand it the
    // page without its list.
    var kept: std.ArrayList(std.meta.Child(@TypeOf(page.dict.entries))) = .empty;
    defer kept.deinit(allocator);
    if (!options.annotations) {
        for (page.dict.entries) |entry| {
            if (!std.mem.eql(u8, entry.key, "Annots")) try kept.append(allocator, entry);
        }
        page.dict = .{ .entries = kept.items };
    }
    diag.page = index;
    diag.incomplete = false;
    var dl = doc.renderer.render(allocator, page) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LimitExceeded => return diag.note("page-too-complex", ""),
        else => return diag.note("page-content-unreadable", @errorName(e)),
    };
    defer dl.deinit();
    noteOmissions(dl.omissions, diag);

    cr.save();
    defer cr.restore();
    cr.scale(scale, scale);
    var base = cm(dl.base);
    cr.transform(&base);
    cr.setSourceRgb(0, 0, 0);
    cr.setLineWidth(1);
    var work: Work = .{};
    // The caller's own transform included: patterns and layers are placed by it.
    var d: Draw = .{ .doc = doc, .gpa = allocator, .diag = diag, .scale = scale, .device = deviceMatrix(cr), .work = &work };
    drawCommands(&d, cr, dl.commands);
}

// ---- tests ------------------------------------------------------------------------------------

const TestObj = struct { dict: []const u8, stream: ?[]const u8 = null };

/// A one-page PDF (page 200x100 points) with a correct cross-reference table.
/// Objects 1 to 5 are the catalog, page tree, page, content and Helvetica (/F1);
/// `extra` become objects 6 and up. `resources` is the inside of /Resources.
fn buildPdf(a: std.mem.Allocator, content: []const u8, resources: []const u8, rotate: i32, extra: []const TestObj) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(a);
    try out.appendSlice(a, "%PDF-1.4\n");
    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(a);
    try page.print(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Rotate {d} /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> {s} >> >>", .{ rotate, resources });
    const base = [_]TestObj{
        .{ .dict = "<< /Type /Catalog /Pages 2 0 R >>" },
        .{ .dict = "<< /Type /Pages /Kids [3 0 R] /Count 1 >>" },
        .{ .dict = page.items },
        .{ .dict = "", .stream = content },
        .{ .dict = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>" },
    };
    const all = try a.alloc(TestObj, base.len + extra.len);
    defer a.free(all);
    @memcpy(all[0..base.len], &base);
    @memcpy(all[base.len..], extra);
    for (all, 0..) |o, i| {
        try offsets.append(a, out.items.len);
        if (o.stream) |data| {
            // The dict text (if any) is the inside of << >> besides /Length.
            try out.print(a, "{d} 0 obj\n<< {s} /Length {d} >>\nstream\n", .{ i + 1, o.dict, data.len });
            try out.appendSlice(a, data);
            try out.appendSlice(a, "\nendstream\nendobj\n");
        } else try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, o.dict });
    }
    const xref = out.items.len;
    try out.print(a, "xref\n0 {d}\n0000000000 65535 f \n", .{all.len + 1});
    for (offsets.items) |o| try out.print(a, "{d:0>10} 00000 n \n", .{o});
    try out.print(a, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ all.len + 1, xref });
    return out.toOwnedSlice(a);
}

/// Renders page 1 of `bytes` at 2x and returns the image; the caller destroys it.
fn renderTest(a: std.mem.Allocator, bytes: []const u8, diag: *Diag, w: c_int, h: c_int) !*cairo.Surface {
    const doc = try Document.openFromMemory(a, bytes);
    defer doc.close();
    const surface = cairo.Surface.imageCreate(.argb32, w, h);
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    cr.setSourceRgb(1, 1, 1);
    cr.paint();
    try renderPage(a, doc, 0, cr, 2.0, diag);
    surface.flush();
    return surface;
}

fn savePng(surface: *cairo.Surface, name: [:0]const u8) void {
    // DKDE_PDF_TEST_DIR=/some/dir keeps the images of the tests, to look at.
    const dir = std.c.getenv("DKDE_PDF_TEST_DIR") orelse return;
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}.png", .{ std.mem.span(dir), name }, 0) catch return;
    _ = surface.writeToPng(path);
}

fn pixel(surface: *cairo.Surface, x: usize, y: usize) [3]u8 {
    const data = surface.imageGetData().?;
    const stride: usize = @intCast(surface.imageGetStride());
    const o = y * stride + x * 4; // BGRA
    return .{ data[o + 2], data[o + 1], data[o] };
}

/// A 1x1 JPEG, to test DCTDecode.
const tiny_jpeg_b64 = "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA=";

test "paths, colours and text are drawn" {
    const a = std.testing.allocator;
    const bytes = try buildPdf(a,
        \\1 0 0 rg 10 10 60 40 re f
        \\0 0 1 RG 4 w 100 20 m 150 80 l S
        \\0 0.6 0 rg 120 10 m 190 10 l 190 40 l h f
        \\BT /F1 18 Tf 1 0 0 1 10 70 Tm 0 g (Hello PDF) Tj ET
    , "", 0, &.{});
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "paths");
    try std.testing.expectEqual(@as(u32, 0), diag.total());
    // The red rectangle: page (10..70, 10..50) at scale 2 from the top of a 200-high surface.
    const red = pixel(surface, 60, 150);
    try std.testing.expect(red[0] > 200 and red[1] < 60 and red[2] < 60);
    const white = pixel(surface, 300, 20);
    try std.testing.expect(white[0] > 240 and white[1] > 240 and white[2] > 240);
}

test "a line of width 0 is drawn, one pixel wide" {
    const a = std.testing.allocator;
    const bytes = try buildPdf(a, "0 w 10 50.25 m 190 50.25 l S", "", 0, &.{});
    defer a.free(bytes);
    var diag: Diag = .init(a);
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    // Page y 50.25 at scale 2 is the middle of surface row 99.
    try std.testing.expect(pixel(surface, 200, 99)[0] < 100);
    try std.testing.expectEqual(@as(u8, 255), pixel(surface, 200, 97)[0]);
}

test "content the library leaves out is reported" {
    const a = std.testing.allocator;
    // A mesh shading with none of its data, which cannot be read.
    const bytes = try buildPdf(a, "q /S1 sh Q", "/Shading << /S1 6 0 R >>", 0, &.{
        .{ .dict = "<< /ShadingType 7 /ColorSpace /DeviceGray >>" },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    try std.testing.expect(diag.incomplete);
    try std.testing.expectEqual(@as(?u32, 1), diag.counts.get("omit-shading"));

    const plain = try buildPdf(a, "10 10 60 40 re f", "", 0, &.{});
    defer a.free(plain);
    const second = try renderTest(a, plain, &diag, 400, 200);
    defer second.destroy();
    try std.testing.expect(!diag.incomplete);
}

test "inline images are drawn, with their abbreviated keys" {
    const a = std.testing.allocator;
    // A 2x1 RGB inline image (red, blue) and a 1-bit stencil painted in green; the page is 200x100 at scale 2.
    const bytes = try buildPdf(a, "q 40 0 0 20 10 60 cm\nBI /W 2 /H 1 /CS /RGB /BPC 8 ID \xFF\x00\x00\x00\x00\xFF EI Q\n" ++
        "0 0.6 0 rg q 30 0 0 20 100 60 cm\nBI /IM true /W 1 /H 1 /BPC 1 ID \x00 EI Q\n" ++
        "0 0 0 rg 10 10 20 20 re f", "", 0, &.{});
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "inline-images");
    try std.testing.expectEqual(@as(u32, 0), diag.total());
    // Page y 60..80 is surface rows 40..80 (scale 2, page 100 high: y = 200 - 2*70).
    const red = pixel(surface, 30, 60);
    const blue = pixel(surface, 70, 60);
    try std.testing.expect(red[0] > 200 and red[1] < 60 and red[2] < 60);
    try std.testing.expect(blue[2] > 200 and blue[0] < 60);
    const green = pixel(surface, 230, 60);
    try std.testing.expect(green[1] > 100 and green[0] < 60);
}

test "images, forms, transparency and rotation" {
    const a = std.testing.allocator;
    // A 2x2 RGB image: red, green / blue, white.
    const rgb = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 };
    const bytes = try buildPdf(a,
        \\q 60 0 0 40 10 50 cm /Im1 Do Q
        \\q 1 0 0 1 100 10 cm /Fm1 Do Q
        \\/GS1 gs 0 0 1 rg 20 5 50 30 re f
        \\BT /F1 12 Tf 1 0 0 1 10 90 Tm (top) Tj ET
    , "/XObject << /Im1 6 0 R /Fm1 7 0 R >> /ExtGState << /GS1 << /ca 0.5 >> >>", 90, &.{
        .{ .dict = "/Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8", .stream = &rgb },
        .{ .dict = "/Type /XObject /Subtype /Form /BBox [0 0 40 40] /Matrix [1 0 0 1 0 0]", .stream = "0.9 0.5 0 rg 0 0 40 40 re f 0 g 5 5 10 10 re f" },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    // Rotated 90 degrees the page is 100 wide and 200 tall.
    const surface = try renderTest(a, bytes, &diag, 200, 400);
    defer surface.destroy();
    savePng(surface, "image-form-rotate");
    try std.testing.expectEqual(@as(u32, 0), diag.total());
}

test "gradients and tiling patterns are drawn" {
    const a = std.testing.allocator;
    const bytes = try buildPdf(a,
        \\/Pattern cs /P1 scn 10 10 80 80 re f
        \\/Pattern cs /P2 scn 110 10 80 80 re f
    , "/Pattern << /P1 6 0 R /P2 7 0 R >>", 0, &.{
        .{ .dict = "<< /PatternType 2 /Shading << /ShadingType 2 /ColorSpace /DeviceRGB /Coords [10 0 90 0] /Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 1 >> >> >>" },
        .{ .dict = "/PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 20 20] /XStep 20 /YStep 20 /Resources << >>", .stream = "0 0.6 0 rg 0 0 10 10 re f 10 10 10 10 re f" },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "patterns");
    try std.testing.expectEqual(@as(u32, 0), diag.total());
    // The gradient runs from red (left) to blue (right).
    const left = pixel(surface, 24, 100);
    const right = pixel(surface, 170, 100);
    try std.testing.expect(left[0] > right[0] and right[2] > left[2]);
    // The tiling pattern has green cells and white gaps: both occur in a row.
    var green: usize = 0;
    var blank: usize = 0;
    for (230..380) |x| {
        const p = pixel(surface, x, 100);
        if (p[1] > 100 and p[0] < 80) green += 1;
        if (p[0] > 230 and p[1] > 230 and p[2] > 230) blank += 1;
    }
    try std.testing.expect(green > 20 and blank > 20);
}

test "a JPEG image is decoded, and an image that cannot be decoded is counted" {
    const a = std.testing.allocator;
    var tiny_jpeg: [134]u8 = undefined;
    try std.base64.standard.Decoder.decode(&tiny_jpeg, tiny_jpeg_b64);
    const bytes = try buildPdf(a,
        \\q 80 0 0 40 10 10 cm /Im1 Do Q
        \\q 80 0 0 40 100 10 cm /Im2 Do Q
    , "/XObject << /Im1 6 0 R /Im2 7 0 R >>", 0, &.{
        .{ .dict = "/Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode", .stream = &tiny_jpeg },
        .{ .dict = "/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode", .stream = "x" },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "jpeg-and-unsupported");
    // Not real JBIG2 data: since pdf-zig 0.9.0 it decodes most JBIG2 itself and
    // calls damaged data a bad image ("image-failed"); what it hands on is
    // counted by jbig2dec's outcome, or as "no library" where that is missing.
    const failed = diag.counts.get("image-jbig2-failed") orelse 0;
    const nolib = diag.counts.get("image-jbig2-nolib") orelse 0;
    const bad = diag.counts.get("image-failed") orelse 0;
    try std.testing.expectEqual(@as(u32, 1), failed + nolib + bad);
}

test "a JPEG in a calibrated space is converted" {
    const a = std.testing.allocator;
    // A whole 8x8 gray picture: `tiny_jpeg_b64` is refused by the usual decoder and
    // left to the fallback, which neither converts it nor reads it the same way twice.
    var gray_jpeg: [331]u8 = undefined;
    try std.base64.standard.Decoder.decode(&gray_jpeg, "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAIBAQEBAQIBAQECAgICAgQDAgICAgUEBAMEBgUGBgYFBgYGBwkIBgcJBwYGCAsICQoKCgoKBggLDAsKDAkKCgr/wAALCAAIAAgBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/ACv/2Q==");
    const bytes = try buildPdf(a,
        \\q 80 0 0 40 10 10 cm /Im1 Do Q
        \\q 80 0 0 40 100 10 cm /Im2 Do Q
    , "/XObject << /Im1 6 0 R /Im2 7 0 R >>", 0, &.{
        .{ .dict = "/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode", .stream = &gray_jpeg },
        .{ .dict = "/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace [/CalGray << /WhitePoint [0.9505 1 1.089] /Gamma 1 >>] /BitsPerComponent 8 /Filter /DCTDecode", .stream = &gray_jpeg },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    // The same sample, taken as linear light, comes out lighter on the screen.
    const plain = pixel(surface, 100, 140)[0];
    const calibrated = pixel(surface, 280, 140)[0];
    try std.testing.expect(plain > 20 and plain < 235);
    try std.testing.expect(calibrated > plain + 20);
}

test "an object with no usable matrix is skipped, and the rest of the page is drawn" {
    const a = std.testing.allocator;
    const bytes = try buildPdf(a, "q 0 0 0 0 0 0 cm 0 0 10 10 re f Q 0 Tz 1 0 0 rg 10 10 50 50 re f", "", 0, &.{});
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    const p = pixel(surface, 70, 130);
    try std.testing.expect(p[0] > 200 and p[1] < 60 and p[2] < 60);
}

test "a pattern that paints itself many times does not take forever" {
    const a = std.testing.allocator;
    var cell: std.ArrayList(u8) = .empty;
    defer cell.deinit(a);
    try cell.appendSlice(a, "/Pattern cs /P1 scn ");
    for (0..40) |_| try cell.appendSlice(a, "0 0 10 10 re f ");
    const bytes = try buildPdf(a, "/Pattern cs /P1 scn 0 0 200 100 re f", "/Pattern << /P1 6 0 R >>", 0, &.{
        .{ .dict = "/PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 20 20] /XStep 20 /YStep 20 /Resources << /Pattern << /P1 6 0 R >> >>", .stream = cell.items },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    surface.destroy();
}

test {
    _ = @import("diag.zig");
    _ = @import("cff.zig");
    _ = @import("type1.zig");
}

test "a ligature is drawn with its own glyph, not its first letter" {
    const a = std.testing.allocator;
    var t: type1.Font = .{};
    defer t.by_name.deinit(a);
    defer t.unicode.deinit(a);
    try t.by_name.put(a, "f", 1);
    try t.by_name.put(a, "fi", 2);
    try t.unicode.put(a, 'f', 1);
    try t.unicode.put(a, 0xFB01, 2);
    t.encoding[3] = 2;
    var names: [256]?[]const u8 = @splat(null);
    names[2] = "fi";
    const g: display.Glyph = .{ .code = 2, .cid = 2, .x = 0, .advance = 0.5, .text = "fi" };
    // By name, then (with no name) by the ligature's code point.
    try std.testing.expectEqual(@as(?u16, 2), glyphFor(&.{ .names = &names }, .{ .t1 = t }, g));
    try std.testing.expectEqual(@as(?u16, 2), glyphFor(&.{}, .{ .t1 = t }, g));
    // Several letters with no code point of their own: the font's encoding, or nothing.
    var other = g;
    other.text = "Th";
    try std.testing.expectEqual(@as(?u16, null), glyphFor(&.{}, .{ .t1 = t }, other));
    other.code = 3;
    try std.testing.expectEqual(@as(?u16, 2), glyphFor(&.{}, .{ .t1 = t }, other));
}

test "a device or a folder is not read as a file" {
    try std.testing.expectError(error.FileUnreadable, Document.open(std.testing.allocator, "/dev/zero"));
    try std.testing.expectError(error.FileUnreadable, Document.open(std.testing.allocator, "/"));
}

test {
    _ = codecs;
}

test "annotations are drawn, and can be left out" {
    const a = std.testing.allocator;
    // A red square and a yellow highlight, neither with a stored appearance.
    const bytes = try buildPdf(a, "", ">> /Annots [6 0 R 7 0 R] /X <<", 0, &.{
        .{ .dict = "<< /Type /Annot /Subtype /Square /Rect [20 20 80 80] /C [1 0 0] /IC [1 0 0] >>" },
        .{ .dict = "<< /Type /Annot /Subtype /Highlight /Rect [100 40 180 60] /QuadPoints [100 60 180 60 100 40 180 40] /C [1 1 0] >>" },
    });
    defer a.free(bytes);
    for ([_]bool{ true, false }) |annotations| {
        var diag = Diag.init(a);
        defer diag.deinit();
        const doc = try Document.openFromMemory(a, bytes);
        defer doc.close();
        const surface = cairo.Surface.imageCreate(.argb32, 400, 200);
        defer surface.destroy();
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        cr.setSourceRgb(1, 1, 1);
        cr.paint();
        try renderPageWith(a, doc, 0, cr, 2.0, &diag, .{ .annotations = annotations });
        surface.flush();
        const white = [3]u8{ 255, 255, 255 };
        if (annotations) {
            try std.testing.expectEqual([3]u8{ 255, 0, 0 }, pixel(surface, 100, 100));
            try std.testing.expectEqual([3]u8{ 255, 255, 0 }, pixel(surface, 280, 100));
        } else {
            try std.testing.expectEqual(white, pixel(surface, 100, 100));
            try std.testing.expectEqual(white, pixel(surface, 280, 100));
        }
    }
}

test "a mesh shading is filled with the colours of its corners" {
    const a = std.testing.allocator;
    // Two triangles that together cover the page: red at the left, blue at the right.
    const bytes = try buildPdf(a, "/S1 sh", "/Shading << /S1 6 0 R >>", 0, &.{
        .{
            .dict = "/ShadingType 4 /ColorSpace /DeviceRGB /BitsPerFlag 8 /BitsPerCoordinate 8 /BitsPerComponent 8 /Decode [0 200 0 100 0 1 0 1 0 1] /Filter /ASCIIHexDecode",
            .stream = "00 0000 FF0000 00 FF00 0000FF 00 00FF FF0000 01 FFFF 0000FF>",
        },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "mesh");
    try std.testing.expectEqual(@as(u32, 0), diag.total());
    const left = pixel(surface, 10, 100);
    const right = pixel(surface, 389, 100);
    try std.testing.expect(left[0] > 230 and left[2] < 30);
    try std.testing.expect(right[0] < 30 and right[2] > 230);
    // No seam where the two triangles meet, along the diagonal.
    for (1..199) |y| {
        const p = pixel(surface, 400 - 2 * y, y);
        try std.testing.expect(p[1] < 10);
    }
}

test "a transparency group is painted once, with its alpha" {
    const a = std.testing.allocator;
    // Two black squares that overlap, in a group painted at half strength.
    const bytes = try buildPdf(a, "/G gs /X Do", "/ExtGState << /G << /ca 0.5 >> >> /XObject << /X 6 0 R >>", 0, &.{
        .{ .dict = "/Type /XObject /Subtype /Form /BBox [0 0 200 100] /Group << /S /Transparency >>", .stream = "0 g 10 10 60 60 re f 40 10 60 60 re f" },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "group");
    const once = pixel(surface, 40, 120);
    const both = pixel(surface, 100, 120);
    try std.testing.expect(once[0] > 115 and once[0] < 140);
    try std.testing.expectEqual(once[0], both[0]);
    try std.testing.expect(pixel(surface, 300, 120)[0] > 250);
}

test "a soft mask hides what is under its black parts" {
    const a = std.testing.allocator;
    // The mask is white over the left half of the page and black (its backdrop) elsewhere.
    const bytes = try buildPdf(a, "/G gs 0 g 0 0 200 100 re f", "/ExtGState << /G << /SMask << /S /Luminosity /G 6 0 R >> >> >>", 0, &.{
        .{ .dict = "/Type /XObject /Subtype /Form /BBox [0 0 200 100] /Group << /S /Transparency /CS /DeviceGray >>", .stream = "1 g 0 0 100 100 re f" },
    });
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "softmask");
    try std.testing.expect(pixel(surface, 100, 100)[0] < 10);
    try std.testing.expect(pixel(surface, 300, 100)[0] > 245);
}

test "text can clip what is painted after it" {
    // The page's font is not embedded, so the canvas needs one handed to it.
    if (@hasDecl(cairo, "font_loader")) {
        const Loader = struct {
            var data: ?[]const u8 = null;
            fn load(_: cairo.FontFamily, _: bool, _: bool) ?[]const u8 {
                return data;
            }
        };
        const io = std.Io.Threaded.global_single_threaded.io();
        Loader.data = std.Io.Dir.cwd().readFileAlloc(io, "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", std.testing.allocator, .limited(1 << 24)) catch return error.SkipZigTest;
        cairo.font_loader = Loader.load;
        defer {
            cairo.font_loader = null;
            std.testing.allocator.free(Loader.data.?);
        }
        return textClips();
    }
    return textClips();
}

fn textClips() !void {
    const a = std.testing.allocator;
    const bytes = try buildPdf(a, "BT /F1 90 Tf 7 Tr 10 20 Td (H) Tj ET 0 g 0 0 200 100 re f", "", 0, &.{});
    defer a.free(bytes);
    var diag = Diag.init(a);
    diag.verbose = false;
    defer diag.deinit();
    const surface = try renderTest(a, bytes, &diag, 400, 200);
    defer surface.destroy();
    savePng(surface, "textclip");
    var inked: usize = 0;
    for (0..200) |y| for (0..140) |x| {
        if (pixel(surface, x, y)[0] < 100) inked += 1;
    };
    // Ink in the letter's shape, not all over its box; nothing beyond it.
    try std.testing.expect(inked > 800 and inked < 140 * 200 / 2);
    try std.testing.expect(pixel(surface, 300, 100)[0] > 250);
}
