//! **The sound designer** (`/sounds`; docs/AUDIO.md → "Making sounds and
//! music"): a preset or a mood, a few
//! sliders, **Play** and **Save** — over the same two ops the agent and the
//! command line call (`make_sound`, `make_music`). Play is the op's
//! `preview`: the sound goes through the preview's own mixer and nothing is
//! written under `assets/`; Save writes the file, its recipe and its credit
//! as the op's one `edit:` checkpoint. The sheet holds no sound logic of its
//! own: what it knows is which slider is which parameter. The presets are
//! searched by typing, by name and by what they sound like; Enter takes the one
//! the keys are on.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const sound_design = @import("../sound_design/sound_design.zig");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");

const sfx = sound_design.sfx;
const music = sound_design.music;
const recipe = sound_design.recipe;
const synth = sound_design.synth;
const Allocator = std.mem.Allocator;

/// The sheet's tag (tests and the UI dump find it by this).
pub const sheet_tag = "sound-sheet";
/// The settings between the switch and the buttons, whose height the sheet
/// takes (`preview_pane.fittedSheetRect`).
pub const list_tag = "sounds.list";
pub const play_tag = "sounds.play";
pub const save_tag = "sounds.save";
pub const status_tag = "sounds.status";
/// The presets' search and its clear button.
pub const search_tag = "sounds.search";
pub const search_clear_tag = "sounds.search.clear";

/// Which generator the sheet is on.
pub const Mode = enum { sound, music };

/// A slider of the sound mode: which parameter, its range, and whether it
/// moves on a log scale (a pitch, a cutoff).
pub const Knob = struct {
    field: []const u8,
    label: []const u8,
    low: f32,
    high: f32,
    log: bool = false,
    /// A cutoff that is off at the slider's far left.
    off_at_zero: bool = false,
    unit: []const u8 = "",
};

/// The sound mode's sliders, in the order they are drawn.
pub const knobs = [_]Knob{
    .{ .field = "frequency", .label = "Pitch", .low = 60, .high = 4000, .log = true, .unit = " Hz" },
    .{ .field = "slide", .label = "Slide", .low = -10, .high = 10, .unit = " oct/s" },
    .{ .field = "attack", .label = "Fade in", .low = 0, .high = 1, .unit = " s" },
    .{ .field = "sustain", .label = "Hold", .low = 0, .high = 1.5, .unit = " s" },
    .{ .field = "decay", .label = "Fade out", .low = 0, .high = 2, .unit = " s" },
    .{ .field = "punch", .label = "Punch", .low = 0, .high = 1 },
    .{ .field = "vibrato_depth", .label = "Vibrato", .low = 0, .high = 4, .unit = " st" },
    .{ .field = "lowpass", .label = "Low-pass", .low = 200, .high = 12000, .log = true, .off_at_zero = true, .unit = " Hz" },
    .{ .field = "volume", .label = "Volume", .low = 0.05, .high = 1 },
};

/// Where `value` sits on `knob`'s slider, 0 … 1.
pub fn fractionOf(knob: Knob, value: f32) f32 {
    if (knob.off_at_zero and value <= 0) return 0;
    const clamped = std.math.clamp(value, knob.low, knob.high);
    if (knob.log) return std.math.clamp(@log2(clamped / knob.low) / @log2(knob.high / knob.low), 0, 1);
    return (clamped - knob.low) / (knob.high - knob.low);
}

/// The value at `fraction` of `knob`'s slider (0 for a cutoff at the far
/// left: off).
pub fn valueAt(knob: Knob, fraction: f32) f32 {
    const position = std.math.clamp(fraction, 0, 1);
    if (knob.off_at_zero and position < 0.02) return 0;
    if (knob.log) return knob.low * std.math.pow(f32, knob.high / knob.low, position);
    return knob.low + (knob.high - knob.low) * position;
}

/// The music mode's whole-number sliders.
pub const tempo_range = [2]f32{ 40, 240 };
pub const bars_range = [2]f32{ 1, 32 };
pub const intro_range = [2]f32{ 0, 4 };

