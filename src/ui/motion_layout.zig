//! **What a layout says of a screen's movements** (docs/UI.md -> "Movement"; how far they
//! are is `motions.zig`'s): which widgets came into sight, whether what each movement waits
//! for is so, what it watches, and which widgets are only still there because they say how
//! they go.
//!
//! Only the player's own layout says anything: a second picture of the screen, a file that
//! is looked at and the checks have everything where it stands at rest.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const conditions = @import("conditions.zig");
const data = @import("data.zig");
const layout = @import("layout.zig");
const motions_mod = @import("motions.zig");
const popup = @import("popup.zig");
const strings_mod = @import("strings.zig");
const values = @import("values.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");

const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const Motion = motions_mod.Motion;
const Motions = motions_mod.Motions;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Error = Pass.Error;

/// A layout begins. It is told nothing of movements when nothing on the screen moves.
pub fn begin(pass: *Pass) void {
    const options = pass.options;
    const view = options.view orelse return;
    if (options.is_design or options.is_stopped or options.arena == null or !popup.leads(pass)) return;
    if (pass.world.entitiesWith(Motion).len == 0 and view.motions.isEmpty()) return;
    view.motions.begin();
    pass.moves = &view.motions;
}

pub fn finish(pass: *Pass) void {
    if (pass.moves) |motions| motions.finish();
}

fn keyOf(pass: *const Pass, entity: Entity) motions_mod.Key {
    return .{ .entity = entity, .row = pass.row.identity };
}

/// **A widget is about to be laid out** at `raw`: what of it is new begins.
pub fn meet(pass: *Pass, entity: Entity, kind: layout.Kind, raw: Rect) Error!void {
    const motions = pass.moves orelse return;
    const motion = pass.world.getComponent(entity, Motion) orelse return;
    // A widget's own way back is asked for among its siblings (`isDrawn`).
    if (kind == .screen) motions.stays(entity, motion);
    var facts: [motions_mod.max_moves]motions_mod.Fact = @splat(.{});
    const states = pass.statesOf(entity);
    for (motion.getMoves(), facts[0..motion.getMoves().len]) |*move, *fact| {
        fact.is_on = move.when_len == 0 or conditions.met(move.getWhen(), &pass.scope);
        switch (move.on) {
            .focus => fact.is_on = fact.is_on and states.contains(.focus),
            .press => fact.is_on = fact.is_on and states.contains(.pressed),
            .change, .rise, .fall => fact.seen = if (move.of_len != 0) seenIn(pass, move.getOf()) else seenOf(pass, entity, kind),
            // Where the pointer is, the hands say (`point`).
            .show, .hide, .hover, .always, .call => {},
        }
    }
    const list = pass.row.list;
    const track = try motions.meet(pass.options.view.?.allocator, .{
        .key = keyOf(pass, entity),
        .list = list,
        .comes = list == null_entity or motions.isNewRow(list, pass.row.identity),
    }, motion, &facts);
    if (track.leaves == null) track.place = .{ raw.x, raw.y, raw.w, raw.h };
}

/// It is laid out, and everything in it: node `index` and those after it.
pub fn close(pass: *Pass, entity: Entity, index: usize) void {
    const motions = pass.moves orelse return;
    const track = motions.trackOf(keyOf(pass, entity)) orelse return;
    const nodes = pass.out.items;
    if (index >= nodes.len) return;
    const own = &nodes[index];
    var many: u32 = 0;
    for (nodes[index + 1 ..]) |*node| {
        if (node.parent == index and isOneOf(own, node)) many += 1;
    }
    track.many = @max(many, 1);
    if (track.leaves == null) return;
    for (nodes[index..]) |*node| {
        node.leaves = true;
        node.is_ghost = true;
        node.focusable = false;
        node.focused = false;
        node.tells = false;
        node.lifts = false;
    }
}

/// Whether `node`, which is right in `owner`, is one of those that `Move.each` is about: a
/// list's rows, a panel's widgets.
pub fn isOneOf(owner: *const Node, node: *const Node) bool {
    return node.part == if (owner.kind == .list) layout.Part.row else layout.Part.none;
}

/// The numbers of a widget that has one that runs, once it is laid out.
pub fn counterOf(pass: *Pass, entity: Entity) ?motions_mod.Counter {
    const motions = pass.moves orelse return null;
    const motion = pass.world.getComponent(entity, Motion) orelse return null;
    for (motion.getMoves()) |*move| {
        if (move.kind == .count) break;
    } else return null;
    const track = motions.trackOf(keyOf(pass, entity)) orelse return null;
    return .{ .motions = motions, .track = track, .motion = motion };
}

// ─── What goes ───────────────────────────────────────────────────────────────

/// One that is gone and still drawn, before which of those that are there.
pub const Going = struct { entity: Entity, before: usize };

/// `Pass.childrenOf`, and among them the widgets that are on their way out.
pub fn childrenOf(pass: *Pass, parent: Entity) Error![]Entity {
    var children: std.ArrayList(Entity) = .empty;
    if (parent == null_entity) {
        try pass.world.appendRoots(pass.working, &children);
    } else {
        try children.appendSlice(pass.working, pass.world.getChildren(parent) orelse &.{});
    }
    var kept: usize = 0;
    for (children.items) |entity| {
        if (layout.kindOf(pass.world, entity) == null or !isDrawn(pass, entity)) continue;
        children.items[kept] = entity;
        kept += 1;
    }
    return children.items[0..kept];
}

