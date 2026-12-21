//! **The state graph as a picture** (`animation_graph`, `zigame animation
//! <dir> graph`; docs/EDITOR.md → "The state graph"): the sheet's own drawing
//! (`state_graph_view.zig`) in an offscreen dvui window on a headless GPU,
//! cropped to the graph and handed to the op, which writes the PNG. So what
//! the agent reads is what the person sees.
//!
//! A host installs it with `install` (the editor, `zigame mcp`, the CLI's
//! command). Painting builds its own window and puts back the design system's
//! globals it touches (the tokens, the reduced-motion flag), so it may run in
//! the editor between two of its frames.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const layout = @import("layout.zig");
const graph_layout = @import("state_graph_layout.zig");
const live_mod = @import("state_graph_live.zig");
const view = @import("state_graph_view.zig");
const drawer_states = @import("drawer_states.zig");
const graph_ops = @import("../ops/animation_graph_ops.zig");
const components = @import("../components/mod.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;
const Picture = live_mod.Picture;

/// The picture's root box (what the readback is cropped to).
pub const picture_tag = "state-graph.picture";

/// Around everything, logical pixels.
const outer_padding: f32 = 20;
/// The narrowest picture: room for the title line and the band.
const min_width: f32 = 640;

var no_state: u8 = 0;

/// The painter every host installs.
pub fn painter() graph_ops.Painter {
    return .{ .ctx = &no_state, .paint = paint };
}

/// Install the painter on `session` (`Session.graph_painter`).
pub fn install(session: *Session) void {
    session.graph_painter = painter();
}

fn paint(_: *anyopaque, allocator: Allocator, session: *Session, subject: graph_ops.Subject, scale: f32) anyerror!graph_ops.Painted {
    var live: live_mod.Live = .{};
    var name_buffer: [64]u8 = undefined;
    var blank: components.AnimationStates = .{};
    const picture: Picture, const states: *const components.AnimationStates = switch (subject) {
        .entity => |entity| blk: {
            if (!live_mod.liveOf(session, entity, &live)) return error.NotFound;
            const path = live.states.getMachine();
            const name = session.world.getName(entity) orelse (std.fmt.bufPrint(&name_buffer, "Entity {d}", .{entity}) catch "");
            break :blk .{ .{ .machine = session.animation_library.machine(path), .title = name, .path = path, .live = &live }, &live.states };
        },
        .file => |path| blk: {
            blank.setMachine(path);
            break :blk .{ .{ .machine = session.animation_library.machine(path), .title = std.fs.path.stem(std.fs.path.stem(path)), .path = path }, &blank };
        },
    };
    var where_buffer: [drawer_states.max_line]u8 = undefined;
    const where = drawer_states.summary(&where_buffer, states, picture.machine);
    var painted = try draw(allocator, &picture, scale);
    errdefer allocator.free(painted.pixels);
    painted.where = try allocator.dupe(u8, where);
    return painted;
}

/// What one frame of the picture is: the title line, the canvas and the band
/// in a column that is as big as they are.
const Body = struct {
    allocator: Allocator,
    picture: *const Picture,
    graph: ?graph_layout.Graph = null,
    failed: bool = false,

    pub fn draw(self: *Body) void {
        const theme = ds.tokens.current;
        var root = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_md) }, .{
            .tag = picture_tag,
            .background = true,
            .color_fill = .{ .color = theme.surface_1 },
            .padding = dvui.Rect.all(layout.snap(outer_padding)),
            .min_size_content = .{ .w = min_width, .h = 0 },
        });
        defer root.deinit();
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
            });
            defer row.deinit();
            view.drawTitle(self.picture);
        }
        const machine = self.picture.machine orelse return;
        if (self.graph == null and !self.failed) {
            self.graph = view.layOut(self.allocator, machine) catch blk: {
                self.failed = true;
                break :blk null;
            };
        }
        const graph = &(self.graph orelse return);
        view.drawCanvas(self.picture, graph);
        view.drawBand(self.picture);
    }

    fn deinit(self: *Body) void {
        if (self.graph) |*graph| graph.deinit(self.allocator);
    }
};

