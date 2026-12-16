//! **The perf overlay** — a glass panel over the picture that shows the last
//! two seconds of frames split by system against the project's budget, every
//! system's cost, and the counts a frame is made of.
//!
//! It draws what the session already measures and nothing else: the graph is
//! `Session.perf`'s ring (`harness/perf.zig`), the "avg" column is
//! `Session.timings` — the accumulator the status strip's perf line, `get_timings`
//! and `zigame bench` report — and every number is the one `get_perf` answers.
//! Toggled by the tool bar's chip and `F3` (the one shortcuts table); off by
//! default, because the picture is the game's.
//!
//! **The GPU's own time**: three lines under the counts — the frame's, then
//! its costliest passes — measured only while the panel is open (the preview
//! asks for it; docs/TESTING.md → "GPU time, pass by pass").
//!
//! **The memory budget** (Phase 18): three lines under the counts — the total
//! against the project's `perf.memory_budget_mb` (red when over), then the GPU
//! side (textures, meshes) and the CPU side (ECS, Lua heap, decoded audio),
//! the categories `perf_ops.memoryUsage` splits the session into.
//!
//! The model (`modelOf`) is pure — no dvui, no allocation — so a test compares
//! it with the session to the last digit; `draw` formats it into labels a UI
//! dump can read back.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const harness = @import("../harness/harness.zig");
const Session = @import("../ops/ops.zig").Session;
const perf_ops = @import("../ops/perf_ops.zig");

const perf = harness.perf;
const System = perf.System;

/// The panel's tag, and the tags a test presses and reads it by.
pub const panel_tag = "preview-perf-overlay";
pub const close_tag = "perf.close";
/// The budget presets, and the tag each button carries.
pub const presets = [_]Preset{
    .{ .label = "30 Hz", .budget_ms = 33.3, .tag = "perf.budget.30" },
    .{ .label = "60 Hz", .budget_ms = 16.6, .tag = "perf.budget.60" },
    .{ .label = "120 Hz", .budget_ms = 8.3, .tag = "perf.budget.120" },
};

pub const Preset = struct {
    label: []const u8,
    budget_ms: f64,
    tag: []const u8,
};

/// The tag of `system`'s "avg" cell.
pub fn averageTag(comptime system: System) []const u8 {
    return "perf.avg." ++ @tagName(system);
}

/// The tag of `system`'s "now" cell.
pub fn latestTag(comptime system: System) []const u8 {
    return "perf.now." ++ @tagName(system);
}

/// The graph's tag.
pub const graph_tag = "perf.graph";
/// The line under the title: the newest frame against the budget.
pub const summary_tag = "perf.summary";
/// The count lines: draws, entities, the GPU's three, then the memory
/// budget's three.
pub const counts_tags = [_][]const u8{ "perf.counts.draws", "perf.counts.entities", "perf.counts.gpu", "perf.counts.gpu.first", "perf.counts.gpu.next", "perf.counts.memory", "perf.counts.memory.gpu", "perf.counts.memory.cpu" };
/// How many count lines the panel draws.
pub const count_lines = counts_tags.len;
/// The GPU's lines in `counts_tags`: the frame's GPU time, then the passes
/// that cost the most, two to a line (docs/TESTING.md → "GPU time, pass by
/// pass").
pub const first_gpu_line: usize = 2;
pub const gpu_passes_shown = 4;
/// The first of the memory lines in `counts_tags` (the rest follow it).
pub const first_memory_line: usize = 5;

/// Logical width the panel asks for.
pub const panel_width: f32 = 320;
const row_height: f32 = 16;
const graph_height: f32 = 72;
const swatch_size: f32 = 8;
const name_width: f32 = 92;
const value_width: f32 = 72;

