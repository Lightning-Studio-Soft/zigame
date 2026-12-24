//! `zigame check` for time lines, conversations and quests (docs/STORY.md →
//! "Checking"). Three passes over a project:
//!
//!   - **every file** in `timelines/`, `talks/` and `quests/` reads, and a
//!     conversation gets through: no line that is never come to, no way in with
//!     no way out;
//!   - **every scene**: what it plays, from its components, its reaction rows and
//!     what those files start in turn, is there, and everything they name is asked
//!     of that scene (`story_names_check.zig`);
//!   - **what no scene plays**, once every scene was seen: whoever comes from a prefab
//!     may, or a script, so its names are asked of the start scene, and are warnings.
//!
//! A scene that is open is looked at as it is there, saved or not (`Check.open`).
//!
//! What the words say in `strings.json` is judged beside the screens' own
//! (`checkKeys`, from `ui_validate.zig`), which know the table.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const field_access = @import("../ecs/field_access.zig");
const prefab = @import("../scene/prefab.zig");
const scene_set = @import("../scene/scene_set.zig");
const serialization = @import("../scene/serialization.zig");
const project_mod = @import("project.zig");
const scene_files = @import("scene_files.zig");
const story_files = @import("story_files.zig");
const names_check = @import("story_names_check.zig");
const labelOf = @import("layer_check.zig").labelOf;
const Nearest = @import("../util/nearest_name.zig").Nearest;
const by_name = @import("../story/by_name.zig");
const Deeds = @import("../story/deed.zig").Deeds;
const quest_control = @import("../story/quest_control.zig");
const quest_file = @import("../story/quest_file.zig");
const talk_control = @import("../story/talk_control.zig");
const talk_file = @import("../story/talk_file.zig");
const timeline_control = @import("../story/timeline_control.zig");
const timeline_file = @import("../story/timeline_file.zig");
const timeline_plan = @import("../story/timeline_plan.zig");
const strings_mod = @import("../ui/strings.zig");
const language_rules = @import("ui_validate_languages.zig");
const Languages = @import("../ui/languages.zig").Languages;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Project = project_mod.Project;
const Script = talk_file.Script;
const Judge = names_check.Judge;
const Oom = error{OutOfMemory};

/// One thing that is wrong.
pub const Finding = names_check.Finding;

/// The kinds of story file something can name.
pub const Kind = story_files.Kind;

/// A scene that is open: its file, and what is in it now.
pub const Open = struct { rel: []const u8, world: *const World };

/// Whether `name` is nobody's: no entity is called that, and the project has no
/// such file. An empty name is the one on the entity that names it.
pub fn isUnknown(world: *const World, project: ?*const Project, kind: Kind, name: []const u8) bool {
    if (name.len == 0) return false;
    return switch (kind) {
        .timeline => isUnknownTo(timeline_control, world, project, name),
        .talk => isUnknownTo(talk_control, world, project, name),
        .quest => blk: {
            const files = project orelse break :blk false;
            var buffer: [quest_control.path_capacity]u8 = undefined;
            break :blk if (quest_control.pathOf(&buffer, quest_control.nameOf(name))) |path| !files.exists(path) else true;
        },
    };
}

fn isUnknownTo(comptime control: type, world: *const World, project: ?*const Project, name: []const u8) bool {
    if (control.find(world, name) != null) return false;
    const files = project orelse return false;
    var buffer: [by_name.path_capacity]u8 = undefined;
    return if (control.pathOf(&buffer, name)) |path| !files.exists(path) else true;
}

