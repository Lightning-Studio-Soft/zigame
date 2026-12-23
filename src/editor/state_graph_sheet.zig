//! **The state graph sheet** (`/graph`, the inspector's **Graph** button on an
//! `AnimationStates` row; docs/EDITOR.md → "The state graph"): a character's
//! animation state machine as boxes and arrows over the preview, lit as the
//! game plays — the state each layer is in, a cross-fade along its arrow, the
//! parameters and the last events. It reads; it edits nothing (the machine
//! is a file the agent and the person write).
//!
//! The character is the one it was opened for, else the one selected. The
//! layout is worked out once per machine and scale (`state_graph_layout.zig`)
//! and kept; the light is read every frame.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const components = @import("../components/mod.zig");
const animation = @import("../animation/animation.zig");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const graph_layout = @import("state_graph_layout.zig");
const live_mod = @import("state_graph_live.zig");
const view = @import("state_graph_view.zig");

const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Machine = animation.Machine;
const Picture = live_mod.Picture;

/// The sheet's tag (tests and the UI dump find it by this).
pub const sheet_tag = "state-graph-sheet";
pub const subject_tag = view.subject_tag;
pub const status_tag = view.status_tag;
pub const empty_tag = "state-graph.empty";

/// The sheet's size when the preview has room: wide enough for five columns
/// of states and their pills.
pub const wanted_width: f32 = 1040;
pub const wanted_height: f32 = 760;
/// Its width while it has no graph to show, only a sentence.
pub const note_width: f32 = 480;

pub const Outcome = enum { none, close };

/// A picture made by hand (`state_graph_demo.zig`): the UI dump and the
/// fixtures draw the sheet with no project behind it. The caller keeps both
/// alive while the sheet shows it.
pub const Fixed = struct {
    machine: *const Machine,
    live: ?*const live_mod.Live,
    title: []const u8,
    path: []const u8,
};

pub const StateGraphSheet = struct {
    open: bool = false,
    /// The character it was opened for; null: the one selected.
    entity: ?Entity = null,
    fixed: ?Fixed = null,
    /// The laid-out graph and what it was laid out for.
    graph: ?graph_layout.Graph = null,
    graph_key: u64 = 0,
    live: live_mod.Live = .{},

    /// Open it on `entity`, or on the selection.
    pub fn show(self: *StateGraphSheet, entity: ?Entity) void {
        self.open = true;
        self.entity = entity;
    }

    pub fn deinit(self: *StateGraphSheet, allocator: Allocator) void {
        if (self.graph) |*graph| graph.deinit(allocator);
        self.graph = null;
    }

    /// The character the sheet shows: the one it was opened for while it
    /// lives and runs a machine, else the selection's.
    pub fn subjectOf(self: *const StateGraphSheet, session: *Session) ?Entity {
        if (self.entity) |entity| {
            if (session.world.getComponent(entity, components.AnimationStates) != null) return entity;
        }
        const selected = session.selection_primary orelse return null;
        if (session.world.getComponent(selected, components.AnimationStates) == null) return null;
        return selected;
    }

    pub fn draw(self: *StateGraphSheet, session: ?*Session, allocator: Allocator, scene: ds.GlassSceneHandle, area: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src()).rect(area).scene(scene).tag(sheet_tag).padding(layout.snap(theme.space_lg)).gap(layout.snap(theme.space_md)).radius(theme.radius_lg).draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);

        var name_buffer: [64]u8 = undefined;
        const picture = self.pictureOf(session, &name_buffer);
        if (self.header(picture)) return .close;

        if (picture) |found| {
            if (found.machine) |machine| {
                if (self.graphFor(allocator, machine)) |graph| {
                    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto, .horizontal_bar = .auto_overlay, .vertical_bar = .auto_overlay }, .{
                        .expand = .both,
                        .background = false,
                        .color_text = .{ .color = chrome.onGlass(.weak) },
                    });
                    defer scroll.deinit();
                    var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_md) }, .{ .expand = .horizontal });
                    defer column.deinit();
                    view.drawCanvas(&found, graph);
                    view.drawBand(&found);
                } else {
                    emptyNote("The graph could not be laid out: out of memory.");
                }
            } else {
                var buffer: [320]u8 = undefined;
                emptyNote(std.fmt.bufPrint(&buffer, "{s} cannot be read. `zigame check` says why.", .{found.path}) catch "The machine file cannot be read.");
            }
        } else {
            emptyNote("Select a character with AnimationStates, or open the graph from its row in the inspector.");
        }

        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            if (event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handled = true;
                return .close;
            }
        }
        return .none;
    }

    /// Whether there is a graph to show, and not only a sentence.
    pub fn hasPicture(self: *const StateGraphSheet, session: *Session) bool {
        if (self.fixed != null) return true;
        const entity = self.subjectOf(session) orelse return false;
        const states = session.world.getComponent(entity, components.AnimationStates) orelse return false;
        return session.animation_library.machine(states.getMachine()) != null;
    }

    /// What to draw: the fixed picture, else the subject's machine and its
    /// live half.
    fn pictureOf(self: *StateGraphSheet, session: ?*Session, name_buffer: []u8) ?Picture {
        if (self.fixed) |fixed| return .{ .machine = fixed.machine, .title = fixed.title, .path = fixed.path, .live = fixed.live };
        const live_session = session orelse return null;
        const entity = self.subjectOf(live_session) orelse return null;
        if (!live_mod.liveOf(live_session, entity, &self.live)) return null;
        const path = self.live.states.getMachine();
        const name = live_session.world.getName(entity) orelse (std.fmt.bufPrint(name_buffer, "Entity {d}", .{entity}) catch "");
        return .{ .machine = live_session.animation_library.machine(path), .title = name, .path = path, .live = &self.live };
    }

    /// The title, whose graph it is, the play state and the close button.
    /// True when the close button was pressed.
    fn header(self: *StateGraphSheet, picture: ?Picture) bool {
        _ = self;
        const theme = ds.tokens.current;
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
        });
        defer row.deinit();
        // The cross first, from the right: no name or path is so long that it takes its room.
        var corner = dvui.box(@src(), .{}, .{ .gravity_x = 1 });
        const closed = ds.iconButton(@src(), "close_state_graph", ds.icons.x).variant(.ghost).draw();
        corner.deinit();
        view.drawTitle(if (picture) |*found| found else null, layout.snap(layout.name_least));
        return closed;
    }

    /// The graph for `machine` in this frame's fonts and scale, laid out again
    /// when either changed.
    fn graphFor(self: *StateGraphSheet, allocator: Allocator, machine: *const Machine) ?*const graph_layout.Graph {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(machine));
        hasher.update(std.mem.asBytes(&dvui.windowNaturalScale()));
        hasher.update(std.mem.asBytes(&ds.tokens.current.font_size_md));
        const key = hasher.final();
        if (self.graph != null and self.graph_key == key) return &self.graph.?;
        self.deinit(allocator);
        self.graph = view.layOut(allocator, machine) catch return null;
        self.graph_key = key;
        return &self.graph.?;
    }
};

fn emptyNote(text: []const u8) void {
    chrome.words(@src(), text, .{
        .tag = empty_tag,
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = chrome.onGlass(.muted) },
    });
}

test {
    _ = @import("state_graph_view.zig");
    _ = @import("state_graph_inspector_tests.zig");
    _ = @import("state_graph_png.zig");
}