/// Each preset chip's tag (`sounds.preset.coin`): a dvui tag must outlive
/// the frame, so they are made at compile time.
pub const preset_tags = tagsOf(sfx.Preset, "sounds.preset.");
/// Each mood chip's tag (`sounds.mood.calm`).
pub const mood_tags = tagsOf(music.Mood, "sounds.mood.");

fn tagsOf(comptime Enum: type, comptime prefix: []const u8) [std.enums.values(Enum).len][]const u8 {
    comptime var list: [std.enums.values(Enum).len][]const u8 = undefined;
    inline for (@typeInfo(Enum).@"enum".field_names, 0..) |name, index| list[index] = prefix ++ name;
    return list;
}

/// What a click asked for.
pub const Outcome = enum { none, close };

pub const SoundSheet = struct {
    open: bool = false,
    mode: Mode = .sound,
    preset: sfx.Preset = .jump,
    /// The preset's variation the parameters started from.
    seed: u32 = 0,
    params: sfx.Params = sfx.preset(.jump, 0),
    track: music.Params = music.preset(.upbeat, 0),
    /// The key as typed (`C major`); read when Play or Save is pressed.
    key_text: [32]u8 = @splat(0),
    /// What the last Play or Save answered.
    status: [320]u8 = @splat(0),
    status_len: usize = 0,
    /// Whether that answer was a refusal.
    refused: bool = false,
    /// It was not drawn yet, and has to be seen.
    unread: bool = false,
    /// The presets' search.
    search: search_field.Search = .{},

    /// Open it (where it was left, or a jump the first time).
    pub fn show(self: *SoundSheet) void {
        self.open = true;
        self.search.reset();
        if (std.mem.sliceTo(&self.key_text, 0).len == 0) self.syncKey();
    }

    /// Start from `which` (its variation `seed`).
    pub fn choosePreset(self: *SoundSheet, which: sfx.Preset) void {
        self.preset = which;
        self.params = sfx.preset(which, self.seed);
    }

    /// Another variation of the preset.
    pub fn chooseSeed(self: *SoundSheet, seed: u32) void {
        self.seed = seed;
        self.params = sfx.preset(self.preset, seed);
    }

    /// Start from `mood`, keeping the loop's length, intro and seed.
    pub fn chooseMood(self: *SoundSheet, mood: music.Mood) void {
        const kept = self.track;
        self.track = music.preset(mood, kept.seed);
        self.track.bars = kept.bars;
        self.track.intro_bars = kept.intro_bars;
        self.syncKey();
    }

    fn syncKey(self: *SoundSheet) void {
        var buffer: [32]u8 = undefined;
        const name = music.keyName(&buffer, self.track.tonic, self.track.mode);
        self.key_text = @splat(0);
        @memcpy(self.key_text[0..name.len], name);
    }

    /// The `make_sound` request for what the sheet shows.
    pub fn soundRequest(self: *const SoundSheet, arena: Allocator, preview: bool) error{OutOfMemory}!api.MakeSoundRequest {
        var out: std.Io.Writer.Allocating = .init(arena);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        recipe.writeSoundParams(&json, self.params) catch return error.OutOfMemory;
        return .{ .preset = @tagName(self.preset), .seed = self.seed, .params = out.written(), .preview = preview };
    }

    /// The `make_music` request for what the sheet shows. The key travels as
    /// typed, so a misspelt one is refused in words.
    pub fn musicRequest(self: *const SoundSheet, arena: Allocator, preview: bool) error{OutOfMemory}!api.MakeMusicRequest {
        var instruments: std.ArrayList(u8) = .empty;
        inline for (.{ "melody", "bass", "pads", "drums", "arpeggio" }) |name| {
            if (@field(self.track, name)) {
                if (instruments.items.len > 0) try instruments.append(arena, ',');
                try instruments.appendSlice(arena, name);
            }
        }
        const typed = std.mem.trim(u8, std.mem.sliceTo(&self.key_text, 0), " ");
        return .{
            .mood = @tagName(self.track.mood),
            .key = try arena.dupe(u8, typed),
            .tempo = self.track.tempo,
            .bars = self.track.bars,
            .intro_bars = self.track.intro_bars,
            .seed = self.track.seed,
            .instruments = instruments.items,
            // Nothing chosen: every one off, which the op refuses in words.
            .params = if (instruments.items.len == 0) "{\"melody\":false,\"bass\":false,\"pads\":false,\"drums\":false,\"arpeggio\":false}" else "",
            .lead = @tagName(self.track.lead),
            .volume = self.track.volume,
            .preview = preview,
        };
    }

    /// **Play** (`preview`) or **Save** what the sheet shows, through the op.
    pub fn run(self: *SoundSheet, session: *Session, allocator: Allocator, preview: bool) void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var made = switch (self.mode) {
            .sound => session.ops().makeSound(allocator, self.soundRequest(arena, preview) catch return self.say(true, "Out of memory.", .{})),
            .music => session.ops().makeMusic(allocator, self.musicRequest(arena, preview) catch return self.say(true, "Out of memory.", .{})),
        } catch |err| return self.say(true, "It could not be made ({s}).", .{@errorName(err)});
        defer made.deinit();
        if (made.refused.len > 0) return self.say(true, "{s}", .{made.refused});
        if (preview) {
            if (!made.played) return self.say(true, "Made, but this session has no sound device to play it on.", .{});
            switch (self.mode) {
                .sound => self.say(false, "Playing: {d:.2} s, peak {d:.2}.", .{ made.seconds, made.peak }),
                .music => self.say(false, "Playing: {s}, {d:.0} bpm, {s} ({d:.1} s).", .{ made.key, made.tempo, made.chords, made.seconds }),
            }
            // It is heard: the list stays at the slider it is tuned with.
            self.unread = false;
            return;
        }
        self.say(false, "Saved {s}{s}: {d:.2} s. Undo takes it back.", .{ made.path, if (made.remade) " again" else "", made.seconds });
    }

    /// What Play or Save answers with.
    pub fn say(self: *SoundSheet, refused: bool, comptime format: []const u8, arguments: anytype) void {
        self.refused = refused;
        self.unread = true;
        const written = std.fmt.bufPrint(&self.status, format, arguments) catch {
            // Too long for the line: what fitted, and an ellipsis.
            @memcpy(self.status[self.status.len - 3 ..], "...");
            self.status_len = self.status.len;
            return;
        };
        self.status_len = written.len;
    }

    /// The last answer.
    pub fn statusText(self: *const SoundSheet) []const u8 {
        return self.status[0..self.status_len];
    }

    pub fn draw(self: *SoundSheet, session: *Session, allocator: Allocator, scene: ds.GlassSceneHandle, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        // Out of sight, where it is measured first (`fittedSheetRect`), it has all the room it wants.
        const low = rect.h < low_sheet and rect.y >= 0;
        const small = low or rect.w < narrow_sheet;
        var sheet = ds.glass(@src()).rect(rect).scene(scene).tag(sheet_tag).padding(layout.snap(theme.space_lg)).gap(layout.snap(theme.space_sm)).radius(theme.radius_lg).draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);
        if (self.search.escaped()) return .close;
        // ⚠ **Every section in a box of its own**: `ui_lint.column` measures
        // stacked sibling rows of one container as a form, and the header, the
        // mode switch and the footer are not one.
        {
            var section = sectionBox(@src(), 0, 0);
            defer section.deinit();
            var header = rowBox(@src(), 0);
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Sound designer", .{}, .{ .font = ds.fontMedium(theme.font_size_lg), .color_text = .{ .color = chrome.onGlass(.primary) }, .gravity_y = 0.5 });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_sounds", ds.icons.x).variant(.ghost).draw()) return .close;
        }
        const narrow = rect.w < narrow_modes;
        if (!small) self.drawModes(narrow);
        {
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.list_viewport } });
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            if (small and self.unread) scroll.sa.si.scrollToOffset(.vertical, 0);
            self.unread = false;
            var list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .tag = list_tag, .expand = .horizontal });
            defer list.deinit();
            if (small) {
                // Two lines from the start where there is room for them: an
                // answer moves neither the list nor the buttons under it.
                if (!low) self.drawWords(0, 2) else if (self.status_len > 0) self.drawWords(0, 1);
                self.drawModes(narrow);
            }
            switch (self.mode) {
                .sound => self.drawSound(),
                .music => self.drawMusic(),
            }
        }
        {
            var section = sectionBox(@src(), 2, layout.text_inset);
            defer section.deinit();
            // As tall as a control, or as what it says on more than one line.
            var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) } });
            defer footer.deinit();
            if (ds.button(@src(), "Play").tag(play_tag).variant(.outlined).size(.sm).draw()) self.run(session, allocator, true);
            if (ds.button(@src(), "Save").tag(save_tag).variant(.filled).size(.sm).draw()) self.run(session, allocator, false);
            // Beside them, not in a row of its own: that room is a slider's.
            if (!small) self.drawWords(0.5, 1);
        }
        return .none;
    }

    /// The two sides of the sheet, and the search over the presets beside them, or
    /// under them in a narrow one: a line of its own would push the last slider out
    /// of a window of 720.
    fn drawModes(self: *SoundSheet, narrow: bool) void {
        var section = sectionBox(@src(), 1, layout.text_inset);
        defer section.deinit();
        {
            var row = rowBox(@src(), 1);
            defer row.deinit();
            inline for (.{ Mode.sound, Mode.music }, 0..) |mode, index| {
                const mode_name = if (mode == .sound) "Sound effect" else "Music loop";
                if (chip(index, mode_name, "sounds.mode." ++ @tagName(mode), self.mode == mode, 132, null)) {
                    self.mode = mode;
                    self.search.reset();
                }
            }
            if (!narrow) self.drawSearch(true);
        }
        if (narrow) self.drawSearch(false);
    }

    fn drawSearch(self: *SoundSheet, in_row: bool) void {
        if (self.mode != .sound) return;
        const presets = std.enums.values(sfx.Preset).len;
        self.search.draw(@src(), presets, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search presets", .in_row = in_row });
    }

    /// What Play or Save answered, or what they do, with the room of at least
    /// `lines` lines. In the list `gravity_y` is 0: anything between 0 and 1 lays
    /// the words over the middle of it.
    fn drawWords(self: *const SoundSheet, gravity_y: f32, lines: f32) void {
        const theme = ds.tokens.current;
        const font = ds.font(theme.font_size_md);
        const text = if (self.status_len > 0) self.statusText() else "Play to hear it here; Save writes it into assets/ with its recipe.";
        chrome.words(@src(), text, .{
            .tag = status_tag,
            .padding = .{ .x = layout.snap(layout.text_inset), .w = layout.snap(layout.text_inset) },
            .gravity_y = gravity_y,
            // As tall as the letters of its lines, or one line stands above the buttons' middle.
            .min_size_content = .{ .w = 0, .h = (lines - 1) * font.lineHeight() + font.textHeight() },
            .font = font,
            .color_text = .{ .color = if (self.refused) theme.destructive else chrome.onGlass(.weak) },
        });
    }

    fn drawSound(self: *SoundSheet) void {
        const presets = std.enums.values(sfx.Preset);

        var left = list_find.order(self.search.text(), sfx.Preset, presets, entryOf);
        const shown = left.count();
        const taken = self.search.settle(shown);
        if (shown == 0) search_field.nothing(@src(), "preset", self.search.text());
        {
            var flow = ChipFlow.begin(@src(), 10, "Preset", chipWidth(comptime enumNames(sfx.Preset), 72));
            defer flow.end();
            var position: usize = 0;
            while (left.next()) |index| : (position += 1) {
                const which = presets[index];
                const pressed = flow.addFound(index, @tagName(which), preset_tags[index], self.preset == which, .{ .search = &self.search, .position = position });
                if (pressed or taken == position) self.choosePreset(which);
            }
        }
        {
            var flow = ChipFlow.begin(@src(), 200, "Wave", chipWidth(comptime enumNames(synth.Wave), 64));
            defer flow.end();
            inline for (comptime std.enums.values(synth.Wave), 0..) |wave, index| {
                if (flow.add(index, @tagName(wave), "sounds.wave." ++ @tagName(wave), self.params.wave == wave)) self.params.wave = wave;
            }
        }
        self.variationRow(self.seed, .sound);
        // A section of their own: a thin track needs no more room round it.
        var sliders = sectionBox(@src(), 4, 0);
        defer sliders.deinit();
        inline for (knobs, 0..) |knob, index| {
            var fraction = fractionOf(knob, @field(self.params, knob.field));
            if (sliderRow(index, knob.label, "sounds.knob." ++ knob.field, &fraction, @field(self.params, knob.field), knob.unit)) {
                @field(self.params, knob.field) = valueAt(knob, fraction);
            }
        }
    }

    fn drawMusic(self: *SoundSheet) void {
        {
            var flow = ChipFlow.begin(@src(), 11, "Mood", chipWidth(comptime enumNames(music.Mood), 104));
            defer flow.end();
            for (std.enums.values(music.Mood), 0..) |mood, index| {
                if (flow.add(index, @tagName(mood), mood_tags[index], self.track.mood == mood)) self.chooseMood(mood);
            }
        }
        {
            const field_height = layout.snap(40);
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = field_height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = field_height } });
            defer row.deinit();
            label(@src(), 1, "Key");
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .min_size_content = .{ .w = 0, .h = field_height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = field_height }, .tag = "sounds.key" });
            defer cell.deinit();
            _ = @import("inspect_drawer.zig").textFieldEx(@src(), 0, &self.key_text, .{ .fill_cell = true });
        }
        self.variationRow(self.track.seed, .music);
        var tempo = (self.track.tempo - tempo_range[0]) / (tempo_range[1] - tempo_range[0]);
        if (sliderRow(10, "Tempo", "sounds.tempo", &tempo, self.track.tempo, " bpm")) self.track.tempo = @round(tempo_range[0] + tempo * (tempo_range[1] - tempo_range[0]));
        var bars = (@as(f32, @floatFromInt(self.track.bars)) - bars_range[0]) / (bars_range[1] - bars_range[0]);
        if (sliderRow(11, "Bars", "sounds.bars", &bars, @floatFromInt(self.track.bars), "")) self.track.bars = @intFromFloat(@round(bars_range[0] + bars * (bars_range[1] - bars_range[0])));
        var intro = @as(f32, @floatFromInt(self.track.intro_bars)) / intro_range[1];
        if (sliderRow(12, "Intro bars", "sounds.intro", &intro, @floatFromInt(self.track.intro_bars), "")) self.track.intro_bars = @intFromFloat(@round(intro * intro_range[1]));
        var volume = self.track.volume;
        if (sliderRow(13, "Volume", "sounds.volume", &volume, self.track.volume, "")) self.track.volume = @max(0.05, volume);
        {
            const instruments = [_][]const u8{ "melody", "bass", "pads", "drums", "arpeggio" };
            var flow = ChipFlow.begin(@src(), 500, "Plays", chipWidth(&instruments, 76));
            defer flow.end();
            inline for (instruments, 0..) |name, index| {
                if (flow.add(index, name, "sounds.instrument." ++ name, @field(self.track, name))) @field(self.track, name) = !@field(self.track, name);
            }
        }
    }

    fn variationRow(self: *SoundSheet, seed: u32, comptime mode: Mode) void {
        var row = rowBox(@src(), 600 + @as(usize, @backingInt(mode)));
        defer row.deinit();
        label(@src(), 3, "Variation");
        var next = seed;
        if (ds.button(@src(), "Previous").idExtra(@backingInt(mode)).tag("sounds.seed.previous").variant(.outlined).size(.sm).draw() and seed > 0) next = seed - 1;
        var buffer: [16]u8 = undefined;
        dvui.labelNoFmt(@src(), std.fmt.bufPrint(&buffer, "{d}", .{seed}) catch "?", .{}, .{ .id_extra = @backingInt(mode), .font = ds.fontMono(ds.tokens.current.font_size_sm), .color_text = .{ .color = chrome.onGlass(.primary) }, .gravity_y = 0.5, .min_size_content = .{ .w = 40, .h = 0 } });
        if (ds.button(@src(), "Next").idExtra(@backingInt(mode)).tag("sounds.seed.next").variant(.outlined).size(.sm).draw()) next = seed + 1;
        if (next == seed) return;
        switch (mode) {
            .sound => self.chooseSeed(next),
            .music => self.track.seed = next,
        }
    }
};