/// One run of the check: the story files, each read once, and what the scenes
/// seen so far do with them. Every `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub const Check = struct {
    allocator: Allocator,
    project: *const Project,
    registry: *const ComponentRegistry,
    files: story_files.Files,
    /// The scenes that are open, which count as they are and not as their files have them.
    open: []const Open = &.{},
    /// The start scene's file, once it was asked for: null when it does not load.
    start: ?World = null,
    is_start_read: bool = false,
    /// The quests some scene lists, or something starts.
    started: std.StringHashMapUnmanaged(void) = .empty,
    /// The files something plays, as `Walk.keyOf` has them.
    played: std.StringHashMapUnmanaged(By) = .empty,
    /// How many scenes the project has, and how many of them loaded and were
    /// looked at: with one missing, nobody can say a quest is in no list.
    scenes: usize = 0,
    judged: usize = 0,

    /// Who plays a file: something in a scene, or only a prefab, or another file that no
    /// scene plays.
    const By = enum { scene, file };

    pub fn init(allocator: Allocator, project: *const Project, registry: *const ComponentRegistry) Check {
        return .{ .allocator = allocator, .project = project, .registry = registry, .files = .init(allocator, project) };
    }

    pub fn deinit(self: *Check) void {
        if (self.start) |*world| world.deinit();
        self.files.deinit();
    }

    // ─── Every file ──────────────────────────────────────────────────────────

    /// Read everything in the three folders.
    pub fn checkFiles(self: *Check, collector: anytype) Oom!void {
        for (try self.files.list(.timeline)) |path| {
            const held = try self.files.plan(path);
            if (held.why.len > 0) try collector.add(.err, path, null, "{s}", .{held.why});
            const file = (try self.files.timeline(path)).file orelse continue;
            const plan = held.file orelse continue;
            if (isOverAtOnce(file, plan)) try collector.add(.warn, path, null, "{s}", .{over_at_once});
        }
        for (try self.files.list(.talk)) |path| {
            const held = try self.files.talk(path);
            if (held.why.len > 0) try collector.add(.err, path, null, "{s}", .{held.why});
            if (held.file) |script| try checkWays(self.files.arena_state.allocator(), collector, path, script);
        }
        for (try self.files.list(.quest)) |path| {
            const held = try self.files.questAt(path);
            if (held.why.len > 0) try collector.add(.err, path, null, "{s}", .{held.why});
            const name = quest_control.nameOf(path);
            if (name.len > components.quests_mod.max_name_len) {
                try collector.add(.err, path, null, "a quest's name has at most {d} letters, and \"{s}\" has {d}", .{ components.quests_mod.max_name_len, name, name.len });
            } else for (name) |byte| {
                if (std.ascii.isAlphanumeric(byte) or byte == '_') continue;
                try collector.add(.warn, path, null, "no condition can ask about \"{s}\" (quest.<name>): call it with letters, digits and _ alone", .{name});
                break;
            }
        }
    }

    // ─── Every scene ─────────────────────────────────────────────────────────

    /// What the scene in `rel` plays. `is_level` when the start scene is there
    /// with it.
    pub fn checkScene(self: *Check, collector: anytype, world: *const World, rel: []const u8, is_level: bool) Oom!void {
        self.judged += 1;
        var walk: Walk = .{ .check = self, .world = world, .rel = rel };
        try walk.addComponents(collector);
        try walk.addRows();
        if (walk.queue.items.len == 0) return;
        var library = prefab.Library.init(self.allocator, self.registry, projectReader(self.project));
        defer library.deinit();
        var judge: Judge = .{
            .arena = self.files.arena_state.allocator(),
            .files = &self.files,
            .registry = self.registry,
            .library = &library,
            .world = world,
            .scene = rel,
            .under = if (is_level) try self.startScene(&library) else null,
        };
        defer judge.deinit();
        try walk.judgeAll(&judge);
        for (judge.findings.items) |*finding| try collector.add(finding.severity, finding.path, null, "{s}", .{finding.message});
    }

    /// Who plays a file, now that `by` comes to it.
    fn notePlayed(self: *Check, key: []const u8, by: By) Oom!By {
        const entry = try self.played.getOrPut(self.files.arena_state.allocator(), key);
        if (!entry.found_existing) entry.value_ptr.* = by;
        return entry.value_ptr.*;
    }

    /// Where a time line's people are looked for: in a world that is open, in the text
    /// a running game began with, or in the scene's file.
    pub const Among = union(enum) { world: *const World, text: []const u8, file };

    /// What is wrong with the time line at `path` and with all it starts, for whoever
    /// just read or changed it (`ops/timeline_ops.zig`): everything they name is asked
    /// of the scene in `rel`, as `among` has it. Nothing for a time line or a scene
    /// that does not read. Lives as long as the check.
    pub fn judgeTimeline(self: *Check, among: Among, rel: []const u8, path: []const u8) Oom![]const Finding {
        const plan = (try self.files.plan(path)).file orelse return &.{};
        var library = prefab.Library.init(self.allocator, self.registry, projectReader(self.project));
        defer library.deinit();
        var loaded: ?World = switch (among) {
            .world => null,
            .text => |text| try self.readWorld(&library, text),
            .file => try self.readScene(&library, rel),
        };
        defer if (loaded) |*world| world.deinit();
        const world = if (among == .world) among.world else if (loaded) |*world| world else return &.{};
        var judge: Judge = .{
            .arena = self.files.arena_state.allocator(),
            .files = &self.files,
            .registry = self.registry,
            .library = &library,
            .world = world,
            .scene = rel,
        };
        defer judge.deinit();
        var walk: Walk = .{ .check = self, .world = world, .rel = rel };
        try walk.push(.timeline, path, timeline_control.find(world, path) orelse world_mod.null_entity);
        try walk.judgeAll(&judge);
        // `checkFiles` says these two of every file there is.
        if (isOverAtOnce((try self.files.timeline(path)).file.?, plan)) {
            try judge.findings.append(judge.arena, .{ .severity = .warn, .path = path, .message = over_at_once });
        }
        for (walk.queue.items) |*item| {
            const file, const why = switch (item.kind) {
                .timeline => .{ item.path, (try self.files.plan(item.path)).why },
                .talk => .{ item.path, (try self.files.talk(item.path)).why },
                .quest => .{ try std.mem.concat(judge.arena, u8, &.{ quest_file.folder, "/", item.path, quest_file.extension }), (try self.files.quest(item.path)).why },
            };
            if (why.len == 0) continue;
            try judge.findings.append(judge.arena, .{ .severity = .err, .path = file, .message = try std.mem.concat(judge.arena, u8, &.{ "does not read: ", why }) });
        }
        return judge.findings.items;
    }

    const over_at_once = "it is over as soon as it starts: nothing in it says how long it is (length, or a for on a row)";

    fn isOverAtOnce(file: *const timeline_file.File, plan: *const timeline_plan.Plan) bool {
        return plan.length == 0 and file.shots.len + file.clips.len + file.timelines.len > 0;
    }

    /// The start scene, or null when it does not load (told where it is checked).
    fn startScene(self: *Check, library: *prefab.Library) Oom!?*const World {
        const rel = self.project.manifest().default_scene;
        if (self.openAt(rel)) |world| return world;
        if (!self.is_start_read) {
            self.start = try self.readScene(library, rel);
            self.is_start_read = true;
        }
        return if (self.start) |*world| world else null;
    }

    /// The scene in `rel` as it is open, or null when it is not.
    pub fn openAt(self: *const Check, rel: []const u8) ?*const World {
        for (self.open) |*scene| if (scene_set.samePath(scene.rel, rel)) return scene.world;
        return null;
    }

    fn readScene(self: *Check, library: *prefab.Library, rel: []const u8) Oom!?World {
        const bytes = self.project.readFile(self.allocator, rel, serialization.max_scene_bytes) catch return null;
        defer self.allocator.free(bytes);
        return self.readWorld(library, bytes);
    }

    fn readWorld(self: *Check, library: *prefab.Library, bytes: []const u8) Oom!?World {
        var world = World.init(self.allocator);
        errdefer world.deinit();
        var diag = serialization.Diag{};
        prefab.loadText(library, &world, bytes, &diag, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                world.deinit();
                return null;
            },
        };
        return world;
    }

    fn noteStarted(self: *Check, name: []const u8) Oom!void {
        const arena = self.files.arena_state.allocator();
        if (!self.started.contains(name)) try self.started.put(arena, try arena.dupe(u8, name), {});
    }

    // ─── Once every scene was seen ───────────────────────────────────────────

    /// What nothing in a scene plays. Whoever comes from a prefab may, and so may a script
    /// (`zigame.timeline.play`), which no check reads: the names in it are asked of the
    /// start scene, and are warnings, for it may be played in another.
    pub fn checkUnused(self: *Check, collector: anytype) Oom!void {
        if (self.judged < self.scenes) return;
        for (std.enums.values(Kind)) |kind| {
            if ((try self.files.list(kind)).len > 0) break;
        } else return;
        const arena = self.files.arena_state.allocator();
        const rel = self.project.manifest().default_scene;
        var library = prefab.Library.init(self.allocator, self.registry, projectReader(self.project));
        defer library.deinit();
        const world = try self.startScene(&library) orelse return self.checkWaiting(collector);
        var judge: Judge = .{
            .arena = arena,
            .files = &self.files,
            .registry = self.registry,
            .library = &library,
            .world = world,
            .scene = rel,
            .under = world,
        };
        defer judge.deinit();
        for (try scene_files.listFiles(arena, self.project, prefab.folder, ".json")) |path| try self.checkPrefab(collector, &judge, path);
        judge.world = world;
        judge.under = null;
        // Where they lead comes first: a time line inside another is looked at with
        // whoever that one brings, and a quest a conversation starts waits for nobody.
        var ahead: Walk = .{ .check = self, .world = world, .rel = rel, .by = .file };
        for (std.enums.values(Kind)) |kind| for (try self.files.list(kind)) |path| {
            const is_read = switch (kind) {
                .timeline => (try self.files.plan(path)).file != null,
                .talk => (try self.files.talk(path)).file != null,
                .quest => (try self.files.quest(quest_control.nameOf(path))).file != null,
            };
            const name = if (kind == .quest) quest_control.nameOf(path) else path;
            if (is_read and !self.played.contains(try ahead.keyOf(kind, name))) try ahead.add(kind, name, world_mod.null_entity);
        };
        const alone = ahead.queue.items.len;
        try ahead.judgeAll(null);
        try self.checkWaiting(collector);

        var walk: Walk = .{ .check = self, .world = world, .rel = rel, .by = .file };
        for (ahead.queue.items[0..alone]) |*item| {
            if (self.played.contains(try walk.keyOf(item.kind, item.path))) continue;
            try walk.add(item.kind, item.path, item.owner);
            try walk.judgeAll(&judge);
            var buffer: [quest_control.path_capacity]u8 = undefined;
            const path = if (item.kind == .quest) quest_control.pathOf(&buffer, item.path).? else item.path;
            // One that waits is told already.
            if (item.kind == .quest and waits((try self.files.quest(item.path)).file.?)) continue;
            try collector.add(.warn, path, null, "nothing in a scene {s} this; its names were held against {s}", .{ if (item.kind == .quest) "starts" else "plays", rel });
        }
        // Those that only start each other.
        for (ahead.queue.items) |*item| try walk.add(item.kind, item.path, item.owner);
        try walk.judgeAll(&judge);
        var told: std.StringHashMapUnmanaged(void) = .empty;
        for (judge.findings.items) |*finding| {
            // Two prefabs that play the same file.
            const words = try std.mem.concat(arena, u8, &.{ finding.path, "\x00", finding.message });
            if ((try told.getOrPut(arena, words)).found_existing) continue;
            try collector.add(.warn, finding.path, null, "{s}", .{finding.message});
        }
    }

    /// What whoever comes from the prefab at `path` plays. The names are looked for in the
    /// prefab, then in the start scene, which `judge` has.
    fn checkPrefab(self: *Check, collector: anytype, judge: *Judge, path: []const u8) Oom!void {
        var diag = serialization.Diag{};
        // One that does not load is told where the prefabs are checked.
        const base = judge.library.base(path, &diag) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
        var walk: Walk = .{ .check = self, .world = &base.world, .rel = path, .by = .file };
        try walk.addComponents(collector);
        try walk.addRows();
        judge.world = &base.world;
        try walk.judgeAll(judge);
    }

    /// Whether a quest starts by itself.
    fn waits(plan: *const quest_file.Plan) bool {
        return !plan.file.on.isEmpty() or !plan.file.when.isEmpty();
    }

    /// The quests that wait for something to start by themselves, in no scene's list.
    fn checkWaiting(self: *Check, collector: anytype) Oom!void {
        for (try self.files.list(.quest)) |path| {
            const plan = (try self.files.questAt(path)).file orelse continue;
            if (!waits(plan) or self.started.contains(quest_control.nameOf(path))) continue;
            try collector.add(.warn, path, null, "it starts by itself ({s}), once a scene's Quests lists it, and none does", .{if (plan.file.on.isEmpty()) "when" else "on"});
        }
    }
};

