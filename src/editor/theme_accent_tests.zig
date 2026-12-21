//! **No editor file composes the accent itself.**
//!
//! A colour at a low alpha over a near-black surface composites to the same
//! murky navy whatever the colour was: the design system measured `#6EB5FF` at
//! 40/255 over `#0C0E14` landing on `#1B2839` — 1.30:1 against the background —
//! and every other candidate blue landing within a few points of it (dvui-ds
//! `d800c43`, its AGENTS.md → "The accent, and why a hex is not the decision").
//! The fix was to derive accent surfaces by MIXING towards the surface, and to
//! expose the results as `Theme.accentSoft()`, `accentSoftHover()`,
//! `accentOnSoft()`, `accentHover()` and `accentPressed()`.
//!
//! That fix only holds if the editor uses them. Every tinted surface here —
//! the selected tree row, the selected assets row, the `+N more` chip, the
//! mention popup's row and its chips, the aside rows, the history confirmation
//! card, the welcome sheet's chosen template — used to build its own fill out
//! of `theme.accent.opacity(x)` or `ds.alpha(tint, theme.opacity_tonal_fill)`,
//! so a change to the design system's palette would have moved the widgets and
//! left every one of those a shade of navy.
//!
//! So this is a **grep over the source**, run as a test: no file under
//! `src/editor/` may spell a tint composite. The one exception is
//! `theme_dvui.zig`, which owns `overlayAccent` — translucent ink drawn OVER
//! the 3-D picture, where an opaque fill would hide what is being selected.
//!
//! **The same rule now covers the status colours** (dvui-ds `8fa44bc`). The
//! editor had its own `tonal` / `onTonal` for "an ink with no derived pair",
//! which in practice meant `destructive`, and it applied the ACCENT's `soft_mix`
//! to it — so an error card was a panel-sized red at 2.12:1 off the background,
//! a brick, and a chat column with two of them in it was the loudest thing on
//! screen. The design system now ships the pairs with their own mixes:
//! `statusSoft(base)` for a chip, `statusWash(base)` for a PANEL (further from
//! the background again, because area is loudness), `onStatusSoft(base)` for
//! the ink on either, plus the danger/warning/success wrappers and the
//! `warning` / `success` tokens. The editor's `tonal` family is gone with them.
//!
//! **And the editor does not name its own accent either** (ruled 2026-09-05).
//! Deriving every accent surface from one hex only helps if the hex is the one
//! the design system measured: it tunes `soft_mix` / `on_soft_mix` and the rest
//! against a WCAG table for ONE hue (`tokens_contrast_tests.zig` in dvui-ds),
//! and naming a different blue here re-runs all five derivations on a colour
//! nobody checked. The editor did exactly that — `#026EFE`, relative luminance
//! **0.18** against `#7CC0FF`'s **0.492** — so the "on" chips and the Approve
//! button came out near-black glyphs on electric blue, the opposite of the
//! ruling that produced `#7CC0FF`. The second half of this file is therefore
//! the design system's own contrast table, run over the EDITOR's theme.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const build_ui_paths = @import("ui_paths");
const theme_dvui = @import("theme_dvui.zig");

const Color = dvui.Color;
const allocator = std.testing.allocator;

/// Where `src/editor/` is, derived from the one path the build hands the test
/// binary (`tests/ui/lint-baseline.json`).
///
/// ⚠ The build hands it as a path RELATIVE to the build root
/// (`tests/ui/lint-baseline.json`), so climbing runs out of components rather
/// than reaching a drive letter — `orelse "."` is the build root itself, which
/// is the directory a test binary runs in.
const editor_dir = blk: {
    const ui_dir = std.fs.path.dirname(build_ui_paths.baseline_file) orelse "."; // <root>/tests/ui
    const tests_dir = std.fs.path.dirname(ui_dir) orelse "."; // <root>/tests
    const root = std.fs.path.dirname(tests_dir) orelse "."; // <root>
    break :blk root ++ std.fs.path.sep_str ++ "src" ++ std.fs.path.sep_str ++ "editor";
};

