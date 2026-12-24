//! **What a networked game forgot**, for `zigame check` (docs/NETWORKING.md →
//! "What `zigame check` says"). In state sync the host decides, and tells the
//! others what each `Replicated` names; of the rest of its rules they never
//! hear. What is forgotten plays well on the host's own screen, so nobody sees
//! it there:
//!
//! - **a field that changes and isn't sent**: the score, a door, a health bar;
//! - **a rule that runs on a client**: a behaviour named in `fields`, a player's
//!   script that changes the game by itself, a button's row;
//! - **a script that trusts a client's number**: `action.data.damage`.
//!
//! Only a scene that holds a `Replicated` is looked at, and no game that says it
//! is played in lockstep or rollback, where every machine runs all of it. A
//! warning about a right script is worse than none, so a player's script is told
//! off only for what the host is known to send. All of it is a warning or a
//! hint: the game runs, and a script's line is left alone where it says `net-ok`.
const std = @import("std");
const behaviour = @import("behaviour.zig");
const components = @import("../components/mod.zig");
const cue_check = @import("cue_check.zig");
const cue_file = @import("../cues/cue_file.zig");
const field_access = @import("../ecs/field_access.zig");
const mesh_renderer = @import("../components/mesh_renderer.zig");
const net_settings = @import("net_settings.zig");
const replication = @import("../net/replication.zig");
const net_script_check = @import("net_script_check.zig");
const player_slot = @import("../components/player_slot.zig");
const prefab = @import("../scene/prefab.zig");
const project_mod = @import("project.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const rooms_mod = @import("../net/rooms.zig");
const serialization = @import("../scene/serialization.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const usage = @import("../assets/usage.zig");
const world_mod = @import("../ecs/world.zig");
const ComponentMeta = @import("../ecs/component_meta.zig").ComponentMeta;
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Allocator = std.mem.Allocator;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Entity = sparse_set.Entity;
const Project = project_mod.Project;
const Reading = net_script_check.Reading;
const Replicated = components.Replicated;
const World = world_mod.World;

/// The longest script read.
const max_script_bytes: usize = 1 << 20;
/// Of one kind, no more than this a script.
const max_said: usize = 8;
/// Things of one tree looked at for a body.
const max_tree: usize = 256;

/// One look at a project, from its first scene to its last script.
pub const Check = struct {
    arena: std.heap.ArenaAllocator,
    project: *const Project,
    library: prefab.Library,
    registry: *const ComponentRegistry,
    /// What each script says, by its path; read once.
    scripts: std.StringArrayHashMapUnmanaged(Script) = .empty,
    /// The start scene is played by state sync: so are the levels under it.
    start_is_networked: bool = false,
    /// It holds the game's numbers and nobody is told of them, although none of
    /// its own rules writes them.
    start_keeps_numbers: bool = false,
    /// Some scene is.
    networked: bool = false,
    /// A player strikes at others somewhere (`net.fair_hits`).
    strikes: bool = false,
    /// Every machine runs the whole game (`playsWhole`); null until asked.
    whole: ?bool = null,
    /// The game's numbers are sent.
    sends_numbers: bool = false,
    /// What is sent, by the names a script finds it under (`keyOf`): a thing,
    /// and each component of it.
    sent: std.StringHashMapUnmanaged(void) = .empty,

    const Script = struct {
        reading: Reading = .{},
        /// On something a player owns: it runs on that player's machine too.
        players: bool = false,
        /// On something of a networked scene.
        used: bool = false,
        /// The fields said to be missing already.
        said: std.StringHashMapUnmanaged(void) = .empty,
    };

    pub fn init(allocator: Allocator, project: *const Project, registry: *const ComponentRegistry) Check {
        return .{
            .arena = .init(allocator),
            .project = project,
            .library = .init(allocator, registry, @import("validate.zig").projectReader(project)),
            .registry = registry,
        };
    }

    pub fn deinit(self: *Check) void {
        self.library.deinit();
        self.arena.deinit();
    }

    /// The start scene, before any other: whether the game is networked.
    pub fn start(self: *Check, world: *const World) error{OutOfMemory}!void {
        self.start_is_networked = isNetworked(world) and !try self.playsWhole();
        if (!self.start_is_networked) return;
        self.networked = true;
        const table = components.variables_mod.owner(world) orelse return;
        const sent = if (world.getComponent(table, Replicated)) |replicated| replicated.sends("Variables", "") else false;
        const look = Look(void){ .check = self, .collector = {}, .world = world, .rel = "" };
        self.start_keeps_numbers = !sent and try look.whoCounts() == null and !try look.hearsNumbers();
    }

    /// One scene, its prefabs expanded. `level`: it is loaded under the start
    /// scene.
    pub fn scene(self: *Check, collector: anytype, world: *const World, rel: []const u8, level: bool) error{OutOfMemory}!void {
        if (!isNetworked(world) and !(level and self.start_is_networked)) return;
        if (try self.playsWhole()) return;
        self.networked = true;
        const look = Look(@TypeOf(collector)){ .check = self, .collector = collector, .world = world, .rel = rel };
        try look.sends();
        try look.numbers();
        try look.untold();
        try look.things();
        try look.unsized();
        try look.rows();
        try look.rooms();
        try look.origins();
        try look.scripts();
    }

    /// One prefab: a thing the host may make while the game runs.
    pub fn prefabFile(self: *Check, collector: anytype, world: *const World, rel: []const u8) error{OutOfMemory}!void {
        if (!isNetworked(world) or try self.playsWhole()) return;
        const look = Look(@TypeOf(collector)){ .check = self, .collector = collector, .world = world, .rel = rel };
        try look.sends();
        try look.things();
        try look.unsized();
        try look.scripts();
    }

    /// **Whether the project says that its matches are lockstep or rollback**,
    /// where every machine runs the whole game and a `Replicated` in it tells
    /// nobody anything. A script or a row that hosts says so with the model it
    /// names (none is state sync), and `net.tick_rate` does, which only lockstep
    /// reads. State sync said anywhere is state sync.
    fn playsWhole(self: *Check) error{OutOfMemory}!bool {
        if (self.whole) |known| return known;
        const arena = self.arena.allocator();
        var said = self.project.manifest().netSettings().tick_rate != net_settings.default_tick_rate;
        var told = false;
        var paths: std.ArrayList([]u8) = .empty;
        try usage.listFiles(arena, self.project, "scripts", ".lua", &paths);
        for (paths.items) |path| {
            const reading = (try self.scriptAt(path)).reading;
            if (!reading.hosts) continue;
            if (reading.names_whole and !reading.names_state_sync) said = true else told = true;
        }
        for ([_][]const u8{ "scenes", "ui", prefab.folder }) |folder| {
            var rows: std.ArrayList([]u8) = .empty;
            try usage.listFiles(arena, self.project, folder, ".json", &rows);
            for (rows.items) |path| {
                const text = self.project.readFile(arena, path, serialization.max_scene_bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                if (std.mem.indexOf(u8, text, "\"host_game\"") == null) continue;
                const whole = std.mem.indexOf(u8, text, "\"lockstep") != null or std.mem.indexOf(u8, text, "\"rollback") != null;
                if (whole and std.mem.indexOf(u8, text, "\"state_sync") == null) said = true else told = true;
            }
        }
        self.whole = said and !told;
        return self.whole.?;
    }

    /// What the scripts say, after every scene has said whose they are.
    pub fn finish(self: *Check, collector: anytype) error{OutOfMemory}!void {
        const arena = self.arena.allocator();
        var paths: std.ArrayList([]u8) = .empty;
        try usage.listFiles(arena, self.project, "scripts", ".lua", &paths);
        std.mem.sort([]u8, paths.items, {}, isBefore);
        for (paths.items) |path| {
            const script = try self.scriptAt(path);
            try self.cues(collector, path, script.reading);
            if (!self.networked) continue;
            try trusts(collector, path, script.reading);
            if (script.players) try self.changes(collector, path, script.reading);
            if (script.used) try self.prefabs(collector, path, script);
        }
        if (!self.networked or !self.strikes) return;
        if (!self.project.manifest().netSettings().fair_hits) try collector.add(.info, project_file, null, "the players of this game strike at others, and each blow is judged where the host has them, not where the player saw them: \"net\": {{\"fair_hits\": true}} looks back (docs/NETWORKING.md, Fair hits)", .{});
    }

    /// The script at `path`, read once; one that cannot be read says nothing.
    fn scriptAt(self: *Check, path: []const u8) error{OutOfMemory}!*Script {
        const arena = self.arena.allocator();
        const place = try self.scripts.getOrPut(arena, path);
        if (place.found_existing) return place.value_ptr;
        place.key_ptr.* = try arena.dupe(u8, path);
        place.value_ptr.* = .{};
        const source = self.project.readFile(arena, path, max_script_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return place.value_ptr,
        };
        const reading = try net_script_check.read(arena, source);
        // Reading one never adds another.
        self.scripts.getPtr(path).?.reading = reading;
        return self.scripts.getPtr(path).?;
    }

    /// The cues a script names that are not there.
    fn cues(self: *Check, collector: anytype, path: []const u8, reading: Reading) error{OutOfMemory}!void {
        for (reading.cues) |cue| {
            if (cue_check.exists(self.project, cue.name)) continue;
            if (cue_file.kindOf(cue.name) != .file) {
                try collector.add(.warn, path, cue.line, "plays {s} as a cue, and it is not in the project", .{cue.name});
                continue;
            }
            const arena = self.arena.allocator();
            var files: std.ArrayList([]u8) = .empty;
            try usage.listFiles(arena, self.project, cue_file.folder, cue_file.extension, &files);
            var nearest = Nearest.init(cue.name);
            for (files.items) |file| nearest.consider(file[cue_file.folder.len + 1 .. file.len - cue_file.extension.len]);
            var hint: [96]u8 = undefined;
            try collector.add(.warn, path, cue.line, "plays the cue \"{s}\", and there is no {s}/{s}{s}{s}", .{ cue.name, cue_file.folder, cue.name, cue_file.extension, didYouMean(&hint, nearest) });
        }
    }

    /// What a script makes that nobody is told of. A function of a player's own
    /// script may be for that player's screen.
    fn prefabs(self: *Check, collector: anytype, path: []const u8, script: *const Script) error{OutOfMemory}!void {
        for (script.reading.prefabs) |made| {
            if (script.players and made.own) continue;
            if (try self.isTold(made.name) orelse true) continue;
            try collector.add(.warn, path, made.line, "makes {s}, which has no Replicated: only the host{s} it. Give its root one, or play it as a cue when it is only to be seen and heard", .{ made.name, if (script.players) " and that player have" else " has" });
        }
    }

    /// What a player's script does on that player's own machine to what the host
    /// sends.
    fn changes(self: *Check, collector: anytype, path: []const u8, reading: Reading) error{OutOfMemory}!void {
        for (std.enums.values(@FieldType(net_script_check.Change, "what"))) |what| {
            var first: ?net_script_check.Change = null;
            var more: usize = 0;
            for (reading.changes) |change| {
                if (change.what != what or !try self.isHosts(change)) continue;
                if (first == null) first = change else more += 1;
            }
            const change = first orelse continue;
            var buffer: [48]u8 = undefined;
            const others = if (more == 0) "" else std.fmt.bufPrint(&buffer, " (and on {d} more line{s})", .{ more, if (more == 1) "" else "s" }) catch "";
            var name: [160]u8 = undefined;
            const of = switch (change.of.by) {
                .nothing => "",
                .name => std.fmt.bufPrint(&name, "\"{s}\"", .{change.of.text}) catch "something",
                .tag => std.fmt.bufPrint(&name, "what is tagged \"{s}\"", .{change.of.text}) catch "something",
            };
            switch (what) {
                .makes => try collector.add(.warn, path, change.line, "makes {s} on the player's own machine too, where the host's comes as well{s}: {s}", .{ if (change.name.len > 0) change.name else "something", others, how_to_decide }),
                .takes_away => try collector.add(.warn, path, change.line, "takes {s} away on the player's own machine too, whatever the host says{s}: {s}", .{ of, others, how_to_decide }),
                .counts => try collector.add(.warn, path, change.line, "writes {s} on the player's own machine too, where the host's number comes over it{s}: {s}", .{ if (change.name.len > 0) change.name else "one of the game's numbers", others, how_to_decide }),
                .writes => try collector.add(.warn, path, change.line, "writes {s} of {s} on the player's own machine too, where the host's comes over it{s}: {s}", .{ change.name, of, others, how_to_decide }),
            }
        }
    }

    /// Whether what a script changes is known to be the host's to tell: only
    /// then is it wrong for certain.
    fn isHosts(self: *Check, change: net_script_check.Change) error{OutOfMemory}!bool {
        return switch (change.what) {
            .counts => self.sends_numbers,
            .makes => change.sent or (std.mem.endsWith(u8, change.name, ".json") and try self.isTold(change.name) orelse false),
            .takes_away => self.isSent(change.of, ""),
            .writes => change.name.len > 0 and self.isSent(change.of, change.name),
        };
    }

    fn isSent(self: *const Check, thing: net_script_check.Thing, component: []const u8) bool {
        if (thing.by == .nothing) return false;
        var buffer: [512]u8 = undefined;
        return self.sent.contains(keyOf(&buffer, thing.by == .tag, thing.text, component) orelse return false);
    }

    /// Whether the clients are told of what a prefab makes; null when it does
    /// not load, which its own check says.
    fn isTold(self: *Check, path: []const u8) error{OutOfMemory}!?bool {
        var diag = serialization.Diag{};
        const base = self.library.base(path, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return base.world.getComponent(base.root, Replicated) != null;
    }
};

const project_file = @import("manifest.zig").file_name;

/// A thing's name or its tag, and a component of it.
fn keyOf(buffer: []u8, is_tag: bool, text: []const u8, component: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}{s}/{s}", .{ if (is_tag) "#" else "", text, component }) catch null;
}

fn isNetworked(world: *const World) bool {
    return world.entitiesWith(Replicated).len > 0;
}

fn isBefore(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

// ─── What a scene forgot ────────────────────────────────────────────────────

/// One scene's or prefab's look, for one collector's type.
fn Look(comptime Collector: type) type {
    return struct {
        check: *Check,
        collector: Collector,
        world: *const World,
        rel: []const u8,

        const Self = @This();

        fn has(self: Self, entity: Entity, comptime Component: type) bool {
            return self.world.getComponent(entity, Component) != null;
        }

        fn say(self: Self, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
            try self.collector.add(.warn, self.rel, null, fmt, args);
        }

        /// What is sent of this scene's things, for what the scripts write.
        fn sends(self: Self) error{OutOfMemory}!void {
            const arena = self.check.arena.allocator();
            if (components.variables_mod.owner(self.world)) |table| {
                if (self.world.getComponent(table, Replicated)) |replicated| self.check.sends_numbers = self.check.sends_numbers or replicated.sends("Variables", "");
            }
            for (self.world.entitiesWith(Replicated)) |entity| {
                const replicated = self.world.getComponent(entity, Replicated).?;
                const tag = if (self.world.getComponent(entity, components.Tag)) |found| found.slice() else "";
                for ([_][]const u8{ self.world.getName(entity) orelse "", tag }, [_]bool{ false, true }) |text, is_tag| {
                    if (text.len == 0) continue;
                    var buffer: [512]u8 = undefined;
                    try self.keep(arena, keyOf(&buffer, is_tag, text, "") orelse continue);
                    var items = std.mem.splitScalar(u8, if (replicated.fields_len == 0) "Transform" else replicated.getFields(), ',');
                    while (items.next()) |item| {
                        var parts = std.mem.splitScalar(u8, std.mem.trim(u8, item, " \t\r\n"), '.');
                        try self.keep(arena, keyOf(&buffer, is_tag, text, parts.first()) orelse continue);
                    }
                }
            }
        }

        fn keep(self: Self, arena: Allocator, key: []const u8) error{OutOfMemory}!void {
            const place = try self.check.sent.getOrPut(arena, key);
            if (!place.found_existing) place.key_ptr.* = try arena.dupe(u8, key);
        }

        /// Whether the players' own scripts write the numbers they are told by a
        /// `net_message`, as a game can do without sending its `Variables`.
        fn hearsNumbers(self: Self) error{OutOfMemory}!bool {
            for (self.world.entitiesWith(components.ScriptComponent)) |entity| {
                const path = self.world.getComponent(entity, components.ScriptComponent).?.getPath();
                if (path.len == 0 or player_slot.ownerOf(self.world, entity) == 0) continue;
                if ((try self.check.scriptAt(path)).reading.hears_numbers) return true;
            }
            return false;
        }

        /// What is told by sight, and the host cannot say how big it is
        /// (`net/sight.zig`, `Size.of`): a model from a file with no body.
        fn unsized(self: Self) error{OutOfMemory}!void {
            const everywhere = self.check.project.manifest().netSettings().sight;
            var found = Some{};
            for (self.world.entitiesWith(Replicated)) |entity| {
                const replicated = self.world.getComponent(entity, Replicated).?;
                if (replicated.always or !(everywhere or replicated.sight) or !self.has(entity, components.Transform)) continue;
                if (replicated.audience == .parts or self.isUnderReplicated(entity)) continue;
                if (self.modelWithoutBody(entity)) |model| found.add(self.world, entity, model);
            }
            if (found.count > 0) try self.collector.add(.info, self.rel, null, "everybody is told of what is meant to be told when seen: {s}. The host knows how big a model from a file is by its body: give {s} a RigidBody and a Collider", .{ found.words(), found.them() });
        }

        /// Whether one above it decides who is told of it.
        fn isUnderReplicated(self: Self, entity: Entity) bool {
            var above = self.world.getParent(entity);
            for (0..max_tree) |_| {
                const at = above orelse return false;
                if (self.world.getComponent(at, Replicated)) |replicated| {
                    if (replicated.audience != .parts) return true;
                }
                above = self.world.getParent(at);
            }
            return false;
        }

        fn isUnder(self: Self, entity: Entity, root: Entity) bool {
            var above = self.world.getParent(entity);
            for (0..max_tree) |_| {
                const at = above orelse return false;
                if (at == root) return true;
                above = self.world.getParent(at);
            }
            return false;
        }

        /// The model a tree is drawn with, when no body in it gives it a size.
        fn modelWithoutBody(self: Self, root: Entity) ?[]const u8 {
            var tree: [max_tree]Entity = undefined;
            tree[0] = root;
            var count: usize = 1;
            var index: usize = 0;
            var model: ?[]const u8 = null;
            while (index < count) : (index += 1) {
                const entity = tree[index];
                if (self.has(entity, components.CharacterBody)) return null;
                if (self.world.getComponent(entity, components.Collider)) |collider| {
                    const solid = if (self.world.getComponent(entity, components.RigidBody)) |body| !body.is_trigger else false;
                    if (solid or collider.shape == .box or collider.shape == .sphere or collider.shape == .capsule) return null;
                }
                if (self.world.getComponent(entity, components.MeshRenderer)) |renderer| {
                    if (model == null and renderer.visible and renderer.mesh_len > 0 and !mesh_renderer.isPrimitiveMesh(renderer.getMesh())) model = renderer.getMesh();
                }
                for (self.world.getChildren(entity) orelse &.{}) |child| {
                    if (count == tree.len) return null;
                    tree[count] = child;
                    count += 1;
                }
            }
            return model;
        }

        /// The game's own numbers: whether a rule writes them, and whether the
        /// clients hear of it.
        fn numbers(self: Self) error{OutOfMemory}!void {
            if (try self.hearsNumbers()) return;
            const table = components.variables_mod.owner(self.world) orelse {
                // A level writes the start scene's.
                if (!self.check.start_keeps_numbers) return;
                const by = try self.whoCounts() orelse return;
                return self.say("{s} changes the numbers of the start scene, whose Variables nobody is told of: every client goes on showing those of the file. Give that entity a Replicated with the fields \"Variables\"", .{by});
            };
            const by = try self.whoCounts() orelse return;
            var buffer: [96]u8 = undefined;
            const label = labelOf(self.world, table, &buffer);
            const replicated = self.world.getComponent(table, Replicated);
            if (replicated == null or !replicated.?.sends("Variables", "")) return self.say(
                "{s} holds the game's numbers, and {s} changes them, but {s}: every client goes on showing those of the scene file. {s}",
                .{ label, by, if (replicated == null) "it has no Replicated" else "its Replicated does not name them", if (replicated == null) "Give it a Replicated with the fields \"Variables\"" else "Add Variables to its fields" },
            );
            const net = self.check.project.manifest().netSettings();
            const kept = net.relevance > 0 or replicated.?.relevance > 0 or net.sight or replicated.?.sight or self.world.entitiesWith(components.Room).len > 0;
            if (kept and !replicated.?.always and self.has(table, components.Transform)) try self.say(
                "{s} holds the game's numbers and stands somewhere, so a player far from it, in another room or out of its sight is not told of them: turn its Replicated.always on",
                .{label},
            );
        }

        /// Whoever writes the numbers here: a row, a pick-up or a script.
        fn whoCounts(self: Self) error{OutOfMemory}!?[]const u8 {
            const arena = self.check.arena.allocator();
            var label: [96]u8 = undefined;
            for (self.world.entitiesWith(components.Collectible)) |entity| {
                const coin = self.world.getComponent(entity, components.Collectible).?;
                if (coin.amount != 0 and coin.getVariable().len > 0) return try std.fmt.allocPrint(arena, "{s}'s Collectible", .{labelOf(self.world, entity, &label)});
            }
            var all = Rows.of(self.world, self.check.registry);
            while (all.next()) |found| {
                if (found.row.do != .add_to_variable and found.row.do != .set_variable) continue;
                if (isPressed(found.meta)) continue;
                return try std.fmt.allocPrint(arena, "a row of {s}'s {s}", .{ labelOf(self.world, found.entity, &label), found.meta.name });
            }
            for (self.world.entitiesWith(components.ScriptComponent)) |entity| {
                const path = self.world.getComponent(entity, components.ScriptComponent).?.getPath();
                if (path.len > 0 and (try self.check.scriptAt(path)).reading.counts) return try arena.dupe(u8, path);
            }
            return null;
        }

        /// What the host's rules move and take away with nobody hearing of it.
        fn untold(self: Self) error{OutOfMemory}!void {
            const arena = self.check.arena.allocator();
            var moved = Some{};
            var taken = Some{};
            var loose = Some{};
            var players = Some{};
            // What a gun or a nest copies is asked with it.
            var patterns: std.AutoHashMapUnmanaged(Entity, void) = .empty;
            for (self.world.entitiesWith(components.Shooter)) |entity| try patterns.put(arena, self.world.getComponent(entity, components.Shooter).?.projectile, {});
            for (self.world.entitiesWith(components.Spawner)) |entity| try patterns.put(arena, self.world.getComponent(entity, components.Spawner).?.prefab, {});
            // A ragdoll's player stands still: its parts are what moves.
            var in_parts: std.AutoHashMapUnmanaged(Entity, void) = .empty;
            for (self.world.entitiesWith(Replicated)) |entity| {
                var above = self.world.getParent(entity);
                for (0..64) |_| {
                    const at = above orelse break;
                    if (self.has(at, components.PlayerSlot)) try in_parts.put(arena, at, {});
                    above = self.world.getParent(at);
                }
            }

            var all = self.world.entityIterator();
            while (all.next()) |entity| {
                if (self.has(entity, Replicated) or patterns.contains(entity)) continue;
                if (self.has(entity, components.PlayerSlot)) {
                    if (!in_parts.contains(entity)) players.add(self.world, entity, "PlayerSlot");
                    continue;
                }
                if (player_slot.ownerOf(self.world, entity) != 0) continue;
                const script: Reading = if (self.world.getComponent(entity, components.ScriptComponent)) |found|
                    (if (found.getPath().len > 0) (try self.check.scriptAt(found.getPath())).reading else .{})
                else
                    .{};
                if (self.goes(entity)) |by| taken.add(self.world, entity, by) else if (script.leaves) taken.add(self.world, entity, "Script");
                if (self.world.getComponent(entity, components.Mover)) |mover| {
                    if (mover.enabled) moved.add(self.world, entity, "Mover");
                } else if (self.has(entity, components.Door)) {
                    moved.add(self.world, entity, "Door");
                } else if (script.moves) {
                    moved.add(self.world, entity, "Script");
                } else if (self.world.getComponent(entity, components.RigidBody)) |body| {
                    if (body.motion == .dynamic) loose.add(self.world, entity, "");
                }
            }
            if (players.count > 0) try self.say("a player nobody is told of: {s}. The others see {s} stand where the scene has {s}: add a Replicated", .{ players.words(), players.them(), players.them() });
            if (moved.count > 0) try self.say("the host moves what it tells nobody of: {s}. On a client {s} still: add a Replicated", .{ moved.words(), if (moved.count == 1) "it stands" else "they stand" });
            if (taken.count > 0) try self.say("the host takes away what it tells nobody of: {s}. A client keeps {s}: add a Replicated", .{ taken.words(), taken.them() });
            if (loose.count > 0) try self.collector.add(.info, self.rel, null, "no Replicated on {s}: each machine moves its own, so {s} elsewhere on each. Leave it so when nothing in the game depends on where", .{ loose.words(), if (loose.count == 1) "it lies" else "they lie" });
        }

        /// The component that ends a thing by a rule, if there is one.
        fn goes(self: Self, entity: Entity) ?[]const u8 {
            if (self.world.getComponent(entity, components.Collectible)) |coin| {
                if (coin.enabled and coin.destroy_on_collect) return "Collectible";
            }
            if (self.world.getComponent(entity, components.Health)) |health| {
                if (health.destroy_on_death) return "Health";
            }
            if (self.has(entity, components.Breakable)) return "Breakable";
            if (self.has(entity, components.Lifetime)) return "Lifetime";
            return null;
        }

        /// What each `Replicated` says, and what the guns and the nests make.
        fn things(self: Self) error{OutOfMemory}!void {
            var buffer: [96]u8 = undefined;
            for (self.world.entitiesWith(Replicated)) |entity| {
                const replicated = self.world.getComponent(entity, Replicated).?;
                try self.fields(entity, replicated);
                const label = labelOf(self.world, entity, &buffer);
                switch (replicated.audience) {
                    .everyone => {},
                    .team, .party => {
                        const side = components.team_mod.of(self.world, entity);
                        const named = if (side) |found| (if (replicated.audience == .team) found.getTeam() else found.getParty()).len > 0 else false;
                        if (!named) try self.say("{s} is told to its {t} only, and no Team on it or above it names one: nobody hears of it", .{ label, replicated.audience });
                    },
                    .owner => if (player_slot.ownerOf(self.world, entity) == 0) try self.say("{s} is told to its owner only, and it is under no PlayerSlot: only the host has it", .{label}),
                    .parts => {
                        const has_one = for (self.world.entitiesWith(Replicated)) |other| {
                            if (other != entity and self.isUnder(other, entity)) break true;
                        } else false;
                        if (!has_one) try self.say("{s} is told to whoever is told of one of its parts, and nothing under it has a Replicated: only the host has it", .{label});
                    },
                }
            }
            for (self.world.entitiesWith(components.Shooter)) |entity| {
                if (player_slot.ownerOf(self.world, entity) != 0) self.check.strikes = true;
                const gun = self.world.getComponent(entity, components.Shooter).?;
                var other: [96]u8 = undefined;
                const bullet = try self.untoldCopy(gun.getPrefabPath(), gun.projectile, &other) orelse continue;
                try self.say("{s} fires {s}, which has no Replicated: only the host and the one who fires see it fly", .{ labelOf(self.world, entity, &buffer), bullet });
            }
            for (self.world.entitiesWith(components.Spawner)) |entity| {
                const nest = self.world.getComponent(entity, components.Spawner).?;
                var other: [96]u8 = undefined;
                const copy = try self.untoldCopy(nest.getPrefabPath(), nest.prefab, &other) orelse continue;
                try self.say("{s} makes copies of {s}, which has no Replicated: only the host has them", .{ labelOf(self.world, entity, &buffer), copy });
            }
            for (self.world.entitiesWith(components.Hitbox)) |entity| {
                if (player_slot.ownerOf(self.world, entity) != 0) self.check.strikes = true;
            }
        }

        /// What a gun or a nest makes copies of, a file or a thing of the
        /// scene, when nobody is told of them.
        fn untoldCopy(self: Self, path: []const u8, entity: Entity, buffer: []u8) error{OutOfMemory}!?[]const u8 {
            if (path.len > 0) return if (try self.check.isTold(path) orelse true) null else path;
            if (!self.world.isAlive(entity) or self.has(entity, Replicated)) return null;
            return labelOf(self.world, entity, buffer);
        }

        /// What a `Replicated.fields` names that is not there, and what would
        /// run on every client for being named.
        fn fields(self: Self, entity: Entity, replicated: *const Replicated) error{OutOfMemory}!void {
            var buffer: [96]u8 = undefined;
            const label = labelOf(self.world, entity, &buffer);
            const registry = self.check.registry;
            var problem: []const u8 = "";
            // The very list the match would be started with.
            _ = replication.buildLayout(self.check.arena.allocator(), registry, replicated, &problem) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnknownComponent, error.UnknownField => {
                    const dot = std.mem.indexOfScalar(u8, problem, '.');
                    var nearest = Nearest.init(if (dot) |at| problem[at + 1 ..] else problem);
                    if (dot) |at| {
                        for (registry.getMetaByName(problem[0..at]).?.fields) |*one| nearest.consider(one.name);
                    } else for (registry.allMetas()) |*one| nearest.consider(one.name);
                    var hint: [96]u8 = undefined;
                    return self.say("{s}: nothing of it is sent, for its Replicated.fields names {s} and there is no such {s}{s}", .{ label, problem, if (dot == null) "component" else "field", didYouMean(&hint, nearest) });
                },
                error.TooManySlots => return self.say("{s}: nothing of it is sent, for its Replicated.fields names more than a snapshot can hold: name single fields (Health.current)", .{label}),
            };
            const by_host = behaviour.of(self.check.project.manifest()).clients_act_at_once;
            for (rules) |rule| {
                if (!replicated.sends(rule.name, "")) continue;
                if (rule.with.len > 0 and !replicated.sends(rule.with, "")) continue;
                if (by_host and replicated.sends(rule.held_by, "")) continue;
                try self.say("{s}: what Replicated.fields names is there on every client, so its {s} {s}. Send what comes of it and leave it out", .{ label, rule.name, rule.does });
            }
        }

        /// Rows whose sound or text only the host has.
        fn rows(self: Self) error{OutOfMemory}!void {
            var heard = Some{};
            var turned = Some{};
            var last: ?Entity = null;
            var last_turned: ?Entity = null;
            var all = Rows.of(self.world, self.check.registry);
            while (all.next()) |found| {
                const list, const seen = switch (found.row.do) {
                    .play_sound, .show_text => .{ &heard, &last },
                    .enter_context, .leave_context => .{ &turned, &last_turned },
                    else => continue,
                };
                // A button's run where it is pressed, a player's own on their
                // machine too.
                if (isPressed(found.meta) or player_slot.ownerOf(self.world, found.entity) != 0 or seen.* == found.entity) continue;
                seen.* = found.entity;
                list.add(self.world, found.entity, found.meta.name);
            }
            if (heard.count > 0) try self.say("only the host runs these rows, so the others neither hear their sounds nor read their texts: {s}. A row that does \"cue\" is played on every machine", .{heard.words()});
            if (turned.count == 0) return;
            // A player's keys are read on their own machine, by its contexts.
            var players = Some{};
            for (self.world.entitiesWith(components.PlayerSlot)) |entity| {
                const replicated = self.world.getComponent(entity, Replicated) orelse continue;
                if (!replicated.sends("InputContext", "")) players.add(self.world, entity, "");
            }
            if (players.count > 0) try self.say("only the host runs the rows that turn controls on or off: {s}. On a client the player's stay as they were: add InputContext to the Replicated.fields of {s}", .{ turned.words(), players.words() });
        }

        /// Rooms that open to nowhere, and more than count.
        fn rooms(self: Self) error{OutOfMemory}!void {
            const all = self.world.entitiesWith(components.Room);
            if (all.len > rooms_mod.max_rooms) try self.say("{d} Rooms, and the first {d} count: what stands in the others is told to everyone", .{ all.len, rooms_mod.max_rooms });
            for (all) |entity| {
                var names = self.world.getComponent(entity, components.Room).?.neighbours();
                while (names.next()) |name| {
                    var nearest = Nearest.init(name);
                    var found = false;
                    for (all) |other| {
                        const real = self.world.getName(other) orelse continue;
                        if (std.mem.eql(u8, real, name)) found = true;
                        if (other != entity) nearest.consider(real);
                    }
                    if (found) continue;
                    var buffer: [96]u8 = undefined;
                    var hint: [96]u8 = undefined;
                    try self.say("{s}: its Room opens to \"{s}\", and no Room here is called that{s}", .{ labelOf(self.world, entity, &buffer), name, didYouMean(&hint, nearest) });
                }
            }
        }

        /// An origin that every machine would move for itself.
        fn origins(self: Self) error{OutOfMemory}!void {
            for (self.world.entitiesWith(components.FloatingOrigin)) |entity| {
                if (!self.world.getComponent(entity, components.FloatingOrigin).?.enabled) continue;
                var buffer: [96]u8 = undefined;
                try self.say("{s} has a FloatingOrigin, which the host and each client move by themselves: far from zero a client sees the host's things whole cells from where they are. Turn its enabled off", .{labelOf(self.world, entity, &buffer)});
            }
        }

        /// Whose the scripts are, and what they write that nobody is told of.
        fn scripts(self: Self) error{OutOfMemory}!void {
            const arena = self.check.arena.allocator();
            for (self.world.entitiesWith(components.ScriptComponent)) |entity| {
                const path = self.world.getComponent(entity, components.ScriptComponent).?.getPath();
                if (path.len == 0) continue;
                const script = try self.check.scriptAt(path);
                script.used = true;
                const players = player_slot.ownerOf(self.world, entity) != 0;
                if (players) script.players = true;
                const replicated = self.world.getComponent(entity, Replicated);
                for (script.reading.written) |written| {
                    // Hiding one's own body from one's own camera, perhaps.
                    if (players and written.own) continue;
                    const meta = self.check.registry.getMetaByName(written.component) orelse continue;
                    if (meta.field(written.field) == null or !isShown(meta)) continue;
                    if (replicated) |sent| {
                        if (sent.sends(meta.name, written.field)) continue;
                    } else if (std.mem.eql(u8, meta.name, "Transform")) continue; // Said of the thing itself.
                    if (script.said.count() == max_said) break;
                    const key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ meta.name, written.field });
                    if ((try script.said.getOrPut(arena, key)).found_existing) continue;
                    var buffer: [96]u8 = undefined;
                    try self.collector.add(.warn, path, written.line, "writes {s} of {s}, {s}: {s} go on seeing the old one. Send it, or play a cue when it is only a moment's effect", .{
                        key,                                                                                                 labelOf(self.world, entity, &buffer),
                        if (replicated == null) "which has no Replicated" else "and its Replicated.fields does not name it", if (players) "the other players" else "the clients",
                    });
                }
            }
        }
    };
}

/// The first few of those one finding is about, and how many more there are.
const Some = struct {
    buffer: [240]u8 = undefined,
    len: usize = 0,
    count: usize = 0,
    listed: usize = 0,

    const most: usize = 4;

    fn add(self: *Some, world: *const World, entity: Entity, by: []const u8) void {
        self.count += 1;
        if (self.listed == most) return;
        var writer: std.Io.Writer = .fixed(self.buffer[self.len .. self.buffer.len - 24]);
        const name = world.getName(entity);
        const ok = blk: {
            if (self.listed > 0) writer.writeAll(", ") catch break :blk false;
            if (name) |text| writer.writeAll(text) catch break :blk false else writer.print("entity {d}", .{entity}) catch break :blk false;
            if (by.len > 0) writer.print(" ({s})", .{by}) catch break :blk false;
            break :blk true;
        };
        // One with a name too long for the line is only counted.
        if (!ok) return;
        self.len += writer.buffered().len;
        self.listed += 1;
    }

    fn words(self: *Some) []const u8 {
        if (self.listed == self.count) return self.buffer[0..self.len];
        const more = std.fmt.bufPrint(self.buffer[self.len..], "{s}{d} more", .{ if (self.listed == 0) "" else " and ", self.count - self.listed }) catch "";
        return self.buffer[0 .. self.len + more.len];
    }

    fn them(self: *const Some) []const u8 {
        return if (self.count == 1) "it" else "them";
    }
};

/// Every reaction row of a world, with whose it is.
const Rows = struct {
    world: *const World,
    metas: []const ComponentMeta,
    all: World.EntityIterator,
    entity: ?Entity = null,
    meta: usize = 0,
    row: usize = 0,

    const Found = struct { entity: Entity, meta: *const ComponentMeta, row: components.Reaction };

    fn of(world: *const World, registry: *const ComponentRegistry) Rows {
        return .{ .world = world, .metas = registry.allMetas(), .all = world.entityIterator() };
    }

    fn next(self: *Rows) ?Found {
        while (true) {
            const entity = self.entity orelse blk: {
                self.entity = self.all.next() orelse return null;
                self.meta = 0;
                self.row = 0;
                break :blk self.entity.?;
            };
            while (self.meta < self.metas.len) : ({
                self.meta += 1;
                self.row = 0;
            }) {
                const meta = &self.metas[self.meta];
                const table = meta.rowTable(components.reactions.table_name) orelse continue;
                if (table.stride != @sizeOf(components.Reaction)) continue;
                const held = self.world.getComponentByMeta(entity, meta) orelse continue;
                if (self.row >= field_access.rowCount(held, table)) continue;
                var found = Found{ .entity = entity, .meta = meta, .row = .{} };
                @memcpy(std.mem.asBytes(&found.row), field_access.rowPtr(held, table, self.row)[0..@sizeOf(components.Reaction)]);
                self.row += 1;
                return found;
            }
            self.entity = null;
        }
    }
};

/// Rows that run where somebody presses, not where the host decides.
fn isPressed(meta: *const ComponentMeta) bool {
    return std.mem.eql(u8, meta.category, "UI");
}

/// Whether a component is something the players see or hear.
fn isShown(meta: *const ComponentMeta) bool {
    if (std.mem.eql(u8, meta.name, "SpriteAnimator")) return true;
    for ([_][]const u8{ "Transform", "Rendering", "UI", "Animation", "Audio", "Effects" }) |category| {
        if (std.mem.eql(u8, meta.category, category)) return true;
    }
    return false;
}

/// Behaviours that go wrong on a client for being named: the others hold back
/// there or do no harm. With `held_by` sent these do too, but in a game that
/// goes on as before `clients_act_at_once` (`net/state_sync_tests.zig`).
const Rule = struct { name: []const u8, with: []const u8 = "", held_by: []const u8, does: []const u8 };
const rules = [_]Rule{
    .{ .name = "Mover", .held_by = "Transform", .does = "moves it there too, by that machine's own clock" },
    .{ .name = "Hitbox", .with = "Damage", .held_by = "Hitbox", .does = "strikes there too, and a blow shows twice until the host's word comes" },
};

/// `; did you mean "…"?`, or nothing.
fn didYouMean(buffer: []u8, nearest: Nearest) []const u8 {
    const best = nearest.best orelse return "";
    return std.fmt.bufPrint(buffer, "; did you mean \"{s}\"?", .{best}) catch "";
}

fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "an entity";
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "an entity";
}