/// Everything one scene can play: what it names, and what that starts in turn.
const Walk = struct {
    check: *Check,
    world: *const World,
    rel: []const u8,
    by: Check.By = .scene,
    queue: std.ArrayList(Item) = .empty,
    /// How many of them were looked at.
    done: usize = 0,
    /// The files in the queue, so each is looked at once.
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// `path` is a quest's name for a quest.
    const Item = struct { kind: Kind, path: []const u8, owner: Entity };

    fn arena(self: *Walk) Allocator {
        return self.check.files.arena_state.allocator();
    }

    fn keyOf(self: *Walk, kind: Kind, path: []const u8) Oom![]const u8 {
        return std.fmt.allocPrint(self.arena(), "{s}:{s}", .{ @tagName(kind), path });
    }

    /// One more file to look at, played by `owner`.
    fn push(self: *Walk, kind: Kind, path: []const u8, owner: Entity) Oom!void {
        if (self.done > 0) {
            // A quest that starts itself again is not started by another.
            const now = &self.queue.items[self.done - 1];
            if (now.kind == kind and std.mem.eql(u8, now.path, path)) return;
        }
        // What a scene plays was looked at there.
        const by = try self.check.notePlayed(try self.keyOf(kind, path), self.by);
        if (by == self.by) try self.add(kind, path, owner);
    }

    /// The same for one that nobody may play.
    fn add(self: *Walk, kind: Kind, path: []const u8, owner: Entity) Oom!void {
        if ((try self.seen.getOrPut(self.arena(), try self.keyOf(kind, path))).found_existing) return;
        try self.queue.append(self.arena(), .{ .kind = kind, .path = try self.arena().dupe(u8, path), .owner = owner });
    }

    /// The one something starts by its name: an entity's own, or a file's.
    fn pushNamed(self: *Walk, kind: Kind, name: []const u8) Oom!void {
        if (name.len == 0) return;
        switch (kind) {
            .timeline => try self.pushFound(timeline_control, components.Timeline, kind, name),
            .talk => try self.pushFound(talk_control, components.Talk, kind, name),
            .quest => {
                const quest = quest_control.nameOf(name);
                try self.check.noteStarted(quest);
                try self.push(kind, quest, world_mod.null_entity);
            },
        }
    }

    fn pushFound(self: *Walk, comptime control: type, comptime Component: type, kind: Kind, name: []const u8) Oom!void {
        // Whoever has it was put in the queue with the components.
        if (control.find(self.world, name)) |entity| {
            if (self.world.getComponent(entity, Component)) |holder| return self.push(kind, holder.getFile(), entity);
        }
        var buffer: [by_name.path_capacity]u8 = undefined;
        try self.push(kind, control.pathOf(&buffer, name) orelse return, world_mod.null_entity);
    }

    fn pushDeeds(self: *Walk, deeds: *const Deeds) Oom!void {
        for (deeds.list) |*deed| switch (deed.*) {
            .play => |name| try self.pushNamed(.timeline, name),
            .start => |name| try self.pushNamed(.quest, name),
            else => {},
        };
    }

    // ─── Where it begins ─────────────────────────────────────────────────────

    fn addComponents(self: *Walk, collector: anytype) Oom!void {
        try self.addHolders(collector, components.Timeline, .timeline, "Timeline");
        try self.addHolders(collector, components.Talk, .talk, "Talk");
        const lists = self.world.entitiesWith(components.Quests);
        if (lists.len == 0) return;
        var buffer: [96]u8 = undefined;
        const owner = components.quests_mod.owner(self.world).?;
        const label = labelOf(self.world, owner, &buffer);
        if (lists.len > 1) try collector.add(.err, self.rel, null, "this scene has {d} Quests components; a game has one (the first, {s}, is the one everything reads)", .{ lists.len, label });
        const quests = components.quests_mod.table(self.world).?;
        for (quests.all(), 1..) |*row, number| {
            const name = row.getName();
            if (name.len == 0) {
                try collector.add(.warn, self.rel, null, "{s}: Quests row {d} names no quest", .{ label, number });
                continue;
            }
            try self.pushNamed(.quest, name);
            const held = try self.check.files.quest(name);
            if (!held.missing) continue;
            try collector.add(.err, self.rel, null, "{s}: Quests row {d} is \"{s}\", and there is no {s}/{s}{s}{s}", .{ label, number, name, quest_file.folder, name, quest_file.extension, try self.nearestFile(.quest, name) });
        }
        const tracked = quests.getTracked();
        if (tracked.len > 0 and quests.find(tracked) == null) {
            try collector.add(.warn, self.rel, null, "{s}: Quests.tracked is \"{s}\", which is not in its list", .{ label, tracked });
        }
    }

    fn addHolders(self: *Walk, collector: anytype, comptime Component: type, kind: Kind, comptime called: []const u8) Oom!void {
        for (self.world.entitiesWith(Component)) |entity| {
            const holder = self.world.getComponent(entity, Component) orelse continue;
            var buffer: [96]u8 = undefined;
            const label = labelOf(self.world, entity, &buffer);
            const path = holder.getFile();
            if (path.len == 0) {
                try collector.add(.warn, self.rel, null, "{s}: " ++ called ++ " has no file: set it to {s}/<name>{s}", .{ label, kind.folder(), kind.extension() });
                continue;
            }
            const held_missing, const why = switch (kind) {
                .timeline => blk: {
                    const held = try self.check.files.plan(path);
                    break :blk .{ held.missing, held.why };
                },
                .talk => blk: {
                    const held = try self.check.files.talk(path);
                    break :blk .{ held.missing, held.why };
                },
                .quest => unreachable,
            };
            if (held_missing) {
                try collector.add(.err, self.rel, null, "{s}: " ++ called ++ ".file \"{s}\" is not there{s}", .{ label, path, try self.nearestFile(kind, path) });
                continue;
            }
            if (Component == components.Timeline) if ((try self.check.files.plan(path)).file) |plan| if (holder.loop and plan.length == 0) {
                try collector.add(.warn, self.rel, null, "{s}: Timeline.loop is on, and {s} is 0 s long: it plays once (its length says how long a round is)", .{ label, path });
            };
            // One in its folder is told with the files.
            if (why.len > 0 and !isListed(try self.check.files.list(kind), path)) {
                try collector.add(.err, self.rel, null, "{s}: {s}: {s}", .{ label, path, why });
            }
            try self.push(kind, path, entity);
        }
    }

    /// ` (did you mean "…"?)` for a file nobody has, or nothing.
    fn nearestFile(self: *Walk, kind: Kind, wanted: []const u8) Oom![]const u8 {
        var nearest = Nearest.init(wanted);
        for (try self.check.files.list(kind)) |path| nearest.consider(if (kind == .quest) quest_control.nameOf(path) else path);
        return std.fmt.allocPrint(self.arena(), " (did you mean \"{s}\"?)", .{nearest.best orelse return ""});
    }

    /// What the reaction rows start; a row that names nobody is told with the rows
    /// (`validate.zig`).
    fn addRows(self: *Walk) Oom!void {
        for (self.check.registry.allMetas()) |*meta| {
            const table = meta.rowTable(components.reactions.table_name) orelse continue;
            if (table.stride != @sizeOf(components.Reaction)) continue;
            const store = self.world.getStore(meta.type_id) orelse continue;
            for (store.entities()) |entity| {
                const bytes = self.world.getComponentByMeta(entity, meta) orelse continue;
                for (0..field_access.rowCount(bytes, table)) |index| {
                    var row: components.Reaction = .{};
                    @memcpy(std.mem.asBytes(&row), field_access.rowPtr(bytes, table, index)[0..@sizeOf(components.Reaction)]);
                    switch (row.do) {
                        .play_timeline => try self.pushNamed(.timeline, row.getTarget()),
                        .start_talk => try self.pushNamed(.talk, row.getTarget()),
                        .start_quest => try self.pushNamed(.quest, row.getTarget()),
                        else => {},
                    }
                }
            }
        }
    }

    // ─── One after the other ─────────────────────────────────────────────────

    /// Everything in the queue, and what it leads to. Without a judge only that.
    fn judgeAll(self: *Walk, judge: ?*Judge) Oom!void {
        const files = &self.check.files;
        while (self.done < self.queue.items.len) {
            const item = self.queue.items[self.done];
            self.done += 1;
            switch (item.kind) {
                .timeline => {
                    const plan = (try files.plan(item.path)).file orelse continue;
                    // The ones inside it too, each by its own times.
                    for (plan.files) |path| {
                        if (!std.mem.eql(u8, path, item.path)) {
                            const by = try self.check.notePlayed(try self.keyOf(.timeline, path), self.by);
                            if (by != self.by) continue;
                        }
                        const key = try std.fmt.allocPrint(self.arena(), "judged:{s}", .{path});
                        if ((try self.seen.getOrPut(self.arena(), key)).found_existing) continue;
                        const file = (try files.timeline(path)).file orelse continue;
                        if (judge) |told| try told.timeline(path, file, plan, item.owner);
                        for (file.talks) |*row| try self.pushNamed(.talk, row.talk);
                        // One of which nothing is played here is in no plan but its own.
                        for (file.timelines) |*row| try self.push(.timeline, row.timeline, item.owner);
                    }
                },
                .talk => {
                    const script = (try files.talk(item.path)).file orelse continue;
                    if (judge) |told| try told.talk(item.path, script, item.owner);
                    for (script.file.lines) |*line| {
                        try self.pushDeeds(&line.do);
                        for (line.choices) |*choice| try self.pushDeeds(&choice.do);
                    }
                },
                .quest => {
                    const plan = (try files.quest(item.path)).file orelse continue;
                    var buffer: [quest_control.path_capacity]u8 = undefined;
                    if (judge) |told| try told.quest(quest_control.pathOf(&buffer, item.path).?, plan);
                    try self.pushDeeds(&plan.file.do);
                    for (plan.file.steps) |*step| try self.pushDeeds(&step.do);
                },
            }
        }
    }
};

