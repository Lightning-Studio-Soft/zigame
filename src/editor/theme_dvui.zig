//! Editor theme — the "zigame glass" palette, expressed as a dvui-ds `Theme`.
//!
//! Single source of truth: `tokens` drives both the dvui-ds widgets (via
//! `ds.init(tokens)`) and the dvui.Window theme (via `ds.tokens.dvuiTheme()`).
//! See `src/game.zig` for the wiring.
//!
//! The aliases below map the design-system token names onto the editor's older
//! names so the panels keep compiling unchanged; as panels migrate to dvui-ds
//! widgets they should read `ds.tokens.current` directly and these can go away.
//! A handful of editor-only extras (accent tints, selection fills) have no 1:1
//! dvui-ds field yet — those become ds state-layers/variants in a later pass.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const Color = dvui.Color;

/// **Can this build capture a blurred backdrop?** — and, since 2026-09-05,
/// **does it**.
///
/// `ds.glass` frosts a panel by rendering the content behind it into an
/// offscreen texture (`dvui.BlurBackdrop`) and blurring that. That needs
/// `dvui.renderTarget`, which was broken twice on the wgpu render backend the
/// editor and the pane harness both draw through, so the answer used to be
/// **no** unless `ZIGAME_GLASS=1` was set. Both halves are fixed in the fork
/// dvui-ds `f42e631` pins (`Lightning-Studio-Soft/dvui@18d3da4`):
///
///  1. `render.clampScissor` clamps a scissor to the BOUND target's size. A
///     triangle batch entirely inside the clip rect is handed `clipr = null`
///     (`dvui/src/render.zig`), and the null branch of `drawClippedTriangles`
///     used to set a scissor of the whole WINDOW on a smaller target — which
///     wgpu answers by rejecting the entire command buffer (*"Scissor Rect
///     { x: 0, y: 0, w: 1400, h: 860 } is not contained in the render target
///     (961, 844, 1)"*), and wgpu-native's default uncaptured-error handler
///     then aborts the process.
///  2. `render.nextRingSlot` gives every `renderTarget` switch its own 256-byte
///     uniform slot, bound with a dynamic offset (slot 0 is the window's; the
///     ring resets per frame and reports exhaustion). The projection used to go
///     into the ONE uniform buffer with `wgpuQueueWriteBuffer`, between passes
///     recorded into the SAME encoder, so every pass read the LAST value
///     written — the window's — and a capture would have been drawn at the
///     window's scale into a smaller target even with (1) fixed.
///
/// So the blur is **on by default**. Two ways to turn it off, both of which
/// leave the look intact — the design system paints its near-opaque fallback
/// (`glass_alpha_opaque`), so the tint, the hairline and the top-edge highlight
/// are all still there and only the blur is missing:
///
///  * **`ZIGAME_GLASS=0`** in the environment. Wins over everything, which is
///    what makes it the flag a measuring run pins an arm with (`1` forces it
///    back on).
///  * **`"reduced_transparency": true`** in the editor's settings file
///    (`editor.json`), applied by the shell
///    through `applyPreference` at startup.
///
/// `setBackdropCapture` is the test door: it forces an answer the environment
/// can still override, and `null` restores "ask the settings, else on".
var forced: ?bool = null;
var environment_read: bool = false;
var environment_answer: ?bool = null;

/// True while glass panels should capture and blur what is behind them.
pub fn backdropCapture() bool {
    if (fromEnvironment()) |demanded| return demanded;
    return forced orelse true;
}

/// `ZIGAME_GLASS`, read once: `0`/`off`/`false` is off, anything else is on,
/// unset is "no opinion".
fn fromEnvironment() ?bool {
    if (environment_read) return environment_answer;
    environment_read = true;
    const requested = std.c.getenv("ZIGAME_GLASS") orelse return null;
    const text = std.mem.span(requested);
    const off = std.mem.eql(u8, text, "0") or
        std.ascii.eqlIgnoreCase(text, "off") or
        std.ascii.eqlIgnoreCase(text, "false");
    environment_answer = !off;
    return environment_answer;
}

