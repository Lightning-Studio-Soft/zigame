//! **The state graph, drawn** (docs/EDITOR.md → "The state graph"): a laid
//! out machine (`state_graph_layout.zig`) as boxes, pills and arrows on a
//! canvas, lit by a character's live state (`state_graph_live.zig`), and the
//! band under it with the parameters and the last events. The sheet draws it
//! over the preview (`state_graph_sheet.zig`) and the PNG door into a picture
//! (`state_graph_png.zig`): one drawing, so the agent sees what the person does.
//!
//! Every box and pill is a widget with a tag (`node_tags`, `label_tags`), so
//! `zigame ui dump --pane graph` gives their rectangles and `ui lint` holds
//! them; the arrows are paths drawn under them. Colours are the design
//! system's tokens, so both themes and every scale come with it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const graph_layout = @import("state_graph_layout.zig");
const live_mod = @import("state_graph_live.zig");
const components = @import("../components/mod.zig");
const animation = @import("../animation/animation.zig");

const machine_mod = animation.states_machine;
const Machine = machine_mod.Machine;
const Graph = graph_layout.Graph;
const Picture = live_mod.Picture;
const Point = graph_layout.Point;

/// Boxes a graph can have: every state, and one "Any state" per layer.
pub const max_nodes = machine_mod.max_states + components.animation_states_mod.max_machine_layers;

fn tagList(comptime prefix: []const u8, comptime count: usize) [count][]const u8 {
    @setEvalBranchQuota(20_000);
    var tags: [count][]const u8 = undefined;
    for (0..count) |index| tags[index] = prefix ++ std.fmt.comptimePrint("{d}", .{index});
    return tags;
}

/// `state-graph.node.<n>`: box `n` of the graph (`Graph.nodes`).
pub const node_tags = tagList("state-graph.node.", max_nodes);
/// `state-graph.label.<n>`: the pill of edge `n` (`Graph.edges`).
pub const label_tags = tagList("state-graph.label.", machine_mod.max_transitions);
/// `state-graph.lane.<n>`: a layer's title.
pub const lane_tags = tagList("state-graph.lane.", components.animation_states_mod.max_machine_layers);
pub const canvas_tag = "state-graph.canvas";
pub const parameters_tag = "state-graph.parameters";
pub const events_tag = "state-graph.events";

/// Around the graph inside its canvas, logical pixels.
pub const canvas_padding: f32 = 16;

/// The fonts the graph is drawn and measured in: the type scale's steps.
pub fn fontOf(style: graph_layout.TextStyle) dvui.Font {
    const theme = ds.tokens.current;
    return switch (style) {
        .name => ds.fontMedium(theme.font_size_md),
        .detail, .label => ds.font(theme.font_size_sm),
        .title => ds.fontMedium(theme.font_size_sm),
    };
}

/// **The layout's measure in a frame**: the width dvui gives each text in the
/// font it is drawn in. Only inside a frame.
pub fn measure() graph_layout.Measure {
    return .{ .width_of = dvuiWidth };
}

fn dvuiWidth(_: ?*const anyopaque, text: []const u8, style: graph_layout.TextStyle) f32 {
    return fontOf(style).textSize(text).w;
}

/// Lay `machine` out in the view's fonts. Only inside a frame; the caller
/// frees the graph.
pub fn layOut(allocator: std.mem.Allocator, machine: *const Machine) std.mem.Allocator.Error!Graph {
    return graph_layout.build(allocator, machine, measure(), .{});
}

/// The canvas's size for `graph`, its padding included.
pub fn canvasSize(graph: *const Graph) dvui.Size {
    return .{ .w = graph.width + 2 * canvas_padding, .h = graph.height + 2 * canvas_padding };
}

