// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The part of cairo that render.zig uses, without cairo: for the Windows PDF
//! viewer. The names and meanings are cairo's, so the renderer is the same
//! code on both systems; build.zig decides which of the two it gets.
//!
//! z2d only turns paths into coverage (how much of each pixel a shape covers).
//! Everything else is here: clipping (a coverage mask kept with the state),
//! sources (a colour, a gradient, an image), alpha and the PDF blend modes.
//! Pixels are premultiplied ARGB in a u32, as cairo's ARGB32 and as a 32-bit
//! Windows bitmap.
//!
//! Errors are not reported: what cannot be drawn (no memory, a shape z2d
//! refuses) is left out, as cairo leaves out what it cannot draw.

const std = @import("std");
const z2d = @import("z2d");
const truetype = @import("truetype");

const gpa = std.heap.smp_allocator;

// ---- fonts for text with no embedded program -------------------------------------------------

pub const FontFamily = enum { sans, serif, mono };

/// Set by the program: the bytes of a TrueType font of this kind, which must
/// stay valid. Without it (or with null) such text is not drawn.
pub var font_loader: ?*const fn (family: FontFamily, bold: bool, italic: bool) ?[]const u8 = null;

// ---- the matrix ------------------------------------------------------------------------------

/// x' = xx*x + xy*y + x0, y' = yx*x + yy*y + y0.
pub const Matrix = extern struct {
    xx: f64,
    yx: f64,
    xy: f64,
    yy: f64,
    x0: f64,
    y0: f64,

    pub const identity: Matrix = .{ .xx = 1, .yx = 0, .xy = 0, .yy = 1, .x0 = 0, .y0 = 0 };

    pub fn init(self: *Matrix, xx: f64, yx: f64, xy: f64, yy: f64, x0: f64, y0: f64) void {
        self.* = .{ .xx = xx, .yx = yx, .xy = xy, .yy = yy, .x0 = x0, .y0 = y0 };
    }

    fn apply(m: Matrix, x: f64, y: f64) [2]f64 {
        return .{ m.xx * x + m.xy * y + m.x0, m.yx * x + m.yy * y + m.y0 };
    }

    /// First `a`, then `b`.
    fn then(a: Matrix, b: Matrix) Matrix {
        return .{
            .xx = b.xx * a.xx + b.xy * a.yx,
            .yx = b.yx * a.xx + b.yy * a.yx,
            .xy = b.xx * a.xy + b.xy * a.yy,
            .yy = b.yx * a.xy + b.yy * a.yy,
            .x0 = b.xx * a.x0 + b.xy * a.y0 + b.x0,
            .y0 = b.yx * a.x0 + b.yy * a.y0 + b.y0,
        };
    }

    fn inverse(m: Matrix) ?Matrix {
        const det = m.xx * m.yy - m.xy * m.yx;
        if (det == 0 or !std.math.isFinite(det)) return null;
        return .{
            .xx = m.yy / det,
            .yx = -m.yx / det,
            .xy = -m.xy / det,
            .yy = m.xx / det,
            .x0 = (m.xy * m.y0 - m.yy * m.x0) / det,
            .y0 = (m.yx * m.x0 - m.xx * m.y0) / det,
        };
    }
};

// ---- surfaces --------------------------------------------------------------------------------

pub const Format = enum { argb32 };

pub const Surface = struct {
    pixels: []u32,
    w: usize,
    h: usize,
    owned: bool,
    refs: u32 = 1,

    var empty_pixels: [0]u32 = .{};
    var nothing: Surface = .{ .pixels = &empty_pixels, .w = 0, .h = 0, .owned = false };

    /// A transparent image. One with no size when there is no memory for it.
    pub fn imageCreate(_: Format, width: c_int, height: c_int) *Surface {
        if (width <= 0 or height <= 0 or width > 32767 or height > 32767) return &nothing;
        const w: usize = @intCast(width);
        const h: usize = @intCast(height);
        const s = gpa.create(Surface) catch return &nothing;
        const pixels = gpa.alloc(u32, w * h) catch {
            gpa.destroy(s);
            return &nothing;
        };
        @memset(pixels, 0);
        s.* = .{ .pixels = pixels, .w = w, .h = h, .owned = true };
        return s;
    }

    /// Over pixels the caller keeps for as long as the surface is used.
    /// `stride` must be `width * 4`.
    pub fn imageCreateForData(data: [*]u8, _: Format, width: c_int, height: c_int, stride: c_int) *Surface {
        if (width <= 0 or height <= 0 or stride != @as(i64, width) * 4) return &nothing;
        const w: usize = @intCast(width);
        const h: usize = @intCast(height);
        const s = gpa.create(Surface) catch return &nothing;
        const pixels: [*]u32 = @ptrCast(@alignCast(data));
        s.* = .{ .pixels = pixels[0 .. w * h], .w = w, .h = h, .owned = false };
        return s;
    }

    fn reference(self: *Surface) *Surface {
        if (self != &nothing) self.refs += 1;
        return self;
    }

    pub fn destroy(self: *Surface) void {
        if (self == &nothing) return;
        self.refs -= 1;
        if (self.refs > 0) return;
        if (self.owned) gpa.free(self.pixels);
        gpa.destroy(self);
    }

    /// Pixels are pixels here: there is no device scale to set.
    pub fn setDeviceScale(_: *Surface, _: f64, _: f64) void {}

    pub fn getDeviceScale(_: *Surface, x: *f64, y: *f64) void {
        x.* = 1;
        y.* = 1;
    }

    pub fn flush(_: *Surface) void {}
    pub fn markDirty(_: *Surface) void {}

    pub fn imageGetData(self: *Surface) ?[*]u8 {
        return if (self.pixels.len == 0) null else @ptrCast(self.pixels.ptr);
    }

    pub fn imageGetStride(self: *Surface) c_int {
        return @intCast(self.w * 4);
    }

    /// Not offered (only the renderer's tests ask, to keep a picture to look at).
    pub fn writeToPng(_: *Surface, _: [*:0]const u8) c_int {
        return 0;
    }
};

// ---- patterns --------------------------------------------------------------------------------

pub const Extend = enum { none, repeat, reflect, pad };
pub const Filter = enum { fast, good, best, nearest, bilinear };

const Stop = struct { offset: f64, rgba: [4]f64 };