/// **The chart's colours, one per system, in `perf.display_order`** (read
/// them through `colorOf`). The first
/// seven are the dark steps of the design method's validated categorical
/// palette in its own slot order (blue, orange, aqua, yellow, magenta, green,
/// violet) — adjacent pairs in a stack are adjacent slots, which is what was
/// checked for colour blindness on this panel's surface (`#161616`: every
/// adjacent pair ≥ 8.4 ΔE under simulation, ≥ 19 in normal vision, every one
/// ≥ 3:1 against the surface). The eighth, audio — nearly always a thin
/// sliver on top — is a neutral grey rather than a hue, so no eighth colour
/// has to be invented; the table beside the chart names every system, so no
/// series is told apart by colour alone. The ninth, the crowd (Phase 25), sits
/// above the grey as a bright teal: far from it in luminance, and the one hue
/// the seven do not use. The budget line is the status red, which none of
/// these is.
pub const series_colors: [perf.system_count]dvui.Color = blk: {
    @setEvalBranchQuota(10000);
    break :blk .{
        .fromHex("#3987e5"), // scripts
        .fromHex("#d95926"), // physics
        .fromHex("#199e70"), // render
        .fromHex("#c98500"), // ui
        .fromHex("#d55181"), // particles
        .fromHex("#008300"), // animation
        .fromHex("#9085e9"), // behaviours
        .fromHex("#6e6e6e"), // audio
        .fromHex("#3cb4b4"), // crowd
    };
};

/// `system`'s colour: its place in `perf.display_order` picks it.
pub fn colorOf(system: System) dvui.Color {
    for (perf.display_order, 0..) |candidate, index| {
        if (candidate == system) return series_colors[index];
    }
    return series_colors[series_colors.len - 1];
}

/// One system's line.
pub const Row = struct {
    system: System,
    /// Mean since Play (`Session.timings.msPerFrame`).
    avg_ms: f64,
    /// The newest frame's.
    last_ms: f64,
};

/// One of the costliest GPU passes.
pub const GpuPass = struct {
    name: harness.gpu_timings.Name = .{},
    ms: f64 = 0,
};

/// The `gpu_passes_shown` costliest passes of late, the dearest first.
fn costliest(timings: *const harness.gpu_timings.Timings) [gpu_passes_shown]GpuPass {
    var best: [gpu_passes_shown]GpuPass = @splat(.{});
    for (timings.slice()) |*row| {
        var candidate = GpuPass{ .name = row.name, .ms = row.recentMs() orelse 0 };
        for (&best) |*held| {
            if (candidate.ms > held.ms) std.mem.swap(GpuPass, held, &candidate);
        }
    }
    return best;
}

/// Everything the panel shows, read from the session in one go.
pub const Model = struct {
    budget_ms: f64,
    playing: bool,
    frames: u64,
    /// Mean tick since Play, and the worst one (`Session.timings`).
    frame_ms: f64,
    worst_ms: f64,
    /// The newest frame's cost: its tick plus the render billed to it.
    last_cost_ms: f64,
    /// Frames in the sustained window, and how many were over.
    window: u32,
    over: u32,
    /// In `perf.display_order`.
    rows: [perf.system_count]Row,
    draw_calls: u32,
    triangles: u64,
    entities: u32,
    allocations_per_frame: f64,
    memory_bytes: u64,
    peak_memory_bytes: u64,
    /// Where the memory is right now (`perf_ops.memoryUsage`), and the budget
    /// it is held against (0: none).
    memory: perf.MemoryUsage,
    memory_budget_bytes: u64,
    /// The GPU's time over about the last half second, its passes, and the
    /// costliest of them; null: not measured.
    gpu_ms: ?f64 = null,
    gpu_pass_count: u32 = 0,
    gpu_passes: [gpu_passes_shown]GpuPass = @splat(.{}),

    /// The newest frame crossed the line: the line is drawn red.
    pub fn overNow(self: *const Model) bool {
        return self.frames > 0 and self.last_cost_ms > self.budget_ms;
    }

    /// The memory is over the memory budget right now: its line is drawn red.
    pub fn overMemory(self: *const Model) bool {
        return self.memory_budget_bytes > 0 and self.memory.total() > self.memory_budget_bytes;
    }
};

/// **The panel's numbers**, straight from the session: pure, no allocation.
pub fn modelOf(session: *const Session) Model {
    const timings = &session.timings;
    const monitor = &session.perf;
    const newest = monitor.latest();
    var rows: [perf.system_count]Row = undefined;
    for (perf.display_order, &rows) |system, *row| {
        row.* = .{
            .system = system,
            .avg_ms = timings.msPerFrame(system),
            .last_ms = if (newest) |sample| sample.systemMs(system) else 0,
        };
    }
    return .{
        .budget_ms = monitor.budget_ms,
        .playing = session.play_state == .playing,
        .frames = timings.frames,
        .frame_ms = timings.frameMs(),
        .worst_ms = timings.worstFrameMs(),
        .last_cost_ms = if (newest) |sample| sample.costMs() else 0,
        .window = @intCast(monitor.windowLen()),
        .over = monitor.overInWindow(),
        .rows = rows,
        .draw_calls = session.render_stats.draw_calls,
        .triangles = session.render_stats.triangles,
        .entities = timings.entities,
        .allocations_per_frame = timings.allocationsPerFrame(),
        .memory_bytes = session.counting.live_bytes,
        .peak_memory_bytes = session.counting.peak_bytes,
        .memory = perf_ops.memoryUsage(session),
        .memory_budget_bytes = monitor.memory_budget_bytes,
        .gpu_ms = session.gpu_timings.recentMs(),
        .gpu_pass_count = session.gpu_timings.count,
        .gpu_passes = costliest(&session.gpu_timings),
    };
}

