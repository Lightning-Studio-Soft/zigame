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
//! **Its pages**: the frames above are the first. "10 min" has all of the last
//! ten minutes and what stood out in them (`perf_history_page.zig`), "Why" is
//! the report of what the frames went to (`perf_why_page.zig`), "Memory" of
//! what is kept (`perf_memory_page.zig`), and "Views" shows the picture in the
//! colours of what it costs (`perf_views_page.zig`).
//!
//! The model (`modelOf`) is pure — no dvui, no allocation — so a test compares
//! it with the session to the last digit; `draw` formats it into labels a UI
//! dump can read back.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const page_rows = @import("perf_page_rows.zig");
const harness = @import("../harness/harness.zig");
const Session = @import("../ops/ops.zig").Session;
const api = @import("../ops/api.zig");
const perf_ops = @import("../ops/perf_ops.zig");
const WhyPage = @import("perf_why_page.zig").WhyPage;
const HistoryPage = @import("perf_history_page.zig").HistoryPage;
const MemoryPage = @import("perf_memory_page.zig").MemoryPage;
const views_page = @import("perf_views_page.zig");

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

/// The panel's pages, in the order of their buttons.
pub const Page = enum {
    frames,
    history,
    why,
    memory,
    views,

    pub fn label(self: Page) []const u8 {
        return switch (self) {
            .frames => "Frames",
            .history => "10 min",
            .why => "Why",
            .memory => "Memory",
            .views => "Views",
        };
    }

    /// Its button's tag.
    pub fn tagName(self: Page) []const u8 {
        return switch (self) {
            .frames => "perf.page.frames",
            .history => "perf.page.history",
            .why => "perf.page.why",
            .memory => "perf.page.memory",
            .views => "perf.page.views",
        };
    }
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

/// Logical width the panel asks for: its pages' five buttons side by side.
pub const panel_width: f32 = 368;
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
/// composite 1.02`, `bloom 0.61 · fxaa 0.55` — then the memory budget's — `the
/// game's own memory 812.4 MB of 1024.0 MB` (or `· no budget`), `GPU: textures
/// 540.0 MB · meshes 12.0 MB`, `CPU: ECS 3.1 MB · Lua 1.2 MB · audio 4.0 MB`.
/// What the picture and the physics take beside it is on the Memory page.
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
            std.fmt.bufPrint(&buffers[5], "the game's own memory {s} of {s}", .{
                formatBytes(&total, usage.total()),
                formatBytes(&budget, model.memory_budget_bytes),
            }) catch ""
        else
            std.fmt.bufPrint(&buffers[5], "the game's own memory {s} · no budget", .{formatBytes(&total, usage.total())}) catch "",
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
    /// Select what a row of the "Why" or the "Memory" page is about.
    select: api.Entity,
};

