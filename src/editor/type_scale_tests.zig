//! **One type scale, measured**.
//!
//! Every letter the editor draws is set in a size from the scale, and the
//! size most text is set in is the body size: the panes and every sheet over
//! the picture are drawn through the pane harness and each text widget's
//! drawn sizes are read from the frame dump (`ui_lint.Widget.text_sizes`,
//! what dvui saw a label or a text layout's run drawn in). A literal size
//! slipped into a call site, or a token the editor overrides off the scale,
//! is a failure naming the widget's source line and its words.
//!
//! The same sweep holds every label to one whole line of its text: a bigger
//! size in a box made for a smaller one is cut off at the descenders, and no
//! layout rule saw it.
//!
//! And it holds every SENTENCE, and every button's caption, to its whole
//! words, at the interface sizes the lint runs too: a dvui label never wraps,
//! so words the row has no room for are cut with "…" — a person's "the text
//! in question is ellipsing instead of wrapping" once the body was 13 px.
const std = @import("std");
const ds = @import("dvui_ds");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// **The scale**, logical pixels: a caption, a small label, the body, a
/// sheet's title, a page's heading, the welcome sheet's wordmark.
const scale = [_]f32{ 11, 12, 13, 15, 18, 22 };

/// The size the most call sites set their text in. A CALL SITE, not a
/// widget: a list of forty buttons is one decision, drawn forty times, and the
/// shell is drawn again under every sheet — counting widgets would weigh the
/// chat's demo conversation fifteen times over.
const body: f32 = 13;

fn onScale(size: f32) bool {
    for (scale) |step| if (step == size) return true;
    return false;
}

/// Every (source line, size) pair a frame drew text with, once each, and how
/// many widgets were drawn off the scale.
const Census = struct {
    keys: [2048]u64 = undefined,
    key_sizes: [2048]f32 = undefined,
    key_count: usize = 0,
    off_scale: usize = 0,
    /// Labels given less room than one line of their text.
    cramped: usize = 0,
    /// Sentences and button captions cut with "…" (`ui_lint.labelCut`).
    cut: usize = 0,
    texts: usize = 0,

    fn add(self: *Census, src_file: []const u8, src_line: u32, size: f32) void {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(src_file);
        hasher.update(std.mem.asBytes(&src_line));
        hasher.update(std.mem.asBytes(&size));
        const key = hasher.final();
        for (self.keys[0..self.key_count]) |seen| if (seen == key) return;
        if (self.key_count == self.keys.len) return;
        self.keys[self.key_count] = key;
        self.key_sizes[self.key_count] = size;
        self.key_count += 1;
    }

    /// How many call sites set text at `size`.
    fn sitesAt(self: *const Census, size: f32) usize {
        var count: usize = 0;
        for (self.key_sizes[0..self.key_count]) |seen| {
            if (seen == size) count += 1;
        }
        return count;
    }

    fn mostCommon(self: *const Census) f32 {
        var best: f32 = 0;
        var best_count: usize = 0;
        for (self.key_sizes[0..self.key_count]) |size| {
            const count = self.sitesAt(size);
            if (count > best_count) {
                best = size;
                best_count = count;
            }
        }
        return best;
    }

    fn print(self: *const Census) void {
        std.debug.print("  call sites per size:", .{});
        for (self.key_sizes[0..self.key_count], 0..) |size, index| {
            const first = for (self.key_sizes[0..index]) |earlier| {
                if (earlier == size) break false;
            } else true;
            if (first) std.debug.print(" {d} px x{d}", .{ size, self.sitesAt(size) });
        }
        std.debug.print("\n", .{});
    }
};

/// One line of text at `size`, logical: every face the design system embeds
/// has a 1.3 em hhea box (dvui-ds `helpers/fonts.zig` checks it against the
/// font files), and a single line is drawn in exactly that box.
fn lineBox(size: f32) f32 {
    return size * 1.3;
}

/// What `measure` prints about a frame: the texts off the scale, the labels
/// given less room than one line of their text, or the sentences and button
/// captions cut short.
const Report = enum { off_scale, cramped, cut };

/// The findings a frame has printed, by source line and words: a list of
/// forty chips drawn from one line of a button is forty captions, each worth
/// its own line, and a label drawn under every sheet is one.
const Seen = struct {
    keys: [64]u64 = undefined,
    count: usize = 0,

    /// Whether `widget` is the first of its line and words to be printed (and
    /// there is room to say so).
    fn first(self: *Seen, widget: ui_lint.Widget) bool {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(widget.src_file);
        hasher.update(std.mem.asBytes(&widget.src_line));
        hasher.update(widget.text);
        const key = hasher.final();
        for (self.keys[0..self.count]) |seen| if (seen == key) return false;
        if (self.count == self.keys.len) return false;
        self.keys[self.count] = key;
        self.count += 1;
        return true;
    }
};

