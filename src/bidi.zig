// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The order a line's words are shown in when some are written right to left
//! (Hebrew, Arabic). A word-level reading of the Unicode bidirectional
//! algorithm: what is inside a word is the text shaper's business.

const std = @import("std");

/// What a word says about its direction.
pub const Kind = enum { ltr, rtl, number, neutral };

pub fn rtlChar(cp: u21) bool {
    return switch (cp) {
        0x0590...0x08ff, 0xfb1d...0xfdff, 0xfe70...0xfeff, 0x10800...0x10fff, 0x1e800...0x1efff => true,
        else => false,
    };
}

/// By the first letter; digits alone make a number.
pub fn kindOf(text: []const u8) Kind {
    var digits = false;
    var it = (std.unicode.Utf8View.init(text) catch return .neutral).iterator();
    while (it.nextCodepoint()) |cp| {
        // Arabic-Indic digits run left to right like any others.
        if ((cp >= '0' and cp <= '9') or (cp >= 0x0660 and cp <= 0x0669) or (cp >= 0x06f0 and cp <= 0x06f9)) {
            digits = true;
        } else if (rtlChar(cp)) {
            return .rtl;
        } else if ((cp < 0x80 and std.ascii.isAlphabetic(@intCast(cp))) or (cp >= 0xc0 and cp <= 0x058f and cp != 0xd7 and cp != 0xf7) or
            (cp >= 0x0900 and cp <= 0x1fff) or (cp >= 0x3040 and cp <= 0x9fff) or (cp >= 0xac00 and cp <= 0xd7ff))
        {
            return .ltr;
        }
    }
    return if (digits) .number else .neutral;
}

/// The most words of one line that are reordered.
pub const max_words = 512;

/// Fills `order` with the logical indexes of `kinds` as shown from left to
/// right, in a paragraph that reads right to left if `rtl`.
pub fn order(kinds: []const Kind, rtl: bool, out: []u16) void {
    std.debug.assert(out.len == kinds.len and kinds.len <= max_words);
    var levels: [max_words]u8 = undefined;
    const base: u8 = @intFromBool(rtl);
    var last_strong = rtl;
    for (kinds, 0..) |k, i| {
        out[i] = @intCast(i);
        levels[i] = switch (k) {
            .rtl => 1,
            .ltr => base * 2,
            .number => if (last_strong) 2 else base * 2,
            .neutral => 0xff,
        };
        if (k == .rtl) last_strong = true;
        if (k == .ltr) last_strong = false;
    }
    // Punctuation between two words of one direction goes with them.
    var i: usize = 0;
    while (i < kinds.len) {
        if (levels[i] != 0xff) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < kinds.len and levels[j] == 0xff) j += 1;
        const before = if (i > 0) levels[i - 1] else base;
        const after = if (j < kinds.len) levels[j] else base;
        @memset(levels[i..j], if (before == after) before else base);
        i = j;
    }
    // Reverse every run at or above each level, highest first.
    var level: u8 = 2;
    while (level > 0) : (level -= 1) {
        var a: usize = 0;
        while (a < kinds.len) {
            if (levels[a] < level) {
                a += 1;
                continue;
            }
            var b = a;
            while (b < kinds.len and levels[b] >= level) b += 1;
            std.mem.reverse(u16, out[a..b]);
            std.mem.reverse(u8, levels[a..b]);
            a = b;
        }
    }
}

fn expectOrder(kinds: []const Kind, rtl: bool, want: []const u16) !void {
    var got: [16]u16 = undefined;
    order(kinds, rtl, got[0..kinds.len]);
    try std.testing.expectEqualSlices(u16, want, got[0..kinds.len]);
}

test "words in the order they are shown" {
    try expectOrder(&.{ .ltr, .ltr }, false, &.{ 0, 1 });
    try expectOrder(&.{ .rtl, .rtl, .rtl }, true, &.{ 2, 1, 0 });
    // Two Hebrew words quoted in an English line.
    try expectOrder(&.{ .ltr, .rtl, .rtl, .ltr }, false, &.{ 0, 2, 1, 3 });
    // An English name of two words in a Hebrew line keeps its order.
    try expectOrder(&.{ .rtl, .ltr, .ltr, .rtl }, true, &.{ 3, 1, 2, 0 });
    // A number between Hebrew words; a dash goes with its neighbours.
    try expectOrder(&.{ .rtl, .number, .rtl }, true, &.{ 2, 1, 0 });
    try expectOrder(&.{ .rtl, .neutral, .rtl }, false, &.{ 2, 1, 0 });
}

test "what a word is" {
    try std.testing.expectEqual(Kind.rtl, kindOf("\u{5e9}\u{5dc}\u{5d5}\u{5dd},"));
    try std.testing.expectEqual(Kind.ltr, kindOf("(word)"));
    try std.testing.expectEqual(Kind.number, kindOf("1948."));
    try std.testing.expectEqual(Kind.neutral, kindOf("\u{2014}"));
}
