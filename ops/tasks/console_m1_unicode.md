# Wave 5 (M1) Task: `src/term/unicode.zig` — Terminal Unicode Width (WCWidth) & Grapheme Helper

## Objective
Implement `src/term/unicode.zig` in Zig 0.16.0: accurate, zero-allocation terminal cell width (`0`, `1`, or `2` columns) and grapheme cluster boundary helpers so TUI borders, spinners, CJK text, Nerd Font icons, and emojis used by Codex, AGY, Claude Code, Neovim, and htop align pixel-perfectly.
Read `src/term/contracts.zig` and `docs/CONSOLE_SPEC.md` first.

## Scope & Strict Ownership
- Create ONLY `src/term/unicode.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/term/unicode.zig -j1` (no `-lc`, pure Zig, zero heap allocations).

## Required Public API

```zig
pub const Range = struct {
    lo: u21,
    hi: u21,
};

/// Terminal display width of a Unicode scalar value:
///   0 -> C0/C1 controls, DEL, zero-width combining marks, variation selectors, ZWJ (U+200D), format chars
///   2 -> East Asian Wide / Fullwidth (CJK, Hangul, Hiragana/Katakana, Fullwidth ASCII) and emoji presentation blocks
///   1 -> Printable ASCII, Latin/Cyrillic/Greek, Box Drawing (U+2500..U+257F), Block Elements (U+2580..U+259F),
///        Braille spinners (U+2800..U+28FF), Powerline / Private Use Nerd Fonts (U+E000..U+F8FF)
pub fn charWidth(cp: u21) u8

/// Total display column width of a UTF-8 string (handling variation selectors FE0E/FE0F,
/// ZWJ emoji sequences, skin-tone modifiers, and invalid UTF-8 as width-1 U+FFFD).
pub fn stringWidth(utf8: []const u8) usize

pub fn isCombining(cp: u21) bool
pub fn isZeroWidthJoiner(cp: u21) bool
pub fn isEmojiPresentation(cp: u21) bool
pub fn isBoxDrawing(cp: u21) bool

/// Given the previous base codepoint (and its assigned width) and the next incoming codepoint,
/// returns whether the next codepoint extends the previous grapheme cluster (e.g. combining mark,
/// variation selector U+FE0F/U+FE0E, skin tone modifier U+1F3FB..U+1F3FF, ZWJ U+200D).
pub fn extendsCluster(prev: u21, next: u21) bool
```

### Accuracy Requirements
- Sorted binary-searched range tables (compile-time verified sorted/non-overlapping via `comptime` check!) covering Unicode 15/16:
  - Zero-width combining/format ranges (`0x0300..0x036F`, `0x1AB0..0x1AFF`, `0x1DC0..0x1DFF`, `0x200B..0x200F`, `0x202A..0x202E`, `0x2060..0x206F`, `0x20D0..0x20FF`, `0xFE00..0xFE0F`, `0xFE20..0xFE2F`, `0xE0100..0xE01EF`, etc.).
  - Wide East Asian & Emoji ranges (`0x1100..0x115F`, `0x231A..0x231B`, `0x23E9..0x23F3`, `0x25FD..0x25FE`, `0x2614..0x2615`, `0x2648..0x2653`, `0x267F`, `0x2693`, `0x26A1`, `0x26AA..0x26AB`, `0x26BD..0x26BE`, `0x26C4..0x26C5`, `0x26CE`, `0x26D4`, `0x26EA`, `0x26F2..0x26F3`, `0x26F5`, `0x26FA`, `0x26FD`, `0x2705`, `0x270A..0x270B`, `0x2728`, `0x274C`, `0x274E`, `0x2753..0x2755`, `0x2757`, `0x2795..0x2797`, `0x27B0`, `0x27BF`, `0x2E80..0xA4CF` excluding `0x303F`, `0xAC00..0xD7A3`, `0xF900..0xFAFF`, `0xFE10..0xFE19`, `0xFE30..0xFE6F`, `0xFF00..0xFF60`, `0xFFE0..0xFFE6`, `0x1F004`, `0x1F0CF`, `0x1F18E`, `0x1F191..0x1F19A`, `0x1F1E6..0x1F1FF`, `0x1F200..0x1F2FF`, `0x1F300..0x1F64F`, `0x1F680..0x1F6FF`, `0x1F900..0x1F9FF`, `0x1FA70..0x1FAFF`, `0x20000..0x3FFFD`).
- **Critical TUI symbols MUST be width 1**: Box Drawing (`U+2500..U+257F`, e.g. `─`, `│`, `╭`, `╮`, `╰`, `╯`), Block Elements (`U+2580..U+259F`), Geometric Shapes (`●` `U+25CF`, `◆`, `▸`), Braille spinners (`⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏` `U+2800..U+28FF`), checkmarks `✓` (`U+2713`), `✗` (`U+2717`), `·` (`U+00B7`), Powerline/Nerd Font PUA (`U+E000..U+F8FF`).
- **Emoji `stringWidth`**: handles `❤️` (`U+2764` + `U+FE0F` -> width 2), `👨‍👩‍👧` (ZWJ sequence -> width 2), `🚀` (`U+1F680` -> width 2), `e\u{0301}` (combining acute -> width 1).

## Required Standalone Tests (`zig test src/term/unicode.zig -j1`)
1. ASCII printable (1), controls/NUL/DEL (0), Spanish accents `ñ`, `á`, `é` (1), combining `e\u{0301}` (1).
2. Box drawing (`╭─╮│╰─╯`), Braille spinners (`⠋⠙⠹`), checkmarks (`✓`, `✗`), `●` are all width 1.
3. CJK (`漢字`, `日本語`, `한글`) and emojis (`🚀`, `🔥`, `✅`) are width 2.
4. `stringWidth` on mixed TUI status lines (`"● Codex [DEV] ⠋ 漢字 🚀 ✓"`), ZWJ emoji sequences, and invalid UTF-8 bytes.
5. `comptime` assertion proving all range tables are strictly sorted and non-overlapping.

## Verification & Commit
Run:
```sh
zig fmt src/term/unicode.zig
zig test src/term/unicode.zig -j1
git add src/term/unicode.zig
git commit -m "Add terminal Unicode width and grapheme module (src/term/unicode.zig)" -- src/term/unicode.zig
```
Report commit SHA and test results, then stop.