/// A duration as a cell shows it: `20.01`.
pub fn formatMs(buffer: []u8, milliseconds: f64) []const u8 {
    return std.fmt.bufPrint(buffer, "{d:.2}", .{milliseconds}) catch "?";
}

/// The line under the title: `21.3 ms · budget 16.6 · 60/60 over`.
pub fn formatSummary(buffer: []u8, model: *const Model) []const u8 {
    if (model.frames == 0) return std.fmt.bufPrint(buffer, "budget {d:.1} ms · press Play to measure", .{model.budget_ms}) catch "";
    return std.fmt.bufPrint(buffer, "{d:.1} ms · budget {d:.1} · {d}/{d} over", .{
        model.last_cost_ms,
        model.budget_ms,
        model.over,
        model.window,
    }) catch "";
}

/// The count lines: `draw calls 3 · triangles 36`, `entities 4 · 0.0
/// allocations/frame`, the GPU's — `GPU 8.31 ms · 14 passes`, `main 4.10 ·
/// composite 1.02`, `bloom 0.61 · fxaa 0.55` — then the memory budget's — `memory 812.4 MB of 1024.0 MB`
/// (or `· no budget`), `GPU: textures 540.0 MB · meshes 12.0 MB`, `CPU: ECS
/// 3.1 MB · Lua 1.2 MB · audio 4.0 MB`.
pub fn formatCounts(buffers: *[count_lines][64]u8, model: *const Model) [count_lines][]const u8 {
    var total: [16]u8 = undefined;
    var budget: [16]u8 = undefined;
    var cells: [5][16]u8 = undefined;
    const usage = model.memory;
    return .{
        std.fmt.bufPrint(&buffers[0], "draw calls {d} · triangles {d}", .{ model.draw_calls, model.triangles }) catch "",
        std.fmt.bufPrint(&buffers[1], "entities {d} · {d:.1} allocations/frame", .{ model.entities, model.allocations_per_frame }) catch "",
        if (model.gpu_ms) |gpu_ms|
            std.fmt.bufPrint(&buffers[2], "GPU {d:.2} ms · {d} passes", .{ gpu_ms, model.gpu_pass_count }) catch ""
        else
            "GPU time: not measured",
        formatPasses(&buffers[3], model.gpu_passes[0..2]),
        formatPasses(&buffers[4], model.gpu_passes[2..4]),
        if (model.memory_budget_bytes > 0)
            std.fmt.bufPrint(&buffers[5], "memory {s} of {s}", .{
                formatBytes(&total, usage.total()),
                formatBytes(&budget, model.memory_budget_bytes),
            }) catch ""
        else
            std.fmt.bufPrint(&buffers[5], "memory {s} · no budget", .{formatBytes(&total, usage.total())}) catch "",
        std.fmt.bufPrint(&buffers[6], "GPU: textures {s} · meshes {s}", .{
            formatBytes(&cells[0], usage.of(.gpu_textures)),
            formatBytes(&cells[1], usage.of(.meshes)),
        }) catch "",
        std.fmt.bufPrint(&buffers[7], "CPU: ECS {s} · Lua {s} · audio {s}", .{
            formatBytes(&cells[2], usage.of(.ecs)),
            formatBytes(&cells[3], usage.of(.lua)),
            formatBytes(&cells[4], usage.of(.audio)),
        }) catch "",
    };
}

/// `main 4.10 · composite 1.02`; a pass that costs nothing is left out.
fn formatPasses(buffer: []u8, shown: []const GpuPass) []const u8 {
    var line = std.Io.Writer.fixed(buffer);
    for (shown, 0..) |*pass, index| {
        if (pass.ms <= 0) break;
        line.print("{s}{s} {d:.2}", .{ if (index == 0) "" else " · ", pass.name.slice(), pass.ms }) catch break;
    }
    return line.buffered();
}