pub const Pattern = struct {
    kind: union(enum) {
        linear: [4]f64,
        radial: [6]f64,
        image: *Surface,
    },
    stops: std.ArrayList(Stop) = .empty,
    extend: Extend = .pad,
    filter: Filter = .good,
    refs: u32 = 1,

    var nothing: Pattern = .{ .kind = .{ .linear = .{ 0, 0, 0, 0 } } };

    fn new(value: Pattern) *Pattern {
        const p = gpa.create(Pattern) catch return &nothing;
        p.* = value;
        return p;
    }

    pub fn linearCreate(x0: f64, y0: f64, x1: f64, y1: f64) *Pattern {
        return new(.{ .kind = .{ .linear = .{ x0, y0, x1, y1 } } });
    }

    pub fn radialCreate(x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64) *Pattern {
        return new(.{ .kind = .{ .radial = .{ x0, y0, r0, x1, y1, r1 } } });
    }

    pub fn surfaceCreate(surface: *Surface) *Pattern {
        const p = new(.{ .kind = .{ .image = surface }, .extend = .none });
        if (p != &nothing) _ = surface.reference();
        return p;
    }

    fn reference(self: *Pattern) *Pattern {
        if (self != &nothing) self.refs += 1;
        return self;
    }

    pub fn destroy(self: *Pattern) void {
        if (self == &nothing) return;
        self.refs -= 1;
        if (self.refs > 0) return;
        if (self.kind == .image) self.kind.image.destroy();
        self.stops.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn gradientAddColorStopRgba(self: *Pattern, offset: f64, r: f64, g: f64, b: f64, a: f64) void {
        if (self == &nothing) return;
        // Kept in order of offset; equal offsets stay in the order given.
        var at = self.stops.items.len;
        while (at > 0 and self.stops.items[at - 1].offset > offset) at -= 1;
        self.stops.insert(gpa, at, .{ .offset = offset, .rgba = .{ r, g, b, a } }) catch {};
    }

    pub fn setExtend(self: *Pattern, extend: Extend) void {
        self.extend = extend;
    }

    pub fn setFilter(self: *Pattern, filter: Filter) void {
        self.filter = filter;
    }

    /// The premultiplied colour of a gradient at its parameter `t`.
    fn colorAt(self: *const Pattern, t_in: f64) u32 {
        const stops = self.stops.items;
        if (stops.len == 0) return 0;
        var t = t_in;
        switch (self.extend) {
            .none => if (t < 0 or t > 1) return 0,
            .pad => t = std.math.clamp(t, 0, 1),
            .repeat => t -= @floor(t),
            .reflect => t = 1 - @abs(@mod(t, 2) - 1),
        }
        var i: usize = 0;
        while (i < stops.len and stops[i].offset <= t) i += 1;
        if (i == 0) return premultiplied(stops[0].rgba);
        if (i == stops.len) return premultiplied(stops[stops.len - 1].rgba);
        const a = stops[i - 1];
        const b = stops[i];
        const span = b.offset - a.offset;
        const f = if (span > 0) (t - a.offset) / span else 0;
        var c: [4]f64 = undefined;
        for (&c, a.rgba, b.rgba) |*out, x, y| out.* = x + (y - x) * f;
        return premultiplied(c);
    }

    /// The gradient's parameter at a point of pattern space; null where a
    /// radial gradient has no circle.
    fn parameter(self: *const Pattern, x: f64, y: f64) ?f64 {
        switch (self.kind) {
            .linear => |c| {
                const dx = c[2] - c[0];
                const dy = c[3] - c[1];
                const len = dx * dx + dy * dy;
                if (len == 0) return null;
                return ((x - c[0]) * dx + (y - c[1]) * dy) / len;
            },
            .radial => |c| {
                // The largest t whose circle (centre and radius moving from
                // the first to the second) passes through the point.
                const cdx = c[3] - c[0];
                const cdy = c[4] - c[1];
                const dr = c[5] - c[2];
                const px = x - c[0];
                const py = y - c[1];
                const qa = cdx * cdx + cdy * cdy - dr * dr;
                const qb = px * cdx + py * cdy + c[2] * dr;
                const qc = px * px + py * py - c[2] * c[2];
                var roots: [2]f64 = undefined;
                if (@abs(qa) < 1e-9) {
                    if (qb == 0) return null;
                    roots = @splat(qc / (2 * qb));
                } else {
                    const disc = qb * qb - qa * qc;
                    if (disc < 0) return null;
                    const s = @sqrt(disc);
                    roots = .{ (qb + s) / qa, (qb - s) / qa };
                    if (roots[0] < roots[1]) std.mem.swap(f64, &roots[0], &roots[1]);
                }
                for (roots) |t| {
                    if (c[2] + t * dr < 0) continue;
                    if (self.extend == .none and (t < 0 or t > 1)) continue;
                    return t;
                }
                return null;
            },
            .image => return null,
        }
    }
};

fn byte(v: f64) u32 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
}

fn premultiplied(c: [4]f64) u32 {
    const a = std.math.clamp(c[3], 0, 1);
    return (byte(a) << 24) | (byte(c[0] * a) << 16) | (byte(c[1] * a) << 8) | byte(c[2] * a);
}

// ---- compositing -----------------------------------------------------------------------------

pub const Operator = enum {
    over,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
};

/// a*b/255, rounded.
fn mul8(a: u32, b: u32) u32 {
    const t = a * b + 128;
    return (t + (t >> 8)) >> 8;
}

/// Each channel of `px` times `k`/255.
fn scalePixel(px: u32, k: u32) u32 {
    if (k >= 255) return px;
    return (mul8(px >> 24, k) << 24) | (mul8((px >> 16) & 255, k) << 16) | (mul8((px >> 8) & 255, k) << 8) | mul8(px & 255, k);
}

fn over(src: u32, dst: u32) u32 {
    const inv = 255 - (src >> 24);
    if (inv == 0) return src;
    return src +% scalePixel(dst, inv);
}

fn hardLight(s: f32, d: f32) f32 {
    return if (s <= 0.5) d * (2 * s) else d + (2 * s - 1) - d * (2 * s - 1);
}