fn isListed(paths: []const []const u8, path: []const u8) bool {
    for (paths) |known| if (std.mem.eql(u8, known, path)) return true;
    return false;
}

fn projectReader(project: *const Project) prefab.Reader {
    return @import("validate.zig").projectReader(project);
}

// ─── The ways through a conversation ─────────────────────────────────────────

/// Lines nothing leads to, and lines that lead round for ever.
pub fn checkWays(arena: Allocator, collector: anytype, path: []const u8, script: *const Script) Oom!void {
    const count = script.file.lines.len;
    const reached = try arena.alloc(bool, count);
    @memset(reached, false);
    var open: std.ArrayList(u32) = .empty;
    reached[0] = true;
    try open.append(arena, 0);
    while (open.pop()) |line| {
        var ways: Ways = .{ .script = script, .line = line };
        while (ways.next()) |goal| switch (goal) {
            .end => {},
            .line => |target| if (!reached[target]) {
                reached[target] = true;
                try open.append(arena, target);
            },
        };
    }
    for (script.file.lines, 0..) |*line, index| {
        // Of several in a row, the first says it.
        if (reached[index] or !reached[index - 1]) continue;
        try collector.add(.warn, path, null, "lines[{d}] is never said (\"{s}\"): the one before it goes elsewhere, and no go leads to it", .{ index, if (line.id.len > 0) line.id else line.say });
    }
    if (script.file.aside) return;

    // From which lines the end can be come to, worked out from the back.
    const ends = try arena.alloc(bool, count);
    @memset(ends, false);
    var changed = true;
    while (changed) {
        changed = false;
        var line = count;
        while (line > 0) {
            line -= 1;
            if (ends[line]) continue;
            var ways: Ways = .{ .script = script, .line = @intCast(line) };
            const is_out = while (ways.next()) |goal| switch (goal) {
                .end => break true,
                .line => |target| if (ends[target]) break true,
            } else false;
            if (!is_out) continue;
            ends[line] = true;
            changed = true;
        }
    }
    for (0..count) |index| {
        if (!reached[index] or ends[index]) continue;
        try collector.add(.warn, path, null, "from lines[{d}] on it goes round for ever: no way leads to the end", .{index});
        return;
    }
}

