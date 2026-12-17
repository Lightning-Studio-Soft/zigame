//! **Editing inside a lane's view**.
//! The drawer, the gizmo and a click edit a `Session`; a lane's world lives in
//! its worker, another process. So the focused lane gets a **copy of its world
//! in the editor** (`LaneEdit.mirror`): a read-only session on the lane's
//! folder (it never writes a file there), loaded from the scene the worker
//! writes when asked (`person_door.zig`'s `scene`). Everything that draws reads
//! the copy, so a drawn frame never waits on the worker.
//!
//! **Writes are the same op, sent to the lane.** The copy's `ops()` answers a
//! table (`mirror_vtable`) whose edits run on the copy at once — the person
//! sees them this frame — and are also sent, in order, through the worker's
//! person door as the op's MCP tool, run there as the person's. Every edit
//! the editor's funnels put on a trail (`edit_trail_ops.recordPerson`) goes on
//! the lane's own trail, so its agent is told on its next call. A caption is
//! the lane's `edit:` checkpoint once the edits go quiet, made in the lane's
//! folder by its worker; Undo and Redo are the lane's.
//!
//! **Refreshed on the worker's changes.** The worker says when its world moved
//! (`{"revision":…}`); once nothing the person sent is still unanswered and no
//! drag is held, the copy asks for the world again and takes it whole. A
//! snapshot that raced an edit sent after it is dropped and asked for again.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const edit_trail = @import("../ops/edit_trail.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const serialization = @import("../scene/serialization.zig");
const person_door = @import("../lanes/person_door.zig");
const context_mod = @import("context.zig");
const source_mod = @import("lane_views_source.zig");
const preview_pane = @import("preview_pane.zig");
const gizmo_mod = @import("gizmo.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const shortcuts = @import("shortcuts.zig");
const editor_settings = @import("../project/editor_settings.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const OverlayBatch = @import("../gpu/overlay_batch.zig").Batch;
const dvui = @import("dvui");
const dvui_enums = dvui.enums;
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const headless = @import("../gpu/headless.zig");
const PendingCheckpoint = preview_pane.PendingCheckpoint;

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Entity = api.Entity;
const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;
const log = @import("../util/log.zig").scoped(.lanes);

/// The most entities one gizmo drag moves (the main view's number).
const max_drag = context_mod.Selection.capacity;

/// How soon after the last answer the copy asks for the world again.
pub const refresh_seconds: f64 = 0.1;

pub const LaneEdit = struct {
    allocator: Allocator,
    io: std.Io,
    /// The lane's worker: its person door and what it says back.
    workers: api.LaneWorkers,
    name: source_mod.Name,
    mirror: *Session,
    /// Where the worker writes its world for the copy (absolute).
    scene_file: []u8,
    /// The copy holds the worker's world (its first snapshot came).
    ready: bool = false,
    seq: u64 = 0,
    /// Answers owed for what was sent (calls, checkpoints, undo, redo).
    owed: u32 = 0,
    /// The scene asked for and not yet answered (its seq; 0 none), and
    /// whether an edit went after it (then it is not taken).
    scene_asked: u64 = 0,
    sent_after_ask: bool = false,
    asked_at: f64 = -1,
    /// The worker's world as it last said, and as the copy holds it.
    worker_revision: u64 = 0,
    loaded_revision: u64 = 0,
    /// Something the worker did that the copy has not seen (an undo, a
    /// refused edit, a spawn's id).
    stale: bool = true,
    playing: bool = false,
    /// A gizmo drag: the copy is the truth until it ends.
    held: bool = false,
    /// The person's selection in this lane, kept while another view has focus.
    selection: context_mod.Selection = .{},
    /// The lane's `edit:` checkpoint, owed once the edits go quiet.
    pending: PendingCheckpoint = .{},
    /// A refusal or an undo's words, for the status strip once.
    notice: source_mod.Text(200) = .{},
    notice_fresh: bool = false,
    /// Spawns and duplicates waiting for the worker's ids: if the worker gave
    /// another, the copy is refreshed and the selection follows.
    made: std.ArrayList(Made) = .empty,
    /// Numbers for the frame budget: the last and the longest snapshot
    /// taken, in microseconds.
    adopt_us_last: u64 = 0,
    adopt_us_max: u64 = 0,
    snapshots: u32 = 0,
    /// A drag's writes, the newest per entity: run on the copy at once, sent
    /// to the lane as previews once a frame (`tick`), and as the one
    /// answered edit per entity at the release (`hold(false)`).
    held_writes: std.ArrayList(HeldWrite) = .empty,
    /// The view's gizmo: its mode follows the main view's keys.
    gizmo: gizmo_mod.Gizmo = .{},
    drag_entities: [max_drag]Entity = @splat(0),
    drag_start: [max_drag]Transform = @splat(.{}),
    drag_count: usize = 0,
    drag_delta: ?gizmo_mod.Delta = null,
    /// The handles' geometry, rebuilt each frame it is drawn.
    overlay: OverlayBatch,
    /// A double click asked for the drawer (the pane opens it).
    open_drawer: bool = false,
    /// A key the drawer runs on this copy, as on main (Delete, Ctrl+D).
    asked: enum { none, delete, duplicate } = .none,
    /// The Undo or Redo waiting for its answer (its seq; 0 none).
    history_seq: u64 = 0,
    last_click_at: f64 = -1000,
    last_click_entity: ?Entity = null,
    last_click_x: f32 = 0,
    last_click_y: f32 = 0,

    /// An edit that made entities, waiting for the lane's answer: `local` is
    /// the copy's id for a spawn or a duplicate's first; `list` holds every id
    /// an `edit_entities` call's spawn rows made on the copy (owned).
    const Made = struct { seq: u64, local: Entity, list: []Entity = &.{} };
    const HeldWrite = struct { entity: Entity, component: []u8, fields: []u8, sent: bool = false };

    /// Open the copy of `name`'s world (`folder` its lane folder) and ask its
    /// worker for the world; `scene_file` is where the worker writes it.
    pub fn open(allocator: Allocator, io: std.Io, workers: api.LaneWorkers, name: []const u8, folder: []const u8, scene_file: []const u8) !*LaneEdit {
        const self = try allocator.create(LaneEdit);
        errdefer allocator.destroy(self);
        const mirror = try Session.openWith(allocator, io, folder, .{ .native = .off, .trusted = false, .side_files = false, .watch = false, .fonts = .add });
        errdefer mirror.deinit();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .workers = workers,
            .name = .of(name),
            .mirror = mirror,
            .scene_file = try allocator.dupe(u8, scene_file),
            .overlay = .init(allocator),
        };
        mirror.mirror = .{ .ctx = self, .vtable = &mirror_vtable, .trail = trailHook };
        return self;
    }

    /// The owed checkpoint sent, the copy closed, its scene file deleted.
    pub fn close(self: *LaneEdit) void {
        if (self.held) self.hold(false);
        self.flush();
        std.Io.Dir.cwd().deleteFile(self.io, self.scene_file) catch {};
        for (self.made.items) |made| self.allocator.free(made.list);
        self.made.deinit(self.allocator);
        self.held_writes.deinit(self.allocator);
        self.overlay.deinit();
        self.mirror.mirror = null;
        self.mirror.deinit();
        self.allocator.free(self.scene_file);
        self.allocator.destroy(self);
    }

    /// The session the drawer, the gizmo and a click edit; null until the
    /// copy holds the lane's world.
    pub fn session(self: *LaneEdit) ?*Session {
        return if (self.ready) self.mirror else null;
    }

    /// Once a frame: read what the worker said, take a snapshot that came,
    /// ask for the next when the world moved, send the checkpoint owed.
    pub fn tick(self: *LaneEdit, now: f64) void {
        self.readSaid();
        self.sendHeld(true);
        if (self.pending.isDue(now) and !self.held) self.flush();
        if (self.scene_asked != 0 or self.held or self.owed > 0) return;
        const behind = !self.ready or self.stale or self.worker_revision != self.loaded_revision;
        if (!behind) return;
        if (self.asked_at >= 0 and now - self.asked_at < refresh_seconds) return;
        self.askScene(now);
    }

    fn askScene(self: *LaneEdit, now: f64) void {
        const seq = self.next();
        const line = person_door.sceneLine(self.allocator, seq, self.scene_file) catch return;
        defer self.allocator.free(line);
        if (!self.workers.person(self.name.slice(), line)) return;
        self.scene_asked = seq;
        self.sent_after_ask = false;
        self.asked_at = now;
    }

    fn readSaid(self: *LaneEdit) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var said: std.ArrayList([]u8) = .empty;
        self.workers.said(arena, self.name.slice(), &said) catch return;
        for (said.items) |text| {
            const read = person_door.parseSaid(arena, text) orelse continue;
            switch (read) {
                .moved => |moved| {
                    self.worker_revision = moved.revision;
                    self.playing = moved.playing;
                },
                .reply => |reply| self.answered(arena, reply),
            }
        }
    }

    fn answered(self: *LaneEdit, arena: Allocator, reply: person_door.Reply) void {
        if (reply.seq != 0 and reply.seq == self.scene_asked) {
            self.scene_asked = 0;
            if (!reply.ok) {
                log.warn("lane '{s}': its world not copied: {s}", .{ self.name.slice(), reply.text });
                // Asked again in two seconds, not every frame.
                self.asked_at += 2;
                return;
            }
            // An edit sent after the ask is not in it: ask again rather than
            // show the person their edit undone for a frame.
            if (self.sent_after_ask) return;
            self.adopt(arena, reply.scene, reply.revision);
            return;
        }
        if (self.owed > 0) self.owed -= 1;
        if (reply.seq == self.history_seq) {
            // Undo and Redo say what moved, or why nothing did.
            self.history_seq = 0;
            self.stale = true;
            var words: [200]u8 = undefined;
            self.say(std.fmt.bufPrint(&words, "{s}: {s}", .{ self.name.slice(), reply.text }) catch reply.text);
            return;
        }
        if (!reply.ok) {
            self.stale = true;
            var buffer: [200]u8 = undefined;
            self.say(std.fmt.bufPrint(&buffer, "{s}: {s}", .{ self.name.slice(), reply.text }) catch reply.text);
        }
        for (self.made.items, 0..) |made, index| {
            if (made.seq != reply.seq) continue;
            _ = self.made.orderedRemove(index);
            defer self.allocator.free(made.list);
            if (made.list.len > 0) {
                self.followList(arena, made.list, reply.text);
                break;
            }
            if (entityIn(reply.text)) |theirs| if (theirs != made.local) {
                // The worker gave the new entity another id (its agent made
                // one meanwhile): follow it once the copy is fresh.
                if (self.selection.indexOf(made.local)) |at| self.selection.entities[at] = theirs;
                self.stale = true;
            };
            break;
        }
    }

    /// An `edit_entities` answer's spawned ids against the copy's, row by row:
    /// a selected entity the lane numbered differently (its agent made one
    /// meanwhile) follows the lane's id, and the copy is refreshed. An answer
    /// that names none (a refusal) leaves the selection; the refreshed copy
    /// drops what is not there.
    fn followList(self: *LaneEdit, arena: Allocator, ours: []const Entity, text: []const u8) void {
        const theirs = spawnedIn(arena, text) orelse {
            self.stale = true;
            return;
        };
        if (std.mem.eql(Entity, ours, theirs)) return;
        self.stale = true;
        if (theirs.len != ours.len) return;
        for (self.selection.entities[0..self.selection.len]) |*entity| {
            if (std.mem.indexOfScalar(Entity, ours, entity.*)) |row| entity.* = theirs[row];
        }
    }

    /// Take the worker's world whole (the copy's world keeps its address).
    fn adopt(self: *LaneEdit, arena: Allocator, scene_path: []const u8, revision: u64) void {
        const started = std.Io.Timestamp.now(self.io, .awake);
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, self.scene_file, arena, .limited(serialization.max_scene_bytes)) catch |err| {
            log.warn("lane '{s}': its world's copy not read: {s}", .{ self.name.slice(), @errorName(err) });
            return;
        };
        var diag: serialization.Diag = .{};
        const path = if (scene_path.len > 0) scene_path else self.mirror.project.defaultScenePath();
        Session.loadSceneText(self.mirror, path, bytes, &diag) catch |err| {
            log.warn("lane '{s}': its world's copy not loaded: {s} {s}", .{ self.name.slice(), @errorName(err), diag.message() });
            return;
        };
        self.ready = true;
        self.stale = false;
        self.loaded_revision = revision;
        if (self.worker_revision < revision) self.worker_revision = revision;
        self.selection.validate(&self.mirror.world);
        const elapsed = started.durationTo(std.Io.Timestamp.now(self.io, .awake)).toNanoseconds();
        self.adopt_us_last = @intCast(@max(@divFloor(elapsed, 1000), 0));
        self.adopt_us_max = @max(self.adopt_us_max, self.adopt_us_last);
        self.snapshots += 1;
    }

    fn next(self: *LaneEdit) u64 {
        self.seq += 1;
        return self.seq;
    }

    /// One line through the door; `answered` counts it owed.
    fn sendLine(self: *LaneEdit, line: []const u8, answered_later: bool) bool {
        if (!self.workers.person(self.name.slice(), line)) {
            self.say("the lane's worker is not running: the edit stayed in the editor's copy");
            self.stale = true;
            return false;
        }
        if (answered_later) self.owed += 1;
        if (self.scene_asked != 0) self.sent_after_ask = true;
        return true;
    }

    /// The op's MCP tool, run by the worker as the person's. Answers its seq.
    pub fn call(self: *LaneEdit, tool: []const u8, arguments_json: []const u8) ?u64 {
        const seq = self.next();
        const line = person_door.callLine(self.allocator, seq, tool, arguments_json, false) catch return null;
        defer self.allocator.free(line);
        return if (self.sendLine(line, true)) seq else null;
    }

    /// A drag's preview: run by the worker, never answered, never on a trail.
    pub fn preview(self: *LaneEdit, tool: []const u8, arguments_json: []const u8) void {
        const line = person_door.callLine(self.allocator, self.next(), tool, arguments_json, true) catch return;
        defer self.allocator.free(line);
        _ = self.sendLine(line, false);
    }

    /// **A direct edit's caption** (the drawer's, the gizmo's, the tree's):
    /// on the lane's trail now, its `edit:` checkpoint once the edits go
    /// quiet (`tick`), as on main (`preview_commands.recordDirectEditKeyed`).
    pub fn noteEdit(self: *LaneEdit, caption: []const u8, key: u64, now: f64) void {
        edit_trail_ops.recordPerson(self.mirror, .{ .caption = caption, .key = key });
        self.pending.add(caption, key, now);
    }

    /// The checkpoint owed, now (before an undo, and when the view closes).
    pub fn flush(self: *LaneEdit) void {
        var buffer: [PendingCheckpoint.caption_bytes + 32]u8 = undefined;
        const caption = self.pending.take(&buffer) orelse return;
        const line = person_door.checkpointLine(self.allocator, self.next(), caption) catch return;
        defer self.allocator.free(line);
        _ = self.sendLine(line, true);
    }

    /// Undo (or Redo) in the lane: its own last checkpoint, in its folder.
    pub fn history(self: *LaneEdit, redo: bool) void {
        self.flush();
        const line = person_door.historyLine(self.allocator, self.next(), redo) catch return;
        defer self.allocator.free(line);
        const seq = self.seq;
        if (self.sendLine(line, true)) {
            self.stale = true;
            self.history_seq = seq;
        }
    }

    /// A gizmo drag starts (`true`) or ends. While held, no snapshot replaces
    /// the copy, and each entity's newest write is sent once a frame as a
    /// preview; the release sends each as the one edit the lane keeps.
    pub fn hold(self: *LaneEdit, held: bool) void {
        if (self.held and !held) self.sendHeld(false);
        self.held = held;
    }

    fn keepHeld(self: *LaneEdit, entity: Entity, component: []const u8, fields: []const u8) void {
        for (self.held_writes.items) |*write| {
            if (write.entity != entity or !std.mem.eql(u8, write.component, component)) continue;
            const copy = self.allocator.dupe(u8, fields) catch return;
            self.allocator.free(write.fields);
            write.fields = copy;
            write.sent = false;
            return;
        }
        const component_copy = self.allocator.dupe(u8, component) catch return;
        const fields_copy = self.allocator.dupe(u8, fields) catch {
            self.allocator.free(component_copy);
            return;
        };
        self.held_writes.append(self.allocator, .{ .entity = entity, .component = component_copy, .fields = fields_copy }) catch {
            self.allocator.free(component_copy);
            self.allocator.free(fields_copy);
        };
    }

    /// The held writes to the lane: as previews (`quiet`, only the ones not
    /// sent yet), or as the edits it keeps (all, then forgotten).
    fn sendHeld(self: *LaneEdit, quiet: bool) void {
        for (self.held_writes.items) |*write| {
            if (quiet and write.sent) continue;
            var args: Args = undefined;
            args.init(self.allocator);
            args.field("entity", write.entity);
            args.field("component", write.component);
            args.raw("fields", write.fields);
            if (quiet) args.preview(self, "set_component") else _ = args.send(self, "set_component");
            write.sent = true;
        }
        if (quiet) return;
        for (self.held_writes.items) |write| {
            self.allocator.free(write.component);
            self.allocator.free(write.fields);
        }
        self.held_writes.clearRetainingCapacity();
    }

    // ─── The view: a click, the outline, the gizmo ─────────────────────────

    /// The person clicked the lane's picture at (`x`, `y`), pixels inside
    /// it: what is under it is selected, as on main (`preview_input.handleClick`):
    /// Shift adds, Ctrl toggles, nothing under it clears, a second click on
    /// the same entity opens the drawer.
    pub fn click(self: *LaneEdit, view: gizmo_mod.View, x: f32, y: f32, mod: dvui_enums.Mod, now: f64) void {
        if (!self.ready) return;
        const picked = self.pickAt(view, x, y);
        const entity = picked orelse {
            if (!mod.shift() and !shortcuts.primaryHeld(mod)) self.selection.set(null);
            self.last_click_entity = null;
            return;
        };
        if (mod.shift()) {
            self.selection.add(entity);
            self.last_click_entity = null;
            return;
        }
        if (shortcuts.primaryHeld(mod)) {
            self.selection.toggle(entity);
            self.last_click_entity = null;
            return;
        }
        const dx = x - self.last_click_x;
        const dy = y - self.last_click_y;
        const slop = inspect_drawer.double_click_slop;
        const double = self.last_click_entity != null and self.last_click_entity.? == entity and
            dx * dx + dy * dy <= slop * slop and now - self.last_click_at <= inspect_drawer.double_click_seconds;
        self.selection.set(entity);
        if (double) {
            self.open_drawer = true;
            self.last_click_entity = null;
        } else {
            self.last_click_entity = entity;
            self.last_click_at = now;
        }
        self.last_click_x = x;
        self.last_click_y = y;
    }

    /// The entity under (`x`, `y`) in the copy, seen as the lane's picture
    /// is drawn: no round trip, the main view's own hit test.
    pub fn pickAt(self: *LaneEdit, view: gizmo_mod.View, x: f32, y: f32) ?Entity {
        if (!self.ready or view.width <= 1 or view.height <= 1) return null;
        return inspect_drawer.pick(&self.mirror.world, view.ray(x, y));
    }

    /// Where the handles sit: the selection's composed centroid (as
    /// `preview_gizmo.gizmoFrame`); null with nothing to move.
    pub fn gizmoFrame(self: *LaneEdit, view: gizmo_mod.View) ?gizmo_mod.Frame {
        if (!self.ready or self.gizmo.mode == .none) return null;
        const world = &self.mirror.world;
        var total = math.vec3(0, 0, 0);
        var count: usize = 0;
        for (self.selection.slice()) |entity| {
            if (!world.hasComponent(entity, Transform)) continue;
            total += world_matrices.transformOf(world, entity).position;
            count += 1;
        }
        if (count == 0) return null;
        const origin = total / math.splat3(@as(f32, @floatFromInt(count)));
        if (self.gizmo.dragFrame()) |captured| {
            var live = captured;
            live.origin = origin;
            live.unit = view.worldPerPixel(origin);
            return live;
        }
        if (self.gizmo.space == .local or self.gizmo.mode == .scale) {
            if (self.selection.primary()) |primary| if (world.hasComponent(primary, Transform)) {
                return gizmo_mod.Frame.local(origin, world_matrices.transformOf(world, primary).rotation, view);
            };
        }
        return gizmo_mod.Frame.world(origin, view);
    }

    /// The pointer moved with no button down: which handle it is over.
    pub fn hover(self: *LaneEdit, view: gizmo_mod.View, x: f32, y: f32) void {
        const frame = self.gizmoFrame(view) orelse {
            self.gizmo.hover = null;
            return;
        };
        self.gizmo.hover = gizmo_mod.hitTest(self.gizmo.mode, frame, view, x, y);
    }

    /// A press: on a handle it starts a drag (true), anything else is the
    /// view's (an orbit, or a click).
    pub fn press(self: *LaneEdit, view: gizmo_mod.View, x: f32, y: f32) bool {
        const frame = self.gizmoFrame(view) orelse return false;
        self.gizmo.snap = editor_settings.snapOf(self.mirror.project.manifest().editor);
        if (!self.gizmo.beginDrag(frame, view, x, y)) return false;
        const world = &self.mirror.world;
        self.drag_count = 0;
        self.drag_delta = null;
        for (self.selection.slice()) |entity| {
            if (self.drag_count == max_drag) break;
            if (!world.hasComponent(entity, Transform)) continue;
            self.drag_entities[self.drag_count] = entity;
            self.drag_start[self.drag_count] = world_matrices.transformOf(world, entity);
            self.drag_count += 1;
        }
        self.hold(true);
        return true;
    }

    /// A drag's move: the copy moves now, the lane once a frame (`tick`).
    pub fn dragTo(self: *LaneEdit, view: gizmo_mod.View, x: f32, y: f32, snapping: bool) void {
        const delta = self.gizmo.dragDelta(view, x, y, snapping) orelse return;
        const frame = self.gizmo.dragFrame() orelse return;
        self.drag_delta = delta;
        preview_pane.applyDragToWorld(self.mirror, self.drag_entities[0..self.drag_count], self.drag_start[0..self.drag_count], frame, delta, null);
    }

    /// The release: one edit per entity moved, one entry on the lane's trail
    /// (one entity's position or scale, as on main), one caption.
    pub fn release(self: *LaneEdit, now: f64) void {
        defer {
            self.gizmo.endDrag();
            self.drag_count = 0;
            self.drag_delta = null;
        }
        const delta = self.drag_delta orelse return self.hold(false);
        self.hold(false);
        if (delta.isIdentity()) return;
        var buffer: [PendingCheckpoint.caption_bytes]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        const world = &self.mirror.world;
        const name = if (self.selection.primary()) |entity| world.getName(entity) orelse "" else "";
        gizmo_mod.writeCaption(&writer, delta, name, self.drag_count) catch {};
        const caption = writer.buffered();
        if (caption.len == 0) return;
        if (self.drag_count == 1) self.noteDragOnTrail(delta);
        self.noteEdit(caption, 0, now);
    }

    /// Esc during a drag: every entity back where it was, on the copy and
    /// in the lane.
    pub fn cancel(self: *LaneEdit) void {
        if (self.gizmo.drag == null) return;
        const all: preview_pane.Lanes = .{ .position = true, .rotation = true, .scale = true };
        for (self.drag_entities[0..self.drag_count], self.drag_start[0..self.drag_count]) |entity, start| {
            const local = world_matrices.localOf(&self.mirror.world, entity, start);
            preview_pane.writeTransformTo(self.mirror, entity, local, all, null);
        }
        self.hold(false);
        self.gizmo.endDrag();
        self.drag_count = 0;
        self.drag_delta = null;
    }

    /// Whether a gizmo drag is under way.
    pub fn dragging(self: *const LaneEdit) bool {
        return self.gizmo.drag != null;
    }

    fn noteDragOnTrail(self: *LaneEdit, delta: gizmo_mod.Delta) void {
        const world = &self.mirror.world;
        const entity = self.drag_entities[0];
        const field: []const u8 = switch (delta) {
            .translate => "position",
            .scale => "scale",
            .rotate => return,
        };
        const now = world.getComponent(entity, Transform) orelse return;
        const before = world_matrices.localOf(world, entity, self.drag_start[0]);
        const was = if (delta == .translate) before.position else before.scale;
        const is = if (delta == .translate) now.position else now.scale;
        var was_text: [64]u8 = undefined;
        var is_text: [64]u8 = undefined;
        edit_trail_ops.recordPerson(self.mirror, .{
            .entity = entity,
            .name = world.getName(entity) orelse "",
            .component = "Transform",
            .field = field,
            .old = edit_trail.formatVec3(&was_text, was[0], was[1], was[2]),
            .new = edit_trail.formatVec3(&is_text, is[0], is[1], is[2]),
        });
    }

    /// The selection's outline and the handles, over the lane's picture
    /// (`rect`, physical): the main view's look, drawn in 2-D because the
    /// picture is the worker's.
    pub fn drawOver(self: *LaneEdit, view: gizmo_mod.View, rect: dvui.Rect.Physical) void {
        if (!self.ready or rect.w <= 1 or rect.h <= 1) return;
        const outer_clip = dvui.clip(rect);
        defer dvui.clipSet(outer_clip);
        const primary = self.selection.primary();
        const accent = ds.tokens.current.accent;
        for (self.selection.slice()) |entity| {
            const box = inspect_drawer.projectEntity(&self.mirror.world, entity, view.view, view.proj, rect.w, rect.h) orelse continue;
            const outline: dvui.Rect.Physical = .{ .x = rect.x + box.x, .y = rect.y + box.y, .w = box.w, .h = box.h };
            const is_primary = primary != null and primary.? == entity;
            outline.stroke(dvui.CornerRect.Physical.round(4), .{
                .thickness = if (is_primary) 2 else 1,
                .color = .{ .color = if (is_primary) accent else theme_dvui.overlayAccent(0.55) },
                .closed = true,
            });
        }
        const frame = self.gizmoFrame(view) orelse return;
        self.overlay.reset();
        const active = if (self.gizmo.drag) |drag| drag.handle else null;
        gizmo_mod.build(&self.overlay, self.gizmo.mode, frame, view, self.gizmo.hover, active) catch return;
        drawBatch(&self.overlay, view, rect);
    }

    fn say(self: *LaneEdit, text: []const u8) void {
        self.notice.set(text);
        self.notice_fresh = true;
    }

    /// What the status strip says once: a refusal, an undo's words.
    pub fn takeNotice(self: *LaneEdit) ?[]const u8 {
        if (!self.notice_fresh) return null;
        self.notice_fresh = false;
        return self.notice.slice();
    }

    /// Whether everything sent has been answered and the copy is fresh: what
    /// a test waits for.
    pub fn settled(self: *const LaneEdit) bool {
        return self.ready and self.owed == 0 and self.scene_asked == 0 and !self.stale and
            self.worker_revision == self.loaded_revision and !self.pending.isPending();
    }
};