/// The blend function of the PDF specification, on colours not premultiplied.
fn blendChannel(op: Operator, s: f32, d: f32) f32 {
    return switch (op) {
        .over => s,
        .multiply => s * d,
        .screen => s + d - s * d,
        .overlay => hardLight(d, s),
        .darken => @min(s, d),
        .lighten => @max(s, d),
        .color_dodge => if (d == 0) 0 else if (s >= 1) 1 else @min(1, d / (1 - s)),
        .color_burn => if (d >= 1) 1 else if (s == 0) 0 else 1 - @min(1, (1 - d) / s),
        .hard_light => hardLight(s, d),
        .soft_light => if (s <= 0.5)
            d - (1 - 2 * s) * d * (1 - d)
        else
            d + (2 * s - 1) * ((if (d <= 0.25) ((16 * d - 12) * d + 4) * d else @sqrt(d)) - d),
        .difference => @abs(s - d),
        .exclusion => s + d - 2 * s * d,
    };
}

fn blend(op: Operator, src: u32, dst: u32) u32 {
    if (op == .over) return over(src, dst);
    const sa: f32 = @as(f32, @floatFromInt(src >> 24)) / 255;
    const da: f32 = @as(f32, @floatFromInt(dst >> 24)) / 255;
    if (sa == 0) return dst;
    if (da == 0) return src;
    const ra = sa + da - sa * da;
    var out: u32 = @as(u32, @intFromFloat(ra * 255 + 0.5)) << 24;
    inline for (.{ 16, 8, 0 }) |shift| {
        const sp: f32 = @as(f32, @floatFromInt((src >> shift) & 255)) / 255;
        const dp: f32 = @as(f32, @floatFromInt((dst >> shift) & 255)) / 255;
        const b = blendChannel(op, @min(1, sp / sa), @min(1, dp / da));
        const r = (1 - da) * sp + (1 - sa) * dp + sa * da * b;
        out |= @as(u32, @intFromFloat(std.math.clamp(r, 0, ra) * 255 + 0.5)) << shift;
    }
    return out;
}

// ---- the context -----------------------------------------------------------------------------

pub const FillRule = enum { winding, even_odd };
pub const LineCap = enum { butt, round, square };
pub const LineJoin = enum { miter, round, bevel };
/// cairo's: of these only the advance is worked out here.
pub const TextExtents = extern struct {
    x_bearing: f64,
    y_bearing: f64,
    width: f64,
    height: f64,
    x_advance: f64,
    y_advance: f64,
};
pub const FontSlant = enum { normal, italic, oblique };
pub const FontWeight = enum { normal, bold };

/// A rectangle of whole pixels, right and bottom not included.
const Box = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    fn isEmpty(b: Box) bool {
        return b.x1 <= b.x0 or b.y1 <= b.y0;
    }
    fn width(b: Box) usize {
        return @intCast(@max(0, b.x1 - b.x0));
    }
    fn height(b: Box) usize {
        return @intCast(@max(0, b.y1 - b.y0));
    }
    fn intersect(a: Box, b: Box) Box {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
};

/// What may be drawn on: the pixels of `box`, each as far as `mask` says
/// (all of them fully when there is no mask).
const Clip = struct {
    box: Box,
    mask: ?[]const u8 = null,
    /// Whether this state frees the mask (a saved copy does not).
    owned: bool = false,

    /// The mask's row `y` from column `x` on; the point must be inside `box`.
    fn row(c: Clip, x: i32, y: i32) ?[]const u8 {
        const m = c.mask orelse return null;
        return m[@as(usize, @intCast(y - c.box.y0)) * c.box.width() + @as(usize, @intCast(x - c.box.x0)) ..];
    }
};

const Source = union(enum) {
    color: u32,
    pattern: struct {
        p: *Pattern,
        /// Device pixels to pattern space, as the matrix was when it was set.
        inverse: Matrix,
    },
};

const State = struct {
    matrix: Matrix = .identity,
    source: Source = .{ .color = 0xFF000000 },
    operator: Operator = .over,
    fill_rule: FillRule = .winding,
    line_width: f64 = 2,
    line_cap: LineCap = .butt,
    line_join: LineJoin = .miter,
    miter_limit: f64 = 10,
    dashes: []const f64 = &.{},
    dash_offset: f64 = 0,
    clip: Clip,
    font_family: FontFamily = .sans,
    bold: bool = false,
    italic: bool = false,
    font_size: f64 = 10,
};

/// A path segment in device pixels.
const Seg = union(enum) {
    move: [2]f64,
    line: [2]f64,
    curve: [6]f64,
    close,
};

/// Coordinates are held to this: far outside any page, and small enough for the
/// rasterizer's arithmetic.
const far: f64 = 1 << 22;

fn bounded(v: f64) f64 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, -far, far);
}

