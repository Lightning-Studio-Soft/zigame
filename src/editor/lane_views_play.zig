//! **Play a copy in its own window**: while
//! lanes exist, the tool bar's Play opens the copy picked next to it — the
//! main folder or a lane's — as `zigame run <folder>`, a window of its own,
//! never inside a worker (a worker draws pictures; it has no window and no
//! input). The `Launcher` is a door so a test hands in a fake and no window
//! opens on anyone's screen. `drawPick` is the tool bar's control that
//! says which copy (in its own file, so `ui dump --pane views` starts at the
//! grid, not at the bar).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const lane_views = @import("lane_views.zig");
const engine_store_start = @import("../package/engine_store_start.zig");
const child_run = @import("../util/child_run.zig");

const log = @import("../util/log.zig").scoped(.lanes);

pub const Launcher = struct {
    ctx: *anyopaque,
    /// Open `folder` in a window. Null when it started; otherwise a sentence
    /// for the status strip, written into `buffer`.
    launch: *const fn (ctx: *anyopaque, folder: []const u8, trusted: bool, buffer: []u8) ?[]const u8,

    pub fn open(self: Launcher, folder: []const u8, trusted: bool, buffer: []u8) ?[]const u8 {
        return self.launch(self.ctx, folder, trusted, buffer);
    }
};

/// The editor's: this executable, by its absolute path (`util/program_path.zig`'s
/// rule: never a bare name), with `run <folder>` in that folder. A trusted
/// project's copy is run trusted (`--trust`): it is the same person's project,
/// and its worker already is.
pub const ProcessLauncher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_path: []u8,

    /// Null when this executable's path cannot be read.
    pub fn create(allocator: std.mem.Allocator, io: std.Io) ?*ProcessLauncher {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = std.process.executablePath(io, &buffer) catch |err| {
            log.warn("play a copy: this executable's path is unreadable ({s})", .{@errorName(err)});
            return null;
        };
        const self = allocator.create(ProcessLauncher) catch return null;
        self.* = .{
            .allocator = allocator,
            .io = io,
            .exe_path = allocator.dupe(u8, buffer[0..length]) catch {
                allocator.destroy(self);
                return null;
            },
        };
        return self;
    }

    pub fn destroy(self: *ProcessLauncher) void {
        self.allocator.free(self.exe_path);
        self.allocator.destroy(self);
    }

    pub fn launcher(self: *ProcessLauncher) Launcher {
        return .{ .ctx = self, .launch = launchFn };
    }

    fn launchFn(ctx: *anyopaque, folder: []const u8, trusted: bool, buffer: []u8) ?[]const u8 {
        const self: *ProcessLauncher = @ptrCast(@alignCast(ctx));
        // This zigame has the project open, so the window beside it is its too.
        const with_trust = [_][]const u8{ self.exe_path, "run", folder, engine_store_start.this_engine_flag, "--trust" };
        const argv: []const []const u8 = if (trusted) &with_trust else with_trust[0..4];
        var child = child_run.start(self.io, .{
            .argv = argv,
            .cwd = .{ .path = folder },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| return std.fmt.bufPrint(buffer, "Could not open {s}: {s}", .{ std.fs.path.basename(folder), @errorName(err) }) catch "Could not open it";
        // Reaped on a thread of its own, so a closed window leaves no zombie
        // and the editor never waits on a game.
        const reaper = std.Thread.spawn(.{}, reap, .{ self.io, child }) catch {
            child.kill(self.io);
            return std.fmt.bufPrint(buffer, "Could not open {s}", .{std.fs.path.basename(folder)}) catch "Could not open it";
        };
        reaper.detach();
        return null;
    }

    fn reap(io: std.Io, child_value: std.process.Child) void {
        var child = child_value;
        _ = child.wait(io) catch {};
    }
};

/// A launcher that opens nothing and remembers what it was asked: the tests'.
pub const Recorder = struct {
    folders: [8][std.Io.Dir.max_path_bytes]u8 = undefined,
    lengths: [8]usize = @splat(0),
    trusted: [8]bool = @splat(false),
    count: usize = 0,

    pub fn launcher(self: *Recorder) Launcher {
        return .{ .ctx = self, .launch = launchFn };
    }

    pub fn last(self: *const Recorder) ?[]const u8 {
        if (self.count == 0) return null;
        const index = (self.count - 1) % self.folders.len;
        return self.folders[index][0..self.lengths[index]];
    }

    fn launchFn(ctx: *anyopaque, folder: []const u8, trusted: bool, buffer: []u8) ?[]const u8 {
        _ = buffer;
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        const index = self.count % self.folders.len;
        const length = @min(folder.len, self.folders[index].len);
        @memcpy(self.folders[index][0..length], folder[0..length]);
        self.lengths[index] = length;
        self.trusted[index] = trusted;
        self.count += 1;
        return null;
    }
};

/// **The tool bar's control next to Play**: which copy it opens. A button
/// that names the pick; its list floats under it (`LaneViews.drawMenus`).
pub fn drawPick(self: *lane_views.LaneViews, unix_now: i64) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    // The slot's width and a chip's height, edges included.
    const border = ds.hairline(scale);
    const pad = layout.snapAt(theme.space_xs, scale);
    const width = lane_views.play_pick_width - 2 * pad - 2 * border;
    const height = layout.snapAt(theme.chrome_chip_size, scale) - 2 * border;
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{ .draw_focus = true }, .{
        .min_size_content = .{ .w = width, .h = height },
        .max_size_content = .{ .w = width, .h = height },
        .background = true,
        .color_fill = .{ .color = if (self.play_menu_open) theme.surface_2 else theme.surface_1 },
        .color_fill_hover = .{ .color = theme.surface_2 },
        .border = dvui.Rect.all(border),
        .color_border = .{ .color = theme.border_subtle },
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.paddingXY(pad, 0),
        .margin = .{},
        .gravity_y = 0.5,
        .tag = lane_views.play_pick_tag,
    });
    button.processEvents();
    button.drawBackground();
    {
        var inner = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snapAt(theme.space_2xs, scale) }, .{ .expand = .both });
        defer inner.deinit();
        var text_buffer: [96]u8 = undefined;
        dvui.labelNoFmt(@src(), self.pickText(&text_buffer, self.play_pick, unix_now), .{ .ellipsize = true }, .{
            .font = ds.font(theme.font_size_sm),
            .color_text = .{ .color = theme.text_primary },
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = .{},
        });
        ds.icon(@src(), ds.Source.namedIcon("play-pick-open", ds.icons.chevron_down)).style(.secondary).size(.sm).gravityY(0.5).draw();
    }
    const rect = button.data().borderRectScale().r;
    if (button.clicked()) {
        self.play_menu_open = !self.play_menu_open;
        if (self.play_menu_open) self.play_search.reset();
        self.menu_view = null;
    }
    button.deinit();
    self.play_anchor = dvui.windowRectScale().rectFromPhysical(rect);
}
