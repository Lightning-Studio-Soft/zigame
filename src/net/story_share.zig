//! **A match's stories are everybody's** (docs/NETWORKING.md → "Stories in a
//! match"): in state sync the host plays the time lines, the conversations and
//! the quests, and every guest has them, whether a `Replicated` names them or not.
//!
//!   - `tend`: each of them gets a `Replicated` that sends it, or its own sends it too, on
//!     the host and on every guest as their games enter a scene, and on the host at the end
//!     of the tick it came in: before anybody is told of it, and never after. So the
//!     runners know a story the host plays from one a guest has for itself.
//!   - `runClocks`: a guest's clocks run on between two snapshots, from the spawn
//!     that brought the story to the first of them, and without a new one for as
//!     long as a body is carried forward.
//!   - `sweep`: what a guest's own player starts by its name, the host starts.
//!   - `giveUp`: so are the stories of a scene a guest adds itself.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const replication = @import("replication.zig");
const timeline_eval = @import("../story/timeline_eval.zig");
const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Replicated = components.Replicated;
const Timeline = components.Timeline;
const Talk = components.Talk;
const Quests = components.Quests;
const epochOf = @import("scene_record.zig").epochOf;
const Layout = replication.Layout;
const Record = replication.Record;

const stories = .{ Timeline, Talk, Quests };

/// How long, in ticks, a guest runs the clock of a story it has only the spawn
/// of: the first snapshot with it is a round trip away.
pub const alone_ticks: f64 = 60;

/// Which stories an entity is shared with. The fields are the components' names.
pub const Kinds = struct {
    Timeline: bool = false,
    Talk: bool = false,
    Quests: bool = false,

    const names = @typeInfo(Kinds).@"struct".field_names;

    pub fn any(self: Kinds) bool {
        return self.Timeline or self.Talk or self.Quests;
    }
};

/// The stories on `entity` now. A time line has the conversation with it that it
/// may start on the way (`talk_control.findOrGive`).
pub fn kindsOf(world: *const World, entity: Entity) Kinds {
    const films = world.hasComponent(entity, Timeline);
    return .{ .Timeline = films, .Talk = films or world.hasComponent(entity, Talk), .Quests = world.hasComponent(entity, Quests) };
}

/// **What `entity` sends when it is shared with `kinds`**: its own `Replicated`
/// with their names on its list, or one with nothing but them. That one is for
/// everybody wherever they are, and the things under it are judged by themselves,
/// as if it had none (`relevance.zig`). Null when it sends nothing at all.
pub fn specFor(world: *const World, entity: Entity, kinds: Kinds) ?Replicated {
    const own = world.getComponent(entity, Replicated);
    if (own == null and !kinds.any()) return null;
    var spec: Replicated = if (own) |found| found.* else .{ .velocity = false, .always = true, .audience = .parts };
    if (!kinds.any()) return spec;
    // An empty list means its place.
    if (own != null and spec.getFields().len == 0) spec.setFields("Transform");
    inline for (Kinds.names) |name| {
        if (@field(kinds, name)) addName(&spec, name);
    }
    return spec;
}

/// Put a component on the list, when there is room for it.
fn addName(spec: *Replicated, name: []const u8) void {
    if (isListed(spec, name)) return;
    const list = spec.getFields();
    var buffer: [components.replicated_mod.max_fields_len]u8 = undefined;
    const longer = std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ list, if (list.len > 0) "," else "", name }) catch return;
    spec.setFields(longer);
}

/// Whether the whole component is on the list, not one field of it.
fn isListed(spec: *const Replicated, name: []const u8) bool {
    var items = std.mem.splitScalar(u8, spec.getFields(), ',');
    while (items.next()) |item| if (std.mem.eql(u8, std.mem.trim(u8, item, " \t\r\n"), name)) return true;
    return false;
}

// ─── Everybody's ─────────────────────────────────────────────────────────────

/// What a machine in a match knows of the stories it has marked.
pub const Marks = struct {
    /// Which world it was, and its revision then: who was born later came since.
    epoch: ?u64 = null,
    seen: u64 = 0,
    /// Who has a story the others know nothing of, and when they were born: said once each.
    alone: std.AutoHashMapUnmanaged(Entity, u64) = .empty,

    pub fn deinit(self: *Marks, allocator: Allocator) void {
        self.alone.deinit(allocator);
    }

    /// The next match begins anew.
    pub fn reset(self: *Marks) void {
        self.epoch = null;
        self.alone.clearRetainingCapacity();
    }
};

/// **Every story of a scene the game has just come to, and those that came since the
/// last call**, is sent from here on. Nobody was told of them yet: what is sent of a
/// thing never changes under a guest. In the world itself, so a replay of the host's
/// frames makes the same one of it.
pub fn tend(marks: *Marks, allocator: Allocator, world: *World) error{OutOfMemory}!void {
    const epoch = epochOf(world);
    const is_new = marks.epoch != epoch;
    inline for (stories) |Component| {
        for (world.entitiesWith(Component)) |entity| {
            const kinds = kindsOf(world, entity);
            if (isSent(world, entity, kinds)) continue;
            const is_untold = is_new or world.bornAfter(entity, marks.seen);
            if (is_untold) try mark(world, entity, kinds);
            if (isSent(world, entity, kinds)) continue;
            const birth = world.entity_table.birth(entity);
            const said = try marks.alone.getOrPut(allocator, entity);
            if (said.found_existing and said.value_ptr.* == birth) continue;
            said.value_ptr.* = birth;
            const who = world.getName(entity) orelse "an entity";
            if (is_untold) {
                log.warn("net: only the host has the {s} of {s}: the fields its Replicated names leave no room for one more (docs/NETWORKING.md)", .{ nameOf(Component), who });
            } else log.warn("net: {s} got a {s} in the middle of the match, and only the host has it: start one by its name, and it gets an entity of its own (docs/NETWORKING.md)", .{ who, nameOf(Component) });
        }
    }
    marks.epoch = epoch;
    marks.seen = world.write_revision;
}