pub const Context = struct {
    surface: *Surface,
    state: State,
    saved: std.ArrayList(State) = .empty,
    /// Saves that found no memory; their restores do nothing.
    lost_saves: usize = 0,
    path: std.ArrayList(Seg) = .empty,
    /// Current point in device pixels.
    current: ?[2]f64 = null,
    sample_cache: Shrunk = .{},

    var nothing_state: State = .{ .clip = .{ .box = .{} } };
    var nothing: Context = undefined;

    pub fn create(surface: *Surface) *Context {
        const c = gpa.create(Context) catch {
            nothing = .{ .surface = &Surface.nothing, .state = nothing_state };
            return &nothing;
        };
        c.* = .{
            .surface = surface.reference(),
            .state = .{ .clip = .{ .box = .{ .x1 = @intCast(surface.w), .y1 = @intCast(surface.h) } } },
        };
        return c;
    }

    pub fn destroy(self: *Context) void {
        while (self.saved.items.len > 0) self.restore();
        self.release(&self.state);
        self.saved.deinit(gpa);
        self.path.deinit(gpa);
        self.sample_cache.deinit();
        self.surface.destroy();
        if (self != &nothing) gpa.destroy(self);
    }

    fn release(_: *Context, s: *State) void {
        if (s.clip.owned) gpa.free(s.clip.mask.?);
        if (s.source == .pattern) s.source.pattern.p.destroy();
        if (s.dashes.len > 0) gpa.free(s.dashes);
    }

    pub fn save(self: *Context) void {
        var copy = self.state;
        copy.clip.owned = false;
        if (copy.source == .pattern) _ = copy.source.pattern.p.reference();
        if (copy.dashes.len > 0) copy.dashes = gpa.dupe(f64, copy.dashes) catch &.{};
        self.saved.append(gpa, self.state) catch {
            self.release(&copy);
            self.lost_saves += 1;
            return;
        };
        self.state = copy;
    }

    pub fn restore(self: *Context) void {
        if (self.lost_saves > 0) {
            self.lost_saves -= 1;
            return;
        }
        const old = self.saved.pop() orelse return;
        self.release(&self.state);
        self.state = old;
    }

    // ---- the matrix

    pub fn getMatrix(self: *Context, out: *Matrix) void {
        out.* = self.state.matrix;
    }

    pub fn setMatrix(self: *Context, m: *const Matrix) void {
        self.state.matrix = m.*;
    }

    pub fn transform(self: *Context, m: *const Matrix) void {
        self.state.matrix = m.then(self.state.matrix);
    }

    pub fn translate(self: *Context, x: f64, y: f64) void {
        self.transform(&.{ .xx = 1, .yx = 0, .xy = 0, .yy = 1, .x0 = x, .y0 = y });
    }

    pub fn scale(self: *Context, x: f64, y: f64) void {
        self.transform(&.{ .xx = x, .yx = 0, .xy = 0, .yy = y, .x0 = 0, .y0 = 0 });
    }

    pub fn getTarget(self: *Context) *Surface {
        return self.surface;
    }

    /// A rectangle, in user space, around what the clip lets through.
    pub fn clipExtents(self: *Context, x1: *f64, y1: *f64, x2: *f64, y2: *f64) void {
        const box = self.state.clip.box;
        const inverse = self.state.matrix.inverse() orelse Matrix.identity;
        var lo: [2]f64 = .{ 0, 0 };
        var hi: [2]f64 = .{ 0, 0 };
        if (!box.isEmpty()) {
            const xs = [2]f64{ @floatFromInt(box.x0), @floatFromInt(box.x1) };
            const ys = [2]f64{ @floatFromInt(box.y0), @floatFromInt(box.y1) };
            lo = inverse.apply(xs[0], ys[0]);
            hi = lo;
            for (xs) |x| for (ys) |y| {
                const p = inverse.apply(x, y);
                lo = .{ @min(lo[0], p[0]), @min(lo[1], p[1]) };
                hi = .{ @max(hi[0], p[0]), @max(hi[1], p[1]) };
            };
        }
        x1.* = lo[0];
        y1.* = lo[1];
        x2.* = hi[0];
        y2.* = hi[1];
    }

    /// A rectangle, in user space, around what filling the path would cover;
    /// all zero when it has no line or curve.
    pub fn fillExtents(self: *Context, x1: *f64, y1: *f64, x2: *f64, y2: *f64) void {
        const inverse = self.state.matrix.inverse() orelse Matrix.identity;
        var lo: [2]f64 = .{ far, far };
        var hi: [2]f64 = .{ -far, -far };
        var at: [2]f64 = .{ 0, 0 };
        const see = struct {
            fn point(l: *[2]f64, h: *[2]f64, m: Matrix, x: f64, y: f64) void {
                const p = m.apply(x, y);
                l.* = .{ @min(l[0], p[0]), @min(l[1], p[1]) };
                h.* = .{ @max(h[0], p[0]), @max(h[1], p[1]) };
            }
        }.point;
        for (self.path.items) |s| switch (s) {
            .move => |p| at = p,
            .line => |p| {
                see(&lo, &hi, inverse, at[0], at[1]);
                see(&lo, &hi, inverse, p[0], p[1]);
                at = p;
            },
            .curve => |c| {
                see(&lo, &hi, inverse, at[0], at[1]);
                see(&lo, &hi, inverse, c[0], c[1]);
                see(&lo, &hi, inverse, c[2], c[3]);
                see(&lo, &hi, inverse, c[4], c[5]);
                at = .{ c[4], c[5] };
            },
            .close => {},
        };
        const none = lo[0] > hi[0];
        x1.* = if (none) 0 else lo[0];
        y1.* = if (none) 0 else lo[1];
        x2.* = if (none) 0 else hi[0];
        y2.* = if (none) 0 else hi[1];
    }

    pub fn userToDeviceDistance(self: *Context, dx: *f64, dy: *f64) void {
        const m = self.state.matrix;
        const x = m.xx * dx.* + m.xy * dy.*;
        dy.* = m.yx * dx.* + m.yy * dy.*;
        dx.* = x;
    }

    // ---- the path

    fn device(self: *Context, x: f64, y: f64) [2]f64 {
        const p = self.state.matrix.apply(x, y);
        return .{ bounded(p[0]), bounded(p[1]) };
    }

    fn add(self: *Context, s: Seg) void {
        self.path.append(gpa, s) catch {};
    }

    pub fn newPath(self: *Context) void {
        self.path.clearRetainingCapacity();
        self.current = null;
    }

    pub fn moveTo(self: *Context, x: f64, y: f64) void {
        const p = self.device(x, y);
        self.add(.{ .move = p });
        self.current = p;
    }

    pub fn lineTo(self: *Context, x: f64, y: f64) void {
        if (self.current == null) return self.moveTo(x, y);
        const p = self.device(x, y);
        self.add(.{ .line = p });
        self.current = p;
    }

    pub fn curveTo(self: *Context, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) void {
        if (self.current == null) self.moveTo(x1, y1);
        const a = self.device(x1, y1);
        const b = self.device(x2, y2);
        const c = self.device(x3, y3);
        self.add(.{ .curve = .{ a[0], a[1], b[0], b[1], c[0], c[1] } });
        self.current = c;
    }

    pub fn closePath(self: *Context) void {
        if (self.current != null) self.add(.close);
    }

    pub fn rectangle(self: *Context, x: f64, y: f64, w: f64, h: f64) void {
        self.moveTo(x, y);
        self.lineTo(x + w, y);
        self.lineTo(x + w, y + h);
        self.lineTo(x, y + h);
        self.closePath();
    }

    /// The pixels the path (its control points) can touch, widened by `margin`.
    fn pathBox(self: *const Context, margin: f64) Box {
        var lo: [2]f64 = .{ far, far };
        var hi: [2]f64 = .{ -far, -far };
        const see = struct {
            fn point(l: *[2]f64, h: *[2]f64, x: f64, y: f64) void {
                l.* = .{ @min(l[0], x), @min(l[1], y) };
                h.* = .{ @max(h[0], x), @max(h[1], y) };
            }
        }.point;
        for (self.path.items) |s| switch (s) {
            .move, .line => |p| see(&lo, &hi, p[0], p[1]),
            .curve => |c| {
                see(&lo, &hi, c[0], c[1]);
                see(&lo, &hi, c[2], c[3]);
                see(&lo, &hi, c[4], c[5]);
            },
            .close => {},
        };
        if (lo[0] > hi[0]) return .{};
        return .{
            .x0 = @intFromFloat(@floor(bounded(lo[0] - margin))),
            .y0 = @intFromFloat(@floor(bounded(lo[1] - margin))),
            .x1 = @intFromFloat(@ceil(bounded(hi[0] + margin))),
            .y1 = @intFromFloat(@ceil(bounded(hi[1] + margin))),
        };
    }

    /// The path for z2d, moved so that `box` starts at 0,0. Filling closes
    /// every subpath, as PDF and cairo do.
    fn z2dPath(self: *const Context, box: Box, close_all: bool) !z2d.Path {
        var p: z2d.Path = .empty;
        errdefer p.deinit(gpa);
        const ox: f64 = @floatFromInt(box.x0);
        const oy: f64 = @floatFromInt(box.y0);
        var open = false;
        for (self.path.items, 0..) |s, i| switch (s) {
            .move => |q| {
                // A move that goes nowhere: z2d will not fill a path with one.
                if (i + 1 == self.path.items.len or self.path.items[i + 1] == .move) continue;
                if (open and close_all) try p.close(gpa);
                try p.moveTo(gpa, q[0] - ox, q[1] - oy);
                open = false;
            },
            .line => |q| {
                try p.lineTo(gpa, q[0] - ox, q[1] - oy);
                open = true;
            },
            .curve => |c| {
                try p.curveTo(gpa, c[0] - ox, c[1] - oy, c[2] - ox, c[3] - oy, c[4] - ox, c[5] - oy);
                open = true;
            },
            .close => {
                try p.close(gpa);
                open = false;
            },
        };
        if (open and close_all) try p.close(gpa);
        return p;
    }

    const white: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };

    /// A z2d surface over `mask`, cleared.
    fn maskSurface(mask: []u8, box: Box) z2d.Surface {
        comptime std.debug.assert(@sizeOf(z2d.pixel.Alpha8) == 1);
        const px: [*]z2d.pixel.Alpha8 = @ptrCast(mask.ptr);
        return z2d.Surface.initBuffer(.image_surface_alpha8, .{ .a = 0 }, px[0..mask.len], @intCast(box.width()), @intCast(box.height()));
    }

    /// The coverage of the filled path over `box`; the caller frees it
    /// (`gpa.free`).
    fn fillMask(self: *Context, box: Box) ?[]u8 {
        const mask = gpa.alloc(u8, box.width() * box.height()) catch return null;
        var surface = maskSurface(mask, box);
        var drawn = false;
        defer if (!drawn) gpa.free(mask);
        var path = self.z2dPath(box, true) catch return null;
        defer path.deinit(gpa);
        z2d.painter.fill(gpa, &surface, &white, path.nodes.items, .{
            .fill_rule = if (self.state.fill_rule == .even_odd) .even_odd else .non_zero,
        }) catch return null;
        drawn = true;
        return mask;
    }

    fn strokeMask(self: *Context, box: Box) ?[]u8 {
        const mask = gpa.alloc(u8, box.width() * box.height()) catch return null;
        var surface = maskSurface(mask, box);
        var drawn = false;
        defer if (!drawn) gpa.free(mask);
        var path = self.z2dPath(box, false) catch return null;
        defer path.deinit(gpa);
        const st = &self.state;
        const m = st.matrix;
        z2d.painter.stroke(gpa, &surface, &white, path.nodes.items, .{
            .line_width = st.line_width,
            .line_cap_mode = switch (st.line_cap) {
                .butt => .butt,
                .round => .round,
                .square => .square,
            },
            .line_join_mode = switch (st.line_join) {
                .miter => .miter,
                .round => .round,
                .bevel => .bevel,
            },
            .miter_limit = st.miter_limit,
            .dashes = st.dashes,
            .dash_offset = st.dash_offset,
            .transformation = .{ .ax = m.xx, .by = m.xy, .cx = m.yx, .dy = m.yy, .tx = 0, .ty = 0 },
        }) catch return null;
        drawn = true;
        return mask;
    }

    // ---- drawing

    pub fn fill(self: *Context) void {
        defer self.newPath();
        const box = self.pathBox(1).intersect(self.state.clip.box);
        if (box.isEmpty()) return;
        const mask = self.fillMask(box) orelse return;
        defer gpa.free(mask);
        self.composite(box, mask, 255);
    }

    pub fn stroke(self: *Context) void {
        defer self.newPath();
        const st = &self.state;
        const m = st.matrix;
        // The most the pen reaches from the path, in pixels.
        const stretch = @sqrt(m.xx * m.xx + m.xy * m.xy + m.yx * m.yx + m.yy * m.yy);
        const reach = st.line_width / 2 * stretch * @max(1.5, if (st.line_join == .miter) st.miter_limit else 1);
        const box = self.pathBox(@min(reach, 4096) + 2).intersect(st.clip.box);
        if (box.isEmpty()) return;
        const mask = self.strokeMask(box) orelse return;
        defer gpa.free(mask);
        self.composite(box, mask, 255);
    }

    pub fn paint(self: *Context) void {
        self.composite(self.state.clip.box, null, 255);
    }

    pub fn paintWithAlpha(self: *Context, alpha: f64) void {
        self.composite(self.state.clip.box, null, byte(alpha));
    }

    pub fn clip(self: *Context) void {
        defer self.newPath();
        const old = self.state.clip;
        var next: Clip = .{ .box = .{} };
        if (self.pixelRect()) |r| {
            next.box = r.intersect(old.box);
            if (!next.box.isEmpty() and old.mask != null) {
                next.mask = cut(old, next.box, null);
                if (next.mask == null) next.box = .{};
            }
        } else {
            next.box = self.pathBox(1).intersect(old.box);
            if (!next.box.isEmpty()) {
                if (self.fillMask(next.box)) |m| {
                    defer gpa.free(m);
                    next.mask = cut(old, next.box, m);
                }
                // No memory for the mask: let nothing through rather than all.
                if (next.mask == null) next.box = .{};
            }
        }
        next.owned = next.mask != null;
        if (old.owned) gpa.free(old.mask.?);
        self.state.clip = next;
    }

    /// `old` limited to `box`, which lies inside it, and by `shape` (over `box`).
    fn cut(old: Clip, box: Box, shape: ?[]const u8) ?[]u8 {
        const w = box.width();
        const out = gpa.alloc(u8, w * box.height()) catch return null;
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            const at = @as(usize, @intCast(y - box.y0)) * w;
            const before = old.row(box.x0, y);
            for (out[at..][0..w], 0..) |*o, x| {
                const a: u32 = if (shape) |s| s[at + x] else 255;
                o.* = @intCast(if (before) |b| mul8(a, b[x]) else a);
            }
        }
        return out;
    }

    /// The path as a rectangle on whole pixels, when it is one: such a clip
    /// needs no mask.
    fn pixelRect(self: *const Context) ?Box {
        const p = self.path.items;
        if (p.len < 4 or p[0] != .move) return null;
        var pts: [4][2]f64 = undefined;
        pts[0] = p[0].move;
        for (p[1..4], 1..) |s, i| {
            if (s != .line) return null;
            pts[i] = s.line;
        }
        for (p[4..], 4..) |s, i| switch (s) {
            .close => {},
            .line => |q| if (i != 4 or q[0] != pts[0][0] or q[1] != pts[0][1]) return null,
            else => return null,
        };
        for (pts) |q| for (q) |v| if (@abs(v - @round(v)) > 1.0 / 256.0) return null;
        const flat_first = pts[0][1] == pts[1][1] and pts[1][0] == pts[2][0] and pts[2][1] == pts[3][1] and pts[3][0] == pts[0][0];
        const upright_first = pts[0][0] == pts[1][0] and pts[1][1] == pts[2][1] and pts[2][0] == pts[3][0] and pts[3][1] == pts[0][1];
        if (!flat_first and !upright_first) return null;
        return .{
            .x0 = @intFromFloat(@round(@min(pts[0][0], pts[2][0]))),
            .y0 = @intFromFloat(@round(@min(pts[0][1], pts[2][1]))),
            .x1 = @intFromFloat(@round(@max(pts[0][0], pts[2][0]))),
            .y1 = @intFromFloat(@round(@max(pts[0][1], pts[2][1]))),
        };
    }

    /// Puts the source on the surface over `box` (inside the clip), as far as
    /// `shape` (coverage over `box`), the clip's mask and `alpha` allow.
    fn composite(self: *Context, box: Box, shape: ?[]const u8, alpha: u32) void {
        if (box.isEmpty() or alpha == 0) return;
        const st = &self.state;
        var sampler: Sampler = switch (st.source) {
            .color => |c| .{ .color = c },
            .pattern => |p| Sampler.of(p.p, p.inverse, &self.sample_cache),
        };
        const w = box.width();
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            const at = @as(usize, @intCast(y - box.y0)) * w;
            const dst = self.surface.pixels[@as(usize, @intCast(y)) * self.surface.w + @as(usize, @intCast(box.x0)) ..][0..w];
            const clip_row = st.clip.row(box.x0, y);
            var x: usize = 0;
            while (x < w) : (x += 1) {
                if (shape) |s| {
                    while (x + 8 <= w and std.mem.readInt(u64, s[at + x ..][0..8], .little) == 0) x += 8;
                    if (x == w) break;
                }
                const d = &dst[x];
                var cover: u32 = if (shape) |s| s[at + x] else 255;
                if (cover == 0) continue;
                if (clip_row) |c| cover = mul8(cover, c[x]);
                if (alpha != 255) cover = mul8(cover, alpha);
                if (cover == 0) continue;
                const src = scalePixel(sampler.at(box.x0 + @as(i32, @intCast(x)), y), cover);
                d.* = blend(st.operator, src, d.*);
            }
        }
    }

    // ---- state

    fn setColor(self: *Context, px: u32) void {
        if (self.state.source == .pattern) self.state.source.pattern.p.destroy();
        self.state.source = .{ .color = px };
    }

    pub fn setSourceRgb(self: *Context, r: f64, g: f64, b: f64) void {
        self.setColor(premultiplied(.{ r, g, b, 1 }));
    }

    pub fn setSourceRgba(self: *Context, r: f64, g: f64, b: f64, a: f64) void {
        self.setColor(premultiplied(.{ r, g, b, a }));
    }

    pub fn setSource(self: *Context, p: *Pattern) void {
        const inverse = self.state.matrix.inverse() orelse return self.setColor(0);
        _ = p.reference();
        if (self.state.source == .pattern) self.state.source.pattern.p.destroy();
        self.state.source = .{ .pattern = .{ .p = p, .inverse = inverse } };
    }

    pub fn setSourceSurface(self: *Context, surface: *Surface, x: f64, y: f64) void {
        const p = Pattern.surfaceCreate(surface);
        defer p.destroy();
        const before = self.state.matrix;
        self.translate(x, y);
        self.setSource(p);
        self.state.matrix = before;
    }

    /// The source pattern, to change how it is sampled.
    pub fn getSource(self: *Context) *Pattern {
        return switch (self.state.source) {
            .pattern => |p| p.p,
            .color => &Pattern.nothing,
        };
    }

    pub fn setOperator(self: *Context, op: Operator) void {
        self.state.operator = op;
    }

    pub fn setFillRule(self: *Context, rule: FillRule) void {
        self.state.fill_rule = rule;
    }

    pub fn setLineWidth(self: *Context, w: f64) void {
        self.state.line_width = @max(0, w);
    }

    pub fn getLineWidth(self: *Context) f64 {
        return self.state.line_width;
    }

    pub fn setLineCap(self: *Context, cap: LineCap) void {
        self.state.line_cap = cap;
    }

    pub fn setLineJoin(self: *Context, join: LineJoin) void {
        self.state.line_join = join;
    }

    pub fn setMiterLimit(self: *Context, limit: f64) void {
        self.state.miter_limit = limit;
    }

    pub fn setDash(self: *Context, dashes: [*]const f64, n: c_int, offset: f64) void {
        if (self.state.dashes.len > 0) gpa.free(self.state.dashes);
        self.state.dashes = &.{};
        self.state.dash_offset = offset;
        if (n > 0) self.state.dashes = gpa.dupe(f64, dashes[0..@intCast(n)]) catch &.{};
    }

    // ---- text with no embedded font

    pub fn selectFontFace(self: *Context, family: [*:0]const u8, slant: FontSlant, weight: FontWeight) void {
        const name = std.mem.span(family);
        self.state.font_family = if (std.mem.eql(u8, name, "serif")) .serif else if (std.mem.eql(u8, name, "monospace")) .mono else .sans;
        self.state.italic = slant != .normal;
        self.state.bold = weight == .bold;
    }

    pub fn setFontSize(self: *Context, size: f64) void {
        self.state.font_size = size;
    }

    const Glyph = struct {
        cr: *Context,
        x: f64,
        y: f64,
        k: f64,
        at: [2]f64 = .{ 0, 0 },

        fn user(g: *Glyph, x: f64, y: f64) [2]f64 {
            return .{ g.x + x * g.k, g.y - y * g.k };
        }
        pub fn moveTo(g: *Glyph, x: f64, y: f64) void {
            g.at = g.user(x, y);
            g.cr.moveTo(g.at[0], g.at[1]);
        }
        pub fn lineTo(g: *Glyph, x: f64, y: f64) void {
            g.at = g.user(x, y);
            g.cr.lineTo(g.at[0], g.at[1]);
        }
        pub fn quadTo(g: *Glyph, cx: f64, cy: f64, x: f64, y: f64) void {
            const c = g.user(cx, cy);
            const e = g.user(x, y);
            g.cr.curveTo(g.at[0] + 2.0 / 3.0 * (c[0] - g.at[0]), g.at[1] + 2.0 / 3.0 * (c[1] - g.at[1]), e[0] + 2.0 / 3.0 * (c[0] - e[0]), e[1] + 2.0 / 3.0 * (c[1] - e[1]), e[0], e[1]);
            g.at = e;
        }
        pub fn curveTo(g: *Glyph, x1: f64, y1: f64, x2: f64, y2: f64, x: f64, y: f64) void {
            const a = g.user(x1, y1);
            const b = g.user(x2, y2);
            g.at = g.user(x, y);
            g.cr.curveTo(a[0], a[1], b[0], b[1], g.at[0], g.at[1]);
        }
        pub fn close(g: *Glyph) void {
            g.cr.closePath();
        }
    };

    /// How far `showText` would move along. With no font to measure, half the
    /// size for each character, so that a layout still holds together.
    pub fn textExtents(self: *Context, text: [*:0]const u8, out: *TextExtents) void {
        out.* = std.mem.zeroes(TextExtents);
        const st = &self.state;
        const chars = std.unicode.Utf8View.init(std.mem.span(text)) catch return;
        var it = chars.iterator();
        const font: ?truetype.Font = parsed: {
            const loader = font_loader orelse break :parsed null;
            const data = loader(st.font_family, st.bold, st.italic) orelse break :parsed null;
            const f = truetype.Font.parse(data) catch break :parsed null;
            break :parsed if (f.units_per_em == 0) null else f;
        };
        var x: f64 = 0;
        while (it.nextCodepoint()) |cp| {
            if (font) |f| {
                const gid = f.glyphForUnicode(cp) orelse continue;
                x += @as(f64, @floatFromInt(f.advance(gid))) * st.font_size / @as(f64, @floatFromInt(f.units_per_em));
            } else x += st.font_size / 2;
        }
        out.width = x;
        out.x_advance = x;
    }

    /// `text` at the origin, filled with the source, in a font from `font_loader`.
    pub fn showText(self: *Context, text: [*:0]const u8) void {
        self.newPath();
        self.textPath(text);
        const rule = self.state.fill_rule;
        self.state.fill_rule = .winding;
        self.fill();
        self.state.fill_rule = rule;
    }

    /// Adds the outlines `showText` would fill to the path.
    pub fn textPath(self: *Context, text: [*:0]const u8) void {
        const loader = font_loader orelse return;
        const st = &self.state;
        const data = loader(st.font_family, st.bold, st.italic) orelse return;
        const font = truetype.Font.parse(data) catch return;
        if (font.units_per_em == 0) return;
        const k = st.font_size / @as(f64, @floatFromInt(font.units_per_em));
        var x: f64 = 0;
        var chars = (std.unicode.Utf8View.init(std.mem.span(text)) catch return).iterator();
        while (chars.nextCodepoint()) |cp| {
            const gid = font.glyphForUnicode(cp) orelse continue;
            var sink: Glyph = .{ .cr = self, .x = x, .y = 0, .k = k };
            font.outline(gid, &sink) catch {};
            x += @as(f64, @floatFromInt(font.advance(gid))) * k;
        }
    }
};

