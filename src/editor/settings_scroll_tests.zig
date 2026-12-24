//! **Settings scrolls without a hitch** (docs/EDITOR.md → "Settings"): a frame
//! of the open sheet redoes no work that only changes when the sheet opens or
//! a row is changed — no file read, no list rebuilt, no allocation — on every
//! page, with the data of an editor in long use (40 trusted projects, 60 always-allowed
//! tools).
//!
//! The measurement that found the hitches is here too, behind
//! `ZIGAME_MEASURE_SETTINGS=1`: it scrolls every page at 1.75 on a 4K-class
//! target and prints each page's frame times. Run it on a ReleaseFast build:
//! `zig build test:all -Doptimize=ReleaseFast -Dtest-filter=settings_scroll`.
const std = @import("std");
const ds = @import("dvui_ds");
const wgpu = @import("wgpu");
const theme_dvui = @import("theme_dvui.zig");
const settings = @import("settings.zig");
const settings_sheet = @import("settings_sheet.zig");
const trusted_projects = @import("trusted_projects.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const CountingAllocator = @import("../harness/bench.zig").CountingAllocator;

const allocator = std.testing.allocator;
const io = std.testing.io;
const expectEqual = std.testing.expectEqual;

const digest: []const u8 = &@as([64]u8, @splat('d'));

/// How many of each a person who has used the editor for a while has.
const trusted_count: usize = 40;
const allowed_count: usize = 60;
const denied_count: usize = 6;

/// Every page a person can scroll, and how the sheet gets there.
const Page = @FieldType(settings_sheet.SettingsSheet, "page");

/// A project with an editor's worth of trusted folders and remembered
/// answers, and the preview pane that shows its Settings (also the scrim's
/// tests').
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    trusted_file: []u8,
    permissions_file: []u8,
    session: *ops_mod.Session,
    counting: *CountingAllocator,
    /// On the heap: half a megabyte (docs/TESTING.md → "The stack a call takes").
    preview: *preview_pane_mod.PreviewPane,
    store: settings.Store,
    ctx: context_mod.Context,
    harness: *harness_mod.Harness,

    pub fn init(harness: *harness_mod.Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const trusted_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "trusted.json" });
        errdefer allocator.free(trusted_file);
        const permissions_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "permissions.json" });
        errdefer allocator.free(permissions_file);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Scroll", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        session.permissions_file = permissions_file;
        try session.loadDefaultScene();
        // The sheet's own allocator, counted: the preview hands it to every
        // page's `show` and `draw`.
        const counting = try allocator.create(CountingAllocator);
        errdefer allocator.destroy(counting);
        counting.* = .{ .child = allocator };
        const preview = try allocator.create(preview_pane_mod.PreviewPane);
        preview.initInPlace(counting.allocator(), harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session);
        var fixture: Fixture = .{
            .tmp = tmp,
            .root = root,
            .trusted_file = trusted_file,
            .permissions_file = permissions_file,
            .session = session,
            .counting = counting,
            .preview = preview,
            .store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} },
            .ctx = .{ .window = undefined, .now = 1.0, .dt = ops_mod.Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
            .harness = harness,
        };
        try fixture.seed();
        fixture.preview.settings_sheet.privacy_page.file_override = fixture.trusted_file;
        return fixture;
    }

    pub fn deinit(self: *Fixture) void {
        self.preview.deinit();
        allocator.destroy(self.preview);
        self.session.deinit();
        allocator.destroy(self.counting);
        allocator.free(self.permissions_file);
        allocator.free(self.trusted_file);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// 40 trusted folders, 60 tools always allowed and 6 always denied, at
    /// fixed old times so nothing on the page moves.
    fn seed(self: *Fixture) !void {
        try self.tmp.dir.createDirPath(io, "config");
        for (0..trusted_count) |index| {
            var path_buffer: [96]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "/projects/jam {d:0>2}/A game with a long name {d}", .{ index, index });
            if (!trusted_projects.remember(allocator, io, self.trusted_file, path, digest)) return error.NotRemembered;
        }
        const permissions = @import("../project/permissions.zig");
        var tools: [allowed_count]permissions.Entry = undefined;
        var names: [allowed_count][32]u8 = undefined;
        for (&tools, &names, 0..) |*entry, *name, index| {
            const written = try std.fmt.bufPrint(name, "project_tool_number_{d}", .{index});
            entry.* = .{ .tool = written, .allowed_at = 1784390400 - @as(i64, @intCast(index)) * 3600 };
        }
        var denied: [denied_count]permissions.Denial = undefined;
        var denied_names: [denied_count][32]u8 = undefined;
        for (&denied, &denied_names, 0..) |*entry, *name, index| {
            const written = try std.fmt.bufPrint(name, "denied_tool_{d}", .{index});
            entry.* = .{ .tool = written, .denied_at = 1784304000 };
        }
        const record: permissions.ProjectRecord = .{ .path = self.session.project.root, .tools = &tools, .denied = &denied };
        const planted = try std.json.Stringify.valueAlloc(allocator, permissions.File{ .projects = &.{record} }, .{});
        defer allocator.free(planted);
        try self.tmp.dir.writeFile(io, .{ .sub_path = "config/permissions.json", .data = planted });
    }

    pub fn draw(self: *Fixture) void {
        self.preview.settings_store = &self.store;
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.ctx.now += ops_mod.Session.fixed_dt;
    }

    pub fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    /// Open the sheet on `page`, the way its tab or its button does.
    fn openOn(self: *Fixture, page: Page) !void {
        self.preview.closeSheets();
        try self.settle(2);
        self.preview.openSettings();
        self.preview.settings_sheet.go(page, self.session, self.preview.allocator);
        try self.settle(8);
    }

    /// One frame with a wheel notch of `ticks` over the sheet's middle.
    fn scrollFrame(self: *Fixture, ticks: f32) !void {
        const sheet = self.harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
        const middle = sheet.rect.center();
        try self.harness.open();
        try self.harness.moveTo(middle.x, middle.y);
        try self.harness.wheel(ticks);
        self.draw();
        try self.harness.close();
    }
};