/// The matrices a lane's picture is drawn with: its worker draws from the
/// pose its view sends (`headless.poseCamera`), at the picture's aspect.
/// `scale` is the display's (physical pixels per logical one).
pub fn viewOf(pose: api.CameraPose, width: f32, height: f32, scale: f32) gizmo_mod.View {
    var source = headless.poseCamera(pose);
    const camera = source.camera();
    return .{
        .view = camera.viewMatrix(),
        .proj = camera.projectionMatrix(width / @max(height, 1)),
        .width = width,
        .height = height,
        .scale = if (scale > 0) scale else 1,
    };
}

/// The handles' triangles, projected onto the picture and drawn by dvui; a
/// triangle with a corner behind the camera is left out.
fn drawBatch(batch: *const OverlayBatch, view: gizmo_mod.View, rect: dvui.Rect.Physical) void {
    const triangles = batch.triangles.items;
    if (triangles.len < 3) return;
    const count = triangles.len - triangles.len % 3;
    var builder = dvui.Triangles.Builder.init(dvui.currentWindow().arena(), count, count) catch return;
    var index: usize = 0;
    var kept: u16 = 0;
    while (index + 3 <= count) : (index += 3) {
        var points: [3]gizmo_mod.ScreenPoint = undefined;
        var whole = true;
        for (0..3) |corner| {
            const at = triangles[index + corner].position;
            points[corner] = view.project(math.vec3(at[0], at[1], at[2])) orelse {
                whole = false;
                break;
            };
        }
        if (!whole or kept > std.math.maxInt(u16) - 3) continue;
        for (0..3) |corner| {
            const colour = triangles[index + corner].color;
            builder.appendVertex(.{
                .pos = .{ .x = rect.x + points[corner].x, .y = rect.y + points[corner].y },
                .col = premultiplied(colour),
            });
        }
        builder.appendTriangles(&.{ kept, kept + 1, kept + 2 });
        kept += 3;
    }
    if (kept == 0) return;
    const built = builder.build_unowned();
    dvui.renderTriangles(built, null) catch {};
}

