//! **What a widget shows** — resolved once per frame, before the layout
//! (docs/UI.md → "Bindings").
//!
//! Three kinds of text and one kind of number, all of them reaching from the
//! SCREEN's world into the GAME's:
//!
//! ```
//! "@play"                  a key in strings.json
//! "Coins: {coins}"         the game's variables
//! "Player/Health.current"  a component field of a game entity   (Bar.source)
//! "{coins}"                a variable                            (Bar.source)
//! ```
//!
//! The authored line stays in the component and in the file; the resolved one
//! goes into a runtime `display` buffer nothing serialises — the same
//! arrangement `Label` uses, so the drawer still edits what was written
//! (docs/HUD.md → "The text may be a binding").
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const components = @import("../components/mod.zig");
const variables = @import("../components/variables.zig");
const strings_mod = @import("strings.zig");
const names_mod = @import("names.zig");
const words = @import("words.zig");
const button_prompt = @import("button_prompt.zig");
const quest_name = @import("../story/quest_name.zig");
const letters = @import("../util/letters.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const Table = strings_mod.Table;

/// The most bytes a line has once it is resolved.
pub const max_line = components.ui_common.max_text_len;

/// **Names a binding may show beside the game's variables**: the level being
/// played (`{level.name}`, `{level.time}`, docs/UI.md -> "Bindings"), answered
/// by the host. `lookup` writes the text into `buffer` and answers it, or null
/// for a name it does not know (which then goes to the variables).
pub const Extra = struct {
    ctx: *anyopaque,
    lookup: *const fn (ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8,
    /// The same names as a number, for a `Bar.source` (`{setting.volume.music}`
    /// reads 0.7); null when the host has no number for it.
    number: ?*const fn (ctx: *anyopaque, name: []const u8) ?f64 = null,
};

/// The names every host answers besides the player's options, which are
/// `{setting.fullscreen}`, `{setting.render_scale}`, `{setting.frame_rate}`,
/// `{setting.still}`, `{setting.language}` and `{setting.volume.<bus>}`. The
/// last four here are what the player is asked (`ops/question_ops.zig`).
pub const host_names = [_][]const u8{
    "level.name",   "level.number", "level.count", "level.time", "level.best_time", "level.best_score", "level.next",
    "ask.question", "ask.title",    "ask.yes",     "ask.no",
};

/// Whether a host answers to `name` (`{level.time}`, `{setting.volume.music}`,
/// `{action:jump}`, `{quest.title}`): what `check` takes beside the variables. Whether
/// the game has that action or quest is judged with the line it is in.
pub fn isHostName(name: []const u8) bool {
    if (std.mem.eql(u8, name, time_name) or button_prompt.isPrompt(name) or quest_name.read(name) != null) return true;
    for (host_names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    // Any value of what is dragged (`ops/carry_ops.zig`).
    if (std.mem.startsWith(u8, name, "drag.")) return true;
    for ([_][]const u8{ still_name, language_name, language_words_name }) |own| if (std.mem.eql(u8, name, own)) return true;
    if (std.mem.startsWith(u8, name, "setting.")) return @import("../components/setting.zig").kindOf(name["setting.".len..]) != null;
    return false;
}

/// Whether the player wants what moves on the screens to keep still (`ops/motion_ops.zig`).
pub const still_name = "setting.still";

/// The language the game speaks, `de`, and what that calls itself, `Deutsch`
/// (`ops/language_ops.zig`). The first is what a widget is bound to.
pub const language_name = "setting.language";
pub const language_words_name = "setting.language.name";

/// `{time}`: the seconds the game has run, as `zigame.time.elapsed()` says them. A
/// variable of the game's called so goes first.
pub const time_name = "time";

/// Everything a binding may reach.
pub const Sources = struct {
    /// The game's world: where `{variables}` and `Component.field` live. Null
    /// when the screen IS the game (an editor preview of a screen on its own).
    game: ?*const World = null,
    registry: ?*const ComponentRegistry = null,
    strings: ?*const Table = null,
    /// The host's own names (`{level.name}`); null knows none.
    extra: ?Extra = null,
    /// What `{time}` says; null is no clock.
    time: ?f64 = null,
    /// The screen's own names (`{Bag.selected.price}`); null knows none.
    own: ?names_mod.Own = null,
};

/// Resolve every `Button`, `Text` and `Bar` on `screen`. Cheap by
/// construction: a line with no `@` and no `{` costs one scan of its bytes, and
/// a widget is written to only when what it shows is something else now, so a
/// screen where nothing changed stays as it was laid out (`kept.zig`).
///
/// What is under a list is left alone: it is a template, and says something else
/// in every row.
pub fn resolve(screen: *World, sources: Sources) void {
    const has_lists = screen.entitiesWith(components.List).len != 0;
    for (screen.entitiesWith(components.Text)) |entity| {
        if (has_lists and isInTemplate(screen, entity)) continue;
        const text = screen.getComponent(entity, components.Text) orelse continue;
        var buffer: [max_line + 1]u8 = undefined;
        const shown = resolveLine(text.getTemplate(), sources, &buffer);
        if (isShowing(text.display_resolved, text.getText(), shown)) continue;
        const written = screen.getComponentMut(entity, components.Text) orelse continue;
        if (shown) |line| written.setResolved(line) else written.clearResolved();
    }
    for (screen.entitiesWith(components.Button)) |entity| {
        if (has_lists and isInTemplate(screen, entity)) continue;
        const button = screen.getComponent(entity, components.Button) orelse continue;
        var buffer: [max_line + 1]u8 = undefined;
        const shown = resolveLine(button.getLabel(), sources, &buffer);
        if (isShowing(button.display_resolved, button.getText(), shown)) continue;
        const written = screen.getComponentMut(entity, components.Button) orelse continue;
        if (shown) |line| written.setResolved(line) else written.clearResolved();
    }
    for (screen.entitiesWith(components.Bar)) |entity| {
        if (has_lists and isInTemplate(screen, entity)) continue;
        const bar = screen.getComponent(entity, components.Bar) orelse continue;
        const source = bar.getSource();
        if (source.len == 0 and bar.getMaxSource().len == 0) continue;
        // One a script fills has no source, and may still be full at what the game says.
        const read: ?f64 = if (source.len == 0) bar.value else readNumber(source, sources);
        const value: f32 = if (read) |number| @floatCast(number) else 0;
        const resolved = if (source.len == 0) bar.resolved else read != null;
        const full = readNumber(bar.getMaxSource(), sources);
        const top: f32 = if (full) |number| @floatCast(number) else 0;
        if (bar.resolved == resolved and bar.value == value and bar.has_top == (full != null) and bar.top == top) continue;
        const written = screen.getComponentMut(entity, components.Bar) orelse continue;
        written.value = value;
        written.resolved = resolved;
        written.top = top;
        written.has_top = full != null;
    }
}

/// Whether a widget that shows `current` already shows `shown` (null: the line
/// as it is written). A line longer than the widget keeps is cut the way the widget
/// cuts it (`ui_common.setString`), or it would be another one in every frame.
fn isShowing(has_line: bool, current: []const u8, shown: ?[]const u8) bool {
    const line = shown orelse return !has_line;
    return has_line and std.mem.eql(u8, current, letters.whole(line, max_line));
}

/// Whether a widget is under a list.
pub fn isInTemplate(screen: *const World, entity: Entity) bool {
    var above = screen.getParent(entity);
    for (0..32) |_| {
        const parent = above orelse return false;
        if (screen.getComponent(parent, components.List) != null) return true;
        above = screen.getParent(parent);
    }
    return false;
}

/// One line with its key looked up and its values in it, or null when it has
/// neither (the authored text is already what is drawn).
pub fn resolveLine(template: []const u8, sources: Sources, buffer: []u8) ?[]const u8 {
    var line = template;
    var is_keyed = false;
    if (strings_mod.keyOf(template)) |key| {
        const table = sources.strings orelse return null;
        if (table.lookup(key) == null) return null;
        line = table.resolve(template);
        is_keyed = true;
    } else if (sources.strings) |table| if (table.long != null) {
        line = table.resolve(template);
        is_keyed = true;
    };
    const knows_none = sources.game == null and sources.extra == null and sources.own == null;
    if (knows_none or !variables.hasBinding(line)) return if (is_keyed) line else null;
    var names = names_mod.Names{ .sources = sources, .own = sources.own };
    return words.into(buffer, line, &.{ .outside = names.outside(), .strings = sources.strings });
}

/// A `Bar.source`: `{variable}`, `Component.field` or `Name/Component.field`.
/// Null when nothing answers to it — which is what makes a broken bar read
/// empty rather than full.
pub fn readNumber(source: []const u8, sources: Sources) ?f64 {
    if (source.len == 0) return null;
    const world = sources.game orelse return null;
    if (source[0] == '{') {
        if (source[source.len - 1] != '}') return null;
        const name = source[1 .. source.len - 1];
        if (sources.extra) |extra| if (extra.number) |number| {
            if (number(extra.ctx, name)) |value| return value;
        };
        if (variables.getNumber(world, name)) |value| return value;
        var names = names_mod.Names{ .sources = sources, .own = sources.own };
        var buffer: [words.value_room]u8 = undefined;
        const value = words.single(source, &.{ .outside = names.outside() }, &buffer) orelse return null;
        return value.asNumber();
    }
    const found = fieldOf(source, sources) orelse return null;
    return switch (found.field.field_type) {
        .float => field_access.readFloat(found.ptr, found.field),
        .int => @floatFromInt(field_access.readInt(found.ptr, found.field)),
        .bool => if (field_access.readBool(found.ptr, found.field)) 1 else 0,
        else => null,
    };
}

/// One field of a component that is in the game now.
pub const FieldHit = struct { ptr: [*]const u8, field: *const registry_mod.FieldDescriptor };

/// `Component.field` of the first entity with one, or `Name/Component.field`.
pub fn fieldOf(source: []const u8, sources: Sources) ?FieldHit {
    const world = sources.game orelse return null;
    const target = targetOf(source, sources) orelse return null;
    const ptr = world.getComponentByMeta(target.entity, target.meta) orelse return null;
    return .{ .ptr = ptr, .field = target.field };
}

/// Whose field `Component.field` or `Name/Component.field` is.
pub const Target = struct { entity: Entity, meta: *const registry_mod.ComponentMeta, field: *const registry_mod.FieldDescriptor };

/// The same for whoever writes there: the entity and which field of it.
pub fn targetOf(source: []const u8, sources: Sources) ?Target {
    const world = sources.game orelse return null;
    const registry = sources.registry orelse return null;

    var rest = source;
    var entity: ?Entity = null;
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        entity = findByName(world, rest[0..slash]) orelse return null;
        rest = rest[slash + 1 ..];
    }
    const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse return null;
    const meta = registry.getMetaByName(rest[0..dot]) orelse return null;
    const field = meta.field(rest[dot + 1 ..]) orelse return null;
    const target = entity orelse firstWith(world, meta) orelse return null;
    return .{ .entity = target, .meta = meta, .field = field };
}

/// The lowest-id entity with this name, so a scene with two behaves the same
/// way twice (the rule `reactions.findByName` follows).
pub fn findByName(world: *const World, name: []const u8) ?Entity {
    var found: ?Entity = null;
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const candidate = world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, candidate, name)) continue;
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// The lowest-id entity carrying this component — what a source with no entity
/// name in it means ("the Health in this scene").
pub fn firstWith(world: *const World, meta: *const registry_mod.ComponentMeta) ?Entity {
    var found: ?Entity = null;
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        if (!world.hasComponentByMeta(entity, meta)) continue;
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

test {
    _ = @import("bindings_tests.zig");
}