/// A sheet lower or narrower than these keeps its title and its two buttons, and scrolls the rest:
/// what Play or Save answered, which stands first there, and the two sides of the sheet.
const low_sheet: f32 = 300;
const narrow_sheet: f32 = 420;
/// The room the two modes and the search need beside each other.
const narrow_modes: f32 = 480;

/// A section: one child box per non-table part of the sheet.
/// `inset` is `layout.text_inset` for a section that starts with a button.
fn sectionBox(src: std.builtin.SourceLocation, index: usize, inset: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical }, .{ .id_extra = index, .expand = .horizontal, .padding = .{ .x = layout.snap(inset) } });
}

fn rowBox(src: std.builtin.SourceLocation, index: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) } });
}

const label_column: f32 = 96;
const value_column: f32 = 88;

fn label(src: std.builtin.SourceLocation, index: usize, text: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .id_extra = index, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .gravity_y = 0.5, .min_size_content = .{ .w = label_column, .h = 0 }, .max_size_content = .{ .w = label_column, .h = dvui.max_float_safe } });
}

/// **Choice chips, as many to a row as the room holds**, each `width` wide,
/// the label's column first and every row of chips beside it. The rows of six
/// presets, four moods and the wave and instrument lines were fixed counts of
/// fixed widths: once the type scale landed their captions were cut with "…"
/// ("powerup", "arpeggio"), and a wider chip in a fixed count runs off a
/// sheet at 150 % (`ui_lint.wordsCut`, the type-scale sweep). How many fit is
/// read off the group's width in the previous frame, the way dvui lays out
/// (and the welcome sheet's gallery counts its columns).
const ChipFlow = struct {
    line: *dvui.BoxWidget,
    area: *dvui.BoxWidget,
    row: ?*dvui.BoxWidget = null,
    width: f32,
    per_row: usize,
    in_row: usize = 0,
    rows: usize = 0,

    fn begin(src: std.builtin.SourceLocation, id: usize, text: []const u8, width: f32) ChipFlow {
        const theme = ds.tokens.current;
        const line = dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = id, .expand = .horizontal });
        {
            // The label stands beside the FIRST row, centred on it: a column
            // as tall as every row (so it fills the line, which keeps it
            // out of `row_centre`'s question when the chips take two rows),
            // holding a cell as tall as one row.
            const height = layout.snap(layout.control_height);
            var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .vertical });
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = 0, .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height } });
            label(@src(), id, text);
            cell.deinit();
            column.deinit();
        }
        const area = dvui.box(src, .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .id_extra = id, .expand = .horizontal });
        return .{ .line = line, .area = area, .width = width, .per_row = chipsPerRow(area.data().contentRect().w, width) };
    }

    /// One chip, on a new row when this one is full. Answers a click.
    fn add(self: *ChipFlow, index: usize, text: []const u8, tag: []const u8, chosen: bool) bool {
        return self.addFound(index, text, tag, chosen, null);
    }

    /// The same for a chip of a list that is searched.
    fn addFound(self: *ChipFlow, index: usize, text: []const u8, tag: []const u8, chosen: bool, found: ?Found) bool {
        if (self.row != null and self.in_row == self.per_row) {
            self.row.?.deinit();
            self.row = null;
        }
        if (self.row == null) {
            self.row = rowBox(@src(), self.rows);
            self.rows += 1;
            self.in_row = 0;
        }
        self.in_row += 1;
        return chip(index, text, tag, chosen, self.width, found);
    }

    fn end(self: *ChipFlow) void {
        if (self.row) |row| row.deinit();
        self.area.deinit();
        self.line.deinit();
    }
};

