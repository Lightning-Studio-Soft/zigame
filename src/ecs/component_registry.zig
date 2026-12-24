/// Component Registry — central catalog of all registered component types.
///
/// The registry stores `ComponentMeta` for each component type, enabling:
/// - Auto-generated inspector UI (no per-component UI code)
/// - Scene serialization/deserialization (driven by field descriptors)
/// - AI discoverability (query what components exist and their fields)
/// - Lua scripting bindings (automatic property access)
///
/// Registration is comptime-driven: call `register()` with a type and its metadata.
/// Runtime queries use `getMeta()` by type ID.
const std = @import("std");
const component_meta = @import("component_meta.zig");
const old_name = @import("old_name.zig");

pub const ComponentMeta = component_meta.ComponentMeta;
pub const DynamicFields = component_meta.DynamicFields;
pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const FieldType = component_meta.FieldType;
pub const typeId = component_meta.typeId;

/// Maximum number of registered component types.
const MAX_COMPONENTS: usize = 256;

/// Component Registry — stores metadata for all registered component types.
pub const ComponentRegistry = struct {
    /// Registered component metadata, indexed by insertion order.
    metas: [MAX_COMPONENTS]ComponentMeta = undefined,
    /// Number of registered component types.
    len: usize = 0,
    /// Lookup: type_id → index into metas.
    id_to_index: std.AutoHashMap(u64, usize),
    /// Lookup: name → type_id.
    name_to_id: std.StringHashMap(u64),
    /// Lookup: a name a component had before → which one it is and since when
    /// (`ComponentMeta.was`). Asked only when `name_to_id` has no answer.
    old_names: std.StringHashMap(Old),

    allocator: std.mem.Allocator,

    /// Where per-instance fields come from (script fields, `DynamicFields`).
    /// Null in a registry nobody wired one to, and then `extraFields` is empty
    /// and every component is exactly its metadata.
    dynamic: ?component_meta.DynamicFields = null,

    const Old = struct { type_id: u64, since: []const u8 };

    pub fn init(allocator: std.mem.Allocator) ComponentRegistry {
        return .{
            .metas = undefined,
            .len = 0,
            .id_to_index = std.AutoHashMap(u64, usize).init(allocator),
            .name_to_id = std.StringHashMap(u64).init(allocator),
            .old_names = std.StringHashMap(Old).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ComponentRegistry) void {
        self.id_to_index.deinit();
        self.name_to_id.deinit();
        self.old_names.deinit();
    }

    /// Register a component type with its metadata.
    /// Returns error if already registered or registry is full.
    pub fn register(self: *ComponentRegistry, meta_val: ComponentMeta) !void {
        if (self.id_to_index.contains(meta_val.type_id)) {
            return error.AlreadyRegistered;
        }
        if (self.len >= MAX_COMPONENTS) {
            return error.RegistryFull;
        }
        const idx = self.len;
        self.metas[idx] = meta_val;
        self.len += 1;
        try self.id_to_index.put(meta_val.type_id, idx);
        try self.name_to_id.put(meta_val.name, meta_val.type_id);
        for (meta_val.was) |old| try self.old_names.put(old.name, .{ .type_id = meta_val.type_id, .since = old.since });
    }

    /// **Drop every registration from index `len` on** (by id and by name),
    /// keeping the ones before it where they are, so pointers to them stay
    /// valid. A project's native components are registered after every
    /// built-in, and a rebuild drops them this way before
    /// registering the new ones. `len` at or past `count()` drops nothing.
    pub fn truncate(self: *ComponentRegistry, len: usize) void {
        if (len >= self.len) return;
        for (self.metas[len..self.len]) |*dropped| self.unlist(dropped);
        self.len = len;
    }

    /// **Take the registration at `index` out of reach**: nothing finds it by
    /// name, by id or in the list, and those after it move up one place. A
    /// pointer to it or to one of those means another component from then on.
    /// Answers what `putBack` puts back.
    pub fn takeOut(self: *ComponentRegistry, index: usize) ComponentMeta {
        const taken = self.metas[index];
        self.unlist(&taken);
        std.mem.copyForwards(ComponentMeta, self.metas[index .. self.len - 1], self.metas[index + 1 .. self.len]);
        self.len -= 1;
        self.renumber(index);
        return taken;
    }

    /// Put one `takeOut` took back at the place it had.
    pub fn putBack(self: *ComponentRegistry, index: usize, taken: ComponentMeta) !void {
        if (self.len >= MAX_COMPONENTS) return error.RegistryFull;
        try self.id_to_index.put(taken.type_id, index);
        try self.name_to_id.put(taken.name, taken.type_id);
        for (taken.was) |old| try self.old_names.put(old.name, .{ .type_id = taken.type_id, .since = old.since });
        std.mem.copyBackwards(ComponentMeta, self.metas[index + 1 .. self.len + 1], self.metas[index..self.len]);
        self.metas[index] = taken;
        self.len += 1;
        self.renumber(index);
    }

    fn renumber(self: *ComponentRegistry, from: usize) void {
        for (self.metas[from..self.len], from..) |*meta, index| {
            if (self.id_to_index.getPtr(meta.type_id)) |place| place.* = index;
        }
    }

    fn unlist(self: *ComponentRegistry, dropped: *const ComponentMeta) void {
        _ = self.id_to_index.remove(dropped.type_id);
        if (self.name_to_id.get(dropped.name)) |owner| {
            if (owner == dropped.type_id) _ = self.name_to_id.remove(dropped.name);
        }
        for (dropped.was) |old| {
            const known = self.old_names.get(old.name) orelse continue;
            if (known.type_id == dropped.type_id) _ = self.old_names.remove(old.name);
        }
    }

    /// Register a component type using comptime type info.
    pub fn registerType(self: *ComponentRegistry, comptime T: type, meta_val: ComponentMeta) !void {
        var m = meta_val;
        m.type_id = typeId(T);
        m.size = @sizeOf(T);
        m.alignment = @alignOf(T);
        try self.register(m);
    }

    /// Look up metadata by type ID.
    pub fn getMeta(self: *const ComponentRegistry, type_id_val: u64) ?*const ComponentMeta {
        const idx = self.id_to_index.get(type_id_val) orelse return null;
        return &self.metas[idx];
    }

    /// Look up metadata by component name, or by a name it had before (whoever
    /// listens on this thread is told: `old_name.zig`).
    pub fn getMetaByName(self: *const ComponentRegistry, name: []const u8) ?*const ComponentMeta {
        if (self.name_to_id.get(name)) |type_id_val| return self.getMeta(type_id_val);
        const old = self.old_names.getEntry(name) orelse return null;
        const found = self.getMeta(old.value_ptr.type_id) orelse return null;
        old_name.tell(.{ .kind = .component, .was = old.key_ptr.*, .now = found.name, .since = old.value_ptr.since });
        return found;
    }

    /// Whether any component, field, table or word here had another name: a
    /// pass over files for old names starts by asking.
    pub fn anyRenamed(self: *const ComponentRegistry) bool {
        if (self.old_names.count() > 0) return true;
        for (self.metas[0..self.len]) |m| if (m.renamed_inside) return true;
        return false;
    }

    /// Get all registered component metadata (for "Add Component" menu, AI queries).
    pub fn allMetas(self: *const ComponentRegistry) []const ComponentMeta {
        return self.metas[0..self.len];
    }

    /// The extra descriptors this component instance carries beyond its
    /// metadata (a `Script`'s declared fields). Empty for every other
    /// component, and for every registry with no source.
    pub fn extraFields(self: *const ComponentRegistry, meta_val: *const ComponentMeta, ptr: [*]const u8) []const FieldDescriptor {
        const source = self.dynamic orelse return &.{};
        return source.fieldsFor(source.ctx, meta_val, ptr);
    }

    /// Write the instance's declared defaults (see `DynamicFields`).
    pub fn applyDynamicDefaults(self: *const ComponentRegistry, meta_val: *const ComponentMeta, ptr: [*]u8) void {
        const source = self.dynamic orelse return;
        source.applyDefaults(source.ctx, meta_val, ptr);
    }

    /// Number of registered component types.
    pub fn count(self: *const ComponentRegistry) usize {
        return self.len;
    }

    /// Get all component names in a given category.
    pub fn getByCategory(self: *const ComponentRegistry, category: []const u8, out: *std.ArrayList([]const u8)) !void {
        for (self.metas[0..self.len]) |m| {
            if (std.mem.eql(u8, m.category, category)) {
                try out.append(self.allocator, m.name);
            }
        }
    }
};

test {
    _ = @import("component_registry_tests.zig");
}