/// Force the answer, for a test that wants both sides of the fallback. `null`
/// hands the decision back to the settings (and so to the default, on).
pub fn setBackdropCapture(value: ?bool) void {
    forced = value;
}

/// Apply the persisted preference (`settings.Settings.reduced_transparency`).
/// The environment still wins — see `backdropCapture`.
pub fn applyPreference(reduced_transparency: bool) void {
    forced = !reduced_transparency;
}

/// Re-read `ZIGAME_GLASS` on the next question. Only a test needs this; the
/// environment does not change under a running editor.
pub fn forgetEnvironment() void {
    environment_read = false;
    environment_answer = null;
}

/// **The colour of a text style drawn ON GLASS** — the design system's rule
/// applied instead of remembered.
///
/// A frosted panel is a tint over a blurred copy of whatever is behind it, so
/// the effective background is lighter and far less predictable than an opaque
/// one, and the quiet end of the ladder stops being readable: `.weak` is tuned
/// to disappear against `surface_1` and over a bright render it does exactly
/// that. `ds.onGlass` moves every style up one rung, which keeps the HIERARCHY
/// a flat "use .secondary on glass" would collapse.
///
/// Usage — anywhere in the drawer, a sheet or the floating bars:
///   .color_text = .{ .color = theme_dvui.onGlass(.weak) },
///
/// ⚠ The editor draws most of its text through raw `dvui.labelNoFmt` rather
/// than `ds.label`, so it needs the style as a COLOUR. That lookup is the
/// design system's own `ds.labelColor` since dvui-ds `12198d5`; this is the
/// composition with `ds.onGlass`, which is the part that is the EDITOR's rule.
pub fn onGlass(style: ds.LabelStyle) Color {
    return ds.labelColor(ds.onGlass(style));
}

/// **Words that wrap at the width they are given**, set the way a label is —
/// dvui's label padding, no margin, no fill — so they start on the text column
/// a label beside or above them does. A dvui label never wraps: it cuts what
/// its row cannot hold with "…", and once the body was 13 px a note under a
/// control, an empty state and a card's explanation no longer fitted the rows
/// a 12 px label had fitted (`ui_lint.wordsCut`, held to zero by the
/// type-scale sweep and every blessed surface). A sentence goes through here;
/// `options` adds the id, font, colour, padding or tag on top. A line ends
/// between two words, however narrow the column.
pub fn words(src: std.builtin.SourceLocation, text: []const u8, options: dvui.Options) void {
    _ = wordsAt(src, text, options);
}

/// How tall `words` sets `text` in `font`, without a padding, in a column `width` wide.
pub fn wordsHeight(text: []const u8, font: dvui.Font, width: f32) f32 {
    const space = font.textSize(" ").w;
    var lines: f32 = 1;
    var taken: f32 = 0;
    var each = std.mem.tokenizeScalar(u8, text, ' ');
    while (each.next()) |word| {
        const wide = font.textSize(word).w;
        if (taken > 0 and taken + space + wide > width) {
            lines += 1;
            taken = wide;
        } else taken += wide + if (taken > 0) space else 0;
    }
    // dvui leaves the room between two lines out under the last one.
    return (lines - 1) * font.lineHeight() + font.textHeight();
}

/// **The last line of a list that shows only its first rows**: how many it
/// leaves out, and the way to them. `format` takes that count.
pub fn leftOut(src: std.builtin.SourceLocation, comptime format: []const u8, count: usize) void {
    if (count == 0) return;
    var buffer: [160]u8 = undefined;
    words(src, std.fmt.bufPrint(&buffer, format, .{count}) catch return, .{
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = onGlass(.weak) },
        .tag = left_out_tag,
    });
}
/// The tag of that line.
pub const left_out_tag = "list.left-out";