/// The pages a person scrolls: every one, in the sheet's own order.
const scrolled_pages = std.enums.values(Page);

/// Frames of wheel each page is scrolled for, down then back up.
const scroll_frames: usize = 60;

test "settings_scroll: measured frame times per page (ZIGAME_MEASURE_SETTINGS=1)" {
    const wanted = std.c.getenv("ZIGAME_MEASURE_SETTINGS") orelse return error.SkipZigTest;
    _ = wanted;
    var harness = try harness_mod.openShared(allocator, 3840, 2160);
    defer harness.deinit();
    harness.drawn = true;
    harness.scale = 1.75;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    const Stats = struct {
        build: [2 * scroll_frames]u64 = undefined,
        whole: [2 * scroll_frames]u64 = undefined,
        allocations: u64 = 0,

        fn report(stats: *@This(), name: []const u8) void {
            // Which frames were the slow ones, and where their time went: a
            // spike in the build is the UI's, one outside it the render's.
            for (stats.whole, stats.build, 0..) |whole, build, index| {
                if (whole > 20 * std.time.ns_per_ms) std.debug.print("  {s} frame {d}: {d} ms, build {d} ms\n", .{ name, index, whole / std.time.ns_per_ms, build / std.time.ns_per_ms });
            }
            std.mem.sort(u64, &stats.build, {}, std.sort.asc(u64));
            std.mem.sort(u64, &stats.whole, {}, std.sort.asc(u64));
            var build_sum: u64 = 0;
            var whole_sum: u64 = 0;
            for (stats.build, stats.whole) |build, whole| {
                build_sum += build;
                whole_sum += whole;
            }
            const count: f64 = @floatFromInt(stats.build.len);
            const ms = struct {
                fn of(nanoseconds: u64) f64 {
                    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
                }
            }.of;
            std.debug.print("{s:<12} build avg {d:>6.2} p95 {d:>6.2} max {d:>6.2} | frame avg {d:>6.2} p95 {d:>6.2} max {d:>6.2} ms | {d:.1} allocations/frame\n", .{
                name,
                ms(build_sum) / count,
                ms(stats.build[stats.build.len * 95 / 100]),
                ms(stats.build[stats.build.len - 1]),
                ms(whole_sum) / count,
                ms(stats.whole[stats.whole.len * 95 / 100]),
                ms(stats.whole[stats.whole.len - 1]),
                @as(f64, @floatFromInt(stats.allocations)) / count,
            });
        }
    };

    const now = struct {
        fn of() i96 {
            return std.Io.Timestamp.now(io, .awake).nanoseconds;
        }
    }.of;

    // What the pane costs with no sheet open, for comparison.
    {
        var stats: Stats = .{};
        fixture.preview.closeSheets();
        try fixture.settle(4);
        for (0..2 * scroll_frames) |index| {
            const before_allocations = fixture.counting.count;
            const start = now();
            try harness.open();
            fixture.draw();
            const built = now();
            try harness.close();
            _ = wgpu.wgpuDevicePoll(harness.device.device, 1, null);
            const done = now();
            stats.build[index] = @intCast(built - start);
            stats.whole[index] = @intCast(done - start);
            stats.allocations += fixture.counting.count - before_allocations;
        }
        stats.report("(no sheet)");
    }

    for (scrolled_pages) |page| {
        try fixture.openOn(page);
        var stats: Stats = .{};
        for (0..2 * scroll_frames) |index| {
            const before_allocations = fixture.counting.count;
            const sheet = harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
            const middle = sheet.rect.center();
            const start = now();
            try harness.open();
            try harness.moveTo(middle.x, middle.y);
            try harness.wheel(if (index < scroll_frames) -12 else 12);
            fixture.draw();
            const built = now();
            try harness.close();
            _ = wgpu.wgpuDevicePoll(harness.device.device, 1, null);
            const done = now();
            stats.build[index] = @intCast(built - start);
            stats.whole[index] = @intCast(done - start);
            stats.allocations += fixture.counting.count - before_allocations;
        }
        stats.report(@tagName(page));
    }

    // The sheet open and still over the picture: the frosted scrim and the
    // glass (one cached capture, a quad each), then the solid ones reduced
    // transparency draws — the difference is what the frosting costs a frame.
    defer theme_dvui.setBackdropCapture(null);
    for ([_]bool{ true, false }) |frosted| {
        theme_dvui.setBackdropCapture(frosted);
        try fixture.openOn(.appearance);
        try fixture.settle(20);
        var stats: Stats = .{};
        for (0..2 * scroll_frames) |index| {
            const before_allocations = fixture.counting.count;
            const start = now();
            try harness.open();
            fixture.draw();
            const built = now();
            try harness.close();
            _ = wgpu.wgpuDevicePoll(harness.device.device, 1, null);
            const done = now();
            stats.build[index] = @intCast(built - start);
            stats.whole[index] = @intCast(done - start);
            stats.allocations += fixture.counting.count - before_allocations;
        }
        stats.report(if (frosted) "still frost" else "still solid");
    }
}

