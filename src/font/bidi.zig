//! Display-only bidirectional reordering for one terminal row.
//!
//! The terminal grid stays in logical order; this only computes where each
//! cell should be drawn so right-to-left text (Hebrew, Arabic) reads
//! correctly. It is a simplified Unicode Bidi Algorithm (UAX #9):
//!
//! - A line (or segment, see below) whose first letter is RTL is an RTL
//!   paragraph, so a Hebrew sentence with English words reads in order.
//!   Indentation, bullets and list numbers before that letter stay at the
//!   left, and the text stays left-aligned.
//! - RTL letters get level 1; digits inside RTL text get level 2, so numbers
//!   keep their own order (W2, W7).
//! - Separators between digits (`1.4.0`, `10:30`, `2026-12-15`) and number
//!   signs next to digits (`50%`, `₪100`) join the number (W4, W5).
//! - Other neutrals take the direction of their two sides when both agree,
//!   otherwise the paragraph direction (N1, N2).
//!
//! Terminal-specific choices: box-drawing characters and runs of two or
//! more blanks are hard separators that split a row into segments, each
//! laid out on its own, so table columns, TUI borders and side-by-side
//! panes never swap places. Wide cells are LTR and never split.
const std = @import("std");
const terminal = @import("../terminal/main.zig");

const Cell = terminal.page.Cell;
const X = terminal.size.CellCountInt;

/// The resolved layout of one row. Free with `deinit`.
pub const Row = struct {
    /// Embedding level per logical column; odd levels are RTL.
    levels: []u8,
    /// Visual column of each logical column.
    visual: []X,
    /// Logical column drawn at each visual column.
    logical: []X,

    pub fn deinit(self: Row, alloc: std.mem.Allocator) void {
        alloc.free(self.levels);
        alloc.free(self.visual.ptr[0 .. self.visual.len * 2]);
    }

    /// True if the cell at logical column `x` is drawn right to left.
    pub fn isRtl(self: Row, x: usize) bool {
        return self.levels[x] & 1 == 1;
    }
};

/// Unicode bidi classes, reduced to what a terminal row needs.
const Class = enum(u8) { l, r, en, es, cs, et, ws, on, sep };

fn isRtlChar(cp: u21) bool {
    return (cp >= 0x0590 and cp <= 0x08FF) or
        (cp >= 0xFB1D and cp <= 0xFDFF) or
        (cp >= 0xFE70 and cp <= 0xFEFF) or
        (cp >= 0x10800 and cp <= 0x10FFF) or
        (cp >= 0x1E800 and cp <= 0x1EFFF);
}

fn classify(cell: Cell) Class {
    // Wide cells and their spacers must never be split or reversed.
    if (cell.wide != .narrow) return .l;
    const cp = cell.codepoint();
    return switch (cp) {
        0, ' ', '\t' => .ws,
        '0'...'9', 0x0660...0x0669, 0x06F0...0x06F9 => .en,
        '+', '-' => .es,
        ',', '.', ':', '/', 0x00A0 => .cs,
        '#', '$', '%', 0x00A2...0x00A5, 0x00B0, 0x2030, 0x20A0...0x20CF => .et,
        // Box drawing and block elements: hard separators.
        0x2500...0x259F => .sep,
        else => if (isRtlChar(cp))
            .r
        else if (cp < 0x80)
            (if (std.ascii.isAlphabetic(@intCast(cp))) .l else .on)
        else if ((cp >= 0x00A1 and cp <= 0x00BF) or
            (cp >= 0x2000 and cp <= 0x2BFF) or
            (cp >= 0x3000 and cp <= 0x303F))
            .on
        else
            .l,
    };
}