/// The same words, and the place they took in the window.
pub fn wordsAt(src: std.builtin.SourceLocation, text: []const u8, options: dvui.Options) dvui.Rect.Physical {
    var layout_words = dvui.textLayout(src, .{ .break_lines = true }, words_options.override(options));
    defer layout_words.deinit();
    addWords(layout_words, text);
    return layout_words.data().borderRectScale().r;
}

const words_options: dvui.Options = .{ .expand = .horizontal, .background = false, .margin = dvui.Rect.all(0) };

/// **`words` with a file's path among them.** One that is longer than the line
/// loses folders in its middle (".github/…/zigame-publish.yml"), where dvui would
/// break it at a letter. Not for what has to be read whole, a command.
pub fn wordsAndPaths(src: std.builtin.SourceLocation, text: []const u8, options: dvui.Options) void {
    var layout_words = dvui.textLayout(src, .{ .break_lines = true }, words_options.override(options));
    defer layout_words.deinit();
    const data = layout_words.data();
    const measure: TextWidth = .{ .font = data.options.fontGet() };
    addWords(layout_words, shortenPaths(dvui.currentWindow().arena(), text, data.contentRect().w, measure) catch text);
}

const TextWidth = struct {
    font: dvui.Font,

    fn of(self: TextWidth, text: []const u8) f32 {
        return self.font.textSize(text).w;
    }
};

/// `text`, its paths without as many folders after the first as it takes for each
/// to be no wider than `room`. `measure.of(text)` is a text's width.
pub fn shortenPaths(arena: std.mem.Allocator, text: []const u8, room: f32, measure: anytype) error{OutOfMemory}![]const u8 {
    // The first frame has no room yet, and most sentences have no path.
    if (room <= 0 or std.mem.count(u8, text, "/") + std.mem.count(u8, text, "\\") < 2) return text;
    var shortened: std.ArrayList(u8) = .empty;
    var each = std.mem.splitScalar(u8, text, ' ');
    while (each.next()) |word| {
        if (word.ptr != text.ptr) try shortened.append(arena, ' ');
        try shortened.appendSlice(arena, if (measure.of(word) <= room) word else try shorterPath(arena, word, room, measure));
    }
    return shortened.items;
}

fn shorterPath(arena: std.mem.Allocator, path: []const u8, room: f32, measure: anytype) error{OutOfMemory}![]const u8 {
    const separators = "/\\";
    // Without its middle a link leads nowhere.
    if (std.mem.indexOf(u8, path, "://") != null) return path;
    const first = std.mem.indexOfAny(u8, path, separators) orelse return path;
    var shorter = path;
    var from = first + 1;
    while (std.mem.indexOfAnyPos(u8, path, from, separators)) |next| : (from = next + 1) {
        shorter = try std.mem.concat(arena, u8, &.{ path[0 .. first + 1], "…", path[next..] });
        if (measure.of(shorter) <= room) break;
    }
    return shorter;
}

/// dvui looks for a space only where ten letters M fit, and breaks at any letter
/// in a narrower column ("net/work"): the lines of such a column are made here.
fn addWords(layout_words: *dvui.TextLayoutWidget, text: []const u8) void {
    const data = layout_words.data();
    const font = data.options.fontGet();
    const room = data.contentRect().w;
    // No room at all is the first frame, for which dvui assumes a wide column.
    if (room <= 0 or room > font.sizeM(10, 1).w) return layout_words.addText(text, .{});
    const lines = dvui.currentWindow().arena().dupe(u8, text) catch return layout_words.addText(text, .{});
    // dvui forgives a line the pixel that rounding took from its column.
    const pixel = 1 / data.contentRectScale().s;
    var start: usize = 0;
    while (start < lines.len) : (start += 1) {
        start += lineEnd(font, lines[start..], room + pixel);
        if (start < lines.len) lines[start] = '\n';
    }
    layout_words.addText(lines, .{});
    // A box as wide as its words is as wide as they are on one line, not as the
    // lines it has now, or it would never grow back.
    data.minSizeMax(data.options.padSize(.{ .w = font.textSize(text).w }));
}

