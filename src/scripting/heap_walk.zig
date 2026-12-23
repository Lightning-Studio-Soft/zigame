//! **What the scripts keep** (docs/TESTING.md → "What holds the memory?"): the
//! bytes of every table, string and function a script can still reach, under
//! the file that holds them, and of each file the one table or text most of it
//! is in.
//! A script that never forgets is named by the list it never empties:
//! `self.trail` in `scripts/player.lua`, 61,000 entries.
//!
//! Only when someone asks: a walk takes about as long as a full garbage
//! collection. It changes nothing: no metamethod runs and nothing is made in
//! Lua. Lua's own stack is the way down, so a list a hundred thousand tables
//! deep is walked like any other.
//!
//! ⚠ **Never ask a table for its length**, not even past its metamethods
//! (`lenRaw`). In a list with holes Lua's `#` starts to look from where it
//! last found an end and keeps the new one, so the script's next `#` answers
//! otherwise: a match in which one side asked what holds the memory went out
//! of sync.
//!
//! Lua tells nobody what a table takes, so the bytes are worked out from its
//! entries, by Lua 5.4's own layout on a 64-bit machine: a few percent off.
//! What a coroutine holds in its locals is not seen.
const std = @import("std");
const zlua = @import("zlua");
const runtime_mod = @import("runtime.zig");

const Allocator = std.mem.Allocator;
const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Entity = runtime_mod.Entity;

/// Tables are told apart this far down: `self.state.world.rooms`. What is
/// deeper is part of the one above it.
const named_depth = 6;
/// Of a long list only the first entries are: the list is what to look at.
const named_entries = 256;
/// And this many tables in all, shared out among those who run a script. What
/// is past it is part of the one it is in, except right below the script and
/// its `self`: no list takes the names of the ones beside it.
const most_named = 60_000;
const always_named_depth = 2;

/// The one table that has this much of what is around it is where to look.
const most_of_it = 0.6;
/// One with less than this of all a script keeps is no answer.
const least_of_it = 0.1;
/// A text this long has a name as a table has: a log that is one string.
const named_text_bytes = 4096;

// Lua 5.4's own sizes (`lobject.h`, `lfunc.h`, `lstate.h`).
const table_bytes = 56;
const array_item_bytes = 16;
const hash_node_bytes = 24;
const string_bytes = 25;
/// Lua finds a short string again in a table of all of them, which has one
/// to two places of 8 bytes for each.
const short_string = 40;
const short_string_bytes = 12;
const closure_bytes = 32;
const captured_bytes = 8;
const c_captured_bytes = 16;
const captured_box_bytes = 40;
const userdata_bytes = 40;
/// A coroutine: its state and the smallest stack it can have.
const thread_bytes = 1024;

/// What one script file keeps, over every entity that runs it.
pub const Kept = struct {
    /// The script, or a module another one required.
    path: []const u8,
    /// Of the entities that run it, the one that holds the most. Null for a
    /// module, which is nobody's.
    entity: ?Entity = null,
    copies: u32 = 0,
    bytes: u64 = 0,
    /// The table most of that is in, as the script writes it: `self.trail`.
    /// Empty: it is spread over many.
    table: []const u8 = "",
    table_bytes: u64 = 0,
    entries: u64 = 0,
    /// It is one long text, and no table.
    is_text: bool = false,
};

pub const Found = struct {
    /// The most first.
    kept: []Kept,
    /// The engine's own: the API and the libraries.
    engine_bytes: u64,
    /// Everything that was reached. What Lua holds beyond it is code, and
    /// what is thrown away and not collected yet.
    bytes: u64,
    /// False: Lua had no room for the way down, and a part was not reached.
    whole: bool,
};