fn premultiplied(colour: [4]f32) dvui.Color.PMA {
    const alpha = std.math.clamp(colour[3], 0, 1);
    const channel = struct {
        fn of(value: f32, a: f32) u8 {
            return @intFromFloat(std.math.clamp(value * a, 0, 1) * 255 + 0.5);
        }
    }.of;
    return .{ .r = channel(colour[0], alpha), .g = channel(colour[1], alpha), .b = channel(colour[2], alpha), .a = channel(1, alpha) };
}

/// The id in a spawn's answer (`{"entity":N,…}`), or a duplicate's first.
/// The ids an `edit_entities` answer says its spawn rows made, in row order
/// ("spawned 5 (7-5, 41, 42)": 7, 6, 5, 41, 42; `EditedEntities.writeIds`), or
/// null when it names none or does not read as such a list.
fn spawnedIn(arena: Allocator, text: []const u8) ?[]Entity {
    const at = std.mem.indexOf(u8, text, "spawned ") orelse return null;
    const open = std.mem.indexOfScalarPos(u8, text, at, '(') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, text, open, ')') orelse return null;
    var ids: std.ArrayList(Entity) = .empty;
    var items = std.mem.splitSequence(u8, text[open + 1 .. close], ", ");
    while (items.next()) |item| {
        const dash = std.mem.indexOfScalar(u8, item, '-');
        const first = std.fmt.parseInt(Entity, item[0 .. dash orelse item.len], 10) catch return null;
        const last = if (dash) |split| std.fmt.parseInt(Entity, item[split + 1 ..], 10) catch return null else first;
        const count = @as(usize, if (last >= first) last - first else first - last) + 1;
        if (ids.items.len + count > api.max_edit_rows) return null;
        ids.ensureUnusedCapacity(arena, count) catch return null;
        var step: usize = 0;
        while (step < count) : (step += 1) {
            const offset: Entity = @intCast(step);
            ids.appendAssumeCapacity(if (last >= first) first + offset else first - offset);
        }
    }
    return ids.items;
}