test "settings_scroll: a wheel past the end of a Settings page moves neither the camera nor the glass behind the sheet" {
    // A scroll area at its end hands the wheel on (dvui's "already maxed
    // out"). Over the picture, the camera took it: the picture moved behind
    // the sheet and every glass panel blurred it again, a whole capture and
    // blur per notch at the end of every page.
    var harness = try harness_mod.openShared(allocator, 1400, 900);
    defer harness.deinit();
    harness.scale = 1.75;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    for ([_]Page{ .privacy, .permissions, .rendering }) |page| {
        try fixture.openOn(page);
        const opened = fixture.preview.glassWitness();
        // Down to the end of the page and on past it, then back up past the
        // top: the page scrolls, and nothing behind the sheet moves.
        for (0..40) |_| try fixture.scrollFrame(-12);
        const at_end = fixture.preview.glassWitness();
        for (0..40) |_| try fixture.scrollFrame(12);
        const at_top = fixture.preview.glassWitness();
        if (at_end != opened or at_top != opened) {
            std.debug.print("{s}: the wheel moved the picture behind the sheet (witness {d} -> {d} at the end -> {d} at the top)\n", .{ @tagName(page), opened, at_end, at_top });
            return error.TestUnexpectedResult;
        }
    }
}

test "settings_scroll: a frame of an open Settings page allocates nothing" {
    // What a page shows is read when it opens; a frame only draws it. The mix
    // meters on Audio are re-read every frame (they move while a sound
    // plays), and that read must not cost a heap list per frame.
    var harness = try harness_mod.openShared(allocator, 1400, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    var allocating: usize = 0;
    for (scrolled_pages) |page| {
        try fixture.openOn(page);
        const before = fixture.counting.count;
        for (0..4) |_| try fixture.scrollFrame(-1);
        try fixture.settle(4);
        const made = fixture.counting.count - before;
        if (made != 0) {
            std.debug.print("{s}: {d} allocations in 8 frames\n", .{ @tagName(page), made });
            allocating += 1;
        }
    }
    try expectEqual(@as(usize, 0), allocating);
}