/// A heap size the way a person reads one: `38 KB` under a megabyte, `3.2 MB`
/// from there on.
pub fn formatBytes(buffer: []u8, bytes: u64) []const u8 {
    const kilobyte: u64 = 1024;
    const megabyte: u64 = 1024 * kilobyte;
    if (bytes < megabyte) return std.fmt.bufPrint(buffer, "{d} KB", .{(bytes + kilobyte / 2) / kilobyte}) catch "?";
    return std.fmt.bufPrint(buffer, "{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(megabyte))}) catch "?";
}

/// What a frame of the panel asks the pane to do.
pub const Outcome = union(enum) {
    none,
    close,
    /// A budget preset was pressed: save it (`set_perf_settings`).
    budget: f64,
};

/// The panel's open/closed state — the only state it has.
pub const PerfOverlay = struct {
    open: bool = false,

    pub fn toggle(self: *PerfOverlay) void {
        self.open = !self.open;
    }

    /// The rect the panel takes in `free` (the picture minus the drawer): its
    /// top-left corner, a margin in, never wider or taller than there is room.
    pub fn rectIn(free: dvui.Rect) dvui.Rect {
        const scale = dvui.windowNaturalScale();
        const margin = layout.snapAt(ds.tokens.current.space_md, scale);
        return .{
            .x = layout.snapAt(free.x + margin, scale),
            .y = layout.snapAt(free.y + margin, scale),
            .w = layout.snapAt(@max(0, @min(panel_width, free.w - 2 * margin)), scale),
            .h = layout.snapAt(@max(0, @min(panelHeight(scale), free.h - 2 * margin)), scale),
        };
    }

    /// Draw the panel over the picture, inside the pane's glass scene.
    pub fn draw(self: *PerfOverlay, session: *const Session, free: dvui.Rect, scene: ds.GlassSceneHandle) Outcome {
        _ = self;
        const theme = ds.tokens.current;
        const model = modelOf(session);
        var sheet = ds.glass(@src())
            .rect(rectIn(free))
            .scene(scene)
            .tag(panel_tag)
            .padding(layout.snap(theme.space_md))
            .gap(0)
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);

        var outcome: Outcome = .none;
        {
            var header = dvui.box(@src(), .{ .dir = .horizontal }, fixedRow(layout.control_height));
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Performance", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .gravity_y = 0.5,
                .color_text = .{ .color = chrome.onGlass(.primary) },
            });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_perf", ds.icons.x).variant(.ghost).tag(close_tag).draw()) outcome = .close;
        }

        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var body = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
        defer body.deinit();

        var summary_buffer: [96]u8 = undefined;
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal }, fixedRow(row_height));
            defer line.deinit();
            dvui.labelNoFmt(@src(), formatSummary(&summary_buffer, &model), .{ .ellipsize = true }, cellOptions(.{
                .expand = true,
                .color = if (model.overNow()) theme.destructive else chrome.onGlass(.secondary),
                .tag = summary_tag,
            }));
        }

        drawGraph(session, &model);
        drawTable(&model);

        var count_buffers: [count_lines][64]u8 = undefined;
        const counts = formatCounts(&count_buffers, &model);
        {
            var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer box.deinit();
            for (counts, 0..) |text, index| {
                var line = dvui.box(@src(), .{ .dir = .horizontal }, withId(fixedRow(row_height), index));
                defer line.deinit();
                // The memory total goes red over its budget, as the frame line does.
                const over = index == first_memory_line and model.overMemory();
                dvui.labelNoFmt(@src(), text, .{ .ellipsize = true }, cellOptions(.{
                    .expand = true,
                    .color = if (over) theme.destructive else chrome.onGlass(.muted),
                    .tag = counts_tags[index],
                    .id_extra = index,
                }));
            }
        }

        {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, fixedRow(layout.control_height));
            defer row.deinit();
            dvui.labelNoFmt(@src(), "Budget", .{}, cellOptions(.{
                .width = name_width,
                .color = chrome.onGlass(.muted),
            }));
            for (presets, 0..) |preset, index| {
                const current = @abs(model.budget_ms - preset.budget_ms) < 0.05;
                var cell = layout.snappedCell(@src(), index);
                const pressed = layout.button(@src(), preset.label, if (current) .accent_ghost else .ghost)
                    .tag(preset.tag)
                    .idExtra(index)
                    .draw();
                cell.deinit();
                if (pressed and !current) outcome = .{ .budget = preset.budget_ms };
            }
        }
        return outcome;
    }
};