/// What each layer is doing, worked out once per draw.
const Lit = struct {
    /// Per node: 1 for the state a layer is in, the fade's remaining share
    /// for one being left, 0 otherwise.
    glow: [max_nodes]f32 = @splat(0),
    /// Per node: whether it is the state a layer is in (the one a cross-fade
    /// goes to included): its box is lit, where the glow is only its ring's.
    in: [max_nodes]bool = @splat(false),
    /// Per node: seconds in it, for the state a layer is in.
    time: [max_nodes]?f32 = @splat(null),
    /// Per edge: how far its cross-fade has come, while one runs.
    fade: [machine_mod.max_transitions]?f32 = @splat(null),

    fn of(picture: *const Picture, graph: *const Graph) Lit {
        var lit: Lit = .{};
        const machine = picture.machine orelse return lit;
        const live = picture.live orelse return lit;
        for (graph.lanes) |lane| {
            const where = live_mod.whereOf(machine, live, lane.layer) orelse continue;
            if (graph.nodeOfState(where.state)) |node| {
                lit.glow[node] = if (where.from != null) @max(0.35, where.fade) else 1;
                lit.in[node] = true;
                if (where.started) lit.time[node] = where.time;
            }
            if (where.from) |from| {
                if (graph.nodeOfState(from)) |node| lit.glow[node] = @max(lit.glow[node], (1 - where.fade) * 0.8);
            }
            if (where.transition) |transition| {
                if (graph.edgeOfTransition(transition)) |edge| lit.fade[edge] = where.fade;
            }
        }
        return lit;
    }
};

/// **The graph on its canvas**: a box the graph's size, its padding
/// included, with every lane's tile, arrow, box and pill in it.
pub fn drawCanvas(picture: *const Picture, graph: *const Graph) void {
    var canvas = dvui.box(@src(), .{ .dir = .vertical }, .{
        .tag = canvas_tag,
        .min_size_content = .{ .w = graph.width, .h = graph.height },
        .max_size_content = .{ .w = graph.width, .h = graph.height },
        .padding = dvui.Rect.all(layout.snap(canvas_padding)),
    });
    defer canvas.deinit();
    const machine = picture.machine orelse return;
    const lit = Lit.of(picture, graph);
    const area = canvas.data().contentRectScale();
    const theme = ds.tokens.current;

    // Lane tiles, under everything: the page colour, as a card on a glass
    // sheet is (and as the band's are).
    for (graph.lanes) |lane| {
        const tile = graph_layout.Rect{ .x = lane.area.x - 8, .y = lane.area.y - 8, .w = lane.area.w + 16, .h = lane.area.h + 16 };
        physicalRect(area, tile).fill(dvui.CornerRect.Physical.round(theme.radius_lg * area.s), .{ .color = .{ .color = theme.surface_0 } });
    }

    // The arrows, then each cross-fade along its own.
    const arena = dvui.currentWindow().arena();
    var line: std.ArrayList(Point) = .empty;
    for (graph.edges, 0..) |*edge, index| {
        line.clearRetainingCapacity();
        graph_layout.flatten(arena, edge, &line) catch continue;
        const active = lit.fade[index] != null;
        // A running arrow is the accent, dimmed: the road still to go under
        // the full-strength stretch the fade has come.
        const colour = if (active) theme_dvui.strokeAccent(0.55) else edgeColour(edge);
        strokeLine(area, line.items, if (edge.any) .dashed else .solid, 1.5, colour);
        arrowHead(area, line.items, colour);
        if (lit.fade[index]) |fade| drawProgress(area, line.items, fade, theme.accent);
    }
    for (graph.lanes) |lane| entryMark(area, lane, graph, edgeColour(null));

    // Boxes and pills.
    for (graph.lanes, 0..) |lane, index| laneTitle(lane, index);
    for (graph.nodes, 0..) |node, index| drawNode(machine, node, index, lit.in[index], lit.time[index]);
    for (graph.edges, 0..) |edge, index| drawPill(edge, index, lit.fade[index] != null);
    // "Any state" is no state of its own: a dashed outline.
    for (graph.nodes) |node| {
        if (node.kind != .any) continue;
        line.clearRetainingCapacity();
        roundedOutline(arena, node.rect, theme.radius_md, &line) catch continue;
        strokeLine(area, line.items, .dashed, 1.5, theme_dvui.onGlass(.muted));
    }
    // The ring round each lit box, over its own edge: full for the state a
    // layer is in, fading in with a cross-fade and out on the state it leaves.
    for (graph.nodes, 0..) |node, index| {
        if (lit.glow[index] <= 0) continue;
        const ring = graph_layout.Rect{ .x = node.rect.x - 3, .y = node.rect.y - 3, .w = node.rect.w + 6, .h = node.rect.h + 6 };
        physicalRect(area, ring).stroke(dvui.CornerRect.Physical.round((theme.radius_md + 3) * area.s), .{
            .thickness = 2 * area.s,
            .color = .{ .color = theme_dvui.strokeAccent(lit.glow[index]) },
        });
    }
}

