# Sub-Spec 308: Semantic Themes and Terminal Color Capabilities

**Spec ID:** `308_themes`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** Stage-200 configuration/theme tokens  
**Target Zig:** `0.14.0`

## 1. Objective

Replace partial Stage-200 colors with one complete semantic theme model, four exact
built-in themes, bounded custom themes, deterministic color downsampling, and atomic
runtime switching.

## 2. Required files

Create:

- `src/tui/theme/mod.zig`
- `src/tui/theme/model.zig`
- `src/tui/theme/builtin.zig`
- `src/tui/theme/capability.zig`
- `src/tui/theme/quantize.zig`
- `src/tui/theme/tests.zig`

Modify configuration parsing/validation, renderer Style creation, Settings appearance
pane, help, and command registry. After migration, no widget contains an RGB literal,
ANSI color number, or built-in theme name.

## 3. Exact semantic model

```zig
pub const Rgb = packed struct { r: u8, g: u8, b: u8 };

pub const Theme = struct {
    name: []const u8,
    bg: Rgb,
    surface: Rgb,
    surface_raised: Rgb,
    surface_active: Rgb,
    border: Rgb,
    border_strong: Rgb,
    text: Rgb,
    text_strong: Rgb,
    muted: Rgb,
    accent: Rgb,
    accent_strong: Rgb,
    selection: Rgb,
    selection_text: Rgb,
    success: Rgb,
    warning: Rgb,
    danger: Rgb,
    info: Rgb,
    method_get: Rgb,
    method_post: Rgb,
    syntax_key: Rgb,
    syntax_string: Rgb,
    syntax_number: Rgb,
};

pub const ColorMode = enum { auto, truecolor, ansi256, ansi16, mono };
```

ThemeManager owns custom theme names and arrays. Built-ins are comptime constants.
Active Theme is copied by value except name points to built-in static storage or
manager-owned custom storage. Rendering receives an immutable pointer valid until the
next coordination-thread theme swap.

## 4. Built-in palettes

Hex values are exact and uppercase/lowercase config input is equivalent:

| Token | dark | light | gruvbox | solarized |
|---|---|---|---|---|
| bg | `#0B0D10` | `#F5F6F8` | `#282828` | `#002B36` |
| surface | `#11151A` | `#FFFFFF` | `#32302F` | `#073642` |
| surface_raised | `#171C22` | `#ECEFF3` | `#3C3836` | `#0B4652` |
| surface_active | `#202833` | `#DDE3EA` | `#504945` | `#124E5A` |
| border | `#343D48` | `#B8C0CC` | `#665C54` | `#586E75` |
| border_strong | `#5D6A79` | `#7A8492` | `#928374` | `#657B83` |
| text | `#D8DEE7` | `#26313D` | `#EBDBB2` | `#839496` |
| text_strong | `#F3F6FA` | `#111820` | `#FBF1C7` | `#EEE8D5` |
| muted | `#7F8A99` | `#657181` | `#A89984` | `#657B83` |
| accent | `#D7A84B` | `#9A6500` | `#D79921` | `#B58900` |
| accent_strong | `#F0C66D` | `#744C00` | `#FABD2F` | `#CB4B16` |
| selection | `#243C50` | `#C8DDF0` | `#3C535A` | `#164E5A` |
| selection_text | `#FFFFFF` | `#111820` | `#FBF1C7` | `#FDF6E3` |
| success | `#69C38F` | `#137A45` | `#B8BB26` | `#859900` |
| warning | `#E3AA59` | `#9A5D00` | `#FE8019` | `#B58900` |
| danger | `#EF746F` | `#B42318` | `#FB4934` | `#DC322F` |
| info | `#73A9DF` | `#1D65A6` | `#83A598` | `#268BD2` |
| method_get | `#78B6E5` | `#155E9B` | `#83A598` | `#268BD2` |
| method_post | `#75C596` | `#137A45` | `#B8BB26` | `#859900` |
| syntax_key | `#9BB9DD` | `#305F8D` | `#8EC07C` | `#2AA198` |
| syntax_string | `#A9CF9B` | `#376F2A` | `#B8BB26` | `#859900` |
| syntax_number | `#E0B879` | `#855600` | `#D79921` | `#B58900` |

`dark` is the Stage-300 default. `default` is a permanent alias to `dark`, never a
fifth theme.

## 5. Stage-200 migration aliases

