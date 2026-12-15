//! Display-only bidirectional reordering for one terminal row.
//!
//! The terminal grid stays in logical order; this only computes where each
//! cell should be drawn so right-to-left text (Hebrew, Arabic) reads
//! correctly. It is a simplified Unicode Bidi Algorithm with a left-to-right
//! base direction: strong RTL letters get level 1, digits inside RTL text get
//! level 2 (so numbers keep their own order), neutrals between two RTL runs
//! join them, and everything else stays at level 0.
const std = @import("std");
const terminal = @import("../terminal/main.zig");

const Cell = terminal.page.Cell;
const X = terminal.size.CellCountInt;

const Class = enum { l, r, en, n };

fn isRtl(cp: u21) bool {
    return (cp >= 0x0590 and cp <= 0x08FF) or
        (cp >= 0xFB1D and cp <= 0xFDFF) or
        (cp >= 0xFE70 and cp <= 0xFEFF) or
        (cp >= 0x10800 and cp <= 0x10FFF) or
        (cp >= 0x1E800 and cp <= 0x1EFFF);
}

fn isNeutral(cp: u21) bool {
    if (cp == 0) return true;
    if (cp < 0x80) return !std.ascii.isAlphanumeric(@intCast(cp));
    return (cp >= 0x00A0 and cp <= 0x00BF) or
        (cp >= 0x2000 and cp <= 0x2BFF) or
        (cp >= 0x3000 and cp <= 0x303F);
}

fn classify(cell: Cell) Class {
    // Wide cells and their spacers must never be split or reversed.
    if (cell.wide != .narrow) return .l;
    const cp = cell.codepoint();
    if (cp >= '0' and cp <= '9') return .en;
    if (isRtl(cp)) return .r;
    if (isNeutral(cp)) return .n;
    return .l;
}

/// Returns the visual column of each logical column (caller frees), or
/// null when the row has no RTL text.
pub fn visualMap(
    alloc: std.mem.Allocator,
    cells: []const Cell,
) !?[]X {
    const len = cells.len;
    var has_rtl = false;
    for (cells) |c| if (c.wide == .narrow and isRtl(c.codepoint())) {
        has_rtl = true;
        break;
    };
    if (!has_rtl) return null;

    const levels = try alloc.alloc(u8, len);
    defer alloc.free(levels);

    // Strong and number levels. 255 marks a neutral, resolved below.
    var prev_strong: Class = .l;
    for (cells, 0..) |c, i| {
        switch (classify(c)) {
            .l => {
                levels[i] = 0;
                prev_strong = .l;
            },
            .r => {
                levels[i] = 1;
                prev_strong = .r;
            },
            .en => levels[i] = if (prev_strong == .r) 2 else 0,
            .n => levels[i] = 255,
        }
    }

    // Neutrals take level 1 only between two RTL sides (numbers in RTL
    // text count as RTL); the row edges count as LTR.
    var i: usize = 0;
    while (i < len) {
        if (levels[i] != 255) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < len and levels[j] == 255) j += 1;
        const before_rtl = i > 0 and levels[i - 1] >= 1;
        const after_rtl = j < len and levels[j] >= 1;
        const lvl: u8 = if (before_rtl and after_rtl) 1 else 0;
        @memset(levels[i..j], lvl);
        i = j;
    }

    // Reverse every run at level >= 2, then every run at level >= 1.
    const order = try alloc.alloc(X, len);
    defer alloc.free(order);
    for (order, 0..) |*o, k| o.* = @intCast(k);
    var lvl: u8 = 2;
    while (lvl >= 1) : (lvl -= 1) {
        i = 0;
        while (i < len) {
            if (levels[i] < lvl) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < len and levels[j] >= lvl) j += 1;
            std.mem.reverse(X, order[i..j]);
            i = j;
        }
    }

    const out = try alloc.alloc(X, len);
    for (order, 0..) |logical, visual| out[logical] = @intCast(visual);
    return out;
}

test "hebrew words reverse, latin and numbers keep order" {
    const testing = std.testing;
    const str = "ab \u{05E9}\u{05DC} 12 \u{05DD} cd";
    var cells: [32]Cell = undefined;
    var n: usize = 0;
    var it = (try std.unicode.Utf8View.init(str)).iterator();
    while (it.nextCodepoint()) |cp| : (n += 1) cells[n] = .init(cp);

    const out = (try visualMap(testing.allocator, cells[0..n])).?;
    defer testing.allocator.free(out);
    // logical: a b _ ש ל _ 1 2 _ ם _ c d
    // visual:  a b _ ם _ 1 2 _ ל ש _ c d
    const want = [_]X{ 0, 1, 2, 9, 8, 7, 5, 6, 4, 3, 10, 11, 12 };
    try testing.expectEqualSlices(X, &want, out);
}