/// One rule the scan applies to one line.
///
/// ⚠ **A needle list over EXPRESSIONS is not enough**, and this file learned it
/// the expensive way: `welcome.drawBanner` wrote `const tint = if (is_error)
/// theme.destructive else theme.accent;` and then `tint.opacity(0.10)`, and the
/// original four needles — which all spell the word `accent` — never saw it.
/// The composite had been there through the whole accent pass. So a rule may
/// also name the SINK (`also`): a line that assigns a fill or a border AND
/// spells an alpha is composing something, whatever the local is called.
const Rule = struct {
    /// The text that has to be on the line.
    needle: []const u8,
    /// A second text that also has to be on it, or empty for "needle alone".
    also: []const u8 = "",
    /// What the call site should have written instead.
    instead: []const u8,

    fn matches(self: Rule, line: []const u8) bool {
        if (std.mem.indexOf(u8, line, self.needle) == null) return false;
        if (self.also.len == 0) return true;
        return std.mem.indexOf(u8, line, self.also) != null;
    }
};

const accent_pairs = "theme.accentSoft()/accentSoftHover()/accentOnSoft(), or theme_dvui.overlayAccent() over the picture, theme_dvui.strokeAccent() for a line";
const status_pairs = "theme.statusSoft(base) for a chip, theme.statusWash(base) for a PANEL, theme.onStatusSoft(base) for its ink (or the danger/warning/success wrappers)";

/// Spellings that mean "I built a tinted surface myself". Each is the exact
/// text a call site would have to write, so the rule is greppable by hand as
/// well as by this test.
const forbidden = [_]Rule{
    // ── The accent ──────────────────────────────────────────────────────────
    .{ .needle = "accent.opacity(", .instead = accent_pairs },
    .{ .needle = "alpha(theme.accent", .instead = accent_pairs },
    .{ .needle = "alpha(accent", .instead = accent_pairs },
    .{ .needle = "opacity_tonal_fill", .instead = accent_pairs },
    // ── The status colours (dvui-ds `8fa44bc`) ──────────────────────────────
    .{ .needle = "destructive.opacity(", .instead = status_pairs },
    .{ .needle = "warning.opacity(", .instead = status_pairs },
    .{ .needle = "success.opacity(", .instead = status_pairs },
    .{ .needle = "alpha(theme.destructive", .instead = status_pairs },
    .{ .needle = "alpha(theme.warning", .instead = status_pairs },
    .{ .needle = "alpha(theme.success", .instead = status_pairs },
    // **Never `soft_mix` for a status colour** — it is the ACCENT's distance,
    // and a panel-sized red at it is a brick. In fact never mix at all: every
    // ink the editor draws has a derived family now.
    .{ .needle = "ds.mix(", .instead = status_pairs },
    .{ .needle = "tokens.soft_mix", .instead = status_pairs },
    .{ .needle = "tokens.soft_hover_mix", .instead = status_pairs },
    .{ .needle = "tokens.on_soft_mix", .instead = status_pairs },
    .{ .needle = "tokens.danger_soft_mix", .instead = status_pairs },
    .{ .needle = "tokens.danger_wash_mix", .instead = status_pairs },
    .{ .needle = "tokens.on_danger_mix", .instead = status_pairs },
    // ── …and the sink, for a composite that went through a local ────────────
    .{ .needle = ".opacity(", .also = "_fill = .{ .color =", .instead = status_pairs },
    .{ .needle = ".opacity(", .also = "_border = .{ .color =", .instead = status_pairs },
    .{ .needle = ".opacity(", .also = "_text = .{ .color =", .instead = status_pairs },
};

/// The one DRAWING file allowed to spell them: it is where the editor's side
/// of the rule lives, and its doc comments name the trap they exist to prevent.
const exempt = [_][]const u8{"theme_dvui.zig"};

/// A `_tests.zig` file is not drawing code — and this one has to be able to
/// write the forbidden spellings down, or it could not look for them.
fn isExempt(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, "_tests.zig")) return true;
    for (exempt) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