fn entityIn(text: []const u8) ?Entity {
    const key = std.mem.indexOf(u8, text, "\"entity\":") orelse std.mem.indexOf(u8, text, "[") orelse return null;
    var start = key;
    while (start < text.len and !std.ascii.isDigit(text[start])) start += 1;
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == start) return null;
    return std.fmt.parseInt(Entity, text[start..end], 10) catch null;
}

// ─── The copy's table: each edit on the copy, then to the lane ─────────────

fn editOf(ctx: *anyopaque) *LaneEdit {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return @ptrCast(@alignCast(session.mirror.?.ctx));
}

fn trailHook(ctx: *anyopaque, edit: edit_trail.PersonEdit) void {
    const self: *LaneEdit = @ptrCast(@alignCast(ctx));
    const line = person_door.trailLine(self.allocator, self.next(), edit) catch return;
    defer self.allocator.free(line);
    _ = self.sendLine(line, true);
}

const direct = Session.direct_vtable;

pub const mirror_vtable: api.Ops.VTable = blk: {
    var table = direct.*;
    table.setComponent = setComponent;
    table.removeComponent = removeComponent;
    table.rename = rename;
    table.destroy = destroy;
    table.spawn = spawn;
    table.editEntities = editEntities;
    table.reparent = reparent;
    table.duplicate = duplicate;
    table.select = select;
    table.checkpoint = checkpoint;
    table.saveScene = saveScene;
    break :blk table;
};

