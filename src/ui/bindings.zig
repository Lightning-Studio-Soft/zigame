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

/// Everything a binding may reach.
pub const Sources = struct {
    /// The game's world: where `{variables}` and `Component.field` live. Null
    /// when the screen IS the game (an editor preview of a screen on its own).
    game: ?*const World = null,
    registry: ?*const ComponentRegistry = null,
    strings: ?*const Table = null,
    /// The host's own names (`{level.name}`); null knows none.
    extra: ?Extra = null,
};

/// Resolve every `Button`, `Text` and `Bar` on `screen`. Cheap by
/// construction: a line with no `@` and no `{` costs one scan of its bytes.
pub fn resolve(screen: *World, sources: Sources) void {
    for (screen.entitiesWith(components.Text)) |entity| {
        const template = blk: {
            const text = screen.getComponent(entity, components.Text) orelse continue;
            break :blk text.getTemplate();
        };
        var buffer: [max_line + 1]u8 = undefined;
        const shown = resolveLine(template, sources, &buffer);
        const text = screen.getComponentMut(entity, components.Text) orelse continue;
        if (shown) |line| text.setResolved(line) else text.clearResolved();
    }
    for (screen.entitiesWith(components.Button)) |entity| {
        const template = blk: {
            const button = screen.getComponent(entity, components.Button) orelse continue;
            break :blk button.getLabel();
        };
        var buffer: [max_line + 1]u8 = undefined;
        const shown = resolveLine(template, sources, &buffer);
        const button = screen.getComponentMut(entity, components.Button) orelse continue;
        if (shown) |line| button.setResolved(line) else button.clearResolved();
    }
    for (screen.entitiesWith(components.Bar)) |entity| {
        const source = blk: {
            const bar = screen.getComponent(entity, components.Bar) orelse continue;
            break :blk bar.getSource();
        };
        const read = readNumber(source, sources);
        const bar = screen.getComponentMut(entity, components.Bar) orelse continue;
        if (read) |value| {
            bar.value = @floatCast(value);
            bar.resolved = true;
        } else if (source.len > 0) {
            bar.value = 0;
            bar.resolved = false;
        }
    }
}

/// One line through both substitutions, or null when it needs neither (the
/// authored text is already what is drawn). One too long for `buffer` ends with
/// a whole letter.
pub fn resolveLine(template: []const u8, sources: Sources, buffer: []u8) ?[]const u8 {
    var line = template;
    var keyed: []const u8 = "";
    if (strings_mod.keyOf(template)) |key| {
        const table = sources.strings orelse return null;
        keyed = table.lookup(key) orelse return null;
        line = keyed;
    }
    if (!variables.hasBinding(line)) {
        return if (keyed.len == 0) null else line;
    }
    var copy: [max_line + 1]u8 = undefined;
    var text: []const u8 = blk: {
        const kept = letters.whole(line, copy.len);
        @memcpy(copy[0..kept.len], kept);
        break :blk copy[0..kept.len];
    };
    // The host's names first (`{level.time}`), into a second copy: what is
    // left is the game's variables.
    var hosted: [max_line + 1]u8 = undefined;
    if (sources.extra) |extra| text = substituteExtra(text, extra, &hosted);
    const world = sources.game orelse {
        if (sources.extra == null) return if (keyed.len == 0) null else line;
        const kept = letters.whole(text, buffer.len);
        @memcpy(buffer[0..kept.len], kept);
        return buffer[0..kept.len];
    };
    return variables.resolve(world, text, buffer);
}

/// Replace every `{name}` the host answers, leaving `{{` and every other
/// `{name}` exactly as written for the variables pass.
fn substituteExtra(template: []const u8, extra: Extra, out: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    var index: usize = 0;
    while (index < template.len) {
        const char = template[index];
        if (char != '{') {
            writer.writeByte(char) catch break;
            index += 1;
            continue;
        }
        if (index + 1 < template.len and template[index + 1] == '{') {
            writer.writeAll("{{") catch break;
            index += 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, template, index + 1, '}') orelse {
            writer.writeByte(char) catch break;
            index += 1;
            continue;
        };
        var value_buffer: [max_line + 1]u8 = undefined;
        if (extra.lookup(extra.ctx, template[index + 1 .. close], &value_buffer)) |value| {
            // Whole or not at all: half a character is no text.
            if (value.len > out.len - writer.buffered().len) break;
            writer.writeAll(value) catch break;
        } else {
            writer.writeAll(template[index .. close + 1]) catch break;
        }
        index = close + 1;
    }
    return letters.whole(writer.buffered(), out.len);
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
        if (sources.extra) |extra| {
            if (extra.number) |number| {
                if (number(extra.ctx, name)) |value| return value;
            }
        }
        return variables.getNumber(world, name);
    }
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
    const ptr = world.getComponentByMeta(target, meta) orelse return null;
    return switch (field.field_type) {
        .float => field_access.readFloat(ptr, field),
        .int => @floatFromInt(field_access.readInt(ptr, field)),
        .bool => if (field_access.readBool(ptr, field)) 1 else 0,
        else => null,
    };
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
fn firstWith(world: *const World, meta: *const registry_mod.ComponentMeta) ?Entity {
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