test "no editor file composes the accent over a surface with its own alpha" {
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, editor_dir, .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read {s}: {s}\n", .{ editor_dir, @errorName(err) });
        return err;
    };
    defer dir.close(std.testing.io);

    var offenders: usize = 0;
    var scanned: usize = 0;
    var walker = dir.iterate();
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (isExempt(entry.name)) continue;
        const source = try dir.readFileAlloc(std.testing.io, entry.name, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        scanned += 1;
        var line_number: usize = 1;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| : (line_number += 1) {
            for (forbidden) |rule| {
                if (!rule.matches(line)) continue;
                std.debug.print(
                    "{s}:{d}: builds a tinted surface by hand (\"{s}\"): use {s}\n",
                    .{ entry.name, line_number, rule.needle, rule.instead },
                );
                offenders += 1;
            }
        }
    }
    // A green run that read nothing is not a green run.
    if (scanned < 10) {
        std.debug.print("only {d} files scanned under {s}\n", .{ scanned, editor_dir });
        return error.NothingScanned;
    }
    try std.testing.expectEqual(@as(usize, 0), offenders);
}

/// How many rules `line` breaks.
fn ruleHits(line: []const u8) usize {
    var hits: usize = 0;
    for (forbidden) |rule| {
        if (rule.matches(line)) hits += 1;
    }
    return hits;
}

test "the rule can say no: a synthetic offender is caught" {
    // The same scan over lines that DO compose a tint, so a green run above
    // cannot be green because the needles never match anything.
    //
    // The accent by name…
    try std.testing.expect(ruleHits(".color_fill = .{ .color = theme.accent.opacity(0.12) },") > 0);
    // …a status colour by name…
    try std.testing.expect(ruleHits(".color_text = .{ .color = theme.destructive.opacity(0.8) },") > 0);
    try std.testing.expect(ruleHits(".color_fill = .{ .color = ds.alpha(theme.warning, 40) },") > 0);
    // …a hand mix at any of the design system's constants…
    try std.testing.expect(ruleHits("return ds.mix(ink, theme.surface_0, ds.tokens.danger_soft_mix);") > 0);
    // …and **the one that got through**: the composite goes into a local first,
    // so nothing on the line names an accent or a status colour at all. This is
    // the literal line `welcome.drawBanner` carried
    // (`const tint = if (is_error) theme.destructive else theme.accent;`).
    try std.testing.expect(ruleHits("        .color_fill = .{ .color = tint.opacity(0.10) },") > 0);
    try std.testing.expect(ruleHits("        .color_border = .{ .color = tint.opacity(0.35) },") > 0);

    // …while the derived pairs are innocent, every one of them.
    const innocent = [_][]const u8{
        ".color_fill = .{ .color = theme.accentSoft() },",
        ".color_fill = .{ .color = theme.statusWash(tint) },",
        ".color_fill = .{ .color = theme.dangerWash() },",
        ".color_text = .{ .color = theme.onStatusSoft(tint) },",
        ".color_text = .{ .color = theme.onDangerSoft() },",
        ".color_border = .{ .color = theme.destructive },",
        // …including a plain status colour used as ink, which is not a
        // composite and must not be swept up by the sink rule.
        ".color_text = .{ .color = if (ok) theme.text_muted else theme.destructive },",
    };
    for (innocent) |line| {
        try std.testing.expectEqual(@as(usize, 0), ruleHits(line));
    }
}

// ── The palette itself: the editor does not name its own accent ─────────────

/// WCAG AA for body-size text — and the threshold the design system tunes its
/// accent mixes against.
const body_min: f32 = 4.5;
/// WCAG AA for large text, the 11 px captions and non-text marks (an icon
/// glyph, a ring, a filled control's own edge).
const caption_min: f32 = 3.0;
/// How far the tonal accent surface has to sit above the app background before
/// a selected row reads as a lit surface rather than as a shadow. The design
/// system's number, arrived at because 2.12 read as "dark blue" to a person.
const min_soft_lift: f32 = 2.5;

/// **The blue the editor used to name for itself**, kept so the table can be
/// shown saying no. Relative luminance **0.18**, against the design system's
/// `#7CC0FF` at **0.492** — and every accent surface in the editor was derived
/// from it, so the whole family came out a stop and a half too dark.
const retired_accent: Color = .fromHex("#026EFE");

/// One row of the design system's contrast table: a colour a widget really
/// draws, on the colour it really draws it on, and the floor it has to clear.
const Pairing = struct {
    /// What draws this pair, in the words a reviewer would use.
    what: []const u8,
    foreground: Color,
    background: Color,
    minimum: f32,
};