/// A table's name in the one it is in.
const Key = struct {
    const most = 26;

    text: [most]u8 = undefined,
    len: u8 = 0,
    form: enum(u8) {
        /// It is the root's own, or has none.
        none,
        /// `.trail`, or `trail` at the root.
        field,
        /// Between brackets, as it stands: `[12]`, `["north gate"]`.
        index,
    } = .none,

    fn field(name: []const u8) Key {
        var key: Key = .{ .form = if (isName(name)) .field else .index };
        if (key.form == .field and name.len <= most) {
            key.len = @intCast(name.len);
            @memcpy(key.text[0..name.len], name);
            return key;
        }
        // Between quotes, and cut where it has no room.
        key.form = .index;
        const kept = if (name.len <= most - 2) name.len else most - 5;
        key.text[0] = '"';
        for (key.text[1 .. kept + 1], name[0..kept]) |*to, from| to.* = if (std.ascii.isPrint(from)) from else '?';
        const end = if (kept < name.len) "...\"" else "\"";
        @memcpy(key.text[kept + 1 ..][0..end.len], end);
        key.len = @intCast(kept + 1 + end.len);
        return key;
    }

    fn slice(self: *const Key) []const u8 {
        return self.text[0..self.len];
    }

    fn isName(name: []const u8) bool {
        if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
        for (name) |character| if (!std.ascii.isAlphanumeric(character) and character != '_') return false;
        return true;
    }
};

/// A table that can be named, or what a script, its `self` and its globals
/// come to.
const Node = struct {
    parent: u32,
    depth: u8,
    key: Key,
    entries: u64 = 0,
    is_text: bool = false,
    /// Its own, and once the walk is over that of all below it.
    bytes: u64 = 0,
    /// The one right below it with the most.
    heaviest: u32 = 0,
    /// Of what a script comes to: the tables below it that have a name.
    named: u32 = 0,
};

/// Something on Lua's stack whose insides are being walked.
const Frame = struct {
    /// Its place on Lua's stack.
    at: i32,
    /// Who its bytes are charged to.
    node: u32,
    stage: enum { metatable, first, entries, captured },
    /// Of a table: it is `node`'s own, and not a part of it.
    named: bool = false,
    /// All entries so far; of a function, how many of what it captured were
    /// looked at.
    seen: u64 = 0,
    /// Of a table: how many of them are its list's, and that list's last place.
    listed: u64 = 0,
    list_end: u64 = 0,

    /// One entry more, at `place` where its key is a whole number. `next` goes
    /// through a table's list first, in order, and through the rest after it.
    fn count(self: *Frame, place: ?i64) void {
        self.seen += 1;
        const at = std.math.cast(u64, place orelse return) orelse return;
        if (self.listed + 1 != self.seen or at <= self.list_end) return;
        self.list_end = at;
        self.listed += 1;
    }

    /// What it takes. Lua keeps no list with more empty places than full ones.
    fn tableRoom(self: *const Frame) u64 {
        const has_list = self.list_end <= 2 * self.listed;
        return if (has_list) tableBytes(self.list_end, self.seen - self.listed) else tableBytes(0, self.seen);
    }
};