/// **Draw `picture` at `scale`** into RGBA8 pixels the caller frees, with the
/// layout's numbers. The window is sized from a first guess at the layout
/// and drawn again bigger if the picture came out larger.
pub fn draw(allocator: Allocator, picture: *const Picture, scale: f32) !graph_ops.Painted {
    const machine = picture.machine orelse return error.NotFound;
    // The globals a harness sets for itself, put back for whoever was here.
    const tokens_before = ds.tokens.current;
    const reduced_before = ds.motion.reduced();
    defer {
        ds.tokens.current = tokens_before;
        ds.motion.setReduced(reduced_before);
    }
    var guess = try graph_layout.build(allocator, machine, graph_layout.Measure.fixed(), .{});
    defer guess.deinit(allocator);
    const rows: f32 = @floatFromInt(@max(machine.parameterList().len, live_mod.max_events) + 1);
    var width: f32 = @max(min_width, guess.width * 1.25) + 2 * (outer_padding + view.canvas_padding) + 64;
    var height: f32 = guess.height * 1.1 + 2 * (outer_padding + view.canvas_padding) + 3 * 48 + rows * 24 + 64;
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const pixels_wide: u32 = @intFromFloat(@ceil(width * scale));
        const pixels_high: u32 = @intFromFloat(@ceil(height * scale));
        if (pixels_wide > graph_ops.max_side or pixels_high > graph_ops.max_side) return error.TooLarge;
        var harness = try openHarness(allocator, pixels_wide, pixels_high);
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        // No fade: the picture is what a settled sheet shows.
        ds.motion.setReduced(true);
        var body: Body = .{ .allocator = allocator, .picture = picture };
        defer body.deinit();
        try harness.settle(&body, 4);
        const graph = &(body.graph orelse return error.OutOfMemory);
        const found = harness.window().tags.get(picture_tag) orelse return error.NothingDrawn;
        const right = found.rect.x + found.rect.w;
        const bottom = found.rect.y + found.rect.h;
        if (right > @as(f32, @floatFromInt(pixels_wide)) - 1 or bottom > @as(f32, @floatFromInt(pixels_high)) - 1) {
            // Bigger than the guess: once more, with room.
            if (attempt > 0) return error.TooLarge;
            width = right / scale + 64;
            height = bottom / scale + 64;
            continue;
        }
        const full = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
        defer allocator.free(full);
        const left: u32 = @intFromFloat(@max(0, @floor(found.rect.x)));
        const top: u32 = @intFromFloat(@max(0, @floor(found.rect.y)));
        const out_wide: u32 = @intFromFloat(@ceil(right) - @as(f32, @floatFromInt(left)));
        const out_high: u32 = @intFromFloat(@ceil(bottom) - @as(f32, @floatFromInt(top)));
        const pixels = try allocator.alloc(u8, @as(usize, out_wide) * out_high * 4);
        errdefer allocator.free(pixels);
        for (0..out_high) |row| {
            const source = ((top + row) * pixels_wide + left) * 4;
            @memcpy(pixels[row * out_wide * 4 ..][0 .. out_wide * 4], full[source..][0 .. out_wide * 4]);
        }
        const counted = try graph_layout.overlaps(allocator, graph);
        return .{
            .pixels = pixels,
            .width = out_wide,
            .height = out_high,
            .states = @intCast(machine.stateList().len),
            .transitions = @intCast(machine.transitionList().len),
            .overlaps = @intCast(counted.total()),
            .unshown = @intCast(graph.unshown),
        };
    }
}
/// A window on a GPU: a test binary's shared device, else one of its own
/// (`headless.sharedDevice` is test-only; a host's frame loop owns its own).
fn openHarness(allocator: Allocator, width: u32, height: u32) !harness_mod.Harness {
    if (@import("builtin").is_test) return harness_mod.openShared(allocator, width, height);
    return harness_mod.Harness.init(allocator, width, height);
}

test {
    _ = @import("state_graph_png_tests.zig");
}