/// Where the first line of `text` ends in a column `room` wide: where its
/// paragraph does, or at the last space that leaves only whole words, one at
/// least.
fn lineEnd(font: dvui.Font, text: []const u8, room: f32) usize {
    const paragraph = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (paragraph.len == 0) return 0;
    var fits: usize = 0;
    _ = font.textSizeEx(paragraph, .{ .max_width = room, .end_idx = &fits });
    if (fits >= paragraph.len) return paragraph.len;
    // The space after the last letter that fits takes no room of its own.
    if (std.mem.lastIndexOfScalar(u8, paragraph[1 .. fits + 1], ' ')) |space| return space + 1;
    return std.mem.indexOfScalarPos(u8, paragraph, 1, ' ') orelse paragraph.len;
}

/// **Words that stay on one line**, cut with "…" when the row is narrower than
/// they are: a file path, a branch, a project's or a controller's name, a
/// count line in a list row. A dvui label, as `dvui.labelNoFmt` draws it,
/// except that it is the one label `ui_lint.wordsCut` lets end in "…": every
/// other label a check finds cut is a failure (the conflict sheet's note, an
/// explanation with no full stop, was cut "…both sides' changes every…" while
/// every check passed). So the call site says in a comment why its words may
/// be cut; a sentence goes through `words` and wraps, and is reported here too
/// when it ends in a full stop, as is a button's caption.
pub fn oneLine(src: std.builtin.SourceLocation, text: []const u8, init_options: dvui.LabelWidget.InitOptions, options: dvui.Options) void {
    var cut_options = init_options;
    cut_options.ellipsize = true;
    var label: dvui.LabelWidget = undefined;
    label.initNoFmt(src, text, cut_options, options);
    label.draw();
    noteOneLine(label.data().id.asU64());
    label.deinit();
}

/// The labels `oneLine` drew while dvui was capturing a frame, by widget id:
/// what `ui_dump` copies into `ui_lint.Widget.may_cut`. Fixed size and
/// process-global like the dump's text registry, so a frame never allocates
/// for it; a label past the 256th is simply not marked, and a check then
/// reports it rather than missing a cut.
var one_line_ids: [256]u64 = undefined;
var one_line_count: usize = 0;

fn noteOneLine(id: u64) void {
    // Only a frame being captured is read, and only once per widget: this
    // runs in a draw, every frame the label is on screen.
    if (!dvui.debug.capturing) return;
    for (one_line_ids[0..one_line_count]) |seen| {
        if (seen == id) return;
    }
    if (one_line_count == one_line_ids.len) return;
    one_line_ids[one_line_count] = id;
    one_line_count += 1;
}

/// Whether `oneLine` drew the widget `id` in the frame being captured.
pub fn drewOneLine(id: u64) bool {
    for (one_line_ids[0..one_line_count]) |seen| {
        if (seen == id) return true;
    }
    return false;
}

/// Forget every label `oneLine` recorded (a capture starts from none:
/// `ui_dump.clearText`).
pub fn clearOneLines() void {
    one_line_count = 0;
}

/// **As much of `text` as a text field's buffer holds**, and the zero that ends
/// it. Never half a letter: dvui draws a field to its last byte and reads on past
/// a letter that is not whole.
pub fn fillField(field: []u8, text: []const u8) void {
    var kept = @min(text.len, field.len - 1);
    while (kept > 0 and kept < text.len and (text[kept] & 0xC0) == 0x80) kept -= 1;
    @memcpy(field[0..kept], text[0..kept]);
    @memset(field[kept..], 0);
}