/// Where the conversation can go from a line, whatever holds when it is there.
const Ways = struct {
    script: *const Script,
    line: u32,
    step: usize = 0,

    fn next(self: *Ways) ?talk_file.Goal {
        const row = &self.script.file.lines[self.line];
        while (true) {
            defer self.step += 1;
            switch (self.step) {
                // Passed over, to the next in the file.
                0 => if (!row.@"if".isEmpty() or row.once) {
                    return if (self.line + 1 < self.script.file.lines.len) .{ .line = self.line + 1 } else .end;
                },
                // Said, with no answer to give.
                1 => if (!hasSureAnswer(row)) return self.script.goals[self.line],
                else => |step| {
                    if (step - 2 >= row.choices.len) return null;
                    return self.script.choice_goals[self.line][step - 2];
                },
            }
        }
    }

    /// Whether one of the answers is offered whatever holds.
    fn hasSureAnswer(row: *const talk_file.Line) bool {
        for (row.choices) |*choice| if (choice.@"if".isEmpty() and !choice.once) return true;
        return false;
    }
};

// ─── What strings.json says for them ─────────────────────────────────────────

/// Every `@key` the story files say, asked of the table: whether it is there, and
/// whether what it says fits where it is shown. In a game that speaks `known`, too, what
/// is written without one: nobody can translate it there. A speaker's name may be the
/// same in all of them.
pub fn checkKeys(collector: anytype, files: *story_files.Files, table: *const strings_mod.Table, known: *const Languages) Oom!void {
    for (try files.list(.timeline)) |path| {
        if ((try files.timeline(path)).file) |file| try checkFilmKeys(collector, path, file, table, known);
    }
    for (try files.list(.talk)) |path| {
        if ((try files.talk(path)).file) |script| try checkTalkKeys(collector, path, script, table, known);
    }
    for (try files.list(.quest)) |path| {
        if ((try files.questAt(path)).file) |plan| try checkQuestKeys(collector, path, plan, table, known);
    }
}