/// The panel: whether it is open, and the page it is on.
pub const PerfOverlay = struct {
    open: bool = false,
    page: Page = .frames,
    why: WhyPage = .{},
    history: HistoryPage = .{},
    memory: MemoryPage = .{},
    /// The view the panel last knew the session to show.
    view: api.DebugView = .none,
    fit: Fit = .{},
    /// It was drawn since the last picture. Closed, it is until it has faded out.
    on_screen: bool = false,

    pub fn deinit(self: *PerfOverlay) void {
        self.why.deinit();
        self.memory.deinit();
    }

    pub fn toggle(self: *PerfOverlay) void {
        self.open = !self.open;
    }

    /// Before the pane draws a picture: a view somebody else asked for (the
    /// agent's `set_debug_draw`) opens the panel on the page that says what its
    /// colours are, and closing the panel gives the game its picture back.
    pub fn syncView(self: *PerfOverlay, session: *Session) void {
        if (session.debug_view != self.view) {
            self.view = session.debug_view;
            if (self.view == .none) return;
            self.open = true;
            self.page = .views;
        } else if (!self.open) {
            session.debug_view = .none;
            self.view = .none;
        }
    }

    /// The pane drew a picture. Once a frame, before the panel is drawn.
    pub fn pictureDrawn(self: *PerfOverlay, session: *Session) void {
        if (!self.open) self.fit.followAtOnce();
        // It fades out with what it had.
        const fading = !self.open and self.on_screen;
        self.on_screen = false;
        if (fading) return;
        // Off the screen, nothing is asked for a page, and it starts afresh.
        if (self.open and self.page == .why) self.why.refresh(session) else self.why.deinit();
        if (self.open and self.page == .memory) self.memory.refresh(session) else self.memory.deinit();
    }

    /// Draw the panel over the picture, inside the pane's glass scene.
    pub fn draw(self: *PerfOverlay, session: *Session, free: dvui.Rect, scene: ds.GlassSceneHandle) Outcome {
        const theme = ds.tokens.current;
        const scale = dvui.windowNaturalScale();
        // The picture minus the drawer, a margin in: its top-left corner.
        const margin = layout.snapAt(theme.space_md, scale);
        const width = layout.snapAt(@max(0, @min(panel_width, free.w - 2 * margin)), scale);
        // In a small window the pages' names stand on more lines than one.
        const inside = width - 2 * layout.snapAt(ds.tokens.current.space_2xs, scale) - chrome_edges(scale);
        const lines: f32 = @floatFromInt(page_rows.choiceLines(Page, inside));
        const more = (lines - 1) * layout.snapAt(layout.control_height, scale);
        const around = aroundPage(scale) + more;
        const room = layout.snapAt(@max(0, @min(panelHeight(scale) + more, free.h - 2 * margin) - around), scale);
        self.on_screen = true;
        // It fades out as tall as it was, whatever its page has left to say.
        if (self.open) self.fit.begin(self.page, room);
        var sheet = ds.glass(@src())
            .rect(.{
                .x = layout.snapAt(free.x + margin, scale),
                .y = layout.snapAt(free.y + margin, scale),
                .w = width,
                .h = layout.snapAt(around + self.fit.height, scale),
            })
            .scene(scene)
            .tag(panel_tag)
            // With `page_rows.inset`, as far in as the margin is out.
            .padding(layout.snap(theme.space_2xs))
            .gap(0)
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);

        const inset = page_rows.inset();
        var outcome: Outcome = .none;
        {
            var header = dvui.box(@src(), .{ .dir = .horizontal }, fixedRow(layout.control_height).override(.{ .margin = .{ .x = inset, .y = inset, .w = inset } }));
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Performance", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .padding = dvui.Rect.all(0),
                .gravity_y = 0.5,
                .color_text = .{ .color = chrome.onGlass(.primary) },
            });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_perf", ds.icons.x).variant(.ghost).tag(close_tag).draw()) outcome = .close;
        }
        if (page_rows.choices(@src(), Page, self.page, Page.tagName, null)) |page| self.page = page;

        // What is seen of the page. A scroll area reports all of its content as
        // its minimum, so what it may take is said here.
        var window = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .margin = .{ .y = page_rows.paragraphGap(), .h = inset },
            .min_size_content = .{ .w = 0, .h = self.fit.seen },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = self.fit.seen },
        });
        defer window.deinit();
        // One page's place in its scroll is not another's.
        var scroll = ds.scrollArea(@src()).expand(.both).idExtra(@backingInt(self.page)).draw();
        defer scroll.deinit();
        // The first page is one table; the others are paragraphs.
        const gap = if (self.page == .frames) layout.snap(theme.space_2xs) else page_rows.paragraphGap();
        var body = dvui.box(@src(), .{ .dir = .vertical, .gap = gap }, .{ .expand = .horizontal });
        defer body.deinit();
        var column: page_rows.Column = .{ .box = body, .room = room };
        defer self.fit.drew(&column);
        const pressed: Outcome = switch (self.page) {
            .frames => drawFrames(&column, session),
            .history => none: {
                const opened = self.history.opened;
                self.history.draw(&column, session);
                if (self.history.opened != opened) self.fit.followAtOnce();
                break :none .none;
            },
            .why => if (self.why.draw(&column)) |entity| .{ .select = entity } else .none,
            .memory => selected: {
                const selected = self.memory.draw(&column);
                if (self.memory.wanted != .nothing) self.fit.followAtOnce();
                break :selected if (selected) |entity| .{ .select = entity } else .none;
            },
            .views => none: {
                const textures: perf.TextureUse = session.render_stats.textures orelse .{};
                if (views_page.draw(&column, session.debug_view, textures.short_bytes != 0)) |view| {
                    self.view = session.ops().debugView(view) catch self.view;
                    self.fit.followAtOnce();
                }
                break :none .none;
            },
        };
        return if (pressed == .none) outcome else pressed;
    }

    /// The first page: the last two seconds of frames, by system.
    fn drawFrames(column: *page_rows.Column, session: *const Session) Outcome {
        const theme = ds.tokens.current;
        const model = modelOf(session);
        var outcome: Outcome = .none;
        var summary_buffer: [96]u8 = undefined;
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal }, pageRow(row_height, 0));
            defer line.deinit();
            column.drew(line.data());
            dvui.labelNoFmt(@src(), formatSummary(&summary_buffer, &model), .{ .ellipsize = true }, cellOptions(.{
                .expand = true,
                .color = if (model.overNow()) theme.destructive else chrome.onGlass(.secondary),
                .tag = summary_tag,
            }));
        }

        drawGraph(column, session, &model);
        drawTable(column, &model);

        var count_buffers: [count_lines][64]u8 = undefined;
        const counts = formatCounts(&count_buffers, &model);
        {
            var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer box.deinit();
            for (counts, 0..) |text, index| {
                var line = dvui.box(@src(), .{ .dir = .horizontal }, pageRow(row_height, index));
                defer line.deinit();
                column.drew(line.data());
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
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, pageRow(layout.control_height, 0));
            defer row.deinit();
            column.drew(row.data());
            // In a small window the word gives way to the buttons.
            const left = row.data().contentRect().w - presetsWidth(layout.snap(theme.space_2xs));
            dvui.labelNoFmt(@src(), "Budget", .{}, cellOptions(.{
                .width = layout.snapDown(std.math.clamp(left, 0, name_width)),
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

/// What the buttons of the budget take side by side, `gap` before each.
fn presetsWidth(gap: f32) f32 {
    const theme = ds.tokens.current;
    var width: f32 = 0;
    for (presets) |preset| {
        // The font and the padding of a small button (`layout.button`).
        const word = ds.fontBold(theme.font_size_sm).textSize(preset.label).w;
        width += gap + layout.snapUp(word + 2 * layout.snap(theme.space_md));
    }
    return width;
}

/// The panel's height on its first page at `scale`: what `draw` lays out, top
/// to bottom, so the rect is sized to its content rather than guessed. No page
/// makes it taller.
pub fn panelHeight(scale: f32) f32 {
    const gap = layout.snapAt(ds.tokens.current.space_2xs, scale);
    const row = layout.snapAt(row_height, scale);
    // summary, graph, table (heading + one row per system), counts, budget
    const table = row * @as(f32, @floatFromInt(1 + perf.system_count));
    const counts = row * @as(f32, @floatFromInt(count_lines));
    return aroundPage(scale) + row + gap + layout.snapAt(graph_height, scale) + gap + table + gap + counts + gap + layout.snapAt(layout.control_height, scale);
}

/// What the panel has around its page: two edges, two insets, its title and the
/// names of its pages.
fn aroundPage(scale: f32) f32 {
    const theme = ds.tokens.current;
    const inset = layout.snapAt(theme.space_2xs, scale) + layout.snapAt(theme.space_sm, scale);
    return 2 * inset + chrome_edges(scale) + 2 * layout.snapAt(layout.control_height, scale) + layout.snapAt(theme.space_md, scale);
}

/// **How much of a page the panel shows**: all of it, up to the room there is.
/// With a longer one it ends under the last line that is whole, and scrolls. A
/// page of numbers that change every second does not make it jump: it grows at
/// once, and gets shorter after a press, or when less has been enough for a
/// while.
pub const Fit = struct {
    /// The panel's height without what is around the page.
    height: f32 = 0,
    /// Of that, what the page is seen in.
    seen: f32 = 0,
    page: ?Page = null,
    /// What the page was laid out in the frame before, and its last whole line.
    column: ?dvui.Id = null,
    whole: f32 = 0,
    /// Frames in a row that less has been enough for.
    less_for: u32 = 0,
    /// Frames to come in which it gets shorter without waiting.
    at_once: u32 = follow_frames,

    /// A page takes a few frames to find its size after a press.
    pub const follow_frames = 12;
    /// More than two reports of the Why page.
    pub const patience = 150;

    pub fn begin(self: *Fit, page: Page, room: f32) void {
        if (self.page != page) {
            self.page = page;
            self.column = null;
            self.followAtOnce();
        }
        const measured = if (self.column) |id| dvui.minSizeGet(id) else null;
        const needed = if (measured) |size| size.h else 0;
        // A page nobody drew yet, or that waits for its report, has what there was.
        self.take(if (needed > 0) needed else if (self.height > 0) self.height else room, room);
    }

    /// What was pressed changes the page.
    pub fn followAtOnce(self: *Fit) void {
        self.at_once = follow_frames;
    }

    /// The page needs `needed`, and there is `room`.
    pub fn take(self: *Fit, needed: f32, room: f32) void {
        const goes_on = needed > room + 0.5 and self.whole > 0;
        const height = @min(if (goes_on) self.whole else needed, room);
        const wait = height < self.height and self.at_once == 0 and self.less_for < patience;
        self.less_for = if (wait) self.less_for + 1 else 0;
        self.height = if (wait) @min(self.height, room) else height;
        self.at_once -|= 1;
        self.seen = if (goes_on) height else self.height;
    }

    fn drew(self: *Fit, column: *const page_rows.Column) void {
        self.column = column.box.data().id;
        self.whole = layout.snapUp(column.whole);
    }
};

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

/// The same in a page.
fn pageRow(height: f32, id_extra: usize) dvui.Options {
    return fixedRow(height).override(.{ .id_extra = id_extra, .padding = page_rows.sides() });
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
fn drawGraph(column: *page_rows.Column, session: *const Session, model: *const Model) void {
    const theme = ds.tokens.current;
    var graph = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.snap(graph_height) },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(graph_height) },
        .margin = page_rows.sides(),
        .name = "PerfGraph",
        .tag = graph_tag,
    });
    defer graph.deinit();
    column.drew(graph.data());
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
    const width = area.w / @as(f32, @floatFromInt(perf.history_capacity));
    const gap: f32 = if (width >= 3) 1 else 0;
    const count = monitor.len;
    for (0..count) |index| {
        const sample = monitor.at(index);
        const slot: f32 = @floatFromInt(perf.history_capacity - count + index);
        const left = @round(area.x + slot * width);
        const right = @round(area.x + (slot + 1) * width) - gap;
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
fn drawTable(column: *page_rows.Column, model: *const Model) void {
    var table = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer table.deinit();
    {
        var heading = dvui.box(@src(), .{ .dir = .horizontal }, pageRow(row_height, 0));
        defer heading.deinit();
        swatch(null, 0);
        dvui.labelNoFmt(@src(), "system", .{}, cellOptions(.{ .width = name_width, .color = chrome.onGlass(.weak) }));
        dvui.labelNoFmt(@src(), "avg ms", .{}, cellOptions(.{ .width = value_width, .color = chrome.onGlass(.weak) }));
        dvui.labelNoFmt(@src(), "now ms", .{}, cellOptions(.{ .width = value_width, .color = chrome.onGlass(.weak) }));
    }
    inline for (perf.display_order, 0..) |system, index| {
        const row = model.rows[index];
        var line = dvui.box(@src(), .{ .dir = .horizontal }, pageRow(row_height, index));
        defer line.deinit();
        column.drew(line.data());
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
pub fn swatch(color: ?dvui.Color, id_extra: usize) void {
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
    // The pages, named so a filter finds their tests.
    _ = @import("perf_history_page.zig");
    _ = @import("perf_why_page.zig");
    _ = @import("perf_memory_page.zig");
    _ = views_page;
    // Editor idle against Phase 18's 1 ms target (docs/TESTING.md -> "Targets").
    _ = @import("perf_overlay_idle_tests.zig");
}