/// Read the frame `run` draws now into `census`, printing the first findings
/// of `report` (one line per source line and words).
fn measure(run: *ui_dump.Run, label: []const u8, census: *Census, report: Report) !void {
    var dump = try run.capture(allocator);
    defer dump.deinit();
    var seen: Seen = .{};
    for (dump.frame.widgets) |widget| {
        if (!widget.visible) continue;
        var tallest: f32 = 0;
        for (widget.text_sizes) |size| {
            tallest = @max(tallest, size);
            census.texts += 1;
            census.add(widget.src_file, widget.src_line, size);
            if (onScale(size)) continue;
            census.off_scale += 1;
            if (report != .off_scale or !seen.first(widget)) continue;
            std.debug.print("  {s}: \"{s}\" at {s}:{d} is {d} px, off the scale\n", .{
                label, widget.text[0..@min(widget.text.len, 40)], widget.src_file, widget.src_line, size,
            });
        }
        // A sentence or a button's caption cut with "…": a dvui label never
        // wraps, so words wider than their row belong in a text layout.
        const cut = ui_lint.wordsCut(dump.frame.widgets, &widget);
        if (cut > 0) cut: {
            census.cut += 1;
            if (report != .cut or !seen.first(widget)) break :cut;
            std.debug.print("  {s}: \"{s}\" at {s}:{d} is cut by {d:.2} px (it wants {d:.2}, it has {d:.2})\n", .{
                label, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut, widget.min_size.?.w, widget.margin.?.w,
            });
        }
        // A dvui label clips its letters to its content rect and draws a line
        // from the rect's top, so a rect shorter than the line cuts the
        // descenders off (a 12 px caption in a 24 px pill, under the label's
        // own 6 px padding a side, had 12 px for a 15.6 px line). A text
        // layout is sized by its lines and is not checked here.
        if (tallest == 0 or !std.mem.eql(u8, widget.name, "Label")) continue;
        const needed = lineBox(tallest);
        if (widget.content.h + 0.5 >= needed) continue;
        census.cramped += 1;
        if (report != .cramped or !seen.first(widget)) continue;
        std.debug.print("  {s}: \"{s}\" at {s}:{d} has {d:.2} px for a {d:.2} px line of {d} px text\n", .{
            label, widget.text[0..@min(widget.text.len, 40)], widget.src_file, widget.src_line, widget.content.h, needed, tallest,
        });
    }
}

/// A sandbox project for the pane runs.
const ProjectDir = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !ProjectDir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Type", .{ .git = true });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *ProjectDir) void {
        self.tmp.cleanup();
        allocator.free(self.root);
    }
};

/// The sheets drawn over the picture, each opened the way its `/` command
/// opens it, plus the two the tool bar opens and the chat's history sheet.
const Sheet = enum { settings, input, assets, theme, camera, prefabs, sounds, graph, sounds_music, screens, scenes, publish, upgrade, features, style, shortcuts, snapshots, history };

fn openSheet(run: *ui_dump.Run, sheet: Sheet) void {
    const preview = &run.scene.preview;
    switch (sheet) {
        .settings => preview.openSettings(),
        .input => preview.openInput(""),
        .assets => preview.openAssets(""),
        .theme => preview.openTheme(),
        .camera => preview.openCamera(),
        .prefabs => preview.openPrefabs(),
        .sounds => preview.openSounds(),
        // Out of memory leaves it shut, and this row measures the bare shell again.
        .graph => run.openGraphDemo() catch {},
        .sounds_music => {
            preview.openSounds();
            preview.sound_sheet.mode = .music;
        },
        .screens => preview.openScreens(),
        .scenes => preview.openScenes(),
        .publish => preview.openPublish(),
        .upgrade => preview.openUpgrade(),
        .features => preview.openFeatures(""),
        .style => preview.openStyle(),
        .shortcuts => preview.show_shortcuts = true,
        .snapshots => preview.show_snapshots = true,
        .history => run.scene.chat.sheet = .{ .tab = .checkpoints },
    }
}

fn closeSheets(run: *ui_dump.Run) void {
    const preview = &run.scene.preview;
    preview.settings_sheet.open = false;
    preview.input.open = false;
    preview.assets.open = false;
    preview.theme_sheet.open = false;
    preview.camera_sheet.open = false;
    preview.prefabs_sheet.open = false;
    preview.sound_sheet.open = false;
    preview.state_graph_sheet.open = false;
    preview.screens_sheet.open = false;
    preview.scenes_sheet.open = false;
    preview.publish_sheet.open = false;
    preview.upgrade_card.open = false;
    preview.features_sheet.open = false;
    preview.style_sheet.open = false;
    preview.show_shortcuts = false;
    preview.show_snapshots = false;
    run.scene.chat.sheet = null;
}