// ---- sampling --------------------------------------------------------------------------------

/// A reduced copy of the image last drawn much smaller than it is: a scanned
/// page shrunk by sampling alone loses its thin strokes.
const Shrunk = struct {
    pixels: []u32 = &.{},
    w: usize = 0,
    h: usize = 0,
    factor: usize = 1,

    fn deinit(self: *Shrunk) void {
        if (self.pixels.len > 0) gpa.free(self.pixels);
        self.* = .{};
    }

    /// `s` with each `factor` by `factor` square averaged into one pixel.
    fn make(self: *Shrunk, s: *const Surface, factor: usize) bool {
        // Not kept between draws: the same address may hold another image.
        self.deinit();
        const w = (s.w + factor - 1) / factor;
        const h = (s.h + factor - 1) / factor;
        const out = gpa.alloc(u32, w * h) catch return false;
        for (0..h) |y| for (0..w) |x| {
            var sum: [4]u64 = @splat(0);
            var n: u64 = 0;
            for (y * factor..@min((y + 1) * factor, s.h)) |sy| for (x * factor..@min((x + 1) * factor, s.w)) |sx| {
                const px = s.pixels[sy * s.w + sx];
                inline for (0..4) |i| sum[i] += (px >> (i * 8)) & 255;
                n += 1;
            };
            var px: u32 = 0;
            inline for (0..4) |i| px |= @as(u32, @intCast((sum[i] + n / 2) / n)) << (i * 8);
            out[y * w + x] = px;
        };
        self.* = .{ .pixels = out, .w = w, .h = h, .factor = factor };
        return true;
    }
};

