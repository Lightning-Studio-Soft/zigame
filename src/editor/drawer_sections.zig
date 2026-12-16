//! **A long card folds the fields nobody set.** A `FieldDescriptor` may name a
//! section (`.section = "Clear coat"`); the neighbours that share the name are
//! drawn under one heading row, closed while every one of them holds its
//! default and open when one is set. Only the inspector reads the name: the
//! scene file, the schema, Lua and the digest do not know it.
//!
//! A heading is a button: a tab stop, Enter and Space, and Left and Right as
//! in the scene tree. Closed over a value somebody set, it says so
//! ("Clear coat · 0.8").

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const serialization = @import("../scene/serialization.zig");
const layout = @import("layout.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_multi = @import("drawer_multi.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const Entity = api.Entity;
const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentMeta = component_meta.ComponentMeta;
const InspectDrawer = inspect_drawer.InspectDrawer;

/// Where the run of fields that starts at `first` ends: the neighbours that
/// share its section. Fields with no section are a run of their own.
pub fn runEnd(fields: []const FieldDescriptor, first: usize) usize {
    var end = first + 1;
    while (end < fields.len and std.mem.eql(u8, fields[end].section, fields[first].section)) end += 1;
    return end;
}

/// Most headings remembered at once. With more, the one met longest ago goes
/// back to the rule.
const remembered_max: usize = 32;

/// **What the drawer remembers about its headings**, while the editor runs.
pub const Sections = struct {
    slots: [remembered_max]Slot = @splat(.{}),
    next: usize = 0,

    pub const Slot = struct {
        /// The component's name and the section's, hashed; 0 is a free slot.
        key: u64 = 0,
        /// What the person last chose with the heading, for every entity; null
        /// until they touch it, when `open` decides.
        chosen: ?bool = null,
        /// The entity this section opened for because a field was set. It stays
        /// open for that one, so a slider dragged back to its default does not
        /// take its own row away.
        opened_for: ?Entity = null,

        /// Whether the section is open for `entity`, with or without a field set.
        pub fn open(self: *Slot, entity: Entity, any_set: bool) bool {
            if (any_set) self.opened_for = entity;
            if (self.opened_for != entity) self.opened_for = null;
            return self.chosen orelse (self.opened_for != null);
        }
    };

    /// The slot of `section` of the component named `component`.
    pub fn slot(self: *Sections, component: []const u8, section: []const u8) *Slot {
        var hash = std.hash.Wyhash.init(0);
        hash.update(component);
        hash.update("\x00");
        hash.update(section);
        const key = @max(1, hash.final());
        for (&self.slots) |*held| {
            if (held.key == key) return held;
        }
        const taken = &self.slots[self.next];
        self.next = (self.next + 1) % remembered_max;
        taken.* = .{ .key = key };
        return taken;
    }
};

/// How many of a section's fields are set, and the number its first field
/// holds when that one is set and is one number for everything selected.
pub const Set = struct {
    count: usize = 0,
    amount: ?f64 = null,
};

const heading_text_max: usize = 96;

/// What a heading says: the section's name, and while it is closed over set
/// fields, the first field's value or else how many are set.
pub fn headingText(buffer: *[heading_text_max]u8, name: []const u8, open: bool, set: Set) []const u8 {
    if (open or set.count == 0) return name;
    const amount = set.amount orelse
        return std.fmt.bufPrint(buffer, "{s} · {d} set", .{ name, set.count }) catch name;
    var number_buffer: [drawer_fields.number_text_max]u8 = undefined;
    const number = drawer_fields.writeNumberText(&number_buffer, @floatCast(amount));
    if (set.count == 1) return std.fmt.bufPrint(buffer, "{s} · {s}", .{ name, number }) catch name;
    return std.fmt.bufPrint(buffer, "{s} · {s} and {d} more", .{ name, number, set.count - 1 }) catch name;
}

/// Which of `fields` are set, for anything selected: not at the component's
/// default, or an override of the entity's prefab (which may be the default).
fn setFields(self: *const InspectDrawer, session: *Session, entity: Entity, meta: *const ComponentMeta, fields: []const FieldDescriptor) Set {
    var set: Set = .{};
    const defaults = meta.default_bytes orelse return set;
    const primary = [1]Entity{entity};
    const entities = if (self.edit_set.len > 1) self.edit_set else &primary;
    for (fields, 0..) |*descriptor, index| {
        const any = for (entities) |one| {
            const ptr = session.world.getComponentByMeta(one, meta) orelse continue;
            if (!serialization.atDefault(descriptor, ptr, defaults.ptr)) break true;
        } else self.fieldIsOverride(meta, descriptor);
        if (!any) continue;
        set.count += 1;
        if (index != 0 or drawer_multi.mixedLanes(&session.world, meta, descriptor, entities).any()) continue;
        const ptr = session.world.getComponentByMeta(entity, meta) orelse continue;
        set.amount = switch (descriptor.field_type) {
            .float => field_access.readFloat(ptr, descriptor),
            .int => @floatFromInt(field_access.readInt(ptr, descriptor)),
            else => null,
        };
    }
    return set;
}

/// **One section's heading row.** True when its fields are drawn under it this
/// frame. A press shows on the next one, so a number box being typed in is
/// drawn once more without the keyboard and keeps what was typed.
pub fn drawHeading(self: *InspectDrawer, session: *Session, entity: Entity, meta: *const ComponentMeta, fields: []const FieldDescriptor, key: usize) bool {
    const theme = ds.tokens.current;
    const name = fields[0].section;
    const set = setFields(self, session, entity, meta, fields);
    const slot = self.sections.slot(meta.name, name);
    const pointed = for (fields) |*descriptor| {
        if (self.fieldIsTagged(meta, descriptor)) break true;
    } else false;
    const open = slot.open(entity, set.count > 0) or pointed;

    const focus_before = dvui.lastFocusedIdInFrame();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = key, .expand = .horizontal });
    defer row.deinit();
    var buffer: [heading_text_max]u8 = undefined;
    const heading = layout.button(@src(), headingText(&buffer, name, open, set), .ghost)
        .idExtra(key)
        .expand(.horizontal)
        .gravityX(0)
        .padding(ds.paddingXY(theme.space_2xs, 0))
        .iconFirst();
    // Two names: the name is the picture's key in dvui's icon cache.
    const pressed = if (open)
        heading.icon("section_open", ds.icons.chevron_down).draw()
    else
        heading.icon("section_shut", ds.icons.chevron_right).draw();
    var wanted = if (pressed) !open else open;

    if (dvui.lastFocusedIdInFrameSince(focus_before)) |focused| {
        for (dvui.events()) |*event| {
            if (event.evt != .key or !dvui.eventMatch(event, .{ .id = focused, .r = row.data().borderRectScale().r })) continue;
            const stroke = event.evt.key;
            if (stroke.action == .up or stroke.mod != .none) continue;
            wanted = switch (stroke.code) {
                .left => false,
                .right => true,
                else => continue,
            };
            event.handle(@src(), row.data());
        }
    }
    if (wanted != open) {
        slot.chosen = wanted;
        dvui.refresh(null, @src(), row.data().id);
    }
    return open;
}