/// Whether a widget is there, or on its way out.
fn isDrawn(pass: *Pass, entity: Entity) bool {
    const is_there = pass.isShown(entity);
    // A row of a list is there or it is not, and so is what is in it.
    if (!pass.row.isNone()) return is_there;
    const motion = pass.world.getComponent(entity, Motion) orelse return is_there;
    if (!is_there) return pass.moves.?.lingers(entity, motion);
    pass.moves.?.stays(entity, motion);
    return true;
}

/// **What goes takes no room**: the others close up at once, and it is drawn where it was,
/// among those it stood between. Null when none does.
pub fn takeOut(pass: *Pass, children: *[]Entity) Error!?[]const Going {
    const motions = pass.moves.?;
    var going: std.ArrayList(Going) = .empty;
    var kept: usize = 0;
    for (children.*) |entity| {
        const track = motions.trackOf(keyOf(pass, entity));
        if (track != null and track.?.leaves != null) {
            try going.append(pass.working, .{ .entity = entity, .before = kept });
            continue;
        }
        children.*[kept] = entity;
        kept += 1;
    }
    children.* = children.*[0..kept];
    return if (going.items.len == 0) null else going.items;
}

/// Those of them that are drawn before child number `place`.
pub fn emitGoing(pass: *Pass, going: []const Going, place: usize, parent_index: ?usize, depth: u16) Error!void {
    for (going) |*one| {
        if (one.before != place) continue;
        const track = pass.moves.?.trackOf(keyOf(pass, one.entity)) orelse continue;
        const was = track.place;
        try pass.emit(one.entity, parent_index, .{ .x = was[0], .y = was[1], .w = was[2], .h = was[3] }, depth);
    }
}

// ─── What is watched ─────────────────────────────────────────────────────────

/// What a widget shows, for a movement that names nothing itself.
fn seenOf(pass: *Pass, entity: Entity, kind: layout.Kind) motions_mod.Seen {
    const world = pass.world;
    switch (kind) {
        .text => {
            const text = world.getComponent(entity, components.Text).?;
            return if (pass.fillsLines()) seenIn(pass, text.getTemplate()) else seenAs(text.getText());
        },
        .button => {
            const button = world.getComponent(entity, components.Button).?;
            return if (pass.fillsLines()) seenIn(pass, button.getLabel()) else seenAs(button.getText());
        },
        .image => return seenIn(pass, world.getComponent(entity, components.Image).?.getTexture()),
        .model => {
            const view = world.getComponent(entity, components.ModelView).?;
            return seenIn(pass, if (view.entity_len != 0) view.getEntity() else view.getModel());
        },
        .bar => {
            const bar = world.getComponent(entity, components.Bar).?;
            const number = pass.valueInRow(bar) orelse bar.value;
            return .{ .hash = @bitCast(number), .number = number };
        },
        .slider, .toggle, .tabs, .dropdown => {
            const holder = values.Holder.of(world, entity) orelse return .{};
            var buffer: [words.value_room]u8 = undefined;
            return seenValue(holder.read(pass.row.identity, pass.options.view, &pass.scope, &buffer));
        },
        // A panel in a list's row stands for all of the row.
        .panel => return .{ .hash = if (pass.scope.row) |row| row.revision else 0 },
        else => return .{},
    }
}

fn seenValue(value: data.Value) motions_mod.Seen {
    var buffer: [words.value_room]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    value.write(&writer) catch {};
    return .{ .hash = std.hash.Wyhash.hash(7, writer.buffered()), .number = value.asNumber() };
}

fn seenAs(text: []const u8) motions_mod.Seen {
    return .{ .hash = std.hash.Wyhash.hash(7, text) };
}

/// What a line says here, and the first number in it.
fn seenIn(pass: *Pass, line: []const u8) motions_mod.Seen {
    const source = strings_mod.spoken(pass.scope.strings, line);
    var buffer: [data.max_text_len + 1024]u8 = undefined;
    var seen = seenAs(words.into(&buffer, source, &pass.scope));
    var numbers = Numbers{ .scope = &pass.scope };
    components.variables_mod.forEachBinding(source, &numbers, Numbers.read);
    seen.number = numbers.first;
    return seen;
}

const Numbers = struct {
    scope: *const words.Scope,
    first: ?f64 = null,

    fn read(self: *Numbers, written: []const u8) void {
        if (self.first != null) return;
        var buffer: [words.value_room]u8 = undefined;
        const value = self.scope.exact(words.Name.of(written).name, &buffer) orelse return;
        self.first = value.asNumber();
    }
};

/// **What the pointer is on**: node `index` and all it is in, for those that move while it
/// is there. Null is nothing.
pub fn point(motions: *Motions, nodes: []const Node, index: ?usize) void {
    for (motions.tracks.values()) |*track| track.is_pointed = false;
    var at = index;
    while (at) |place| {
        const node = &nodes[place];
        const row = if (node.row >= view_mod.first_piece) 0 else node.row;
        if (motions.trackOf(.{ .entity = node.entity, .row = row })) |track| track.is_pointed = true;
        at = node.parent;
    }
}

test {
    _ = @import("motion_layout_tests.zig");
}