// ── Tinted surfaces ─────────────────────────────────────────────────────────
//
// **The editor mixes no tint of its own any more** (2026-09-05). It used to own
// `tonal` / `tonalStrong` / `onTonal` — the accent's `soft_mix` applied to an
// ink with no derived pair, which in practice meant `destructive` — and every
// error card, confirmation card and harness card went through them. dvui-ds
// `8fa44bc` ships the pairs those were standing in for, with their OWN mixes:
//
//   * a chip, a pill, a badge, a danger button → `theme.statusSoft(base)` /
//     `statusSoftHover(base)`, or `dangerSoft()` / `warningSoft()` /
//     `successSoft()`;
//   * a PANEL — an error card, a banner, a confirmation card →
//     `theme.statusWash(base)`, or `dangerWash()` / `warningWash()` /
//     `successWash()`. Area is loudness: the chip-sized mix across a whole card
//     is a brick, which is exactly what the editor's cards had become;
//   * text and glyphs on either → `theme.onStatusSoft(base)`, or
//     `onDangerSoft()` / `onWarningSoft()` / `onSuccessSoft()`. The base colour
//     on its own tint is 3.90:1, under the body bar, so a status ink is never
//     the status colour itself.
//
// So there is nothing left for a local mix to do, and `theme_accent_tests.zig`
// now enforces that: no file under `src/editor/` composes an accent OR a status
// colour, by alpha or by mix.

/// **Accent ink drawn OVER THE PICTURE**, at `alpha` — the one place in the
/// editor where a translucent accent is right rather than wrong.
///
/// The gizmo's selection box and its axis lines are painted on top of the
/// rendered 3-D scene, not on a chrome surface: an opaque fill there would hide
/// the thing being selected, and translucency is the affordance. The rule the
/// derived pairs exist to enforce is about SURFACES, so this is the named,
/// documented exception rather than a `theme.accent.opacity(…)` scattered
/// through the overlay code (`theme_accent_tests.zig`).
pub fn overlayAccent(alpha: f32) Color {
    return ds.tokens.current.accent.opacity(alpha);
}

/// **Accent ink for a LINE that fades**, at `alpha`: a stroke a couple of
/// pixels wide, never a fill. The state graph's running arrow and the ring
/// round each lit state (`state_graph_view.zig`) are the lines it is for.
///
/// The derived pairs exist for SURFACES: a low-alpha accent under text
/// composites to navy, and a box, a pill or a card takes `theme.accentSoft()`.
/// A 2 px line carries no text; its alpha is what it says (the ring dims as a
/// cross-fade leaves its state, the arrow under the progress is the road still
/// to go). And the canvas it is drawn on sits on glass, over the picture, so
/// there is no one opaque colour to mix it towards: an alpha is the only fade
/// that is right over whatever is behind. Named here, beside `overlayAccent`,
/// rather than as a `theme.accent.opacity(…)` in the drawing code
/// (`theme_accent_tests.zig`).
pub fn strokeAccent(alpha: f32) Color {
    return ds.tokens.current.accent.opacity(std.math.clamp(alpha, 0, 1));
}

/// **The approval card's fill**: `ds.chat.approvalCard`'s own mix, for the
/// editor's card of the same look (`approval_card.zig`, which shows the whole
/// request where the design system's cuts it to a line).
pub fn approvalFill() Color {
    const theme = ds.tokens.current;
    return ds.mix(theme.accentSoft(), theme.surface_1, 0.55);
}