/// **The design system's own table** (`tokens_contrast_tests.zig` in dvui-ds),
/// applied to whichever theme is handed in rather than to the design system's
/// default — because what ships is the EDITOR's theme, and the table is only
/// evidence about the palette it was run on.
///
/// Usage:
///   const failures = contrastFailures(theme_dvui.tokens, true);
fn accentPairings(theme: ds.Theme) [11]Pairing {
    const soft = theme.accentSoft();
    const soft_hover = theme.accentSoftHover();
    const on_soft = theme.accentOnSoft();
    return .{
        // A filled button, an "on" chip, an accent pill: the solid accent with
        // `surface_0` as the ink (the M3 / iOS convention the design system's
        // widgets follow). This is the pair the electric blue broke — dark
        // glyphs need a LIGHT fill under them.
        .{ .what = "dark ink on the solid accent", .foreground = theme.surface_0, .background = theme.accent, .minimum = body_min },
        .{ .what = "dark ink on the accent, hovered", .foreground = theme.surface_0, .background = theme.accentHover(), .minimum = body_min },
        // Pressed is the tight one: it mixes *towards* the background.
        .{ .what = "dark ink on the accent, pressed", .foreground = theme.surface_0, .background = theme.accentPressed(), .minimum = body_min },
        // A selected row has to read as a surface, not as a shadow.
        .{ .what = "the tonal accent surface lifts off the background", .foreground = soft, .background = theme.surface_0, .minimum = min_soft_lift },
        .{ .what = "accent ink on the tonal surface", .foreground = on_soft, .background = soft, .minimum = body_min },
        .{ .what = "accent ink on the tonal surface, hovered", .foreground = on_soft, .background = soft_hover, .minimum = body_min },
        .{ .what = "primary text on the tonal surface", .foreground = theme.text_primary, .background = soft, .minimum = body_min },
        // `ds.label(.accent)`, an accent icon, a link: the accent as TEXT on
        // each surface the editor's chrome is built out of.
        .{ .what = "accent ink on the app background", .foreground = theme.accent, .background = theme.surface_0, .minimum = body_min },
        .{ .what = "accent ink on a card", .foreground = theme.accent, .background = theme.surface_1, .minimum = body_min },
        .{ .what = "accent ink on an elevated surface", .foreground = theme.accent, .background = theme.surface_2, .minimum = body_min },
        // …and an accent pill sitting ON a selected row is still its own object.
        .{ .what = "a solid accent control on the tonal surface", .foreground = theme.accent, .background = soft, .minimum = caption_min },
    };
}

/// How many rows of the table `theme` fails. `report` prints each one with the
/// number it measured, so a red run names the pair rather than the file.
fn contrastFailures(theme: ds.Theme, report: bool) usize {
    var failures: usize = 0;
    for (accentPairings(theme)) |pairing| {
        const measured = ds.contrastRatio(pairing.foreground, pairing.background);
        if (measured >= pairing.minimum) continue;
        failures += 1;
        if (report) {
            std.debug.print(
                "{s}: {d:.2}:1, needs {d:.2}:1\n",
                .{ pairing.what, measured, pairing.minimum },
            );
        }
    }
    return failures;
}

/// The editor's theme with one different accent — the only way to ask the table
/// about a colour that is no longer in the tree.
fn withAccent(accent: Color) ds.Theme {
    var theme = theme_dvui.tokens;
    theme.accent = accent;
    return theme;
}

test "the editor's accent is the design system's, not one of its own" {
    // The design system tunes five derivations and a WCAG table against ONE
    // hex. Naming another here re-runs all five on a colour nobody measured, so
    // the editor takes the shared one and moves when it moves.
    try std.testing.expectEqual(ds.tokens.default_theme.accent, theme_dvui.tokens.accent);
    try std.testing.expectEqual(ds.tokens.default_theme.accent_muted, theme_dvui.tokens.accent_muted);
    // …and today that is the light sky blue a person ruled for (dvui-ds
    // `d800c43`). If the design system moves it again this line is the one to
    // update — deliberately, having read the new picture.
    try std.testing.expectEqual(Color.fromHex("#7CC0FF"), theme_dvui.tokens.accent);

    // The same rule for the ink with a derived family of its own: the design
    // system's destructive hue is what its danger surfaces are tuned for.
    try std.testing.expectEqual(ds.tokens.default_theme.destructive, theme_dvui.tokens.destructive);
    try std.testing.expectEqual(ds.tokens.default_theme.destructive_muted, theme_dvui.tokens.destructive_muted);
}

