//! Terminal Unicode display width (WCWidth) and grapheme cluster helpers.
//! Pure Zig 0.16 — zero heap allocations, compile-time verified range tables.

const std = @import("std");

pub const Range = struct {
    lo: u21,
    hi: u21,
};

const zero_width_ranges = [_]Range{
    .{ .lo = 0x0000, .hi = 0x001F }, // C0 controls
    .{ .lo = 0x007F, .hi = 0x009F }, // DEL + C1 controls
    .{ .lo = 0x0300, .hi = 0x036F }, // Combining Diacritical Marks
    .{ .lo = 0x0483, .hi = 0x0489 }, // Combining Cyrillic
    .{ .lo = 0x0591, .hi = 0x05BD }, // Hebrew combining
    .{ .lo = 0x05BF, .hi = 0x05BF },
    .{ .lo = 0x05C1, .hi = 0x05C2 },
    .{ .lo = 0x05C4, .hi = 0x05C5 },
    .{ .lo = 0x05C7, .hi = 0x05C7 },
    .{ .lo = 0x0610, .hi = 0x061A }, // Arabic combining
    .{ .lo = 0x064B, .hi = 0x065F },
    .{ .lo = 0x0670, .hi = 0x0670 },
    .{ .lo = 0x06D6, .hi = 0x06DC },
    .{ .lo = 0x06DF, .hi = 0x06E4 },
    .{ .lo = 0x06E7, .hi = 0x06E8 },
    .{ .lo = 0x06EA, .hi = 0x06ED },
    .{ .lo = 0x1AB0, .hi = 0x1AFF }, // Combining Diacritical Marks Extended
    .{ .lo = 0x1DC0, .hi = 0x1DFF }, // Combining Diacritical Marks Supplement
    .{ .lo = 0x200B, .hi = 0x200F }, // ZWSP, ZWNJ, ZWJ, LRM, RLM
    .{ .lo = 0x202A, .hi = 0x202E }, // Bidi formatting
    .{ .lo = 0x2060, .hi = 0x206F }, // Word Joiner & invisible operators
    .{ .lo = 0x20D0, .hi = 0x20FF }, // Combining Diacritical Marks for Symbols
    .{ .lo = 0xFE00, .hi = 0xFE0F }, // Variation Selectors
    .{ .lo = 0xFE20, .hi = 0xFE2F }, // Combining Half Marks
    .{ .lo = 0xFEFF, .hi = 0xFEFF }, // BOM / ZWNBSP
    .{ .lo = 0xE0100, .hi = 0xE01EF }, // Variation Selectors Supplement
};