/// Resolves the levels of one segment in place (`classes` and `levels`
/// share memory). A segment whose first letter is RTL is laid out as an
/// RTL paragraph (P2, P3) from that letter on; anything before it, such as
/// indentation, a bullet or "5.", stays at the left. Trailing blanks keep
/// their place, so text stays left-aligned.
fn resolveSegment(classes: []Class, levels: []u8) void {
    const first = for (classes, 0..) |k, idx| {
        if (k == .l or k == .r) break idx;
    } else {
        @memset(levels, 0);
        return;
    };
    const rtl = classes[first] == .r;
    const start: usize = if (rtl) first else 0;
    var end = classes.len;
    while (end > start and classes[end - 1] == .ws) end -= 1;

    // W2, W7: the direction each cell shows its neighbours. Numbers count
    // as RTL (N1) unless they follow LTR text (W7).
    const l: u8 = 0;
    const r: u8 = 1;
    const num: u8 = 2;
    const neutral: u8 = 3;
    var prev_rtl = rtl;
    for (classes[start..end], levels[start..end]) |k, *d| {
        d.* = switch (k) {
            .l => dir: {
                prev_rtl = false;
                break :dir l;
            },
            .r => dir: {
                prev_rtl = true;
                break :dir r;
            },
            .en => if (prev_rtl) num else l,
            .es, .cs, .et, .ws, .on, .sep => neutral,
        };
    }

    // N1, N2: neutrals between two sides of the same direction take it,
    // otherwise the paragraph direction. The segment edges count as the
    // paragraph direction.
    const base_dir = if (rtl) r else l;
    var i = start;
    while (i < end) {
        if (levels[i] != neutral) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < end and levels[j] == neutral) j += 1;
        const before = if (i > start) @min(levels[i - 1], r) else base_dir;
        const after = if (j < end) @min(levels[j], r) else base_dir;
        @memset(levels[i..j], if (before == after) before else base_dir);
        i = j;
    }

    // I1, I2: directions to levels.
    for (levels[start..end]) |*d| d.* = switch (d.*) {
        l => if (rtl) 2 else 0,
        r => 1,
        else => 2, // num
    };
    @memset(levels[0..start], 0);
    @memset(levels[end..], 0);
}

/// Resolves the layout of a row, or returns null when the row has no RTL
/// text (the common case, which costs one scan and no allocation).
pub fn resolve(alloc: std.mem.Allocator, cells: []const Cell) !?Row {
    for (cells) |c| {
        if (c.wide == .narrow and isRtlChar(c.codepoint())) break;
    } else return null;

    const len = cells.len;
    const levels = try alloc.alloc(u8, len);
    errdefer alloc.free(levels);
    const xs = try alloc.alloc(X, len * 2);
    const visual = xs[0..len];
    const logical = xs[len..];

    // `levels` first holds classes, then resolved levels.
    const classes: []Class = @ptrCast(levels);
    for (cells, classes) |c, *k| k.* = classify(c);

    // Two or more blanks in a row separate columns or panes.
    var i: usize = 0;
    while (i < len) {
        if (classes[i] != .ws) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < len and classes[j] == .ws) j += 1;
        if (j - i >= 2) @memset(classes[i..j], .sep);
        i = j;
    }

    // W4: a single separator between two digits joins the number.
    for (1..len -| 1) |k| {
        if ((classes[k] == .es or classes[k] == .cs) and
            classes[k - 1] == .en and classes[k + 1] == .en) classes[k] = .en;
    }
    // W5: number signs next to digits join the number.
    i = 0;
    while (i < len) {
        if (classes[i] != .et) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < len and classes[j] == .et) j += 1;
        if ((i > 0 and classes[i - 1] == .en) or (j < len and classes[j] == .en))
            @memset(classes[i..j], .en);
        i = j;
    }

    // Each segment between hard separators is laid out on its own.
    i = 0;
    while (i < len) {
        if (classes[i] == .sep) {
            levels[i] = 0;
            i += 1;
            continue;
        }
        var j = i;
        while (j < len and classes[j] != .sep) j += 1;
        resolveSegment(classes[i..j], levels[i..j]);
        i = j;
    }

    // L2: reverse every run at level >= 2, then every run at level >= 1.
    for (logical, 0..) |*o, k| o.* = @intCast(k);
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
            std.mem.reverse(X, logical[i..j]);
            i = j;
        }
    }
    for (logical, 0..) |l, v| visual[l] = @intCast(v);

    return .{ .levels = levels, .visual = visual, .logical = logical };
}

/// L4: the glyph to draw for `cp` in right-to-left text.
pub fn mirror(cp: u21) u21 {
    return switch (cp) {
        '(' => ')',
        ')' => '(',
        '[' => ']',
        ']' => '[',
        '{' => '}',
        '}' => '{',
        '<' => '>',
        '>' => '<',
        0x00AB => 0x00BB,
        0x00BB => 0x00AB,
        0x2039 => 0x203A,
        0x203A => 0x2039,
        else => cp,
    };
}

fn testCells(buf: []Cell, str: []const u8) ![]Cell {
    var n: usize = 0;
    var it = (try std.unicode.Utf8View.init(str)).iterator();
    while (it.nextCodepoint()) |cp| : (n += 1) buf[n] = .init(cp);
    return buf[0..n];
}