fn edgeColour(edge: ?*const graph_layout.Edge) dvui.Color {
    const base = theme_dvui.onGlass(.muted);
    if (edge) |known| {
        if (known.any) return base.opacity(0.75);
    }
    return base;
}

fn physicalRect(area: dvui.RectScale, rect: graph_layout.Rect) dvui.Rect.Physical {
    return area.rectToPhysical(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h });
}

fn physicalPoint(area: dvui.RectScale, point: Point) dvui.Point.Physical {
    return area.pointToPhysical(.{ .x = point.x, .y = point.y });
}

const Dash = enum { solid, dashed };

/// A polyline in logical points, stroked; `dashed` in 6-on 4-off dashes.
fn strokeLine(area: dvui.RectScale, points: []const Point, dash: Dash, thickness: f32, colour: dvui.Color) void {
    if (points.len < 2) return;
    const lifo = dvui.currentWindow().lifo();
    const options: dvui.Path.StrokeOptions = .{ .thickness = thickness * area.s, .color = .{ .color = colour }, .endcap_style = .none };
    switch (dash) {
        .solid => {
            var builder = dvui.Path.Builder.init(lifo);
            defer builder.deinit();
            for (points) |point| builder.addPoint(physicalPoint(area, point));
            builder.build().stroke(options);
        },
        .dashed => {
            const on: f32 = 6;
            const off: f32 = 4;
            var travelled: f32 = 0;
            for (points[0 .. points.len - 1], points[1..]) |from, to| {
                const length = std.math.hypot(to.x - from.x, to.y - from.y);
                if (length == 0) continue;
                var along: f32 = 0;
                while (along < length) {
                    const phase = @mod(travelled + along, on + off);
                    const left = if (phase < on) on - phase else on + off - phase;
                    const step = @min(left, length - along);
                    if (phase < on) {
                        var builder = dvui.Path.Builder.init(lifo);
                        defer builder.deinit();
                        builder.addPoint(physicalPoint(area, lerp(from, to, along / length)));
                        builder.addPoint(physicalPoint(area, lerp(from, to, (along + step) / length)));
                        builder.build().stroke(options);
                    }
                    along += step;
                }
                travelled += length;
            }
        },
    }
}

/// A rounded rectangle's edge as a closed polyline, half a pixel inside it.
fn roundedOutline(allocator: std.mem.Allocator, rect: graph_layout.Rect, radius: f32, out: *std.ArrayList(Point)) std.mem.Allocator.Error!void {
    const inner = graph_layout.Rect{ .x = rect.x + 0.75, .y = rect.y + 0.75, .w = rect.w - 1.5, .h = rect.h - 1.5 };
    const round = @min(radius, @min(inner.w, inner.h) / 2);
    // Each corner's centre, clockwise from the top right, and the angle its
    // quarter starts at (y grows downwards).
    const corners = [_]struct { x: f32, y: f32, start: f32 }{
        .{ .x = inner.right() - round, .y = inner.y + round, .start = -std.math.pi / 2.0 },
        .{ .x = inner.right() - round, .y = inner.bottom() - round, .start = 0 },
        .{ .x = inner.x + round, .y = inner.bottom() - round, .start = std.math.pi / 2.0 },
        .{ .x = inner.x + round, .y = inner.y + round, .start = std.math.pi },
    };
    const steps = 6;
    for (corners) |corner| {
        for (0..steps + 1) |step| {
            const angle = corner.start + (std.math.pi / 2.0) * @as(f32, @floatFromInt(step)) / steps;
            try out.append(allocator, .{ .x = corner.x + round * @cos(angle), .y = corner.y + round * @sin(angle) });
        }
    }
    try out.append(allocator, out.items[0]);
}

fn lerp(from: Point, to: Point, t: f32) Point {
    return .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
}

/// The head at the polyline's end, pointing the way it last went.
fn arrowHead(area: dvui.RectScale, points: []const Point, colour: dvui.Color) void {
    if (points.len < 2) return;
    const tip = points[points.len - 1];
    var back = points.len - 2;
    while (back > 0 and std.math.hypot(tip.x - points[back].x, tip.y - points[back].y) < 2) back -= 1;
    const before = points[back];
    const length = std.math.hypot(tip.x - before.x, tip.y - before.y);
    if (length == 0) return;
    const along: Point = .{ .x = (tip.x - before.x) / length, .y = (tip.y - before.y) / length };
    const head: f32 = 8;
    const half: f32 = 4;
    const base: Point = .{ .x = tip.x - along.x * head, .y = tip.y - along.y * head };
    var builder = dvui.Path.Builder.init(dvui.currentWindow().lifo());
    defer builder.deinit();
    builder.addPoint(physicalPoint(area, tip));
    builder.addPoint(physicalPoint(area, .{ .x = base.x - along.y * half, .y = base.y + along.x * half }));
    builder.addPoint(physicalPoint(area, .{ .x = base.x + along.y * half, .y = base.y - along.x * half }));
    builder.build().fillConvex(.{ .color = .{ .color = colour }, .fade = 1 });
}