const Image = struct {
    pixels: []const u32,
    w: usize,
    h: usize,
    /// Pattern units per pixel of `pixels` (more than 1 for a reduced copy).
    unit: f64,
    extend: Extend,
    nearest: bool,

    fn wrap(extend: Extend, v: i64, n: usize) ?usize {
        const len: i64 = @intCast(n);
        return switch (extend) {
            .none => if (v < 0 or v >= len) null else @intCast(v),
            .pad => @intCast(std.math.clamp(v, 0, len - 1)),
            .repeat => @intCast(@mod(v, len)),
            .reflect => blk: {
                const m = @mod(v, 2 * len);
                break :blk @intCast(if (m < len) m else 2 * len - 1 - m);
            },
        };
    }

    fn texel(i: Image, x: i64, y: i64) u32 {
        const cx = wrap(i.extend, x, i.w) orelse return 0;
        const cy = wrap(i.extend, y, i.h) orelse return 0;
        return i.pixels[cy * i.w + cx];
    }

    fn sample(i: Image, px: f64, py: f64) u32 {
        const x = bounded(px / i.unit);
        const y = bounded(py / i.unit);
        if (i.nearest) return i.texel(@intFromFloat(@floor(x)), @intFromFloat(@floor(y)));
        const fx = x - 0.5;
        const fy = y - 0.5;
        const x0: i64 = @intFromFloat(@floor(fx));
        const y0: i64 = @intFromFloat(@floor(fy));
        const wx: u32 = @intFromFloat((fx - @floor(fx)) * 256);
        const wy: u32 = @intFromFloat((fy - @floor(fy)) * 256);
        const q = [4]u32{ i.texel(x0, y0), i.texel(x0 + 1, y0), i.texel(x0, y0 + 1), i.texel(x0 + 1, y0 + 1) };
        var out: u32 = 0;
        inline for (.{ 0, 8, 16, 24 }) |shift| {
            const top = ((q[0] >> shift) & 255) * (256 - wx) + ((q[1] >> shift) & 255) * wx;
            const bottom = ((q[2] >> shift) & 255) * (256 - wx) + ((q[3] >> shift) & 255) * wx;
            out |= ((top * (256 - wy) + bottom * wy + 32768) >> 16) << shift;
        }
        return out;
    }
};