test "the editor's palette clears the design system's contrast table" {
    // The named pair from the ruling: an "on" chip and the Approve button are
    // the solid accent with `surface_0` drawn on top, so the FILL has to be
    // light enough for dark glyphs. `#026EFE` measured 4.31:1 here.
    const ink_on_fill = ds.contrastRatio(theme_dvui.tokens.surface_0, theme_dvui.tokens.accent);
    if (ink_on_fill < body_min) {
        std.debug.print("dark ink on the solid accent: {d:.2}:1, needs {d:.2}:1\n", .{ ink_on_fill, body_min });
    }
    try std.testing.expect(ink_on_fill >= body_min);

    // …and the whole table, so the editor's own surfaces (neutral near-blacks,
    // not the design system's cool ones) are checked as the ANCHOR every mix
    // runs against rather than assumed harmless.
    try std.testing.expectEqual(@as(usize, 0), contrastFailures(theme_dvui.tokens, true));
}

test "the table can say no: the retired #026EFE fails it" {
    // A green run above must not be green because every threshold is trivially
    // met. On the blue this stream removed, seven of the eleven rows fail —
    // including both halves of the complaint: dark glyphs on the fill, and a
    // selected row that reads as a shadow.
    const failures = contrastFailures(withAccent(retired_accent), false);
    try std.testing.expect(failures >= 7);

    // Named, so the two that matter cannot quietly stop being measured.
    const retired = withAccent(retired_accent);
    try std.testing.expect(ds.contrastRatio(retired.surface_0, retired.accent) < body_min);
    try std.testing.expect(ds.contrastRatio(retired.accentSoft(), retired.surface_0) < min_soft_lift);

    // And it is genuinely a luminance gap, not a hue preference.
    try std.testing.expect(ds.relativeLuminance(retired_accent) < 0.25);
    try std.testing.expect(ds.relativeLuminance(theme_dvui.tokens.accent) > 0.45);
}

// ── The status surfaces: a card is a WASH, and its ink is not its base ──────

/// **The most a PANEL's tint may lift off the app background.**
///
/// The whole complaint was loudness, and loudness is measurable: the editor's
/// error card was `soft_mix` applied to `destructive`, which is **2.12:1** off
/// `surface_0` — a slab, and a chat column with two of them in it was the
/// brightest thing on screen. `danger_wash_mix` puts it at **1.22:1**. The
/// ceiling is what stops the next change drifting back up; the design system's
/// own floor (a status surface must still be *visible*) is the other side of
/// the same band and is asserted there.
const max_panel_lift: f32 = 1.4;

/// The status pairings the editor actually draws, on the editor's theme.
///
/// The three cards and the banner all follow one rule now — **a panel is
/// `statusWash(base)` and its ink is `onStatusSoft(base)`** — so the table is
/// mostly that rule applied to each base, plus the two cross pairings a mixed
/// card produces (a removed file's red ink on an accent-tinted confirmation
/// card, an added file's blue ink on a red-tinted one).
fn statusPairings(theme: ds.Theme) [12]Pairing {
    const danger_wash = theme.dangerWash();
    const accent_wash = theme.statusWash(theme.accent);
    return .{
        .{ .what = "danger ink on the error card", .foreground = theme.onDangerSoft(), .background = danger_wash, .minimum = body_min },
        .{ .what = "primary text on the error card", .foreground = theme.text_primary, .background = danger_wash, .minimum = body_min },
        .{ .what = "the muted sub-line on the error card", .foreground = theme.text_muted, .background = danger_wash, .minimum = body_min },
        // The card is a calm tint INSIDE a red hairline, so the hairline has to
        // read against its own fill. Non-text, so 3:1.
        .{ .what = "the error card's hairline on its own wash", .foreground = theme.destructive, .background = danger_wash, .minimum = caption_min },
        // The harness card, passing.
        .{ .what = "success ink on a passing harness card", .foreground = theme.onSuccessSoft(), .background = theme.successWash(), .minimum = body_min },
        .{ .what = "the harness card's hairline on its own wash", .foreground = theme.success, .background = theme.successWash(), .minimum = caption_min },
        // A caution banner, which nothing draws yet but the tokens promise.
        .{ .what = "warning ink on a caution panel", .foreground = theme.onWarningSoft(), .background = theme.warningWash(), .minimum = body_min },
        // The confirmation card and the welcome banner in their accent form.
        .{ .what = "accent ink on an accent-tinted panel", .foreground = theme.onStatusSoft(theme.accent), .background = accent_wash, .minimum = body_min },
        .{ .what = "primary text on an accent-tinted panel", .foreground = theme.text_primary, .background = accent_wash, .minimum = body_min },
        // …and the cross pairings, because one card carries both inks: a
        // removed file is red on whichever tint the card has, an added one blue.
        .{ .what = "a removed file's ink on an accent-tinted card", .foreground = theme.onDangerSoft(), .background = accent_wash, .minimum = body_min },
        .{ .what = "an added file's ink on a red-tinted card", .foreground = theme.accentOnSoft(), .background = danger_wash, .minimum = body_min },
        .{ .what = "a removed file's ink on a red-tinted card", .foreground = theme.onDangerSoft(), .background = danger_wash, .minimum = body_min },
    };
}