/// A cross-fade `fade` of the way along its arrow: the stretch it has come
/// in the accent, and a dot where it is.
fn drawProgress(area: dvui.RectScale, points: []const Point, fade: f32, colour: dvui.Color) void {
    if (points.len < 2) return;
    var total: f32 = 0;
    for (points[0 .. points.len - 1], points[1..]) |from, to| total += std.math.hypot(to.x - from.x, to.y - from.y);
    const goal = total * std.math.clamp(fade, 0, 1);
    var builder = dvui.Path.Builder.init(dvui.currentWindow().lifo());
    defer builder.deinit();
    var walked: f32 = 0;
    var head = points[0];
    builder.addPoint(physicalPoint(area, head));
    for (points[0 .. points.len - 1], points[1..]) |from, to| {
        const length = std.math.hypot(to.x - from.x, to.y - from.y);
        if (walked + length >= goal) {
            head = if (length > 0) lerp(from, to, (goal - walked) / length) else to;
            builder.addPoint(physicalPoint(area, head));
            break;
        }
        walked += length;
        head = to;
        builder.addPoint(physicalPoint(area, to));
    }
    builder.build().stroke(.{ .thickness = 3 * area.s, .color = .{ .color = colour } });
    var dot = dvui.Path.Builder.init(dvui.currentWindow().lifo());
    defer dot.deinit();
    dot.addArc(physicalPoint(area, head), 4.5 * area.s, std.math.pi * 2, 0, false);
    dot.build().fillConvex(.{ .color = .{ .color = colour }, .fade = 1 });
}

/// Where a lane's machine starts: a dot and a short arrow into its box.
fn entryMark(area: dvui.RectScale, lane: graph_layout.Lane, graph: *const Graph, colour: dvui.Color) void {
    const target = graph.nodes[lane.entry].rect;
    const from = lane.entry_mark;
    const to: Point = .{ .x = target.x, .y = from.y };
    strokeLine(area, &.{ from, to }, .solid, 1.5, colour);
    arrowHead(area, &.{ from, to }, colour);
    var dot = dvui.Path.Builder.init(dvui.currentWindow().lifo());
    defer dot.deinit();
    dot.addArc(physicalPoint(area, from), 5 * area.s, std.math.pi * 2, 0, false);
    dot.build().fillConvex(.{ .color = .{ .color = colour }, .fade = 1 });
}