/// The room for where in a file something is: an index is no longer than its file.
const Where = [96]u8;

pub fn checkFilmKeys(collector: anytype, path: []const u8, file: *const timeline_file.File, table: *const strings_mod.Table, known: *const Languages) Oom!void {
    var written: language_rules.Few = .{ .is_quoted = true };
    for (file.lines) |*line| written.look(line.text);
    try sayWritten(collector, path, &written, known);
    for (file.lines) |*line| {
        var buffer: Where = undefined;
        // 1e-200 is a time too, and two hundred digits long.
        const where = std.fmt.bufPrint(&buffer, "the line at {d} s", .{line.at}) catch "a line";
        try checkKey(collector, table, path, where, line.who);
        try checkKey(collector, table, path, where, line.text);
    }
}

pub fn checkTalkKeys(collector: anytype, path: []const u8, script: *const talk_file.Script, table: *const strings_mod.Table, known: *const Languages) Oom!void {
    var buffer: Where = undefined;
    var written: language_rules.Few = .{ .is_quoted = true };
    for (script.file.lines) |*line| {
        written.look(line.say);
        for (line.choices) |*choice| written.look(choice.say);
    }
    try sayWritten(collector, path, &written, known);
    for (script.file.speakers, 0..) |*speaker, index| {
        try checkKey(collector, table, path, std.fmt.bufPrint(&buffer, "speakers[{d}].name", .{index}) catch unreachable, speaker.name);
    }
    for (script.file.lines, 0..) |*line, index| {
        try checkKey(collector, table, path, std.fmt.bufPrint(&buffer, "lines[{d}].say", .{index}) catch unreachable, line.say);
        for (line.choices, 0..) |*choice, number| {
            try checkKey(collector, table, path, std.fmt.bufPrint(&buffer, "lines[{d}].choices[{d}].say", .{ index, number }) catch unreachable, choice.say);
        }
    }
}