const wide_ranges = [_]Range{
    .{ .lo = 0x1100, .hi = 0x115F }, // Hangul Jamo
    .{ .lo = 0x231A, .hi = 0x231B }, // Watch / Hourglass
    .{ .lo = 0x2329, .hi = 0x232A },
    .{ .lo = 0x23E9, .hi = 0x23F3 }, // Media & timer emojis
    .{ .lo = 0x25FD, .hi = 0x25FE }, // Medium squares
    .{ .lo = 0x2614, .hi = 0x2615 }, // Umbrella / Hot beverage
    .{ .lo = 0x2648, .hi = 0x2653 }, // Zodiac
    .{ .lo = 0x267F, .hi = 0x267F },
    .{ .lo = 0x2693, .hi = 0x2693 },
    .{ .lo = 0x26A1, .hi = 0x26A1 },
    .{ .lo = 0x26AA, .hi = 0x26AB },
    .{ .lo = 0x26BD, .hi = 0x26BE },
    .{ .lo = 0x26C4, .hi = 0x26C5 },
    .{ .lo = 0x26CE, .hi = 0x26CE },
    .{ .lo = 0x26D4, .hi = 0x26D4 },
    .{ .lo = 0x26EA, .hi = 0x26EA },
    .{ .lo = 0x26F2, .hi = 0x26F3 },
    .{ .lo = 0x26F5, .hi = 0x26F5 },
    .{ .lo = 0x26FA, .hi = 0x26FA },
    .{ .lo = 0x26FD, .hi = 0x26FD },
    .{ .lo = 0x2705, .hi = 0x2705 }, // White heavy check mark
    .{ .lo = 0x270A, .hi = 0x270B },
    .{ .lo = 0x2728, .hi = 0x2728 },
    .{ .lo = 0x274C, .hi = 0x274C },
    .{ .lo = 0x274E, .hi = 0x274E },
    .{ .lo = 0x2753, .hi = 0x2755 },
    .{ .lo = 0x2757, .hi = 0x2757 },
    .{ .lo = 0x2795, .hi = 0x2797 },
    .{ .lo = 0x27B0, .hi = 0x27B0 },
    .{ .lo = 0x27BF, .hi = 0x27BF },
    .{ .lo = 0x2E80, .hi = 0x303E }, // CJK Radicals..Ideographic Symbols (excl 0x303F)
    .{ .lo = 0x3040, .hi = 0xA4CF }, // Hiragana, Katakana, CJK Unified, Yi
    .{ .lo = 0xAC00, .hi = 0xD7A3 }, // Hangul Syllables
    .{ .lo = 0xF900, .hi = 0xFAFF }, // CJK Compatibility Ideographs
    .{ .lo = 0xFE10, .hi = 0xFE19 }, // Vertical Forms
    .{ .lo = 0xFE30, .hi = 0xFE6F }, // CJK Compatibility Forms
    .{ .lo = 0xFF00, .hi = 0xFF60 }, // Fullwidth Forms
    .{ .lo = 0xFFE0, .hi = 0xFFE6 }, // Fullwidth Symbols
    .{ .lo = 0x1F004, .hi = 0x1F004 },
    .{ .lo = 0x1F0CF, .hi = 0x1F0CF },
    .{ .lo = 0x1F18E, .hi = 0x1F18E },
    .{ .lo = 0x1F191, .hi = 0x1F19A },
    .{ .lo = 0x1F1E6, .hi = 0x1F1FF }, // Regional Indicators
    .{ .lo = 0x1F200, .hi = 0x1F2FF }, // Enclosed Ideographic Supplement
    .{ .lo = 0x1F300, .hi = 0x1F64F }, // Misc Symbols & Emoticons
    .{ .lo = 0x1F680, .hi = 0x1F6FF }, // Transport & Map Symbols
    .{ .lo = 0x1F900, .hi = 0x1F9FF }, // Supplemental Symbols & Pictographs
    .{ .lo = 0x1FA70, .hi = 0x1FAFF }, // Extended-A Emoji
    .{ .lo = 0x20000, .hi = 0x3FFFD }, // CJK Extensions B..I
};

comptime {
    verifySorted(&zero_width_ranges);
    verifySorted(&wide_ranges);
}

fn verifySorted(comptime table: []const Range) void {
    for (table, 0..) |r, idx| {
        if (r.lo > r.hi) @compileError("Range lo > hi");
        if (idx > 0 and table[idx - 1].hi >= r.lo) @compileError("Ranges not strictly sorted/non-overlapping");
    }
}