/// The display scale and the interface size a sweep draws at.
const Size = struct {
    scale: f32 = 1,
    ui_scale_percent: u16 = @import("appearance.zig").default_ui_scale_percent,
};

/// Draw the shell with each sheet open in turn, the drawer, the welcome sheet
/// and the tour's bubble, and read every frame into `census`.
fn sweep(census: *Census, report: Report) !void {
    try sweepAt(census, report, .{});
}

/// `sweep` at one display scale and interface size; what it prints names it.
fn sweepAt(census: *Census, report: Report, size: Size) !void {
    var dir = try ProjectDir.init();
    defer dir.deinit();

    // The shell (chat, picture, tool bar, status strip) with each sheet open
    // in turn.
    {
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.openWith(allocator, session, .shell, .{ .scale = size.scale, .ui_scale_percent = size.ui_scale_percent, .state = .hover });
        defer run.deinit();
        var name: [64]u8 = undefined;
        try measure(&run, sizedName(&name, "shell", size), census, report);
        for (std.meta.tags(Sheet)) |sheet| {
            closeSheets(&run);
            openSheet(&run, sheet);
            try run.settle(ui_dump.Run.settle_frames);
            try measure(&run, sizedName(&name, @tagName(sheet), size), census, report);
        }
    }
    // The drawer, the welcome sheet and the tour's bubble.
    for ([_]ui_dump.Pane{ .drawer, .welcome, .tour }) |pane| {
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.openWith(allocator, session, pane, .{ .scale = size.scale, .ui_scale_percent = size.ui_scale_percent, .state = .rest });
        defer run.deinit();
        var name: [64]u8 = undefined;
        try measure(&run, sizedName(&name, @tagName(pane), size), census, report);
    }
}

/// "settings@1.75x125": a surface and the size it was drawn at.
fn sizedName(buffer: []u8, surface: []const u8, size: Size) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}@{d:.2}x{d}", .{ surface, size.scale, size.ui_scale_percent }) catch surface;
}

test "every letter the editor draws is set in a size from the type scale, and most of it in the body size" {
    var census: Census = .{};
    try sweep(&census, .off_scale);
    errdefer census.print();
    // Guard against a green run that measured nothing.
    try expect(census.texts > 500);
    try std.testing.expectEqual(@as(usize, 0), census.off_scale);
    try std.testing.expectEqual(body, census.mostCommon());
}

test "every label the editor draws is given at least one whole line of its text" {
    var census: Census = .{};
    try sweep(&census, .cramped);
    try expect(census.texts > 500);
    try std.testing.expectEqual(@as(usize, 0), census.cramped);
}

test "every sentence the editor writes and every button's caption is shown whole, at the interface sizes the lint runs" {
    // At 13 px a note under a control, an empty state and Settings'
    // "Set up Blender…" no longer fitted the row a 12 px label had fitted, and
    // a dvui label cuts what does not fit with "…" — no layout rule saw it,
    // because a label that expands across its row is left out of `elided`.
    var census: Census = .{};
    try sweepAt(&census, .cut, .{});
    for (ui_dump.sized_runs) |run| try sweepAt(&census, .cut, .{ .scale = run.scale, .ui_scale_percent = run.ui_scale_percent });
    try expect(census.texts > 1500);
    try std.testing.expectEqual(@as(usize, 0), census.cut);
}

test "with the body at 13 px a first-time window still shows the welcome sheet's Create without scrolling" {
    // The welcome sheet is one scroll area, but its one action belongs in a
    // first-time window (1400 x 860, `ui_dump.window_height`): at the old
    // 10 px sizes the New project card ended at 787, and the same layout set
    // in the scale's sizes pushed Create to 889, under the fold.
    var dir = try ProjectDir.init();
    defer dir.deinit();
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = try ui_dump.Run.open(allocator, session, .welcome, 1, .rest);
    defer run.deinit();
    var dump = try run.capture(allocator);
    defer dump.deinit();
    const fold: f32 = @floatFromInt(ui_dump.window_height);
    var found = false;
    for (dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.text, "Create")) continue;
        found = true;
        const bottom = widget.border.y + widget.border.h;
        errdefer std.debug.print("  Create ends at {d:.0}, the window at {d:.0}\n", .{ bottom, fold });
        try expect(bottom <= fold);
    }
    try expect(found);
}