/// How many chips `width` wide fit across `room`, with the row's gap between
/// them; one at least (and on the first frame, when the room is not known).
fn chipsPerRow(room: f32, width: f32) usize {
    const gap = layout.snap(ds.tokens.current.space_sm);
    if (!(room > width) or !(width > 0)) return 1;
    return @max(1, @as(usize, @intFromFloat(@floor((room + gap) / (width + gap)))));
}

/// **How wide a group's chips are to show every one of `names` whole**,
/// logical: the widest caption in the small button's face plus that button's
/// insets and border (dvui-ds `button.opts` at `.sm`: bold at
/// `font_size_sm`, `space_md` a side, a border of whole physical pixels as
/// `ds.border` rounds it: at 150 % a 1 px border is 2 physical, and the 1.5
/// this once assumed cut "explosion" by one), up to a whole physical pixel,
/// and never under `floor` (the width the group was drawn at before). Only
/// callable inside a frame: it measures glyphs.
fn chipWidth(names: []const []const u8, floor: f32) f32 {
    const theme = ds.tokens.current;
    const face = ds.fontBold(theme.font_size_sm);
    var widest: f32 = 0;
    for (names) |name| widest = @max(widest, face.textSize(name).w);
    return @max(floor, layout.snapUp(widest + 2 * layout.snap(theme.space_md) + 2 * layout.snap(theme.border_width)));
}

