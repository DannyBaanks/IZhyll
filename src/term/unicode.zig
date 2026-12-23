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
    .{ .lo = 0xE0001, .hi = 0xE007F }, // Tags
    .{ .lo = 0xE0100, .hi = 0xE01EF }, // Variation Selectors Supplement
};

const wide_ranges = [_]Range{
    .{ .lo = 0x1100, .hi = 0x115F }, // Hangul Jamo
    .{ .lo = 0x231A, .hi = 0x231B },
    .{ .lo = 0x2329, .hi = 0x232A },
    .{ .lo = 0x23E9, .hi = 0x23EC },
    .{ .lo = 0x23F0, .hi = 0x23F0 },
    .{ .lo = 0x23F3, .hi = 0x23F3 },
    .{ .lo = 0x25FD, .hi = 0x25FE },
    .{ .lo = 0x2614, .hi = 0x2615 },
    .{ .lo = 0x2648, .hi = 0x2653 },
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
    .{ .lo = 0x2705, .hi = 0x2705 },
    .{ .lo = 0x270A, .hi = 0x270B },
    .{ .lo = 0x2728, .hi = 0x2728 },
    .{ .lo = 0x274C, .hi = 0x274C },
    .{ .lo = 0x274E, .hi = 0x274E },
    .{ .lo = 0x2753, .hi = 0x2755 },
    .{ .lo = 0x2757, .hi = 0x2757 },
    .{ .lo = 0x2795, .hi = 0x2797 },
    .{ .lo = 0x27B0, .hi = 0x27B0 },
    .{ .lo = 0x27BF, .hi = 0x27BF },
    .{ .lo = 0x2B1B, .hi = 0x2B1C },
    .{ .lo = 0x2B50, .hi = 0x2B50 },
    .{ .lo = 0x2B55, .hi = 0x2B55 },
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
    .{ .lo = 0x1F200, .hi = 0x1F202 },
    .{ .lo = 0x1F210, .hi = 0x1F23B },
    .{ .lo = 0x1F240, .hi = 0x1F248 },
    .{ .lo = 0x1F250, .hi = 0x1F251 },
    .{ .lo = 0x1F260, .hi = 0x1F265 },
    .{ .lo = 0x1F300, .hi = 0x1F320 },
    .{ .lo = 0x1F32D, .hi = 0x1F335 },
    .{ .lo = 0x1F337, .hi = 0x1F37C },
    .{ .lo = 0x1F37E, .hi = 0x1F393 },
    .{ .lo = 0x1F3A0, .hi = 0x1F3CA },
    .{ .lo = 0x1F3CF, .hi = 0x1F3D3 },
    .{ .lo = 0x1F3E0, .hi = 0x1F3F0 },
    .{ .lo = 0x1F3F4, .hi = 0x1F3F4 },
    .{ .lo = 0x1F3F8, .hi = 0x1F43E },
    .{ .lo = 0x1F440, .hi = 0x1F440 },
    .{ .lo = 0x1F442, .hi = 0x1F4FC },
    .{ .lo = 0x1F4FF, .hi = 0x1F53D },
    .{ .lo = 0x1F54B, .hi = 0x1F54E },
    .{ .lo = 0x1F550, .hi = 0x1F567 },
    .{ .lo = 0x1F57A, .hi = 0x1F57A },
    .{ .lo = 0x1F595, .hi = 0x1F596 },
    .{ .lo = 0x1F5A4, .hi = 0x1F5A4 },
    .{ .lo = 0x1F5FB, .hi = 0x1F64F },
    .{ .lo = 0x1F680, .hi = 0x1F6C5 },
    .{ .lo = 0x1F6CC, .hi = 0x1F6CC },
    .{ .lo = 0x1F6D0, .hi = 0x1F6D2 },
    .{ .lo = 0x1F6D5, .hi = 0x1F6D7 },
    .{ .lo = 0x1F6DC, .hi = 0x1F6DF },
    .{ .lo = 0x1F6EB, .hi = 0x1F6EC },
    .{ .lo = 0x1F6F4, .hi = 0x1F6FC },
    .{ .lo = 0x1F7E0, .hi = 0x1F7EB },
    .{ .lo = 0x1F7F0, .hi = 0x1F7F0 },
    .{ .lo = 0x1F90C, .hi = 0x1F93A },
    .{ .lo = 0x1F93C, .hi = 0x1F945 },
    .{ .lo = 0x1F947, .hi = 0x1F9FF },
    .{ .lo = 0x1FA70, .hi = 0x1FAFF }, // Extended-A Emoji
    .{ .lo = 0x20000, .hi = 0x3FFFD }, // CJK Extensions B..I
};