/// Arguments written into a fixed buffer; an edit too big for it is sent
/// from the heap.
const Args = struct {
    out: Writer.Allocating,
    json: Stringify,

    fn init(self: *Args, allocator: Allocator) void {
        self.out = .init(allocator);
        self.json = .{ .writer = &self.out.writer };
        self.json.beginObject() catch {};
    }
    fn field(self: *Args, name: []const u8, value: anytype) void {
        self.json.objectField(name) catch {};
        self.json.write(value) catch {};
    }
    fn raw(self: *Args, name: []const u8, json_text: []const u8) void {
        self.json.objectField(name) catch {};
        self.json.print("{s}", .{json_text}) catch {};
    }
    fn send(self: *Args, edit: *LaneEdit, tool: []const u8) ?u64 {
        defer self.out.deinit();
        self.json.endObject() catch return null;
        return edit.call(tool, self.out.written());
    }
    fn preview(self: *Args, edit: *LaneEdit, tool: []const u8) void {
        defer self.out.deinit();
        self.json.endObject() catch return;
        edit.preview(tool, self.out.written());
    }
};

fn setComponent(ctx: *anyopaque, request: api.SetComponentRequest) api.Error!void {
    try direct.setComponent(ctx, request);
    const edit = editOf(ctx);
    // A drag's write: the newest per entity, sent once a frame (`hold`).
    if (edit.held) return edit.keepHeld(request.entity, request.component, request.fields_json);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("entity", request.entity);
    args.field("component", request.component);
    args.raw("fields", request.fields_json);
    _ = args.send(edit, "set_component");
}