Accept old `[ui.colors]` keys and map them before validation:

```text
panel         -> surface
border_focus  -> accent_strong
text_muted    -> muted
error         -> danger
selection_bg  -> selection
```

`bg`, `border`, `text`, `accent`, `success`, `warning`, and `selection_text` retain
their names. Supplying old and new names that map to the same token is a duplicate-key
error. Unspecified new tokens inherit from dark. After Stage 300, serialization/help
shows only new names.

## 6. Custom-theme configuration

Extend the TOML parser to accept:

```toml
[ui]
theme = "dark"
color_mode = "auto"

[ui.themes.ocean]
extends = "dark"

[ui.themes.ocean.colors]
bg = "#001018"
accent = "#22AACC"
```

Theme names match `[a-z][a-z0-9_-]{0,31}`, ASCII lowercase only. Maximum custom themes
is 16. Names `default`, `dark`, `light`, `gruvbox`, and `solarized` are reserved.
`extends` is required and must be one built-in name or `default`; custom-to-custom
inheritance is forbidden, eliminating cycles. Colors table may contain each exact
Theme field except name at most once. Empty override table is valid.

Colors are exactly `#RRGGBB`; reject shorthand, alpha, whitespace inside, and nonhex.
Build every custom Theme candidate fully before publishing Config. Unknown theme,
token, duplicate, invalid base, or invalid color rejects the entire startup/reload.

## 7. Capability detection

Explicit `ui.color_mode` other than auto always wins. Auto evaluates in order:

1. nonempty `NO_COLOR` → mono;
2. missing/empty `TERM` or exact `TERM=dumb` → mono;
3. `COLORTERM` ASCII-case-insensitive exact `truecolor` or `24bit` → truecolor;
4. `TERM` containing ASCII substring `-direct` or `truecolor` → truecolor;
5. `TERM` containing `256color` → ansi256;
6. otherwise ansi16.

Do not execute `tput`, read terminfo, or infer from stdout being a file. If stdout is
not a TTY, normal interactive startup already fails before theme initialization.

## 8. Deterministic quantization

Truecolor emits `38;2;r;g;b`/`48;2;r;g;b`. ANSI256 considers indices 16–231 using
levels `[0,95,135,175,215,255]` and 232–255 using gray `8+10*n`. Choose minimum
squared Euclidean RGB distance using u32; ties choose lower palette index.

ANSI16 compares this fixed xterm palette and chooses the same way:

```text
0 #000000  1 #800000  2 #008000  3 #808000
4 #000080  5 #800080  6 #008080  7 #C0C0C0
8 #808080  9 #FF0000 10 #00FF00 11 #FFFF00
12 #0000FF 13 #FF00FF 14 #00FFFF 15 #FFFFFF
```

Mono emits no color SGR. It retains bold, dim, underline, and reverse attributes.
Renderer resets style at pane boundaries and end of frame. Cache quantized foreground
and background for every theme token and mode during theme construction; frame render
does no distance calculation.

## 9. Switching and configuration reload

`:theme NAME` resolves exact lowercase name/alias, creates a candidate quantized
palette, then swaps active theme on the coordination thread. Failure leaves current
theme and frame unchanged. Success marks the entire screen dirty and reports
`Theme: NAME (MODE)`.

`:set ui.color_mode MODE` follows the same atomic path. Config reload constructs all
themes/palettes before the Stage-200 transaction commit. Existing syntax spans remain;
cached rendered cells are invalidated.

## 10. Accessibility requirements

Status/diff/listener/focus states always include text, symbol, bold, or underline in
addition to color. Focus is `FOCUS`, errors use `!`/`ERR`, running uses `WAIT`, and
listener includes `LISTENING`/`STOPPED`. Snapshot tests must prove meaning remains in
mono output after removing all SGR sequences.

## 11. Tests and acceptance criteria

Tests must cover every built-in token byte-for-byte, default alias, migration aliases/
duplicates, custom grammar/limits/inheritance, all color validation, detection order,
every explicit mode, quantization boundary/tie, SGR foreground/background, mono
meaning, atomic switch allocation failure, config reload rollback, and no RGB literal
in widget source (enforced by a source scan limited to `src/tui/widgets` and views).

This spec is complete when all UI styles resolve through Theme, all four built-ins and
custom themes switch without restart, output is deterministic on every color class,
and `zig build test` passes.