/// Every tag of an enum, as the chips show them.
fn enumNames(comptime T: type) []const []const u8 {
    const values = std.enums.values(T);
    var names: [values.len][]const u8 = undefined;
    for (values, 0..) |value, index| names[index] = @tagName(value);
    const final = names;
    return &final;
}

/// Where a chip is among what a search leaves.
const Found = struct { search: *const search_field.Search, position: usize };

/// What the search reads of a preset: "zap" finds the laser.
fn entryOf(which: *const sfx.Preset) list_find.Entry {
    return .{ .name = @tagName(which.*), .about = which.description() };
}

/// A choice button: filled when chosen. Answers a click.
fn chip(index: usize, text: []const u8, tag: []const u8, chosen: bool, width: f32, found: ?Found) bool {
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = index, .min_size_content = .{ .w = layout.snap(width), .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = layout.snap(width), .h = layout.snap(layout.control_height) } });
    defer cell.deinit();
    if (found) |place| place.search.mark(place.position, cell.data());
    return ds.button(@src(), text).idExtra(index).tag(tag).variant(if (chosen) .filled else .outlined).size(.sm).expand(.horizontal).draw();
}

/// A labelled slider with its value; answers whether it moved.
fn sliderRow(index: usize, text: []const u8, tag: []const u8, fraction: *f32, value: f32, unit: []const u8) bool {
    const theme = ds.tokens.current;
    var row = rowBox(@src(), 1000 + index);
    defer row.deinit();
    label(@src(), 10 + index, text);
    var track = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .gravity_y = 0.5, .tag = tag });
    const moved = ds.slider(@src(), fraction).size(.sm).idExtra(index).expand(.horizontal).draw();
    track.deinit();
    var buffer: [24]u8 = undefined;
    const shown = if (value == 0 and std.mem.eql(u8, unit, " Hz")) "off" else std.fmt.bufPrint(&buffer, "{d:.2}{s}", .{ value, unit }) catch "";
    dvui.labelNoFmt(@src(), shown, .{}, .{ .id_extra = index, .font = ds.fontMono(theme.font_size_sm), .color_text = .{ .color = chrome.onGlass(.weak) }, .gravity_y = 0.5, .min_size_content = .{ .w = value_column, .h = 0 }, .max_size_content = .{ .w = value_column, .h = dvui.max_float_safe } });
    return moved;
}

test {
    _ = @import("sound_sheet_tests.zig");
}
