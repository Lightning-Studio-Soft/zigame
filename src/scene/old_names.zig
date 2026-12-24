//! **Old names in a file** (docs/PROJECT_FORMAT.md -> "When a name changes"):
//! where a scene, a prefab, a screen or a one-component file still says what a
//! component, a field, a row table or a word was called before
//! (`ecs/old_name.zig`), and the same text saying the new names with every
//! other byte as it was: its spacing, its numbers, the order of its members.
//!
//! Reading such a file needs none of this: the registry answers to old names.
//! `zigame check` finds them here to name their lines, `zigame upgrade`
//! rewrites them, and a merge compares two sides in the same words.
//!
//! **What it follows.** A `"components"` member at any depth holds components
//! by name (an entry, a prefab's override, a screen's widget); a component
//! holds fields and row tables; an enum field holds a word; a few string
//! fields hold `Component.field` (`FieldDescriptor.names`). Everything else is
//! passed over, so a name in a description or a script's own data stays.
//!
//! **A file that says both names** means the new one, wherever it stands
//! (`serialization.saidAnew`), so the old member is taken out whole.
//!
//! A text that is not JSON holds nothing to rename: its reader says what is
//! wrong with it.
const std = @import("std");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const old_name = @import("../ecs/old_name.zig");
const OldName = old_name.OldName;
const json_depth = @import("../util/json_depth.zig");
const reactions = @import("../components/reactions.zig");

const Allocator = std.mem.Allocator;
const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;
pub const Use = old_name.Use;

/// Why the names in a text stay as they are (`Found.left`).
pub const left_outgrown = "The old name still works, and `zigame upgrade` leaves it: in today's names this text is longer than its field holds";

/// What a file is made of.
pub const Holds = union(enum) {
    /// Components under every `"components"` member: a scene, a prefab, a
    /// screen, a snapshot.
    entities,
    /// One component's fields: a material file, an animation state machine.
    component: *const ComponentMeta,
};

/// One old name in a text.
pub const Found = struct {
    use: Use,
    /// The line it is on, from 1.
    line: usize,
    /// The bytes to replace, and what takes their place.
    start: usize,
    end: usize,
    with: []const u8,
    /// The object says a newer name of it too: this one is taken out.
    said_twice: bool = false,
    /// Why it stays as it is, a sentence for whoever reads the list
    /// (`scripting/lua_old_names.zig`); "" for one a rewrite changes.
    left: []const u8 = "",
};