/// Draws `cells` in visual order, without mirroring.
fn testVisual(buf: []u8, cells: []const Cell, row: ?Row) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (0..cells.len) |v| {
        const l = if (row) |r| r.logical[v] else v;
        var cp_buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cells[l].codepoint(), &cp_buf);
        try w.writeAll(cp_buf[0..n]);
    }
    return w.buffered();
}

test "bidi matches UAX #9 on terminal text" {
    const testing = std.testing;
    // Expected output from python-bidi (no mirroring): text before the
    // first letter stays, the rest in the direction of that letter.
    const cases = [_][2][]const u8{
        .{ "ab שלום 12 עולם cd", "ab םלוע 12 םולש cd" },
        .{ "גרסה 1.4.0 יצאה", "האצי 1.4.0 הסרג" },
        .{ "בשעה 10:30 בבוקר", "רקובב 10:30 העשב" },
        .{ "תאריך 2026-12-15 היום", "םויה 2026-12-15 ךיראת" },
        .{ "הנחה של 50% היום", "םויה 50% לש החנה" },
        .{ "שלום (עולם) טוב", "בוט )םלוע( םולש" },
        .{ "א -> ב", "ב >- א" },
        .{ "הקובץ src/main.ts עודכן", "ןכדוע src/main.ts ץבוקה" },
        .{ "יש לי 25 תפוחים ו-3 בננות.", ".תוננב 3-ו םיחופת 25 יל שי" },
        .{ "מחיר ₪100 בלבד", "דבלב ₪100 ריחמ" },
        .{ "1. שלום עולם", "1. םלוע םולש" },
        .{ "5. הקובץ src/main.ts עודכן בהצלחה", "5. החלצהב ןכדוע src/main.ts ץבוקה" },
        .{ "⏺ הקובץ src/main.ts עודכן", "⏺ ןכדוע src/main.ts ץבוקה" },
        .{ "  שלום world 25 עולם", "  םלוע world 25 םולש" },
        .{ "2. תאריך 2026-12-15, הנחה של 50% על ₪100", "2. ₪100 לע 50% לש החנה ,2026-12-15 ךיראת" },
    };
    for (cases) |c| {
        var cells_buf: [64]Cell = undefined;
        const cells = try testCells(&cells_buf, c[0]);
        const row = (try resolve(testing.allocator, cells)).?;
        defer row.deinit(testing.allocator);
        var out: [256]u8 = undefined;
        try testing.expectEqualStrings(c[1], try testVisual(&out, cells, row));
        for (row.logical, 0..) |l, v| try testing.expectEqual(v, row.visual[l]);
    }
}

test "bidi keeps table columns and wide cells in place" {
    const testing = std.testing;
    const cases = [_][2][]const u8{
        .{ "│ שם │ 42 │ עיר │", "│ םש │ 42 │ ריע │" },
        .{ "שלום  עולם", "םולש  םלוע" },
        .{ "Hello  │ שלום עולם │  ok", "Hello  │ םלוע םולש │  ok" },
        .{ "שלום עולם   ", "םלוע םולש   " },
    };
    for (cases) |c| {
        var cells_buf: [64]Cell = undefined;
        const cells = try testCells(&cells_buf, c[0]);
        const row = (try resolve(testing.allocator, cells)).?;
        defer row.deinit(testing.allocator);
        var out: [256]u8 = undefined;
        try testing.expectEqualStrings(c[1], try testVisual(&out, cells, row));
    }

    // A wide cell between Hebrew words stays put with its spacer.
    var cells_buf: [16]Cell = undefined;
    const cells = try testCells(&cells_buf, "אב 中_ גד");
    cells[3].wide = .wide;
    cells[4] = .{ .wide = .spacer_tail };
    const row = (try resolve(testing.allocator, cells)).?;
    defer row.deinit(testing.allocator);
    try testing.expectEqual(3, row.visual[3]);
    try testing.expectEqual(4, row.visual[4]);
}

test "bidi skips rows without RTL text" {
    var cells_buf: [64]Cell = undefined;
    const cells = try testCells(&cells_buf, "plain English (1.4.0) -> ok");
    try std.testing.expectEqual(null, try resolve(std.testing.allocator, cells));
}

test "bidi mirrors brackets" {
    try std.testing.expectEqual(')', mirror('('));
    try std.testing.expectEqual('<', mirror('>'));
    try std.testing.expectEqual('a', mirror('a'));
}