fn inRanges(table: []const Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = table[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

pub fn isCombining(cp: u21) bool {
    return cp >= 0x0300 and inRanges(&zero_width_ranges, cp);
}

pub fn isZeroWidthJoiner(cp: u21) bool {
    return cp == 0x200D;
}

pub fn isEmojiPresentation(cp: u21) bool {
    return (cp >= 0x1F000 and inRanges(&wide_ranges, cp)) or
        (cp >= 0x231A and cp <= 0x27BF and inRanges(&wide_ranges, cp));
}

pub fn isBoxDrawing(cp: u21) bool {
    return (cp >= 0x2500 and cp <= 0x257F) or (cp >= 0x2580 and cp <= 0x259F);
}

pub fn isSkinToneModifier(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

/// Terminal cell display width of a Unicode scalar value (0, 1, or 2).
pub fn charWidth(cp: u21) u8 {
    if (cp >= 0x20 and cp < 0x7F) return 1; // Fast path for printable ASCII
    if (inRanges(&zero_width_ranges, cp)) return 0;
    if (inRanges(&wide_ranges, cp)) return 2;
    return 1;
}

/// Returns true if `next` attaches to `prev` as part of the same grapheme cluster.
pub fn extendsCluster(prev: u21, next: u21) bool {
    if (prev == 0) return false;
    if (next == 0x200D) return true; // ZWJ
    if (next == 0xFE0E or next == 0xFE0F) return true; // Variation selectors
    if (isSkinToneModifier(next)) return true;
    if (isCombining(next)) return true;
    return false;
}

/// Total display column width of a UTF-8 string (handles FE0F emoji upgrade,
/// ZWJ emoji sequences, skin-tone modifiers, combining marks, and invalid UTF-8).
pub fn stringWidth(utf8: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    var prev_cp: u21 = 0;
    var prev_w: u8 = 0;
    var after_zwj = false;

    while (i < utf8.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            total += 1;
            prev_cp = 0xFFFD;
            prev_w = 1;
            after_zwj = false;
            i += 1;
            continue;
        };
        if (i + seq_len > utf8.len) {
            total += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            total += 1;
            prev_cp = 0xFFFD;
            prev_w = 1;
            after_zwj = false;
            i += 1;
            continue;
        };
        i += seq_len;

        if (cp == 0x200D) {
            after_zwj = true;
            continue;
        }
        if (after_zwj) {
            // Joined emoji glyph stays within the existing cluster width (upgrading to 2 if needed).
            if (prev_w < 2 and charWidth(cp) == 2) {
                total += 2 - prev_w;
                prev_w = 2;
            }
            after_zwj = false;
            continue;
        }
        if (cp == 0xFE0F) {
            // Emoji presentation selector upgrades text-default pictographs (e.g. U+2764 heart) to 2.
            if (prev_cp != 0 and prev_w == 1 and prev_cp >= 0x203C) {
                total += 1;
                prev_w = 2;
            }
            continue;
        }
        if (isSkinToneModifier(cp) and prev_cp != 0) {
            continue;
        }
        const w = charWidth(cp);
        total += w;
        if (w > 0) {
            prev_cp = cp;
            prev_w = w;
        }
    }
    return total;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "ASCII, controls, Spanish accents, and combining marks" {
    try testing.expectEqual(@as(u8, 1), charWidth('A'));
    try testing.expectEqual(@as(u8, 0), charWidth(0));
    try testing.expectEqual(@as(u8, 0), charWidth('\n'));
    try testing.expectEqual(@as(u8, 0), charWidth(0x7F));
    try testing.expectEqual(@as(u8, 1), charWidth(0x00F1)); // ñ
    try testing.expectEqual(@as(u8, 1), charWidth(0x00E1)); // á
    try testing.expectEqual(@as(u8, 0), charWidth(0x0301)); // combining acute
    try testing.expectEqual(@as(usize, 1), stringWidth("e\u{0301}"));
}

test "TUI symbols: box-drawing, Braille spinners, checkmarks, bullets are width 1" {
    for ([_]u21{ '─', '│', '╭', '╮', '╰', '╯', '⠋', '⠙', '⠹', '✓', '✗', '●', '·', 0xE0B0 }) |cp| {
        try testing.expectEqual(@as(u8, 1), charWidth(cp));
    }
    try testing.expect(isBoxDrawing('╭'));
    try testing.expect(!isBoxDrawing('A'));
}

test "CJK and emojis are width 2" {
    for ([_]u21{ '漢', '字', 'あ', '한', '🚀', '🔥', '✅' }) |cp| {
        try testing.expectEqual(@as(u8, 2), charWidth(cp));
    }
    try testing.expect(isEmojiPresentation('🚀'));
}

test "stringWidth handles mixed TUI status lines, FE0F, ZWJ, and invalid UTF-8" {
    try testing.expectEqual(@as(usize, 2), stringWidth("❤️"));
    try testing.expectEqual(@as(usize, 2), stringWidth("👨‍👩‍👧"));
    // "● Codex [DEV] ⠋ 漢字 🚀 ✓"
    // 1+1+5+1+5+1+1+1+4+1+2+1+1 = 25
    try testing.expectEqual(@as(usize, 25), stringWidth("● Codex [DEV] ⠋ 漢字 🚀 ✓"));
    try testing.expectEqual(@as(usize, 2), stringWidth(&.{ 0xFF, 'a' }));
    try testing.expect(extendsCluster('e', 0x0301));
    try testing.expect(extendsCluster('❤', 0xFE0F));
    try testing.expect(!extendsCluster('a', 'b'));
}