/// The panel's natural height at `scale`: what `draw` lays out, top to
/// bottom, so the rect is sized to its content rather than guessed.
pub fn panelHeight(scale: f32) f32 {
    const theme = ds.tokens.current;
    const padding = layout.snapAt(theme.space_md, scale);
    const gap = layout.snapAt(theme.space_2xs, scale);
    const row = layout.snapAt(row_height, scale);
    const control = layout.snapAt(layout.control_height, scale);
    // header | summary, graph, table (heading + one row per system), counts, budget
    const table = row * @as(f32, @floatFromInt(1 + perf.system_count));
    const counts = row * @as(f32, @floatFromInt(count_lines));
    return 2 * padding + chrome_edges(scale) + control + row + gap + layout.snapAt(graph_height, scale) + gap + table + gap + counts + gap + control;
}

/// A glass panel's two edges (`preview_pane.glassEdges`).
fn chrome_edges(scale: f32) f32 {
    return 2 * ds.thinLine(scale);
}

/// A row box exactly `height` tall and as wide as its parent.
fn fixedRow(height: f32) dvui.Options {
    const snapped = layout.snap(height);
    return .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = snapped },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = snapped },
    };
}

fn withId(options: dvui.Options, id_extra: usize) dvui.Options {
    var copy = options;
    copy.id_extra = id_extra;
    return copy;
}

const CellSpec = struct {
    /// 0: as wide as the text (or `expand`).
    width: f32 = 0,
    expand: bool = false,
    color: dvui.Color,
    mono: bool = true,
    tag: ?[]const u8 = null,
    id_extra: usize = 0,
};

/// A label in a table cell: no padding of its own (the rows are 16 px), on
/// the row's centre line, a fixed width when asked.
fn cellOptions(spec: CellSpec) dvui.Options {
    const theme = ds.tokens.current;
    var options: dvui.Options = .{
        .id_extra = spec.id_extra,
        .font = if (spec.mono) ds.fontMono(theme.font_size_sm) else ds.font(theme.font_size_md),
        .color_text = .{ .color = spec.color },
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .gravity_y = 0.5,
        .tag = spec.tag,
    };
    if (spec.expand) options.expand = .horizontal;
    if (spec.width > 0) {
        const width = layout.snap(spec.width);
        options.min_size_content = .{ .w = width, .h = 0 };
        options.max_size_content = .{ .w = width, .h = dvui.max_float_safe };
    }
    return options;
}

/// **The graph**: one column per kept frame, newest at the right, each a stack
/// of its systems in `display_order`, bottom up, scaled so the budget line
/// sits halfway up. A frame over twice the budget is cut at the top — the
/// numbers are in the table.
fn drawGraph(session: *const Session, model: *const Model) void {
    const theme = ds.tokens.current;
    var graph = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.snap(graph_height) },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(graph_height) },
        .name = "PerfGraph",
        .tag = graph_tag,
    });
    defer graph.deinit();
    // The well the bars stand in, painted rather than a box background: the
    // budget label below is the box's one child, placed in a CORNER, and a
    // filled box's lone child is expected in its middle (`ui_lint.centred`).
    const scale = dvui.windowNaturalScale();
    const well = graph.data().contentRectScale().r;
    well.fill(dvui.CornerRect.Physical.round(@round(theme.radius_sm * scale)), .{ .color = .{ .color = theme.surface_0 } });
    var label_buffer: [32]u8 = undefined;
    dvui.labelNoFmt(@src(), std.fmt.bufPrint(&label_buffer, "budget {d:.1} ms", .{model.budget_ms}) catch "budget", .{}, .{
        .font = ds.fontMono(theme.font_size_sm),
        .color_text = .{ .color = chrome.onGlass(.muted) },
        .padding = ds.paddingXY(layout.snap(theme.space_2xs), layout.snap(theme.space_3xs)),
        .margin = dvui.Rect.all(0),
        .gravity_x = 1,
        .gravity_y = 0,
    });

    const area = well;
    if (area.w <= 0 or area.h <= 0) return;
    const monitor = &session.perf;
    const top_ms = @max(model.budget_ms * 2, 0.001);
    const column = area.w / @as(f32, @floatFromInt(perf.history_capacity));
    const gap: f32 = if (column >= 3) 1 else 0;
    const count = monitor.len;
    for (0..count) |index| {
        const sample = monitor.at(index);
        const slot: f32 = @floatFromInt(perf.history_capacity - count + index);
        const left = @round(area.x + slot * column);
        const right = @round(area.x + (slot + 1) * column) - gap;
        if (right <= left) continue;
        var bottom = area.y + area.h;
        for (perf.display_order) |system| {
            const share: f32 = @floatCast(sample.systemMs(system) / top_ms);
            if (!(share > 0)) continue;
            const top = @max(area.y, bottom - share * area.h);
            if (bottom - top < 0.5) continue;
            const bar: dvui.Rect.Physical = .{ .x = left, .y = @round(top), .w = right - left, .h = @round(bottom) - @round(top) };
            bar.fill(.square, .{ .color = .{ .color = colorOf(system) } });
            bottom = top;
            if (bottom <= area.y) break;
        }
    }
    // The budget line, halfway up: red while the newest frame is over it.
    const thickness = @max(1, @round(ds.hairline(scale) * scale));
    const line: dvui.Rect.Physical = .{
        .x = area.x,
        .y = @round(area.y + area.h * 0.5 - thickness / 2),
        .w = area.w,
        .h = thickness,
    };
    line.fill(.square, .{ .color = .{ .color = if (model.overNow()) theme.destructive else chrome.onGlass(.muted) } });
}