/// **Editor design tokens: the design system's palette, with the editor's own
/// density.**
///
/// It starts as `ds.tokens.default_theme` and names only what is genuinely the
/// EDITOR's — the neutral near-black surfaces and neutral text a pro tool's
/// chrome wants next to a rendered picture, neutral borders, tighter radii and
/// type, and an icon scale on the 4 px grid.
///
/// ⚠ **Every ink a widget derives a FAMILY from stays the design system's**
/// (`accent`, `accent_muted`, `destructive`, `destructive_muted`). The design
/// system tunes `soft_mix` / `on_soft_mix` / `hover_mix` / `pressed_mix` and a
/// WCAG table against ONE hue (`tokens_contrast_tests.zig` in dvui-ds), so
/// naming a different hex here silently re-runs all five derivations on a
/// colour nobody measured. The editor did exactly that until 2026-09-05:
/// `#026EFE`, relative luminance **0.18** where `#7CC0FF` is **0.492**, which
/// made the "on" chips and the Approve button near-black glyphs on electric
/// blue and every selected row a shadow rather than a surface — the opposite of
/// the ruling that produced `#7CC0FF`. `theme_accent_tests.zig` runs the design
/// system's own table over THIS theme, so a re-override fails a test instead of
/// waiting for someone to review a screenshot.
///
/// The surfaces below are still the anchor every one of those mixes runs
/// against, which is why the table is run here rather than assumed from the
/// design system's green run: neutral `#0D0D0D` instead of the design system's
/// cool `#0C0E14` moves `accentSoft()` by three points of blue and nothing else
/// (measured — every row clears its threshold).
pub const tokens: ds.Theme = blk: {
    @setEvalBranchQuota(10000);
    var theme = ds.tokens.default_theme;
    // Surfaces (app bg → elevated → hover). Neutral, not the design system's
    // cool near-blacks: the editor's chrome frames a picture whose colours are
    // the user's, and a hue in the frame reads as a cast on the render.
    theme.surface_0 = .fromHex("#0D0D0D");
    theme.surface_1 = .fromHex("#161616");
    theme.surface_2 = .fromHex("#222222");
    theme.surface_3 = .fromHex("#2A2A2A");
    theme.surface_4 = .fromHex("#333333");
    // Text, neutral for the same reason.
    theme.text_primary = .fromHex("#FFFFFF");
    theme.text_secondary = .fromHex("#C6C6C6");
    theme.text_muted = .fromHex("#909090");
    theme.text_ghost = .fromHex("#5E5E5E");
    // Borders.
    theme.border = .fromHex("#383838");
    theme.border_subtle = .fromHex("#2C2C2C");
    theme.border_input = .fromHex("#383838");
    theme.border_strong = .fromHex("#4A4A4A");
    // Denser than the design system's defaults.
    theme.radius_sm = 4;
    theme.radius_md = 6;
    theme.radius_lg = 8;
    theme.radius_xl = 12;
    // **No sizes of its own.** The type scale (11 / 12 / 13 / 15 / 18 / 22, the
    // body 13), its line heights and the icon sizes (12 / 16 / 20, on the 4 px
    // grid) are the design system's tokens, read as they are: one size system
    // for the editor, the storybook and every widget (`type_scale_tests.zig`
    // fails on a size off it). The editor once set its own 10 / 11 / 13 / 16,
    // which put nine in ten of its words at 10 px.
    break :blk theme;
};