fn removeComponent(ctx: *anyopaque, entity: Entity, component: []const u8) api.Error!void {
    try direct.removeComponent(ctx, entity, component);
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("entity", entity);
    args.field("component", component);
    _ = args.send(edit, "remove_component");
}

fn rename(ctx: *anyopaque, entity: Entity, name: []const u8) api.Error!void {
    try direct.rename(ctx, entity, name);
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("entity", entity);
    args.field("name", name);
    _ = args.send(edit, "rename");
}

fn destroy(ctx: *anyopaque, entity: Entity) api.Error!void {
    try direct.destroy(ctx, entity);
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("entity", entity);
    _ = args.send(edit, "destroy");
}

fn spawn(ctx: *anyopaque, request: api.SpawnRequest) api.Error!Entity {
    const entity = try direct.spawn(ctx, request);
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("name", request.name);
    args.raw("components", if (request.components_json.len == 0) "{}" else request.components_json);
    if (request.parent) |parent| args.field("parent", parent);
    if (args.send(edit, "spawn")) |seq| edit.made.append(edit.allocator, .{ .seq = seq, .local = entity }) catch {};
    return entity;
}

/// A list of edits: on the copy at once, then to the lane as the same list in
/// one `edit_entities` call (one line, all or nothing there too). A refused
/// list changed nothing on the copy and is not sent. The ids its spawn rows
/// made on the copy are kept, as a single `spawn`'s is, until the lane answers
/// with its own: a selected one the lane numbered differently follows it.
fn editEntities(ctx: *anyopaque, allocator: Allocator, request: api.EditEntitiesRequest) api.Error!api.EditedEntities {
    const result = try direct.editEntities(ctx, allocator, request);
    if (result.refused.len > 0) return result;
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.raw("edits", request.edits_json);
    const seq = args.send(edit, "edit_entities") orelse return result;
    if (result.spawned.len > 0) {
        const list = edit.allocator.dupe(Entity, result.spawned) catch return result;
        edit.made.append(edit.allocator, .{ .seq = seq, .local = list[0], .list = list }) catch edit.allocator.free(list);
    }
    return result;
}