const Sampler = union(enum) {
    color: u32,
    gradient: struct { p: *const Pattern, inverse: Matrix },
    image: struct { i: Image, inverse: Matrix },

    fn of(p: *Pattern, inverse: Matrix, shrunk: *Shrunk) Sampler {
        const s = switch (p.kind) {
            .image => |s| s,
            else => return .{ .gradient = .{ .p = p, .inverse = inverse } },
        };
        if (s.pixels.len == 0) return .{ .color = 0 };
        var image: Image = .{ .pixels = s.pixels, .w = s.w, .h = s.h, .unit = 1, .extend = p.extend, .nearest = p.filter == .nearest or p.filter == .fast };
        // Image pixels under one device pixel, along the less shrunk side.
        const step = @min(@sqrt(inverse.xx * inverse.xx + inverse.yx * inverse.yx), @sqrt(inverse.xy * inverse.xy + inverse.yy * inverse.yy));
        // A repeating cell keeps its size, so that the repeats stay in step.
        if (!image.nearest and step >= 2 and p.extend != .repeat) {
            const factor: usize = @intFromFloat(@min(step, 64));
            if (shrunk.make(s, factor)) {
                image.pixels = shrunk.pixels;
                image.w = shrunk.w;
                image.h = shrunk.h;
                image.unit = @floatFromInt(factor);
            }
        }
        return .{ .image = .{ .i = image, .inverse = inverse } };
    }

    /// The premultiplied source colour of device pixel `x`, `y`.
    fn at(self: *Sampler, x: i32, y: i32) u32 {
        switch (self.*) {
            .color => |c| return c,
            .gradient => |g| {
                const q = g.inverse.apply(@as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5);
                const t = g.p.parameter(q[0], q[1]) orelse return 0;
                return g.p.colorAt(t);
            },
            .image => |im| {
                const q = im.inverse.apply(@as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5);
                return im.i.sample(q[0], q[1]);
            },
        }
    }
};