/// Every old name in `text`, in its order. Empty when nothing in the registry
/// had another name. The result lives in `arena`.
pub fn find(arena: Allocator, registry: *const ComponentRegistry, holds: Holds, text: []const u8) error{OutOfMemory}![]const Found {
    if (!registry.anyRenamed()) return &.{};
    if (json_depth.exceeds(text, json_depth.max_depth)) return &.{};
    var walk: Walk = .{ .arena = arena, .registry = registry, .scanner = .initCompleteInput(arena, text), .text = text };
    walk.value(switch (holds) {
        .entities => .any,
        .component => |meta| .{ .component = meta },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => return &.{},
    };
    std.mem.sort(Found, walk.found.items, {}, struct {
        fn before(_: void, a: Found, b: Found) bool {
            return a.start < b.start;
        }
    }.before);
    var line: usize = 1;
    var counted: usize = 0;
    for (walk.found.items) |*found| {
        line += std.mem.count(u8, text[counted..found.start], "\n");
        counted = found.start;
        found.line = line;
    }
    return walk.found.items;
}

/// `text` with every change in `found` made (`find`'s answer over it), but for
/// what stays as it is.
pub fn rewrite(arena: Allocator, text: []const u8, found: []const Found) error{OutOfMemory}![]const u8 {
    if (found.len == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    for (found) |change| {
        if (change.left.len != 0) continue;
        try out.appendSlice(arena, text[copied..change.start]);
        try out.appendSlice(arena, change.with);
        copied = change.end;
    }
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// `text` in the names of this engine: itself when it says no old one.
pub fn current(arena: Allocator, registry: *const ComponentRegistry, holds: Holds, text: []const u8) error{OutOfMemory}![]const u8 {
    return rewrite(arena, text, try find(arena, registry, holds, text));
}

/// What is being read.
const Context = union(enum) {
    any,
    /// Component names, each with its fields.
    components,
    component: *const ComponentMeta,
    rows: *const RowsDescriptor,
    row: *const RowsDescriptor,
    field: Field,

    /// A field, and whose it is: a component's, or a row table's.
    const Field = struct { owner: []const u8, what: *const FieldDescriptor };
};

const Token = struct {
    kind: std.json.TokenType,
    start: usize,
    end: usize,
    /// A string's decoded text.
    text: []const u8 = "",
};

const Member = struct {
    key: Token,
    /// Where its value ends.
    end: usize = 0,
    /// The name it goes by now, when that is another one, and every old name
    /// of what it is.
    now: ?[]const u8 = null,
    olds: []const OldName = &.{},
    /// Its own `Found` in the list.
    found: usize = 0,
    dropped: bool = false,

    fn startsAfter(place: usize, member: Member) std.math.Order {
        return std.math.order(place, member.key.start);
    }
};

const Walk = struct {
    arena: Allocator,
    registry: *const ComponentRegistry,
    scanner: std.json.Scanner,
    text: []const u8,
    found: std.ArrayList(Found) = .empty,

    const Error = error{ OutOfMemory, NotJson };

    fn next(self: *Walk) Error!Token {
        // A peek leaves the cursor on the token's first byte.
        const kind = self.scanner.peekNextTokenType() catch return error.NotJson;
        const start = self.scanner.cursor;
        const token = self.scanner.nextAllocMax(self.arena, .alloc_if_needed, self.text.len) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotJson,
        };
        return .{ .kind = kind, .start = start, .end = self.scanner.cursor, .text = switch (token) {
            .string, .allocated_string => |text| text,
            else => "",
        } };
    }

    fn value(self: *Walk, context: Context) Error!void {
        const token = try self.next();
        switch (token.kind) {
            .object_begin => try self.object(context),
            .array_begin => try self.array(context),
            .string => if (context == .field) try self.string(context.field, token),
            .object_end, .array_end, .end_of_document => return error.NotJson,
            .true, .false, .null, .number => {},
        }
    }

    fn array(self: *Walk, context: Context) Error!void {
        const inner: Context = if (context == .rows) .{ .row = context.rows } else .any;
        while ((self.scanner.peekNextTokenType() catch return error.NotJson) != .array_end) try self.value(inner);
        _ = try self.next();
    }

    fn object(self: *Walk, context: Context) Error!void {
        const first = self.found.items.len;
        var members: std.ArrayList(Member) = .empty;
        // What a reaction row's target and value mean depends on what it does:
        // known once the whole row is read.
        var target: ?struct { field: Context.Field, token: Token } = null;
        var written: ?Token = null;
        var action: ?usize = null;
        while (true) {
            const key = try self.next();
            if (key.kind == .object_end) break;
            if (key.kind != .string) return error.NotJson;
            var member: Member = .{ .key = key };
            const inner = try self.memberOf(context, &member);
            const names: component_meta.Names = if (inner == .field and self.isString()) inner.field.what.names else .nothing;
            switch (names) {
                .reaction_target => target = .{ .field = inner.field, .token = try self.next() },
                .reaction_value => written = try self.next(),
                .nothing, .one, .list => if (context == .row and inner == .field and isAction(context.row, inner.field.what) and self.isString()) {
                    action = try self.wordIn(inner.field, try self.next());
                } else try self.value(inner),
            }
            member.end = self.scanner.cursor;
            try members.append(self.arena, member);
        }
        const does = if (action) |index| std.enums.fromInt(reactions.Action, index) else null;
        if (target != null and does != null and reactions.namesComponent(does.?)) {
            if (try self.references(target.?.field, target.?.token, false)) |field| {
                if (written != null and field.what.field_type == .enum_field) _ = try self.wordIn(field, written.?);
            }
        }
        try self.dropSaidTwice(members.items, first);
    }

    /// Whether `field` is the `do` of a reaction table.
    fn isAction(table: *const RowsDescriptor, field: *const FieldDescriptor) bool {
        return std.mem.eql(u8, table.name, reactions.table_name) and std.mem.eql(u8, field.name, reactions.action_field);
    }

    fn isString(self: *Walk) bool {
        return (self.scanner.peekNextTokenType() catch return false) == .string;
    }

    /// What `member`'s value is, and its new name when it goes by an old one.
    fn memberOf(self: *Walk, context: Context, member: *Member) Error!Context {
        var heard: old_name.Heard = .{};
        const before = old_name.listen(&heard);
        defer _ = old_name.listen(before);
        const name = member.key.text;
        const inner: Context = switch (context) {
            .any, .field, .rows => if (std.mem.eql(u8, name, "components")) .components else .any,
            .components => if (self.registry.getMetaByName(name)) |meta| .{ .component = meta } else .any,
            .component => |meta| if (meta.field(name)) |descriptor|
                .{ .field = .{ .owner = meta.name, .what = descriptor } }
            else if (meta.rowTable(name)) |table|
                .{ .rows = table }
            else
                .any,
            .row => |table| if (table.field(name)) |descriptor| .{ .field = .{ .owner = table.name, .what = descriptor } } else .any,
        };
        for (heard.uses()) |use| {
            member.now = use.now;
            member.olds = switch (inner) {
                .component => |meta| meta.was,
                .rows => |table| table.was,
                .field => |field| field.what.was,
                .any, .components, .row => &.{},
            };
            member.found = self.found.items.len;
            try self.renamed(use, member.key.start, member.key.end, try self.quoted(use.now));
        }
        return inner;
    }

    fn string(self: *Walk, field: Context.Field, token: Token) Error!void {
        if (field.what.field_type == .enum_field) {
            _ = try self.wordIn(field, token);
        } else switch (field.what.names) {
            .nothing, .reaction_target, .reaction_value => {},
            .one => _ = try self.references(field, token, false),
            .list => _ = try self.references(field, token, true),
        }
    }

    /// The index of an enum field's word, noted when it is an old one.
    fn wordIn(self: *Walk, field: Context.Field, token: Token) Error!?usize {
        var heard: old_name.Heard = .{};
        const before = old_name.listen(&heard);
        defer _ = old_name.listen(before);
        const index = field.what.word(token.text);
        if (heard.len == 0) return index;
        var use = heard.list[0];
        // The descriptor knows its own name only, and many have a `shape`.
        use.owner = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ field.owner, field.what.name });
        try self.renamed(use, token.start, token.end, try self.quoted(use.now));
        return index;
    }

    /// The old names in `holder`'s string, which names components:
    /// `Component.field`, `Entity/Component.field`, `Component`, or a
    /// comma-separated list. The answer is the last field named.
    fn references(self: *Walk, holder: Context.Field, token: Token, is_list: bool) Error!?Context.Field {
        // The text as it stands in the file, so a change is only the name's
        // bytes; one written with escapes is passed over (`check` still names
        // what the reader makes of it).
        const raw = self.text[token.start + 1 .. token.end - 1];
        if (std.mem.indexOfScalar(u8, raw, '\\') != null) return null;
        // No reader takes a text longer than its field holds, so none is made:
        // not from one that fits, and not one that fits from one that doesn't.
        const holds = holder.what.capacity -| 1;
        if (raw.len > holds) return null;
        const first = self.found.items.len;
        var named: ?Context.Field = null;
        var at: usize = 0;
        while (at <= raw.len) {
            const end = if (is_list) std.mem.indexOfScalarPos(u8, raw, at, ',') orelse raw.len else raw.len;
            named = try self.reference(token.start + 1 + at, raw[at..end]);
            at = end + 1;
        }
        var len = raw.len;
        for (self.found.items[first..]) |change| len = len - (change.end - change.start) + change.with.len;
        if (len > holds) {
            for (self.found.items[first..]) |*change| change.left = left_outgrown;
        }
        return named;
    }

    fn reference(self: *Walk, start: usize, item: []const u8) Error!?Context.Field {
        var from = item.len - std.mem.trimStart(u8, item, " \t").len;
        if (from < item.len and item[from] == '{') return null;
        if (std.mem.indexOfScalarPos(u8, item, from, '/')) |slash| from = slash + 1;
        const end = std.mem.trimEnd(u8, item, " \t").len;
        if (from >= end) return null;
        const dot = std.mem.indexOfScalarPos(u8, item[0..end], from, '.') orelse end;

        var heard: old_name.Heard = .{};
        const before = old_name.listen(&heard);
        defer _ = old_name.listen(before);
        const meta = self.registry.getMetaByName(item[from..dot]) orelse return null;
        if (heard.len > 0) try self.renamed(heard.list[0], start + from, start + dot, heard.list[0].now);
        if (dot == end) return null;
        heard = .{};
        const descriptor = meta.field(item[dot + 1 .. end]) orelse return null;
        if (heard.len > 0) try self.renamed(heard.list[0], start + dot + 1, start + end, heard.list[0].now);
        return .{ .owner = meta.name, .what = descriptor };
    }

    /// Take out each member a newer name of which the object also says
    /// (`old_name.isSaidAnew`), with the comma that goes with it.
    fn dropSaidTwice(self: *Walk, members: []Member, first: usize) Error!void {
        for (members) |member| {
            if (member.now != null) break;
        } else return;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (members) |member| {
            // No reader takes a member that is there twice under one name.
            if ((try names.getOrPut(self.arena, member.key.text)).found_existing) return error.NotJson;
        }
        var last_kept: usize = 0;
        var any = false;
        for (members, 0..) |*member, index| {
            if (member.now) |now| member.dropped = old_name.isSaidAnew(names, member.key.text, now, member.olds);
            if (member.dropped) any = true else last_kept = index;
        }
        if (!any) return;
        for (members, 0..) |member, index| {
            if (!member.dropped) continue;
            const change = &self.found.items[member.found];
            change.said_twice = true;
            change.with = "";
            // Up to the next member, or from the end of the one before when
            // nothing is kept after it: one comma goes either way.
            change.start = if (index < last_kept) member.key.start else members[index - 1].end;
            change.end = if (index < last_kept) members[index + 1].key.start else member.end;
        }
        // What was renamed inside one that is gone, is gone.
        var kept: usize = first;
        for (first..self.found.items.len) |index| {
            const each = self.found.items[index];
            const member = members[std.sort.upperBound(Member, members, each.start, Member.startsAfter) -| 1];
            if (member.dropped and index != member.found and each.start > member.key.start and each.start < member.end) continue;
            self.found.items[kept] = each;
            kept += 1;
        }
        self.found.shrinkRetainingCapacity(kept);
    }

    fn renamed(self: *Walk, use: Use, start: usize, end: usize, with: []const u8) Error!void {
        try self.found.append(self.arena, .{ .use = use, .line = 0, .start = start, .end = end, .with = with });
    }

    fn quoted(self: *Walk, name: []const u8) Error![]const u8 {
        return std.json.Stringify.valueAlloc(self.arena, name, .{});
    }
};

test {
    _ = @import("old_names_tests.zig");
}