/// The stories of the scene a guest's game has just come to are the host's to play.
pub fn markScene(world: *World) error{OutOfMemory}!void {
    inline for (stories) |Component| {
        for (world.entitiesWith(Component)) |entity| try mark(world, entity, kindsOf(world, entity));
    }
}

fn nameOf(comptime Component: type) []const u8 {
    return comptime @typeName(Component)[std.mem.lastIndexOfScalar(u8, @typeName(Component), '.').? + 1 ..];
}

/// Whether what `entity` sends has all of `kinds` in it.
fn isSent(world: *const World, entity: Entity, kinds: Kinds) bool {
    const spec = world.getComponent(entity, Replicated) orelse return false;
    inline for (Kinds.names) |name| if (@field(kinds, name) and !isListed(spec, name)) return false;
    return true;
}

/// Write down in this world that the host shares `entity` with `kinds`.
pub fn mark(world: *World, entity: Entity, kinds: Kinds) error{OutOfMemory}!void {
    const spec = specFor(world, entity, kinds) orelse return;
    world.setComponent(entity, Replicated, spec) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

// ─── A guest's ───────────────────────────────────────────────────────────────

/// **The clocks of `entity`'s stories at the moment this machine draws**, `ticks`
/// after the snapshot `older`: they run at a speed that is known, so they run on
/// from it, no further than `newer` says when it is of the same run. So a
/// snapshot that was lost does not stop a film, and one that goes round, or was
/// moved, never slides through what lies between. The moment a conversation
/// begins at comes with the conversation, and not a frame before it.
pub fn runClocks(world: *World, layout: *const Layout, entity: Entity, older: *const Record, newer: ?*const Record, ticks: f64) void {
    const seconds = ticks / 60;
    if (world.getComponent(entity, Timeline)) |line| {
        const stride = if (line.state == .playing and !line.waiting) line.speed * seconds else 0;
        if (valueIn(layout, "Timeline", "time", older)) |time| {
            var limit = if (newer) |next| valueIn(layout, "Timeline", "time", next) else null;
            // It waits a tick into the conversation (`timeline_runner.run`).
            const waits = if (newer) |next| (valueIn(layout, "Timeline", "waiting", next) orelse 0) != 0 else false;
            if (waits and stride > 0) limit = limit.? - 2 / timeline_eval.ticks_per_second;
            world.getComponentMut(entity, Timeline).?.time = runOn(time, stride, limit);
        }
    }
    if (world.getComponent(entity, Talk)) |talk| {
        const stride = if (talk.state == .off) 0 else seconds;
        if (valueIn(layout, "Talk", "time", older)) |time| {
            world.getComponentMut(entity, Talk).?.time = runOn(time, stride, if (newer) |next| valueIn(layout, "Talk", "time", next) else null);
        }
    }
}

/// `time` and `stride` more, up to `limit` when that lies ahead.
fn runOn(time: f64, stride: f64, limit: ?f64) f64 {
    const end = limit orelse return time + stride;
    if (stride >= 0) return if (end >= time) @min(time + stride, end) else time + stride;
    return if (end <= time) @max(time + stride, end) else time + stride;
}

/// What a record says of one field of the component called `component`.
fn valueIn(layout: *const Layout, component: []const u8, field: []const u8, record: *const Record) ?f64 {
    for (layout.slots, record.values) |slot, value| {
        const descriptor = slot.descriptor orelse continue;
        if (slot.source != .field or !std.mem.eql(u8, descriptor.name, field)) continue;
        if (std.mem.eql(u8, slot.meta.name, component)) return replication.slotFloat(slot, value);
    }
    return null;
}

/// **What a guest's own player started by its name, the host starts**: the same
/// script runs there, for the same player, and its story comes back for
/// everybody. The entity the name was given here (`by_name.findOrMake`), after the
/// world stood at `revision`, goes. In the step that brought another world nothing
/// ran in that one yet.
pub fn sweep(world: *World, revision: u64) void {
    if (epochOf(world) != revision >> world_mod.world_epoch_shift) return;
    inline for (stories) |Component| {
        var index: usize = 0;
        while (index < world.entitiesWith(Component).len) {
            const entity = world.entitiesWith(Component)[index];
            // The last one takes its place.
            if (world.bornAfter(entity, revision) and isOnlyThat(world, entity)) world.destroyEntity(entity) else index += 1;
        }
    }
}

/// **A scene a guest's game added by itself** has the host's stories in it: the host
/// tells of its own when it adds that scene too, so the guest's copy would be the same
/// film a second time. With nothing else on it the entity goes as well.
pub fn giveUp(world: *World, entity: Entity) void {
    var had = false;
    inline for (stories) |Component| if (world.hasComponent(entity, Component)) {
        world.removeComponent(entity, Component);
        had = true;
    };
    if (!had) return;
    if (world.getChildren(entity)) |children| if (children.len > 0) return;
    if (world.hasComponent(entity, components.Transform)) world.removeComponent(entity, components.Transform);
    if (isOnlyThat(world, entity)) world.destroyEntity(entity);
}

/// Whether an entity has one component and no more.
fn isOnlyThat(world: *const World, entity: Entity) bool {
    var all = world.componentsOf(entity);
    return all.next() != null and all.next() == null;
}

test {
    _ = @import("story_share_tests.zig");
}