// ---- tests -----------------------------------------------------------------------------------

fn pixelAt(s: *const Surface, x: usize, y: usize) u32 {
    return s.pixels[y * s.w + x];
}

test "fill, clip, blend and restore" {
    const s = Surface.imageCreate(.argb32, 40, 40);
    defer s.destroy();
    const cr = Context.create(s);
    defer cr.destroy();
    cr.setSourceRgb(1, 1, 1);
    cr.paint();
    cr.save();
    // A clip that is not a rectangle: the triangle above the diagonal.
    cr.moveTo(0, 0);
    cr.lineTo(40, 0);
    cr.lineTo(0, 40);
    cr.clip();
    cr.setSourceRgb(1, 0, 0);
    cr.rectangle(0, 0, 40, 40);
    cr.fill();
    cr.restore();
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), pixelAt(s, 5, 5));
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), pixelAt(s, 35, 35));
    // Multiply: yellow over red stays red, over white is yellow.
    cr.setOperator(.multiply);
    cr.setSourceRgb(1, 1, 0);
    cr.paint();
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), pixelAt(s, 5, 5));
    try std.testing.expectEqual(@as(u32, 0xFFFFFF00), pixelAt(s, 35, 35));
    // A clip with no area lets nothing through.
    cr.setOperator(.over);
    cr.rectangle(0, 0, 0, 0);
    cr.clip();
    cr.setSourceRgb(0, 0, 0);
    cr.paint();
    try std.testing.expectEqual(@as(u32, 0xFFFFFF00), pixelAt(s, 35, 35));
}

test "gradients, images and strokes" {
    const s = Surface.imageCreate(.argb32, 20, 20);
    defer s.destroy();
    const cr = Context.create(s);
    defer cr.destroy();
    const g = Pattern.linearCreate(0, 0, 20, 0);
    g.gradientAddColorStopRgba(0, 0, 0, 0, 1);
    g.gradientAddColorStopRgba(1, 1, 1, 1, 1);
    cr.setSource(g);
    g.destroy(); // the context holds it
    cr.paint();
    try std.testing.expect((pixelAt(s, 1, 0) & 255) < 40 and (pixelAt(s, 18, 0) & 255) > 215);

    var two = [_]u32{ 0xFFFF0000, 0xFF0000FF };
    const image = Surface.imageCreateForData(@ptrCast(&two), .argb32, 2, 1, 8);
    defer image.destroy();
    cr.save();
    cr.scale(10, 20);
    cr.setSourceSurface(image, 0, 0);
    cr.getSource().setFilter(.nearest);
    cr.paint();
    cr.restore();
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), pixelAt(s, 4, 10));
    try std.testing.expectEqual(@as(u32, 0xFF0000FF), pixelAt(s, 15, 10));

    cr.setSourceRgb(0, 1, 0);
    cr.setLineWidth(4);
    cr.moveTo(0, 10);
    cr.lineTo(20, 10);
    cr.stroke();
    try std.testing.expectEqual(@as(u32, 0xFF00FF00), pixelAt(s, 10, 9));
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), pixelAt(s, 4, 5));
}