/// Emoji drawn as text unless U+FE0F follows (Emoji=Yes, Emoji_Presentation=No). Unicode 15.
const text_default_emoji_ranges = [_]Range{
    .{ .lo = 0x0023, .hi = 0x0023 },
    .{ .lo = 0x002A, .hi = 0x002A },
    .{ .lo = 0x0030, .hi = 0x0039 },
    .{ .lo = 0x00A9, .hi = 0x00A9 },
    .{ .lo = 0x00AE, .hi = 0x00AE },
    .{ .lo = 0x203C, .hi = 0x203C },
    .{ .lo = 0x2049, .hi = 0x2049 },
    .{ .lo = 0x2122, .hi = 0x2122 },
    .{ .lo = 0x2139, .hi = 0x2139 },
    .{ .lo = 0x2194, .hi = 0x2199 },
    .{ .lo = 0x21A9, .hi = 0x21AA },
    .{ .lo = 0x2328, .hi = 0x2328 },
    .{ .lo = 0x23CF, .hi = 0x23CF },
    .{ .lo = 0x23ED, .hi = 0x23EF },
    .{ .lo = 0x23F1, .hi = 0x23F2 },
    .{ .lo = 0x23F8, .hi = 0x23FA },
    .{ .lo = 0x24C2, .hi = 0x24C2 },
    .{ .lo = 0x25AA, .hi = 0x25AB },
    .{ .lo = 0x25B6, .hi = 0x25B6 },
    .{ .lo = 0x25C0, .hi = 0x25C0 },
    .{ .lo = 0x25FB, .hi = 0x25FC },
    .{ .lo = 0x2600, .hi = 0x2604 },
    .{ .lo = 0x260E, .hi = 0x260E },
    .{ .lo = 0x2611, .hi = 0x2611 },
    .{ .lo = 0x2618, .hi = 0x2618 },
    .{ .lo = 0x261D, .hi = 0x261D },
    .{ .lo = 0x2620, .hi = 0x2620 },
    .{ .lo = 0x2622, .hi = 0x2623 },
    .{ .lo = 0x2626, .hi = 0x2626 },
    .{ .lo = 0x262A, .hi = 0x262A },
    .{ .lo = 0x262E, .hi = 0x262F },
    .{ .lo = 0x2638, .hi = 0x263A },
    .{ .lo = 0x2640, .hi = 0x2640 },
    .{ .lo = 0x2642, .hi = 0x2642 },
    .{ .lo = 0x265F, .hi = 0x2660 },
    .{ .lo = 0x2663, .hi = 0x2663 },
    .{ .lo = 0x2665, .hi = 0x2666 },
    .{ .lo = 0x2668, .hi = 0x2668 },
    .{ .lo = 0x267B, .hi = 0x267B },
    .{ .lo = 0x267E, .hi = 0x267E },
    .{ .lo = 0x2692, .hi = 0x2692 },
    .{ .lo = 0x2694, .hi = 0x2697 },
    .{ .lo = 0x2699, .hi = 0x2699 },
    .{ .lo = 0x269B, .hi = 0x269C },
    .{ .lo = 0x26A0, .hi = 0x26A0 },
    .{ .lo = 0x26A7, .hi = 0x26A7 },
    .{ .lo = 0x26B0, .hi = 0x26B1 },
    .{ .lo = 0x26C8, .hi = 0x26C8 },
    .{ .lo = 0x26CF, .hi = 0x26CF },
    .{ .lo = 0x26D1, .hi = 0x26D1 },
    .{ .lo = 0x26D3, .hi = 0x26D3 },
    .{ .lo = 0x26E9, .hi = 0x26E9 },
    .{ .lo = 0x26F0, .hi = 0x26F1 },
    .{ .lo = 0x26F4, .hi = 0x26F4 },
    .{ .lo = 0x26F7, .hi = 0x26F9 },
    .{ .lo = 0x2702, .hi = 0x2702 },
    .{ .lo = 0x2708, .hi = 0x2709 },
    .{ .lo = 0x270C, .hi = 0x270D },
    .{ .lo = 0x270F, .hi = 0x270F },
    .{ .lo = 0x2712, .hi = 0x2712 },
    .{ .lo = 0x2714, .hi = 0x2714 },
    .{ .lo = 0x2716, .hi = 0x2716 },
    .{ .lo = 0x271D, .hi = 0x271D },
    .{ .lo = 0x2721, .hi = 0x2721 },
    .{ .lo = 0x2733, .hi = 0x2734 },
    .{ .lo = 0x2744, .hi = 0x2744 },
    .{ .lo = 0x2747, .hi = 0x2747 },
    .{ .lo = 0x2763, .hi = 0x2764 },
    .{ .lo = 0x27A1, .hi = 0x27A1 },
    .{ .lo = 0x2934, .hi = 0x2935 },
    .{ .lo = 0x2B05, .hi = 0x2B07 },
    .{ .lo = 0x3030, .hi = 0x3030 },
    .{ .lo = 0x303D, .hi = 0x303D },
    .{ .lo = 0x3297, .hi = 0x3297 },
    .{ .lo = 0x3299, .hi = 0x3299 },
    .{ .lo = 0x1F170, .hi = 0x1F171 },
    .{ .lo = 0x1F17E, .hi = 0x1F17F },
    .{ .lo = 0x1F202, .hi = 0x1F202 },
    .{ .lo = 0x1F237, .hi = 0x1F237 },
    .{ .lo = 0x1F321, .hi = 0x1F321 },
    .{ .lo = 0x1F324, .hi = 0x1F32C },
    .{ .lo = 0x1F336, .hi = 0x1F336 },
    .{ .lo = 0x1F37D, .hi = 0x1F37D },
    .{ .lo = 0x1F396, .hi = 0x1F397 },
    .{ .lo = 0x1F399, .hi = 0x1F39B },
    .{ .lo = 0x1F39E, .hi = 0x1F39F },
    .{ .lo = 0x1F3CB, .hi = 0x1F3CE },
    .{ .lo = 0x1F3D4, .hi = 0x1F3DF },
    .{ .lo = 0x1F3F3, .hi = 0x1F3F3 },
    .{ .lo = 0x1F3F5, .hi = 0x1F3F5 },
    .{ .lo = 0x1F3F7, .hi = 0x1F3F7 },
    .{ .lo = 0x1F43F, .hi = 0x1F43F },
    .{ .lo = 0x1F441, .hi = 0x1F441 },
    .{ .lo = 0x1F4FD, .hi = 0x1F4FD },
    .{ .lo = 0x1F549, .hi = 0x1F54A },
    .{ .lo = 0x1F56F, .hi = 0x1F570 },
    .{ .lo = 0x1F573, .hi = 0x1F579 },
    .{ .lo = 0x1F587, .hi = 0x1F587 },
    .{ .lo = 0x1F58A, .hi = 0x1F58D },
    .{ .lo = 0x1F590, .hi = 0x1F590 },
    .{ .lo = 0x1F5A5, .hi = 0x1F5A5 },
    .{ .lo = 0x1F5A8, .hi = 0x1F5A8 },
    .{ .lo = 0x1F5B1, .hi = 0x1F5B2 },
    .{ .lo = 0x1F5BC, .hi = 0x1F5BC },
    .{ .lo = 0x1F5C2, .hi = 0x1F5C4 },
    .{ .lo = 0x1F5D1, .hi = 0x1F5D3 },
    .{ .lo = 0x1F5DC, .hi = 0x1F5DE },
    .{ .lo = 0x1F5E1, .hi = 0x1F5E1 },
    .{ .lo = 0x1F5E3, .hi = 0x1F5E3 },
    .{ .lo = 0x1F5E8, .hi = 0x1F5E8 },
    .{ .lo = 0x1F5EF, .hi = 0x1F5EF },
    .{ .lo = 0x1F5F3, .hi = 0x1F5F3 },
    .{ .lo = 0x1F5FA, .hi = 0x1F5FA },
    .{ .lo = 0x1F6CB, .hi = 0x1F6CB },
    .{ .lo = 0x1F6CD, .hi = 0x1F6CF },
    .{ .lo = 0x1F6E0, .hi = 0x1F6E5 },
    .{ .lo = 0x1F6E9, .hi = 0x1F6E9 },
    .{ .lo = 0x1F6F0, .hi = 0x1F6F0 },
    .{ .lo = 0x1F6F3, .hi = 0x1F6F3 },
};