fn widgetRect(rect: graph_layout.Rect) dvui.Rect {
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

fn laneTitle(lane: graph_layout.Lane, index: usize) void {
    dvui.labelNoFmt(@src(), graph_layout.laneTitle(lane.layer), .{}, .{
        .id_extra = index,
        .tag = lane_tags[index],
        .rect = widgetRect(lane.title),
        .padding = dvui.Rect.all(0),
        .font = fontOf(.title),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .gravity_y = 0.5,
    });
}

/// One box: its name and, while it is the state a layer is in, the seconds;
/// its clip under it. "Any state" is a dashed outline.
///
/// The state a layer is in (`lit`) is the design system's tonal accent
/// surface, a selected row's, with its ink: the box is lit or not, and the
/// ring round it carries a cross-fade's share.
fn drawNode(machine: *const Machine, node: graph_layout.Node, index: usize, lit: bool, time: ?f32) void {
    const theme = ds.tokens.current;
    const any = node.kind == .any;
    var box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = index,
        .tag = node_tags[index],
        .rect = widgetRect(node.rect),
        .background = !any,
        .color_fill = .{ .color = if (lit) theme.accentSoft() else theme.surface_2 },
        .color_border = .{ .color = if (node.entry) theme.border_strong else theme.border },
        .border = if (any) dvui.Rect.all(0) else dvui.Rect.all(layout.snap(theme.border_width)),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = .{ .x = layout.snap(12), .y = layout.snap(6), .w = layout.snap(12), .h = layout.snap(6) },
    });
    defer box.deinit();
    const name = switch (node.kind) {
        .state => machine.stateList()[node.state].getName(),
        .any => graph_layout.any_name,
    };
    var detail_buffer: [machine_mod.clip_capacity + 32]u8 = undefined;
    const detail = switch (node.kind) {
        .state => graph_layout.detailText(&detail_buffer, &machine.stateList()[node.state]),
        .any => graph_layout.any_detail,
    };
    {
        // The seconds sit at the box's right edge, a gap clear of the name:
        // the layout keeps `time_room` for them beside the widest name.
        var top = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = index, .expand = .horizontal });
        defer top.deinit();
        // A state's name, which the box's width may cut with "…" (the full
        // name is the inspector's and the machine file's).
        theme_dvui.oneLine(@src(), name, .{}, .{
            .id_extra = index,
            .font = fontOf(.name),
            .padding = dvui.Rect.all(0),
            .color_text = .{ .color = if (any) theme.text_secondary else theme.text_primary },
            .gravity_y = 0.5,
        });
        if (time) |seconds| {
            var buffer: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{d:.1} s", .{seconds}) catch "";
            ds.spacer(@src());
            dvui.labelNoFmt(@src(), text, .{}, .{
                .id_extra = index,
                .font = fontOf(.detail),
                .padding = dvui.Rect.all(0),
                // Only the state a layer is in has seconds: on the lit box.
                .color_text = .{ .color = theme.accentOnSoft() },
                .gravity_y = 0.5,
            });
        }
    }
    // The clip's name, which a narrow box may cut with "…". On a lit box the
    // accent's ink: `text_muted` there is under the body bar.
    theme_dvui.oneLine(@src(), detail, .{}, .{
        .id_extra = index,
        .font = fontOf(.detail),
        .padding = dvui.Rect.all(0),
        .color_text = .{ .color = if (lit) theme.accentOnSoft() else theme.text_muted },
    });
}

/// One transition's `when` on its pill, over its arrow. A running one's pill
/// is an accent badge: the tonal accent surface, its ink, an accent edge.
fn drawPill(edge: graph_layout.Edge, index: usize, active: bool) void {
    const theme = ds.tokens.current;
    var pill = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = index,
        .tag = label_tags[index],
        .rect = widgetRect(edge.label),
        .background = true,
        .color_fill = .{ .color = if (active) theme.accentSoft() else theme.surface_1 },
        .color_border = .{ .color = if (active) theme.accent else theme.border },
        .border = dvui.Rect.all(layout.snap(theme.border_width)),
        .corners = dvui.CornerRect.round(edge.label.h / 2),
    });
    defer pill.deinit();
    // A `when` longer than a pill holds is cut with "…": the whole of it is
    // the machine file's (and `animation_states` names the one taken).
    theme_dvui.oneLine(@src(), edge.text, .{}, .{
        .id_extra = index,
        .font = fontOf(.label),
        .padding = dvui.Rect.all(0),
        .color_text = .{ .color = if (active) theme.accentOnSoft() else theme.text_secondary },
        .gravity_x = 0.5,
        .gravity_y = 0.5,
    });
}

pub const subject_tag = "state-graph.subject";
pub const status_tag = "state-graph.status";

/// **The title line**, into a horizontal row the caller opened: "State
/// graph", whose it is and where the file is, and whether the game plays.
/// `least` is the width that name and path ask for: they take what is left.
pub fn drawTitle(picture: ?*const Picture, least: f32) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(@src(), "State graph", .{}, .{ .font = ds.fontMedium(theme.font_size_lg), .color_text = .{ .color = theme_dvui.onGlass(.primary) }, .gravity_y = 0.5 });
    const found = picture orelse {
        ds.spacer(@src());
        return;
    };
    var buffer: [320]u8 = undefined;
    const subject = std.fmt.bufPrint(&buffer, "{s} · {s}", .{ found.title, found.path }) catch found.path;
    // A character's name and its machine's path: cut with "…" in a narrow
    // preview, whole in the inspector and the machine file.
    theme_dvui.oneLine(@src(), subject, .{}, .{
        .tag = subject_tag,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .gravity_y = 0.5,
        .expand = .horizontal,
        .max_size_content = .{ .w = least, .h = dvui.max_float_safe },
    });
    const playing = if (found.live) |live| live.playing else false;
    const paused = if (found.live) |live| live.paused else false;
    const words = if (found.live == null) "As it starts" else if (paused) "Paused" else if (playing) "Playing" else "Stopped";
    ds.pill(@src(), words).tone(if (playing) .accent else .neutral).tag(status_tag).gravityY(0.5).draw();
}