// ─── What a script says ─────────────────────────────────────────────────────

const how_to_decide = "do it under zigame.net.is_host(), or start it with zigame.net.act (docs/NETWORKING.md, Predicted actions)";

/// What a script takes a player's machine at its word for.
fn trusts(collector: anytype, path: []const u8, reading: Reading) error{OutOfMemory}!void {
    for (reading.trusts[0..@min(reading.trusts.len, max_said)]) |trust| switch (trust.from) {
        .action => try collector.add(.warn, path, trust.line, "takes action.data{s}{s} as the player's machine says it, and a changed game says what it likes: look it up on the host, or hold it to what is possible (math.min)", .{ if (trust.name.len > 0) "." else "", trust.name }),
        .target => try collector.add(.warn, path, trust.line, "works on the action's target without asking what it is or how far: a changed game names any thing there is. Look at its distance, tag or components first", .{}),
        .message => try collector.add(.warn, path, trust.line, "takes what a net_message says as it comes, and a changed game says what it likes: look it up on the host, or hold it to what is possible", .{}),
    };
}

// ─── What a screen shows ────────────────────────────────────────────────────

/// Whether the screens over the start scene `game` are asked at all: a game
/// played by state sync.
pub fn asksScreens(allocator: Allocator, project: *const Project, registry: *const ComponentRegistry, game: *const World) error{OutOfMemory}!bool {
    if (!isNetworked(game)) return false;
    var check = Check.init(allocator, project, registry);
    defer check.deinit();
    return !try check.playsWhole();
}