/// Characters U+200D can join into one emoji (Extended_Pictographic). Unicode 15.
const pictographic_ranges = [_]Range{
    .{ .lo = 0x00A9, .hi = 0x00A9 },
    .{ .lo = 0x00AE, .hi = 0x00AE },
    .{ .lo = 0x203C, .hi = 0x203C },
    .{ .lo = 0x2049, .hi = 0x2049 },
    .{ .lo = 0x2122, .hi = 0x2122 },
    .{ .lo = 0x2139, .hi = 0x2139 },
    .{ .lo = 0x2194, .hi = 0x2199 },
    .{ .lo = 0x21A9, .hi = 0x21AA },
    .{ .lo = 0x231A, .hi = 0x231B },
    .{ .lo = 0x2328, .hi = 0x2328 },
    .{ .lo = 0x2388, .hi = 0x2388 },
    .{ .lo = 0x23CF, .hi = 0x23CF },
    .{ .lo = 0x23E9, .hi = 0x23F3 },
    .{ .lo = 0x23F8, .hi = 0x23FA },
    .{ .lo = 0x24C2, .hi = 0x24C2 },
    .{ .lo = 0x25AA, .hi = 0x25AB },
    .{ .lo = 0x25B6, .hi = 0x25B6 },
    .{ .lo = 0x25C0, .hi = 0x25C0 },
    .{ .lo = 0x25FB, .hi = 0x25FE },
    .{ .lo = 0x2600, .hi = 0x2605 },
    .{ .lo = 0x2607, .hi = 0x2612 },
    .{ .lo = 0x2614, .hi = 0x2685 },
    .{ .lo = 0x2690, .hi = 0x2705 },
    .{ .lo = 0x2708, .hi = 0x2712 },
    .{ .lo = 0x2714, .hi = 0x2714 },
    .{ .lo = 0x2716, .hi = 0x2716 },
    .{ .lo = 0x271D, .hi = 0x271D },
    .{ .lo = 0x2721, .hi = 0x2721 },
    .{ .lo = 0x2728, .hi = 0x2728 },
    .{ .lo = 0x2733, .hi = 0x2734 },
    .{ .lo = 0x2744, .hi = 0x2744 },
    .{ .lo = 0x2747, .hi = 0x2747 },
    .{ .lo = 0x274C, .hi = 0x274C },
    .{ .lo = 0x274E, .hi = 0x274E },
    .{ .lo = 0x2753, .hi = 0x2755 },
    .{ .lo = 0x2757, .hi = 0x2757 },
    .{ .lo = 0x2763, .hi = 0x2767 },
    .{ .lo = 0x2795, .hi = 0x2797 },
    .{ .lo = 0x27A1, .hi = 0x27A1 },
    .{ .lo = 0x27B0, .hi = 0x27B0 },
    .{ .lo = 0x27BF, .hi = 0x27BF },
    .{ .lo = 0x2934, .hi = 0x2935 },
    .{ .lo = 0x2B05, .hi = 0x2B07 },
    .{ .lo = 0x2B1B, .hi = 0x2B1C },
    .{ .lo = 0x2B50, .hi = 0x2B50 },
    .{ .lo = 0x2B55, .hi = 0x2B55 },
    .{ .lo = 0x3030, .hi = 0x3030 },
    .{ .lo = 0x303D, .hi = 0x303D },
    .{ .lo = 0x3297, .hi = 0x3297 },
    .{ .lo = 0x3299, .hi = 0x3299 },
    .{ .lo = 0x1F000, .hi = 0x1F0FF },
    .{ .lo = 0x1F10D, .hi = 0x1F10F },
    .{ .lo = 0x1F12F, .hi = 0x1F12F },
    .{ .lo = 0x1F16C, .hi = 0x1F171 },
    .{ .lo = 0x1F17E, .hi = 0x1F17F },
    .{ .lo = 0x1F18E, .hi = 0x1F18E },
    .{ .lo = 0x1F191, .hi = 0x1F19A },
    .{ .lo = 0x1F1AD, .hi = 0x1F1E5 },
    .{ .lo = 0x1F201, .hi = 0x1F20F },
    .{ .lo = 0x1F21A, .hi = 0x1F21A },
    .{ .lo = 0x1F22F, .hi = 0x1F22F },
    .{ .lo = 0x1F232, .hi = 0x1F23A },
    .{ .lo = 0x1F23C, .hi = 0x1F23F },
    .{ .lo = 0x1F249, .hi = 0x1F3FA },
    .{ .lo = 0x1F400, .hi = 0x1F53D },
    .{ .lo = 0x1F546, .hi = 0x1F64F },
    .{ .lo = 0x1F680, .hi = 0x1F6FF },
    .{ .lo = 0x1F774, .hi = 0x1F77F },
    .{ .lo = 0x1F7D5, .hi = 0x1F7FF },
    .{ .lo = 0x1F80C, .hi = 0x1F80F },
    .{ .lo = 0x1F848, .hi = 0x1F84F },
    .{ .lo = 0x1F85A, .hi = 0x1F85F },
    .{ .lo = 0x1F888, .hi = 0x1F88F },
    .{ .lo = 0x1F8AE, .hi = 0x1F8FF },
    .{ .lo = 0x1F90C, .hi = 0x1F93A },
    .{ .lo = 0x1F93C, .hi = 0x1F945 },
    .{ .lo = 0x1F947, .hi = 0x1FAFF },
    .{ .lo = 0x1FC00, .hi = 0x1FFFD },
};