/// **The band under the graph**: the parameters as the character has them
/// (or the machine's defaults), and the last events the machine told.
pub fn drawBand(picture: *const Picture) void {
    const theme = ds.tokens.current;
    var band = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_md) }, .{ .expand = .horizontal });
    defer band.deinit();
    {
        var card = section(@src(), parameters_tag, "Parameters");
        defer card.deinit();
        const machine = picture.machine;
        const count = if (machine) |found| found.parameterList().len else 0;
        if (count == 0) emptyLine(@src(), "This machine reads no parameters.");
        for (0..count) |index| {
            const parameter = live_mod.parameterOf(machine.?, picture.live, index);
            var buffer: [32]u8 = undefined;
            const value = live_mod.valueText(&buffer, parameter);
            bandRow(index, parameter.name, value, if (parameter.set) theme.text_primary else theme.text_muted);
        }
    }
    {
        var card = section(@src(), events_tag, "Last events");
        defer card.deinit();
        const live = picture.live orelse {
            emptyLine(@src(), "Events are told while the game plays.");
            return;
        };
        if (live.event_count == 0) emptyLine(@src(), "None yet.");
        for (live.eventList(), 0..) |*note, index| {
            var buffer: [96]u8 = undefined;
            const ago = live.states.steps -| note.step;
            const layer = if (note.getLayer().len == 0) "" else " · ";
            const text = std.fmt.bufPrint(&buffer, "{s}{s}{s} · {d} frames ago", .{ note.getState(), layer, note.getLayer(), ago }) catch note.getState();
            bandRow(index, note.getName(), text, theme.text_secondary);
        }
    }
}

const band_name_width: f32 = 112;
const band_row_height: f32 = 24;

fn section(src: std.builtin.SourceLocation, tag: []const u8, heading: []const u8) *dvui.BoxWidget {
    const theme = ds.tokens.current;
    // Both cards take the band's height, so the shorter one's centre is
    // the row's (`ui_lint` row_centre) and the two read as one band. On the
    // glass sheet a card is the page colour, as the history sheet's are.
    const card = dvui.box(src, .{ .dir = .vertical }, .{
        .tag = tag,
        .expand = .both,
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .corners = dvui.CornerRect.round(theme.radius_lg),
        .padding = .{ .x = layout.snap(theme.space_md), .y = layout.snap(theme.space_sm), .w = layout.snap(theme.space_md), .h = layout.snap(theme.space_sm) },
    });
    dvui.labelNoFmt(@src(), heading, .{}, .{
        .id_extra = @intFromPtr(tag.ptr),
        .font = fontOf(.title),
        .padding = dvui.Rect.all(0),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .min_size_content = .{ .w = 0, .h = layout.snap(band_row_height) },
    });
    return card;
}

fn emptyLine(src: std.builtin.SourceLocation, text: []const u8) void {
    // On the heading's left edge, as the rows are: no label inset across.
    var padding = dvui.LabelWidget.defaults.paddingGet();
    padding.x = 0;
    padding.w = 0;
    theme_dvui.words(src, text, .{
        .padding = padding,
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
}

fn bandRow(index: usize, name: []const u8, value: []const u8, colour: dvui.Color) void {
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.snap(band_row_height) },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(band_row_height) },
    });
    defer row.deinit();
    // A parameter's or an event's name: the machine file's, cut with "…" in a
    // narrow sheet.
    theme_dvui.oneLine(@src(), name, .{}, .{
        .id_extra = index,
        .font = ds.font(theme.font_size_md),
        .padding = dvui.Rect.all(0),
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        .min_size_content = .{ .w = band_name_width, .h = 0 },
        .max_size_content = .{ .w = band_name_width, .h = dvui.max_float_safe },
        .gravity_y = 0.5,
    });
    // The value, or where and when an event was told: state names, cut in a
    // narrow sheet.
    theme_dvui.oneLine(@src(), value, .{}, .{
        .id_extra = index,
        .font = ds.font(theme.font_size_md),
        .padding = dvui.Rect.all(0),
        .color_text = .{ .color = colour },
        .gravity_y = 0.5,
        .expand = .horizontal,
    });
}

test {
    _ = @import("state_graph_layout.zig");
    _ = @import("state_graph_live.zig");
    _ = @import("state_graph_view_tests.zig");
}