const Walk = struct {
    lua: *Lua,
    scratch: Allocator,
    seen: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Whose each file's own tables are, by address.
    claims: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    /// The node a function's captured locals are named under: they are the
    /// file's own, wherever the function was found.
    file: u32 = 0,
    /// Tables of each that can have a name (`most_named`).
    share: u32 = most_named,
    whole: bool = true,

    fn add(self: *Walk, node: Node) error{OutOfMemory}!u32 {
        try self.nodes.append(self.scratch, node);
        return @intCast(self.nodes.items.len - 1);
    }

    /// The first time this object is met.
    fn first(self: *Walk, address: ?*const anyopaque) error{OutOfMemory}!bool {
        const found = try self.seen.getOrPut(self.scratch, @intFromPtr(address orelse return false));
        return !found.found_existing;
    }

    /// The node of a table called `key` in `parent`, or `parent` where the
    /// names end.
    fn nodeOf(self: *Walk, parent: u32, key: *const Key) error{OutOfMemory}!u32 {
        const depth = self.nodes.items[parent].depth;
        if (key.form == .none or depth >= named_depth) return parent;
        const root = &self.nodes.items[self.file];
        if (depth >= always_named_depth and root.named >= self.share) return parent;
        root.named += 1;
        return self.add(.{ .parent = parent, .depth = depth + 1, .key = key.* });
    }

    fn charge(self: *Walk, node: u32, bytes: u64) void {
        self.nodes.items[node].bytes += bytes;
    }

    fn string(self: *Walk, index: i32, node: u32) error{OutOfMemory}!void {
        if (!try self.first(self.lua.toPointer(index))) return;
        const len: u64 = self.lua.lenRaw(index);
        self.charge(node, string_bytes + len + @as(u64, if (len <= short_string) short_string_bytes else 0));
    }

    /// The text on top. A long one has a name, as a table has.
    fn takeText(self: *Walk, parent: u32, key: *const Key) error{OutOfMemory}!void {
        const len: u64 = self.lua.lenRaw(-1);
        if (len < named_text_bytes) return self.string(-1, parent);
        if (!try self.first(self.lua.toPointer(-1))) return;
        const node = try self.nodeOf(parent, key);
        if (node != parent) self.nodes.items[node].is_text = true;
        self.charge(node, string_bytes + len);
    }

    /// Take the value on top of the stack, called `key` in `parent`: what has
    /// no inside is charged and gone, and anything else stays there for
    /// `drain` to walk.
    fn take(self: *Walk, parent: u32, key: *const Key) error{OutOfMemory}!void {
        const lua = self.lua;
        switch (lua.typeOf(-1)) {
            .string => try self.takeText(parent, key),
            .userdata => if (try self.first(lua.toPointer(-1))) self.charge(parent, userdata_bytes + @as(u64, lua.lenRaw(-1))),
            .thread => if (try self.first(lua.toPointer(-1))) self.charge(parent, thread_bytes),
            .table, .function => if (try self.first(lua.toPointer(-1))) return self.enter(parent, key),
            else => {},
        }
        lua.pop(1);
    }

    /// `take` for a table or a function whose turn it is.
    fn enter(self: *Walk, parent: u32, key: *const Key) error{OutOfMemory}!void {
        const lua = self.lua;
        const is_table = lua.typeOf(-1) == .table;
        // It needs the key and the value of the entry it is at.
        lua.checkStack(4) catch {
            self.whole = false;
            return lua.pop(1);
        };
        const node = if (is_table) try self.nodeOf(parent, key) else parent;
        try self.frames.append(self.scratch, .{
            .at = lua.getTop(),
            .node = node,
            .stage = if (is_table) .metatable else .captured,
            .named = node != parent,
        });
    }

    /// Walk what `take` left on the stack, to the end.
    fn drain(self: *Walk) error{OutOfMemory}!void {
        const lua = self.lua;
        while (self.frames.items.len != 0) {
            const frame = &self.frames.items[self.frames.items.len - 1];
            switch (frame.stage) {
                .metatable => {
                    frame.stage = .first;
                    lua.getMetatable(frame.at) catch continue;
                    try self.take(frame.node, &.{});
                },
                .first => {
                    frame.stage = .entries;
                    lua.pushNil();
                },
                .entries => {
                    if (!lua.next(frame.at)) {
                        self.charge(frame.node, frame.tableRoom());
                        if (frame.named) self.nodes.items[frame.node].entries = frame.seen;
                        self.leave();
                        continue;
                    }
                    frame.count(if (lua.isInteger(-2)) lua.toInteger(-2) catch null else null);
                    const key = try self.keyOf(frame.node);
                    try self.take(frame.node, if (frame.seen <= named_entries) &key else &.{});
                },
                .captured => {
                    const node = frame.node;
                    const at = frame.at;
                    frame.seen += 1;
                    const index: i32 = @intCast(frame.seen);
                    const native = lua.isCFunction(at);
                    const name = lua.getUpvalue(at, index) catch {
                        const captured = frame.seen - 1;
                        // A C function that captures nothing is its address in
                        // the entry that has it, and no object: most of the
                        // libraries are.
                        if (!native or captured != 0) self.charge(node, closure_bytes + captured * @as(u64, if (native) c_captured_bytes else captured_bytes));
                        self.leave();
                        continue;
                    };
                    if (native) {
                        try self.take(node, &.{});
                        continue;
                    }
                    if (try self.first(lua.upvalueId(at, index))) self.charge(node, captured_box_bytes);
                    // `_ENV` has the file's globals, which need no name before theirs.
                    try self.take(self.file, if (std.mem.eql(u8, name, "_ENV")) &.{} else &.field(name));
                },
            }
        }
    }

    fn leave(self: *Walk) void {
        self.lua.pop(1);
        _ = self.frames.pop();
    }

    /// The name of the entry whose key is under the value on top. A key is a
    /// string to pay for as well.
    fn keyOf(self: *Walk, node: u32) error{OutOfMemory}!Key {
        const lua = self.lua;
        switch (lua.typeOf(-2)) {
            .string => {
                try self.string(-2, node);
                return .field(lua.toString(-2) catch "");
            },
            .number => {
                var key: Key = .{ .form = .index };
                const text = if (lua.isInteger(-2))
                    std.fmt.bufPrint(&key.text, "{d}", .{lua.toInteger(-2) catch 0})
                else
                    std.fmt.bufPrint(&key.text, "{d}", .{lua.toNumber(-2) catch 0});
                key.len = @intCast((text catch return .{}).len);
                return key;
            },
            else => return .{},
        }
    }

    fn addRoot(self: *Walk) error{OutOfMemory}!u32 {
        return self.add(.{ .parent = @intCast(self.nodes.items.len), .depth = 0, .key = .{} });
    }

    /// Pop the value on top: it is `node`'s, whoever is found holding it.
    fn claim(self: *Walk, node: u32) error{OutOfMemory}!void {
        const lua = self.lua;
        defer lua.pop(1);
        if (!isWalked(lua)) return;
        if (try self.first(lua.toPointer(-1))) try self.claims.put(self.scratch, @intFromPtr(lua.toPointer(-1)), node);
    }

    /// Pop the value on top, and walk it if it is `node`'s.
    fn own(self: *Walk, node: u32, key: *const Key) error{OutOfMemory}!void {
        const lua = self.lua;
        self.file = node;
        if (!isWalked(lua) or self.claims.get(@intFromPtr(lua.toPointer(-1))) != node) return self.take(node, key);
        try self.enter(node, key);
        try self.drain();
    }

    fn isWalked(lua: *Lua) bool {
        const kind = lua.typeOf(-1);
        return kind == .table or kind == .function;
    }

    /// Something of a script's that the engine calls.
    fn called(self: *Walk, runtime: *ScriptRuntime, ref: i32, owner: ?u32) error{OutOfMemory}!void {
        const root = owner orelse return;
        self.file = root;
        try self.reference(runtime, ref, root, &.{});
    }

    /// What a registry reference holds, under `parent`.
    fn reference(self: *Walk, runtime: *ScriptRuntime, ref: i32, parent: u32, key: *const Key) error{OutOfMemory}!void {
        if (ref == zlua.no_ref) return;
        runtime.pushRef(ref);
        try self.take(parent, key);
        try self.drain();
    }

    /// Bytes of all below each, in the one above it.
    fn addUp(self: *Walk) void {
        const nodes = self.nodes.items;
        var index = nodes.len;
        while (index > 0) {
            index -= 1;
            const node = nodes[index];
            if (node.parent == index) continue;
            const parent = &nodes[node.parent];
            parent.bytes += node.bytes;
            if (parent.heaviest == 0 or node.bytes > nodes[parent.heaviest].bytes) parent.heaviest = @intCast(index);
        }
    }

    /// The table, or the long text, to look at in `root`: the largest it has,
    /// and down from there while one has most of that. Null: none of them has
    /// a good part of it.
    fn heart(self: *const Walk, root: u32) ?u32 {
        const nodes = self.nodes.items;
        var at = root;
        while (nodes[at].heaviest != 0) {
            const next = nodes[at].heaviest;
            if (!self.has(next, least_of_it, root)) break;
            // `self` is where everything is: no answer, while there is a better one.
            const is_self = nodes[at].parent == root and std.mem.eql(u8, nodes[at].key.slice(), "self");
            if (at != root and !is_self and !self.has(next, most_of_it, at)) break;
            at = next;
        }
        return if (at == root) null else at;
    }

    /// Whether `node` has this part of what `of` comes to.
    fn has(self: *const Walk, node: u32, part: f64, of: u32) bool {
        return @as(f64, @floatFromInt(self.nodes.items[node].bytes)) >= part * @as(f64, @floatFromInt(self.nodes.items[of].bytes));
    }

    /// `self.state.rooms[12]`, or nothing for a root.
    fn pathOf(self: *const Walk, arena: Allocator, node: u32) error{OutOfMemory}![]const u8 {
        const nodes = self.nodes.items;
        var keys: [named_depth + 2]*const Key = undefined;
        var count: usize = 0;
        var at = node;
        while (nodes[at].parent != at) : (at = nodes[at].parent) {
            if (nodes[at].key.form == .none) continue;
            keys[count] = &nodes[at].key;
            count += 1;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        while (count > 0) {
            count -= 1;
            const first_one = out.written().len == 0;
            const text = keys[count].slice();
            (switch (keys[count].form) {
                .none => {},
                .field => out.writer.print("{s}{s}", .{ if (first_one) "" else ".", text }),
                .index => out.writer.print("[{s}]", .{text}),
            }) catch return error.OutOfMemory;
        }
        return out.written();
    }
};

fn tableBytes(listed: u64, others: u64) u64 {
    // A list written out in the script has the room it needs, and three are
    // mostly that: a place, a colour.
    const items = if (listed == 3) 3 else roomFor(listed);
    return table_bytes + items * array_item_bytes + roomFor(others) * hash_node_bytes;
}

/// Lua grows both parts of a table by doubling them.
fn roomFor(count: u64) u64 {
    return if (count == 0) 0 else std.math.ceilPowerOfTwoAssert(u64, count);
}

/// Look at everything the scripts of `runtime` hold. The answer is `arena`'s;
/// `scratch` is for the walk alone.
pub fn look(runtime: *ScriptRuntime, arena: Allocator, scratch: Allocator) error{OutOfMemory}!Found {
    const lua = runtime.lua;
    var room: std.heap.ArenaAllocator = .init(scratch);
    defer room.deinit();
    var walk: Walk = .{ .lua = lua, .scratch = room.allocator() };
    const base = lua.getTop();
    defer lua.setTop(base);

    // The engine's own first: what every script shares is none's.
    const engine = try walk.add(.{ .parent = 0, .depth = named_depth, .key = .{} });
    lua.pushGlobalTable();
    try walk.take(engine, &.{});
    try walk.drain();
    for ([_]i32{ runtime.base_ref, runtime.env_meta_ref, runtime.entity_meta_ref, runtime.entity_methods_ref, runtime.handle_meta_ref, runtime.players_ref }) |ref| {
        try walk.reference(runtime, ref, engine, &.{});
    }

    // A file's own tables are its own, whoever else holds on to them: all of
    // them are claimed before the first is walked.
    var owners: std.ArrayList(Owner) = .empty;
    const has_modules = runtime.modules_ref != zlua.no_ref;
    if (has_modules) {
        runtime.pushRef(runtime.modules_ref);
        _ = try walk.first(lua.toPointer(-1));
        lua.pushNil();
        while (lua.next(-2)) {
            const path = if (lua.typeOf(-2) == .string) lua.toString(-2) catch "" else "";
            const node = try walk.addRoot();
            try owners.append(walk.scratch, .{ .node = node, .path = try walk.scratch.dupe(u8, path), .entity = null });
            try walk.claim(node);
        }
        lua.pop(1);
    }
    var by_instance: std.AutoHashMapUnmanaged(*const runtime_mod.Instance, u32) = .empty;
    for (runtime.instances.items) |instance| {
        const node = try walk.addRoot();
        try owners.append(walk.scratch, .{ .node = node, .path = instance.path, .entity = instance.entity });
        try by_instance.put(walk.scratch, instance, node);
        for ([_]i32{ instance.self_ref, instance.env_ref }) |ref| {
            runtime.pushRef(ref);
            try walk.claim(node);
        }
    }
    walk.share = @intCast(most_named / @max(owners.items.len, 1));
    if (has_modules) {
        runtime.pushRef(runtime.modules_ref);
        lua.pushNil();
        var index: usize = 0;
        // What a module gave back is the file itself, and needs no name.
        while (lua.next(-2)) : (index += 1) try walk.own(owners.items[index].node, &.{});
        lua.pop(1);
    }
    for (runtime.instances.items) |instance| {
        const node = by_instance.get(instance).?;
        runtime.pushRef(instance.self_ref);
        try walk.own(node, &.field("self"));
        runtime.pushRef(instance.env_ref);
        try walk.own(node, &.{});
    }
    // What a script gave the engine to call: its timers, its listeners.
    for (runtime.timers.items) |timer| try walk.called(runtime, timer.fn_ref, by_instance.get(timer.owner));
    for (runtime.listeners.items) |listener| try walk.called(runtime, listener.fn_ref, by_instance.get(listener.owner));
    for (runtime.coroutines.items) |routine| try walk.called(runtime, routine.thread_ref, by_instance.get(routine.owner));
    walk.addUp();

    var files: std.StringArrayHashMapUnmanaged(File) = .empty;
    var total: u64 = walk.nodes.items[engine].bytes;
    for (owners.items) |owner| {
        const bytes = walk.nodes.items[owner.node].bytes;
        total += bytes;
        const slot = try files.getOrPut(walk.scratch, owner.path);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        try slot.value_ptr.add(&walk, owner.node, owner.entity, bytes);
    }
    const kept = try arena.alloc(Kept, files.count());
    for (kept, files.keys(), files.values()) |*out, path, *file| {
        out.* = file.kept;
        out.path = try arena.dupe(u8, path);
        out.table = try arena.dupe(u8, file.kept.table);
    }
    std.mem.sort(Kept, kept, {}, struct {
        fn more(_: void, left: Kept, right: Kept) bool {
            return if (left.bytes == right.bytes) std.mem.lessThan(u8, left.path, right.path) else left.bytes > right.bytes;
        }
    }.more);
    return .{ .kept = kept, .engine_bytes = walk.nodes.items[engine].bytes, .bytes = total, .whole = walk.whole };
}

/// Who a file's bytes are for: an entity that runs it, or a module.
const Owner = struct { node: u32, path: []const u8, entity: ?Entity };

/// One file over all who run it.
const File = struct {
    kept: Kept = .{ .path = "" },
    /// The most one of them holds.
    most: u64 = 0,
    /// The tables of all of them, by name: every guard has a `self.path`.
    tables: std.StringArrayHashMapUnmanaged(struct { bytes: u64, entries: u64 }) = .empty,

    fn add(self: *File, walk: *const Walk, root: u32, entity: ?Entity, bytes: u64) error{OutOfMemory}!void {
        self.kept.bytes += bytes;
        if (entity != null) self.kept.copies += 1;
        if (self.kept.entity == null or bytes > self.most) {
            self.kept.entity = entity;
            self.most = bytes;
        }
        const heart = walk.heart(root) orelse return;
        const name = try walk.pathOf(walk.scratch, heart);
        const found = &walk.nodes.items[heart];
        if (found.entries == 0 and !found.is_text) return;
        const slot = try self.tables.getOrPut(walk.scratch, name);
        if (!slot.found_existing) slot.value_ptr.* = .{ .bytes = 0, .entries = 0 };
        slot.value_ptr.bytes += found.bytes;
        slot.value_ptr.entries += found.entries;
        if (slot.value_ptr.bytes <= self.kept.table_bytes) return;
        self.kept.table = slot.key_ptr.*;
        self.kept.table_bytes = slot.value_ptr.bytes;
        self.kept.entries = slot.value_ptr.entries;
        self.kept.is_text = slot.value_ptr.entries == 0;
    }
};

test {
    _ = @import("heap_walk_tests.zig");
}