/// Emoji that accept a skin tone (Emoji_Modifier_Base). Unicode 15.
const modifier_base_ranges = [_]Range{
    .{ .lo = 0x261D, .hi = 0x261D },
    .{ .lo = 0x26F9, .hi = 0x26F9 },
    .{ .lo = 0x270A, .hi = 0x270D },
    .{ .lo = 0x1F385, .hi = 0x1F385 },
    .{ .lo = 0x1F3C2, .hi = 0x1F3C4 },
    .{ .lo = 0x1F3C7, .hi = 0x1F3C7 },
    .{ .lo = 0x1F3CA, .hi = 0x1F3CC },
    .{ .lo = 0x1F442, .hi = 0x1F443 },
    .{ .lo = 0x1F446, .hi = 0x1F450 },
    .{ .lo = 0x1F466, .hi = 0x1F478 },
    .{ .lo = 0x1F47C, .hi = 0x1F47C },
    .{ .lo = 0x1F481, .hi = 0x1F483 },
    .{ .lo = 0x1F485, .hi = 0x1F487 },
    .{ .lo = 0x1F48F, .hi = 0x1F48F },
    .{ .lo = 0x1F491, .hi = 0x1F491 },
    .{ .lo = 0x1F4AA, .hi = 0x1F4AA },
    .{ .lo = 0x1F574, .hi = 0x1F575 },
    .{ .lo = 0x1F57A, .hi = 0x1F57A },
    .{ .lo = 0x1F590, .hi = 0x1F590 },
    .{ .lo = 0x1F595, .hi = 0x1F596 },
    .{ .lo = 0x1F645, .hi = 0x1F647 },
    .{ .lo = 0x1F64B, .hi = 0x1F64F },
    .{ .lo = 0x1F6A3, .hi = 0x1F6A3 },
    .{ .lo = 0x1F6B4, .hi = 0x1F6B6 },
    .{ .lo = 0x1F6C0, .hi = 0x1F6C0 },
    .{ .lo = 0x1F6CC, .hi = 0x1F6CC },
    .{ .lo = 0x1F90C, .hi = 0x1F90C },
    .{ .lo = 0x1F90F, .hi = 0x1F90F },
    .{ .lo = 0x1F918, .hi = 0x1F91F },
    .{ .lo = 0x1F926, .hi = 0x1F926 },
    .{ .lo = 0x1F930, .hi = 0x1F939 },
    .{ .lo = 0x1F93C, .hi = 0x1F93E },
    .{ .lo = 0x1F977, .hi = 0x1F977 },
    .{ .lo = 0x1F9B5, .hi = 0x1F9B6 },
    .{ .lo = 0x1F9B8, .hi = 0x1F9B9 },
    .{ .lo = 0x1F9BB, .hi = 0x1F9BB },
    .{ .lo = 0x1F9CD, .hi = 0x1F9CF },
    .{ .lo = 0x1F9D1, .hi = 0x1F9DD },
    .{ .lo = 0x1FAC3, .hi = 0x1FAC5 },
    .{ .lo = 0x1FAF0, .hi = 0x1FAF8 },
};