/// How many rows of the status table `theme` fails, printing each.
fn statusFailures(theme: ds.Theme, report: bool) usize {
    var failures: usize = 0;
    for (statusPairings(theme)) |pairing| {
        const measured = ds.contrastRatio(pairing.foreground, pairing.background);
        if (measured >= pairing.minimum) continue;
        failures += 1;
        if (report) {
            std.debug.print("{s}: {d:.2}:1, needs {d:.2}:1\n", .{ pairing.what, measured, pairing.minimum });
        }
    }
    return failures;
}

/// How far a surface sits above the app background, on the editor's theme.
fn liftOffBackground(surface: Color) f32 {
    return ds.contrastRatio(surface, theme_dvui.tokens.surface_0);
}

test "a status PANEL is a wash, and a wash is quieter than a chip" {
    const theme = theme_dvui.tokens;
    const wash_lift = liftOffBackground(theme.dangerWash());
    const chip_lift = liftOffBackground(theme.dangerSoft());
    // A chip has to be findable at 24 px; a card is 400 px wide and must not
    // shout. So the panel tint sits CLOSER to the background than the chip
    // tint — which is the one thing "area is loudness" means as a number.
    if (wash_lift >= chip_lift or wash_lift > max_panel_lift) {
        std.debug.print(
            "danger: wash lifts {d:.2}:1, chip {d:.2}:1 (ceiling {d:.2})\n",
            .{ wash_lift, chip_lift, max_panel_lift },
        );
    }
    try std.testing.expect(wash_lift < chip_lift);
    try std.testing.expect(wash_lift <= max_panel_lift);
    // …and the same for the other two, so nothing is calm by accident.
    try std.testing.expect(liftOffBackground(theme.warningWash()) <= max_panel_lift);
    try std.testing.expect(liftOffBackground(theme.successWash()) <= max_panel_lift);
    try std.testing.expect(liftOffBackground(theme.statusWash(theme.accent)) <= max_panel_lift);
}

test "the editor's status surfaces clear the contrast table" {
    try std.testing.expectEqual(@as(usize, 0), statusFailures(theme_dvui.tokens, true));
}

test "the table can say no: the accent's own mix on a status panel fails it" {
    // What the editor drew until 2026-09-05: `theme_dvui.tonal(destructive)`,
    // which is the ACCENT's `soft_mix` applied to a red — the brick
    // in `shell@1.75.png`. It is over the panel ceiling, and by a lot.
    const theme = theme_dvui.tokens;
    const old_card = ds.mix(theme.destructive, theme.surface_0, ds.tokens.soft_mix);
    const old_lift = liftOffBackground(old_card);
    try std.testing.expect(old_lift > max_panel_lift);
    // …and it was louder than a CHIP is allowed to be, which is what made a
    // column of two cards the brightest thing on the screen.
    try std.testing.expect(old_lift > liftOffBackground(theme.dangerSoft()));

    // The other half of the rule: a status colour is never its own ink. The
    // base red on its own tint is under the body bar, which is why
    // `onStatusSoft` lifts it towards white.
    try std.testing.expect(ds.contrastRatio(theme.destructive, theme.dangerSoft()) < body_min);
    try std.testing.expect(ds.contrastRatio(theme.onDangerSoft(), theme.dangerSoft()) >= body_min);
}