fn reparent(ctx: *anyopaque, request: api.ReparentRequest) api.Error!void {
    try direct.reparent(ctx, request);
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("entity", request.entity);
    if (request.parent) |parent| args.field("parent", parent);
    args.field("keep_world", request.keep_world);
    if (request.index) |index| args.field("index", index);
    _ = args.send(edit, "reparent");
}

fn duplicate(ctx: *anyopaque, allocator: Allocator, entities: []const Entity) api.Error![]Entity {
    const made = try direct.duplicate(ctx, allocator, entities);
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("entities", entities);
    if (args.send(edit, "duplicate")) |seq| if (made.len > 0) {
        edit.made.append(edit.allocator, .{ .seq = seq, .local = made[0] }) catch {};
    };
    return made;
}

fn select(ctx: *anyopaque, request: api.SelectRequest) api.Error!void {
    try direct.select(ctx, request);
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("entities", request.entities);
    if (request.primary) |primary| args.field("primary", primary);
    _ = args.send(edit, "select");
}

/// Never on the copy (it writes nothing): the lane's worker checkpoints.
fn checkpoint(ctx: *anyopaque, allocator: Allocator, request: api.CheckpointRequest) api.Error!api.CheckpointResult {
    const edit = editOf(ctx);
    const line = person_door.checkpointLine(edit.allocator, edit.next(), request.summary) catch return error.OutOfMemory;
    defer edit.allocator.free(line);
    _ = edit.sendLine(line, true);
    return .{ .commit = try allocator.dupe(u8, ""), .files_changed = 0 };
}

/// Never on the copy: the lane's worker saves its own scene.
fn saveScene(ctx: *anyopaque, path: []const u8) api.Error!void {
    const edit = editOf(ctx);
    var args: Args = undefined;
    args.init(edit.allocator);
    args.field("path", path);
    _ = args.send(edit, "save_scene");
}

test {
    _ = @import("lane_views_edit_tests.zig");
    _ = @import("lane_views_edit_ui_tests.zig");
}