comptime {
    @setEvalBranchQuota(10_000);
    verifySorted(&text_default_emoji_ranges);
    verifySorted(&pictographic_ranges);
    verifySorted(&modifier_base_ranges);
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

pub fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn isTag(cp: u21) bool {
    return cp >= 0xE0020 and cp <= 0xE007F;
}

/// Longest cluster kept; further marks are dropped. The longest standard emoji has 10.
pub const max_cluster = 16;

pub const Join = enum {
    /// `next` starts its own cell.
    none,
    /// `next` belongs to the cluster, whose width does not change.
    extend,
    /// `next` belongs to the cluster and makes it two columns wide.
    widen,
};

/// How `next` relates to the cluster before it, which is `width` columns wide.
pub fn joinCluster(cluster: []const u21, width: u8, next: u21) Join {
    if (cluster.len == 0 or next < 0x300) return .none;
    const base = cluster[0];
    const last = cluster[cluster.len - 1];
    const emoji_join: Join = if (width < 2) .widen else .extend;
    if (isRegionalIndicator(next)) {
        return if (cluster.len == 1 and isRegionalIndicator(base)) emoji_join else .none;
    }
    if (isSkinToneModifier(next)) {
        const toned = if (last == 0xFE0F and cluster.len >= 2) cluster[cluster.len - 2] else last;
        return if (inRanges(&modifier_base_ranges, toned)) emoji_join else .none;
    }
    if (last == 0x200D and inRanges(&pictographic_ranges, next)) {
        return if (inRanges(&pictographic_ranges, base)) emoji_join else .none;
    }
    if (next == 0xFE0F) {
        return if (cluster.len == 1 and inRanges(&text_default_emoji_ranges, base)) emoji_join else .extend;
    }
    // Tags only spell subdivision flags; elsewhere they are invisible text and stay out.
    if (isTag(next)) return if (base == 0x1F3F4) .extend else .none;
    if (next == 0x200C or isZeroWidthJoiner(next)) return .extend;
    return if (isCombining(next) and !isFormatControl(next)) .extend else .none;
}

/// Invisible controls (zero-width space, bidi marks, word joiner, BOM, tags).
fn isFormatControl(cp: u21) bool {
    return (cp >= 0x200B and cp <= 0x200F) or (cp >= 0x202A and cp <= 0x202E) or
        (cp >= 0x2060 and cp <= 0x206F) or cp == 0xFEFF or (cp >= 0xE0001 and cp <= 0xE007F);
}

/// Walks UTF-8 text one displayed character at a time. Invalid bytes become U+FFFD.
pub const ClusterIterator = struct {
    bytes: []const u8,
    pos: usize = 0,
    buf: [max_cluster]u21 = undefined,

    pub const Cluster = struct { codepoints: []const u21, width: u8 };

    fn decode(self: *const ClusterIterator) struct { cp: u21, len: usize } {
        const rest = self.bytes[self.pos..];
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return .{ .cp = 0xFFFD, .len = 1 };
        if (len > rest.len) return .{ .cp = 0xFFFD, .len = rest.len };
        const cp = std.unicode.utf8Decode(rest[0..len]) catch return .{ .cp = 0xFFFD, .len = 1 };
        return .{ .cp = cp, .len = len };
    }

    /// The result is valid until the next call. Zero-width characters without a base are skipped.
    pub fn next(self: *ClusterIterator) ?Cluster {
        while (self.pos < self.bytes.len) {
            const first = self.decode();
            self.pos += first.len;
            var width = charWidth(first.cp);
            if (width == 0) continue;
            self.buf[0] = first.cp;
            var len: usize = 1;
            while (self.pos < self.bytes.len) {
                const item = self.decode();
                const join = joinCluster(self.buf[0..len], width, item.cp);
                if (join == .none and charWidth(item.cp) != 0) break;
                self.pos += item.len;
                if (join == .none) continue;
                if (join == .widen) width = 2;
                if (len < max_cluster) {
                    self.buf[len] = item.cp;
                    len += 1;
                }
            }
            return .{ .codepoints = self.buf[0..len], .width = width };
        }
        return null;
    }
};

/// Total display column width of a UTF-8 string, counting each cluster once.
pub fn stringWidth(utf8: []const u8) usize {
    var total: usize = 0;
    var it = ClusterIterator{ .bytes = utf8 };
    while (it.next()) |cluster| total += cluster.width;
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
}

test "emoji widths follow their default presentation" {
    for ([_]u21{ '⭐', '⬛', '⭕', '🟢', '🟡', '👍' }) |cp| try testing.expectEqual(@as(u8, 2), charWidth(cp));
    for ([_]u21{ '⚠', '❤', '⏱', '🖥', '✔' }) |cp| try testing.expectEqual(@as(u8, 1), charWidth(cp));
}

test "clusters: joined, toned, flag, keycap and accented characters count once" {
    for ([_][]const u8{ "👨‍👩‍👧", "👍🏽", "⚠️", "❤️", "🇲🇽", "1️⃣", "❤️‍🔥", "👩🏽‍💻", "☝🏽", "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}" }) |text| {
        var it = ClusterIterator{ .bytes = text };
        try testing.expectEqual(@as(u8, 2), it.next().?.width);
        try testing.expect(it.next() == null);
    }
    try testing.expectEqual(@as(usize, 1), stringWidth("e\u{0301}\u{0302}"));
    try testing.expectEqual(@as(usize, 4), stringWidth("🇲🇽🇪🇸"));
    try testing.expectEqual(@as(usize, 3), stringWidth("a🏽")); // A tone needs an emoji that takes it.
    try testing.expectEqual(Join.none, joinCluster(&.{'a'}, 1, 0x202E)); // No bidi override hidden in a cell.
    try testing.expectEqual(Join.none, joinCluster(&.{'a'}, 1, 0xE0041));
}