/// **The table**: a heading, then one row per system — its colour, its name,
/// its mean since Play and its newest frame.
fn drawTable(model: *const Model) void {
    var table = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer table.deinit();
    {
        var heading = dvui.box(@src(), .{ .dir = .horizontal }, fixedRow(row_height));
        defer heading.deinit();
        swatch(null, 0);
        dvui.labelNoFmt(@src(), "system", .{}, cellOptions(.{ .width = name_width, .color = chrome.onGlass(.weak) }));
        dvui.labelNoFmt(@src(), "avg ms", .{}, cellOptions(.{ .width = value_width, .color = chrome.onGlass(.weak) }));
        dvui.labelNoFmt(@src(), "now ms", .{}, cellOptions(.{ .width = value_width, .color = chrome.onGlass(.weak) }));
    }
    inline for (perf.display_order, 0..) |system, index| {
        const row = model.rows[index];
        var line = dvui.box(@src(), .{ .dir = .horizontal }, withId(fixedRow(row_height), index));
        defer line.deinit();
        swatch(colorOf(system), index + 1);
        dvui.labelNoFmt(@src(), system.name(), .{}, cellOptions(.{ .width = name_width, .color = chrome.onGlass(.secondary), .id_extra = index }));
        var average_buffer: [24]u8 = undefined;
        var latest_buffer: [24]u8 = undefined;
        dvui.labelNoFmt(@src(), formatMs(&average_buffer, row.avg_ms), .{}, cellOptions(.{
            .width = value_width,
            .color = chrome.onGlass(.primary),
            .tag = averageTag(system),
            .id_extra = index,
        }));
        dvui.labelNoFmt(@src(), formatMs(&latest_buffer, row.last_ms), .{}, cellOptions(.{
            .width = value_width,
            .color = chrome.onGlass(.secondary),
            .tag = latestTag(system),
            .id_extra = index,
        }));
    }
}

/// A system's colour square, in a cell as wide as a swatch and a gap; null
/// draws the empty cell a heading row keeps the columns with.
fn swatch(color: ?dvui.Color, id_extra: usize) void {
    const theme = ds.tokens.current;
    var cell = dvui.box(@src(), .{}, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = layout.snap(swatch_size + theme.space_sm), .h = 0 },
        .max_size_content = .{ .w = layout.snap(swatch_size + theme.space_sm), .h = dvui.max_float_safe },
        .expand = .vertical,
    });
    defer cell.deinit();
    const fill = color orelse return;
    var square = dvui.box(@src(), .{}, .{
        .min_size_content = .{ .w = layout.snap(swatch_size), .h = layout.snap(swatch_size) },
        .max_size_content = .{ .w = layout.snap(swatch_size), .h = layout.snap(swatch_size) },
        .gravity_y = 0.5,
        .background = true,
        .color_fill = .{ .color = fill },
        .corners = dvui.CornerRect.round(2),
    });
    square.deinit();
}

test {
    _ = @import("perf_overlay_tests.zig");
    // Editor idle against Phase 18's 1 ms target (docs/TESTING.md -> "Targets").
    _ = @import("perf_overlay_idle_tests.zig");
}