/// **The high-contrast editor theme** (Phase 16):
/// `tokens` with every pairing the panes actually draw moved
/// to WCAG AA or better — text at 4.5:1 on every surface it sits on, a glyph,
/// a hairline and the focus ring at 3:1 — and no translucency anywhere.
///
/// What changes, and why each is the smallest change that does it:
///
///  - **Surfaces go to black**, one small step apart. The standard `surface_4`
///    (`#333333`, the hover step) is where the quiet end of the ladder failed:
///    `text_muted` on it is 3.96:1 and `text_ghost` (a field's placeholder) is
///    1.95:1 even on the page itself. Black gives every rung of the ladder the
///    whole range to live in.
///  - **The text ladder keeps its FOUR rungs**, all of them lifted: ghost
///    `#B3B3B3` is 6.75:1 on the lightest surface, so a placeholder is readable
///    and still quieter than muted. A high-contrast theme that paints every
///    label white loses the hierarchy that tells a heading from a caption.
///  - **Borders become boundaries**: the input border is 4.1:1 on the lightest
///    surface and the subtle one 3.1:1 on the page (WCAG 1.4.11, the edge of a
///    control), where the standard ones were 1.4–2.1:1 — fine next to a
///    translucent picture, invisible to somebody who needs this theme.
///  - **No glass.** A frosted panel's background is whatever happens to be
///    behind it, which no contrast table can promise anything about, so both
///    glass alphas are opaque and the hairline round a panel is a 4:1 line.
///  - **The inks stay the design system's** (`accent`, `destructive`,
///    `warning`, `success`), exactly as in `tokens`: on black each clears 4.5:1
///    on every surface (the accent 7.3:1 on the lightest), and every accent
///    surface the design system derives from them re-derives against the new
///    `surface_0` and still clears its own table (`contrast_tests.zig` runs
///    it). The focus ring is dvui's `theme.focus`, which the design system sets
///    to the accent: 7.3–10.8:1 on every surface, 4.1:1 on a selected row.
pub const high_contrast_tokens: ds.Theme = blk: {
    @setEvalBranchQuota(10000);
    var theme = tokens;
    theme.surface_0 = .fromHex("#000000");
    theme.surface_1 = .fromHex("#0A0A0A");
    theme.surface_2 = .fromHex("#141414");
    theme.surface_3 = .fromHex("#1F1F1F");
    theme.surface_4 = .fromHex("#2B2B2B");
    theme.text_primary = .fromHex("#FFFFFF");
    theme.text_secondary = .fromHex("#EBEBEB");
    theme.text_muted = .fromHex("#D0D0D0");
    theme.text_ghost = .fromHex("#B3B3B3");
    theme.border = .fromHex("#707070");
    theme.border_subtle = .fromHex("#5C5C5C");
    theme.border_input = .fromHex("#8A8A8A");
    theme.border_strong = .fromHex("#A0A0A0");
    theme.glass_alpha = 255;
    theme.glass_alpha_opaque = 255;
    theme.glass_border_alpha = 110;
    theme.border_inner_alpha = 64;
    theme.border_inner_alpha_unfocused = 40;
    break :blk theme;
};

/// **Give a floating panel's subwindow the keyboard when it is pressed in.**
///
/// dvui sends a key to the FOCUSED subwindow's focused widget, and a placed
/// `ds.glass` panel is a `dvui.FloatingWidget`, whose own note reads "it
/// doesn't focus itself (as a subwindow)". So a sheet over the picture draws
/// perfectly and is deaf: every key goes on reaching whatever had the keyboard
/// before it opened — which, with the inspect drawer open, is a text entry in
/// the drawer. The `/input` sheet's "press a key to rebind" never saw a key
/// that way (found 2026-09-06 driving the Phase 10 gate).
///
/// On a press INSIDE, never on the frame it opens: a panel sliding out must not
/// take the keyboard away from the chat composer. A press outside is left
/// alone, and dvui hands the base window its focus back on any unclaimed click.
///
/// ```zig
/// var sheet = ds.glass(@src()).rect(rect).scene(scene).draw();
/// defer sheet.deinit();
/// theme_dvui.focusGlassOnPress(sheet);
/// ```
pub fn focusGlassOnPress(panel: ds.GlassHandle) void {
    const floater = panel.floater orelse return;
    const id = floater.data().id;
    const rect = floater.data().rectScale().r;
    // **…and on the frame it opens, when a KEY opened it** (Phase 16).
    // `/settings` + Enter, `I`, `F1`: the
    // person is on the keyboard, and a sheet that leaves the keyboard behind
    // is one they cannot reach. `ds.focusVisible` is "the last input was a
    // key"; a sheet a click opened still leaves the keyboard where it was.
    if (dvui.firstFrame(id) and ds.focusVisible()) dvui.focusSubwindow(id, null);
    for (dvui.events()) |*event| {
        if (event.evt != .mouse) continue;
        const mouse = event.evt.mouse;
        if (mouse.action != .press or !rect.contains(mouse.p)) continue;
        dvui.focusSubwindow(id, event.num);
    }
}

test {
    _ = @import("theme_dvui_tests.zig");
}