/// One screen (`ui/<name>.json`) over the start scene `game` of a game played by
/// state sync (`asksScreens`): bars of what is not sent, and buttons that change
/// the game where they are pressed.
pub fn screen(collector: anytype, registry: *const ComponentRegistry, game: *const World, shown: *const World, path: []const u8) error{OutOfMemory}!void {
    for (shown.entitiesWith(components.Bar)) |entity| {
        const source = shown.getComponent(entity, components.Bar).?.getSource();
        const slash = std.mem.indexOfScalar(u8, source, '/') orelse continue;
        const dot = std.mem.lastIndexOfScalar(u8, source, '.') orelse continue;
        if (dot < slash) continue;
        const holder = entityNamed(game, source[0..slash]) orelse continue;
        const replicated = game.getComponent(holder, Replicated);
        if (replicated) |sent| {
            if (sent.sends(source[slash + 1 .. dot], source[dot + 1 ..])) continue;
        }
        try collector.add(.warn, path, null, "{s} shows {s}, which the host sends nobody: on a client it stays as it began. {s} {s} to the Replicated.fields of \"{s}\"", .{
            shown.getName(entity) orelse "a Bar", source, if (replicated == null) "Add a Replicated, and" else "Add", source[slash + 1 ..], source[0..slash],
        });
    }
    var all = Rows.of(shown, registry);
    while (all.next()) |found| {
        const row = &found.row;
        const what = switch (row.do) {
            .add_to_variable, .set_variable => row.getTarget(),
            .set_field => blk: {
                const slash = std.mem.indexOfScalar(u8, row.getTarget(), '/') orelse continue;
                if (entityNamed(shown, row.getTarget()[0..slash]) != null or entityNamed(game, row.getTarget()[0..slash]) == null) continue;
                break :blk row.getTarget();
            },
            else => continue,
        };
        try collector.add(.warn, path, null, "{s} writes {s} on the machine it is pressed on and nowhere else: take that row out, and let a script hear the press (zigame.on(\"ui_click\")) and start an action on it (zigame.net.act)", .{ shown.getName(found.entity) orelse found.meta.name, what });
    }
}

fn entityNamed(world: *const World, name: []const u8) ?Entity {
    var all = world.entityIterator();
    while (all.next()) |entity| {
        const found = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

test {
    _ = net_script_check;
    _ = @import("net_check_tests.zig");
}