pub fn checkQuestKeys(collector: anytype, path: []const u8, plan: *const quest_file.Plan, table: *const strings_mod.Table, known: *const Languages) Oom!void {
    var buffer: Where = undefined;
    var written: language_rules.Few = .{ .is_quoted = true };
    for ([_][]const u8{ plan.file.title, plan.file.text }) |line| written.look(line);
    for (plan.file.steps) |*step| written.look(step.text);
    try sayWritten(collector, path, &written, known);
    try checkKey(collector, table, path, "title", plan.file.title);
    try checkKey(collector, table, path, "text", plan.file.text);
    for (plan.file.steps, 0..) |*step, index| {
        try checkKey(collector, table, path, std.fmt.bufPrint(&buffer, "steps[{d}].text", .{index}) catch unreachable, step.text);
    }
}

fn sayWritten(collector: anytype, path: []const u8, written: *const language_rules.Few, known: *const Languages) Oom!void {
    if (known.count == 0 or written.count == 0) return;
    try collector.add(.warn, path, null, "words are written in the file itself, where no translation reaches them: {f}. Put each line in {s} and write its key in its place, like \"@guard.halt\"", .{ written.*, strings_mod.file_name });
}

fn checkKey(collector: anytype, table: *const strings_mod.Table, path: []const u8, where: []const u8, text: []const u8) Oom!void {
    const key = strings_mod.keyOf(text) orelse return;
    const words = table.lookup(key) orelse {
        var nearest = Nearest.init(key);
        for (table.rows()) |*row| nearest.consider(row.key);
        if (nearest.best) |name| return collector.add(.err, path, null, "{s} is \"{s}\", and {s} has no \"{s}\" (did you mean \"@{s}\"?)", .{ where, text, strings_mod.file_name, key, name });
        return collector.add(.err, path, null, "{s} is \"{s}\", and {s} has no \"{s}\"", .{ where, text, strings_mod.file_name, key });
    };
    if (words.len > talk_file.max_words) {
        try collector.add(.err, path, null, "{s} is \"{s}\", which is {d} bytes long in {s}; at most {d} are shown at once", .{ where, text, words.len, strings_mod.file_name, talk_file.max_words });
    }
}

test {
    _ = @import("story_check_tests.zig");
}
