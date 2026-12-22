//! **Old names in a script** (docs/PROJECT_FORMAT.md -> "When a name changes"):
//! where a Lua file says a function, a method, a callback, a component, a field
//! or a word the way an older zigame called it, for `zigame check` to list and
//! `zigame upgrade` to rewrite. The script runs without any of this: the API
//! answers to its old names (`old_lua.zig`).
//!
//! **The file is parsed, never searched.** The whole of Lua's grammar is read,
//! with what each name stands for, so `local W = zigame.world` and `W.find` are
//! known for what they are, and the same words in a comment, a string or a
//! table of the game's own are left alone. A value is followed only as far as
//! it is certain: an entity from `self`, from the API or from another entity;
//! a component's table from `:get("Name")`; the table handed to
//! `:set("Name", { … })`; a field of it compared with a word.
//!
//! **What is not certain is said and stays** (`Found.left`): `thing:get("Clasp")`
//! may be an entity or the game's own inventory. It is an entity's when nothing
//! in the project's scripts defines a `get` (`Own`), and otherwise nobody can
//! say from here. The same for a component's table with another one in its place:
//! `(hand:get("Clasp") or defaults).range`.
//!
//! **How.** The file is read `passes` times. A pass learns what is put in each
//! local and global, and the next one reads it from there, so a function may
//! use what another one, further down, sets. A place that is given two
//! different things stands for neither.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const old_name = @import("../ecs/old_name.zig");
const old_names = @import("../scene/old_names.zig");
const old_lua_names = @import("old_lua_names.zig");
const lua_lexer = @import("lua_lexer.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const Allocator = std.mem.Allocator;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;
const Token = lua_lexer.Token;
pub const Found = old_names.Found;

/// Whether a script can say an old name at all.
pub fn any(registry: *const ComponentRegistry) bool {
    return registry.anyRenamed() or old_lua_names.all().len != 0;
}

/// The names a project's scripts give their own functions and members, its
/// packages' included.
pub const Own = struct {
    names: std.StringHashMapUnmanaged(void) = .empty,

    /// Add what `text` defines. It is kept as long as `arena`. Of a text that
    /// can't be read that is every name in it: any may be one it defines.
    pub fn add(self: *Own, arena: Allocator, text: []const u8) error{OutOfMemory}!void {
        var scratch: std.heap.ArenaAllocator = .init(arena);
        defer scratch.deinit();
        var defined: std.StringHashMapUnmanaged(void) = .empty;
        definedIn(scratch.allocator(), text, &defined) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotLua => {
                var at: usize = 0;
                while (at < text.len) : (at += 1) {
                    const start = at;
                    while (at < text.len and lua_lexer.isNameByte(text[at])) at += 1;
                    if (at > start) try self.put(arena, text[start..at]);
                }
                return;
            },
        };
        var each = defined.keyIterator();
        while (each.next()) |name| try self.put(arena, name.*);
    }

    fn definedIn(arena: Allocator, text: []const u8, defined: *std.StringHashMapUnmanaged(void)) Error!void {
        var parser: Parser = .{ .arena = arena, .text = text, .tokens = try lua_lexer.all(arena, text), .defined = defined };
        try parser.run();
    }

    fn put(self: *Own, arena: Allocator, name: []const u8) error{OutOfMemory}!void {
        const slot = try self.names.getOrPut(arena, name);
        if (!slot.found_existing) slot.key_ptr.* = try arena.dupe(u8, name);
    }

    fn has(self: *const Own, name: []const u8) bool {
        // Any string answers to these: `label:find("a")`.
        return self.names.contains(name) or string_methods.has(name);
    }
};

const string_methods = std.StaticStringMap(void).initComptime(.{
    .{"byte"},  .{"char"}, .{"dump"},     .{"find"}, .{"format"},  .{"gmatch"}, .{"gsub"},   .{"len"},   .{"lower"},
    .{"match"}, .{"pack"}, .{"packsize"}, .{"rep"},  .{"reverse"}, .{"sub"},    .{"unpack"}, .{"upper"},
});

/// Every old name in `text`, in its order, or `error.NotLua` when it can't be
/// read, and nobody knows what it says. In `arena`.
pub fn find(arena: Allocator, registry: *const ComponentRegistry, own: *const Own, text: []const u8) Error![]const Found {
    const tokens = try lua_lexer.all(arena, text);
    var worded: std.ArrayList(Field) = .empty;
    for (registry.allMetas()) |*meta| {
        for (meta.fields) |*what| if (what.old_words.len != 0) try worded.append(arena, .{ .owner = meta.name, .what = what });
        for (meta.rows) |*rows| {
            for (rows.fields) |*what| if (what.old_words.len != 0) try worded.append(arena, .{ .owner = rows.name, .what = what });
        }
    }
    var learned: [passes]Learned = @splat(.{});
    for (0..passes) |pass| {
        var parser: Parser = .{
            .arena = arena,
            .text = text,
            .tokens = tokens,
            .registry = registry,
            .own = own,
            .worded = worded.items,
            .before = if (pass == 0) null else &learned[pass - 1],
            .finding = pass == passes - 1,
        };
        try parser.run();
        if (parser.finding) return parser.sorted();
        learned[pass] = parser.learned;
    }
    unreachable;
}

/// The first only learns which names are given a value twice; each after it
/// follows a value through one more name that is.
const passes = 4;

/// What the API answers, where that is sure whatever it is given.
pub const gives = [_]struct { path: []const u8, value: enum { entity, entities, handle } }{
    .{ .path = "zigame.world.find", .value = .entity },
    .{ .path = "zigame.world.get", .value = .entity },
    .{ .path = "zigame.world.spawn", .value = .entity },
    .{ .path = "zigame.world.spawn_prefab", .value = .entity },
    .{ .path = "zigame.world.find_by_tag", .value = .entities },
    .{ .path = "zigame.world.find_with", .value = .entities },
    .{ .path = "zigame.world.find_in_radius", .value = .entities },
    .{ .path = "zigame.world.entities", .value = .entities },
    .{ .path = "zigame.physics.overlap_sphere", .value = .entities },
    .{ .path = "zigame.physics.overlap_box", .value = .entities },
    .{ .path = "zigame.after", .value = .handle },
    .{ .path = "zigame.every", .value = .handle },
    .{ .path = "zigame.spawn", .value = .handle },
    .{ .path = "zigame.on", .value = .handle },
};

/// The functions of the API that take a component's name, and the one that
/// takes a field of it: which argument, from 1; `last` is whichever comes last.
pub const takes = [_]struct { path: []const u8, component: usize, field: usize = 0 }{
    .{ .path = "zigame.world.find_with", .component = 1 },
    .{ .path = "zigame.world.find_in_radius", .component = last },
    .{ .path = "zigame.world.get_many", .component = 2, .field = 3 },
    .{ .path = "zigame.world.set_many", .component = 2, .field = 3 },
};
const last = 0;

/// The functions a script defines for the engine to call; the first argument is
/// the script's entity.
pub const callbacks = [_][]const u8{ "on_start", "on_update", "on_destroy", "on_reload" };

/// Why an old name stays as it is (`Found.left`), for whoever reads the list.
pub const left = struct {
    const works = "The old name still works, and `zigame upgrade` leaves it: ";
    pub const own = works ++ "it may be something of the game's own";
    pub const perhaps = works ++ "the table may be one of the script's own here, with this name in it";
    pub const read_too = works ++ "the script does more with this table than hand it over";
    pub const variable = works ++ "it comes through a variable";
    pub const elsewhere = works ++ "another component is given the same table, and has this name today";
    pub const moved = works ++ "it is in another table now, and this one has a name of the script's own";
    pub const said_too = "A newer name of it is said here too, so this one does nothing: take it out";
    pub const named_too = works ++ "a function of the script's own has the new name, so give that one another first";
    pub const compared = "The engine answers the new word, so a comparison with this one no longer holds: change it by hand if it is that word";
};

/// What an expression stands for, as far as it is certain.
const Value = union(enum) {
    /// Nil, or a place nothing was put in yet.
    nothing,
    unknown,
    api: Api,
    entity,
    entities,
    /// What `ipairs` answers for a list of entities.
    each_entity,
    handle,
    made: Made,
    field: Field,
    text: Text,
    /// A table written out in the file, by its number.
    table: usize,

    /// A table the engine made.
    const Made = struct {
        what: What,
        /// It may be another one: the `{ … }` after an `or`.
        perhaps: bool = false,

        const What = union(enum) {
            component: *const ComponentMeta,
            /// A table of rows of one, what `ipairs` answers for it, and a row.
            rows: *const RowsDescriptor,
            each_row: *const RowsDescriptor,
            row: *const RowsDescriptor,
        };

        /// What comes out of this one, no surer than it is.
        fn part(self: Made, what: What) Value {
            return .{ .made = .{ .what = what, .perhaps = self.perhaps } };
        }
    };

    /// A name of the API, as it is today.
    const Api = struct {
        path: []const u8,
        /// Where it starts, when the whole of it is written out here.
        from: ?usize,
    };

    /// A string written out in the file.
    const Text = struct {
        token: Token,
        /// It came through a name, so the string may be there for more than this.
        by_name: bool = false,
    };

    /// What a place stands for that is given `self` and `other`.
    fn either(self: Value, other: Value) Value {
        if (self == .nothing) return other;
        if (other == .nothing) return self;
        if (self != .made and other == .made) return other.either(self);
        if (self == .made and other != .made) return .{ .made = .{ .what = self.made.what, .perhaps = true } };
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return .unknown;
        const same = switch (self) {
            .nothing, .unknown, .entity, .entities, .each_entity, .handle => true,
            .api => |api| std.mem.eql(u8, api.path, other.api.path),
            .made => |made| std.meta.eql(made.what, other.made.what),
            .field => |field| field.what == other.field.what,
            .text => |text| text.token.start == other.text.token.start,
            .table => |number| number == other.table,
        };
        if (!same) return .unknown;
        return if (other == .made and other.made.perhaps) other else self;
    }
};

/// A field of a component's table, or of a row of it.
const Field = struct { owner: []const u8, what: *const FieldDescriptor };

/// A name something is asked for: `.range`, `["range"]`, or the `range` of
/// `{ range = 3 }`.
const Member = struct {
    name: []const u8,
    /// The bytes that say the name, and where the whole of it ends (`"]`).
    start: usize,
    end: usize,
    whole_end: usize,
    line: usize,
    /// What it is given, for one that is.
    value: Value = .unknown,

    fn at(token: Token, text: []const u8) Member {
        return .{ .name = token.of(text), .start = token.start, .end = token.end, .whole_end = token.end, .line = token.line };
    }

    /// The name inside a string.
    fn in(token: Token, name: []const u8, whole_end: usize) Member {
        return .{ .name = name, .start = token.inner_start, .end = token.inner_end, .whole_end = whole_end, .line = token.line };
    }
};

/// What one pass learned.
const Learned = struct {
    /// By the number of its declaration in the file.
    locals: std.ArrayList(Local) = .empty,
    /// The globals the file gives a value.
    globals: std.StringHashMapUnmanaged(Value) = .empty,
    /// The tables written out, in the order they end.
    tables: std.ArrayList(Table) = .empty,

    const Local = struct {
        value: Value = .nothing,
        /// It is given a value after its declaration.
        assigned: bool = false,
    };
};

/// A table written out in the file.
const Table = struct {
    /// Every place that gives a member of it a value, and their names.
    given: std.ArrayList(Member) = .empty,
    names: std.StringHashMapUnmanaged(void) = .empty,
    /// How often it is reached through a name, and how many of these are for a
    /// member to be given a value or for it to be handed over.
    reached: usize = 0,
    written: usize = 0,
    handed: usize = 0,
};

/// A local that can be seen from here.
const Seen = struct {
    name: []const u8,
    number: usize,
    /// The one of the same name it hides, by where it is in `Parser.seen`.
    hides: ?usize,
};

const Error = error{ OutOfMemory, NotLua };

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    tokens: []const Token,
    registry: ?*const ComponentRegistry = null,
    own: *const Own = &.{},
    /// The fields of the registry that took another word before.
    worded: []const Field = &.{},
    /// Where the names the file defines go (`Own.add`).
    defined: ?*std.StringHashMapUnmanaged(void) = null,
    before: ?*const Learned = null,
    finding: bool = false,

    at: usize = 0,
    depth: usize = 0,
    seen: std.ArrayList(Seen) = .empty,
    names: std.StringHashMapUnmanaged(usize) = .empty,
    /// How many tables ended.
    tables: usize = 0,
    learned: Learned = .{},

    /// The tables handed over as a component's fields.
    handed: std.ArrayList(struct { meta: *const ComponentMeta, table: usize }) = .empty,
    /// The enum fields with an old word that the file reads.
    words: std.ArrayList(Field) = .empty,
    found: std.ArrayList(Found) = .empty,
    /// Where each of `found` starts.
    starts: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Where a member stands that has one of today's names.
    today: std.AutoHashMapUnmanaged(usize, void) = .empty,

    /// Deeper than Lua's own compiler goes (200), so it reads all that one takes.
    const max_depth = 250;

    fn run(self: *Parser) Error!void {
        if (self.before) |before| try self.learned.tables.appendNTimes(self.arena, .{}, before.tables.items.len);
        try self.block();
        if (self.now().kind != .end) return error.NotLua;
    }

    // ─── Tokens ─────────────────────────────────────────────────────────

    fn now(self: *const Parser) Token {
        return self.tokens[self.at];
    }

    fn take(self: *Parser) Token {
        const token = self.tokens[self.at];
        if (token.kind != .end) self.at += 1;
        return token;
    }

    fn isThe(self: *const Parser, token: Token, word: []const u8) bool {
        return (token.kind == .keyword or token.kind == .sign) and std.mem.eql(u8, token.of(self.text), word);
    }

    fn is(self: *const Parser, word: []const u8) bool {
        return self.isThe(self.now(), word);
    }

    fn accept(self: *Parser, word: []const u8) bool {
        if (!self.is(word)) return false;
        self.at += 1;
        return true;
    }

    fn expect(self: *Parser, word: []const u8) Error!void {
        if (!self.accept(word)) return error.NotLua;
    }

    fn takeName(self: *Parser) Error!Token {
        if (self.now().kind != .name) return error.NotLua;
        return self.take();
    }

    fn enter(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > max_depth) return error.NotLua;
    }

    fn leave(self: *Parser) void {
        self.depth -= 1;
    }

    // ─── Statements ─────────────────────────────────────────────────────

    fn atBlockEnd(self: *const Parser) bool {
        return self.now().kind == .end or self.is("end") or self.is("else") or self.is("elseif") or self.is("until");
    }

    /// The statements up to whatever ends them. Its locals are the caller's to
    /// end: the condition of `repeat … until` sees them.
    fn block(self: *Parser) Error!void {
        try self.enter();
        defer self.leave();
        while (!self.atBlockEnd()) {
            if (self.accept("return")) {
                if (!self.atBlockEnd() and !self.is(";")) _ = try self.expressions();
                _ = self.accept(";");
                return if (self.atBlockEnd()) {} else error.NotLua;
            }
            try self.statement();
        }
    }

    fn scope(self: *Parser) Error!void {
        const outer = self.seen.items.len;
        try self.block();
        self.close(outer);
    }

    fn statement(self: *Parser) Error!void {
        const outer = self.seen.items.len;
        if (self.accept(";") or self.accept("break")) return;
        if (self.accept("::")) {
            _ = try self.takeName();
            return self.expect("::");
        }
        if (self.accept("goto")) {
            _ = try self.takeName();
            return;
        }
        if (self.accept("do")) {
            try self.scope();
            return self.expect("end");
        }
        if (self.accept("while")) {
            _ = try self.expression();
            try self.expect("do");
            try self.scope();
            return self.expect("end");
        }
        if (self.accept("repeat")) {
            try self.block();
            try self.expect("until");
            _ = try self.expression();
            return self.close(outer);
        }
        if (self.accept("if")) {
            _ = try self.expression();
            try self.expect("then");
            try self.scope();
            while (self.accept("elseif")) {
                _ = try self.expression();
                try self.expect("then");
                try self.scope();
            }
            if (self.accept("else")) try self.scope();
            return self.expect("end");
        }
        if (self.accept("for")) {
            try self.forLoop();
            return self.close(outer);
        }
        if (self.accept("function")) return self.functionStatement();
        if (self.accept("local")) {
            if (!self.accept("function")) return self.localStatement();
            const called = try self.takeName();
            try self.declare(called.of(self.text), .unknown);
            return self.functionBody(false, .unknown);
        }
        return self.expressionStatement();
    }

    fn forLoop(self: *Parser) Error!void {
        const first = try self.takeName();
        if (self.accept("=")) {
            _ = try self.expressions();
            try self.declare(first.of(self.text), .unknown);
        } else {
            var names: std.ArrayList(Token) = .empty;
            try names.append(self.arena, first);
            while (self.accept(",")) try names.append(self.arena, try self.takeName());
            try self.expect("in");
            const values = try self.expressions();
            const each: Value = switch (values[0]) {
                .each_entity => .entity,
                .made => |made| if (made.what == .each_row) made.part(.{ .row = made.what.each_row }) else .unknown,
                else => .unknown,
            };
            for (names.items, 0..) |token, index| try self.declare(token.of(self.text), if (index == 1) each else .unknown);
        }
        try self.expect("do");
        try self.block();
        return self.expect("end");
    }

    fn functionStatement(self: *Parser) Error!void {
        const first = try self.takeName();
        if (!self.is(".") and !self.is(":")) {
            const given: Value = if (try self.isCallback(first)) .entity else .unknown;
            try self.assign(.{ .value = .unknown, .name = first }, .unknown);
            return self.functionBody(false, given);
        }
        var reached: Reached = .{ .value = try self.named(first), .name = first };
        while (self.accept(".")) reached = try self.memberOf(reached.value, .at(try self.takeName(), self.text));
        const is_method = self.accept(":");
        if (is_method) reached = try self.memberOf(reached.value, .at(try self.takeName(), self.text));
        try self.assign(reached, .unknown);
        return self.functionBody(is_method, .unknown);
    }

    /// Whether the global `token` is given a function the engine calls. An old
    /// name of one is found.
    fn isCallback(self: *Parser, token: Token) Error!bool {
        const word = token.of(self.text);
        if (self.names.contains(word)) return false;
        for (callbacks) |known| if (std.mem.eql(u8, known, word)) return true;
        return self.oldCallback(token);
    }

    fn oldCallback(self: *Parser, token: Token) Error!bool {
        const row = old_lua_names.find("script:", token.of(self.text)) orelse return false;
        const today = row.now["script:".len..];
        const both = if (self.before) |before| before.globals.contains(today) else false;
        try self.add(old_lua_names.use(row), .at(token, self.text), today, if (both) left.named_too else "");
        return true;
    }

    /// `(a, b) … end`, whose first parameter is `first`.
    fn functionBody(self: *Parser, is_method: bool, first: Value) Error!void {
        const outer = self.seen.items.len;
        if (is_method) try self.declare("self", .unknown);
        try self.expect("(");
        var value = first;
        while (!self.is(")")) {
            if (!self.accept("...")) {
                try self.declare((try self.takeName()).of(self.text), value);
                value = .unknown;
            }
            if (!self.accept(",")) break;
        }
        try self.expect(")");
        try self.block();
        try self.expect("end");
        self.close(outer);
    }

    fn localStatement(self: *Parser) Error!void {
        var names: std.ArrayList(Token) = .empty;
        while (true) {
            try names.append(self.arena, try self.takeName());
            if (self.accept("<")) {
                _ = try self.takeName();
                try self.expect(">");
            }
            if (!self.accept(",")) break;
        }
        const values = if (self.accept("=")) try self.expressions() else &.{};
        for (names.items, 0..) |token, index| try self.declare(token.of(self.text), givenTo(values, index));
    }

    /// What the name at `index` of a list gets of `values`: a call at their end
    /// may answer more than one.
    fn givenTo(values: []const Value, index: usize) Value {
        if (index < values.len) return values[index];
        return if (values.len == 0) .nothing else .unknown;
    }

    fn expressionStatement(self: *Parser) Error!void {
        const first = try self.suffixed();
        if (!self.is("=") and !self.is(",")) return;
        var targets: std.ArrayList(Reached) = .empty;
        try targets.append(self.arena, self.asTarget(first));
        while (self.accept(",")) try targets.append(self.arena, self.asTarget(try self.suffixed()));
        try self.expect("=");
        // `on_update = function(self) … end` is the callback as well.
        if (targets.items.len == 1 and self.is("function")) if (first.name) |token| if (try self.isCallback(token)) {
            self.at += 1;
            try self.assign(first, .unknown);
            try self.functionBody(false, .entity);
            while (self.accept(",")) _ = try self.expression();
            return;
        };
        const values = try self.expressions();
        for (targets.items, 0..) |target, index| try self.assign(target, givenTo(values, index));
    }

    /// `reached` as what is given a value: its field is not read for that.
    fn asTarget(self: *Parser, reached: Reached) Reached {
        if (reached.member != null) self.words.shrinkRetainingCapacity(reached.words);
        return reached;
    }

    fn assign(self: *Parser, target: Reached, given: Value) Error!void {
        if (target.member) |member| {
            try self.defines(member.name);
            if (target.object == .table) {
                const table = &self.learned.tables.items[target.object.table];
                table.written += 1;
                try self.putMember(table, member, given);
            }
            return self.compare(target.value, given);
        }
        const word = (target.name orelse return).of(self.text);
        const value = kept(given);
        if (self.names.get(word)) |index| {
            const local = &self.learned.locals.items[self.seen.items[index].number];
            local.assigned = true;
            local.value = local.value.either(value);
            return;
        }
        const global = try self.learned.globals.getOrPutValue(self.arena, word, .nothing);
        global.value_ptr.* = global.value_ptr.either(value);
    }

    fn putMember(self: *Parser, table: *Table, member: Member, value: Value) error{OutOfMemory}!void {
        var given = member;
        given.value = value;
        try table.given.append(self.arena, given);
        try table.names.put(self.arena, member.name, {});
    }

    fn defines(self: *Parser, word: []const u8) error{OutOfMemory}!void {
        if (self.defined) |defined| try defined.put(self.arena, word, {});
    }

    // ─── Locals and globals ─────────────────────────────────────────────

    fn declare(self: *Parser, word: []const u8, given: Value) error{OutOfMemory}!void {
        const slot = try self.names.getOrPut(self.arena, word);
        try self.seen.append(self.arena, .{
            .name = word,
            .number = self.learned.locals.items.len,
            .hides = if (slot.found_existing) slot.value_ptr.* else null,
        });
        slot.value_ptr.* = self.seen.items.len - 1;
        try self.learned.locals.append(self.arena, .{ .value = kept(given) });
    }

    /// The locals past `outer` are no longer seen.
    fn close(self: *Parser, outer: usize) void {
        while (self.seen.items.len > outer) {
            const gone = self.seen.pop().?;
            if (gone.hides) |index| self.names.putAssumeCapacity(gone.name, index) else _ = self.names.remove(gone.name);
        }
    }

    /// `value` as a name keeps it: it is not written out where the name is.
    fn kept(value: Value) Value {
        return switch (value) {
            .api => |known| .{ .api = .{ .path = known.path, .from = null } },
            else => value,
        };
    }

    /// `value` as it is reached through the name that keeps it.
    fn reach(self: *Parser, value: Value) Value {
        switch (value) {
            .nothing => return .unknown,
            .table => |number| self.learned.tables.items[number].reached += 1,
            .text => |text| return .{ .text = .{ .token = text.token, .by_name = true } },
            else => {},
        }
        return value;
    }

    /// What the name `token` stands for: a local, a global of the file's own,
    /// or one of the API.
    fn named(self: *Parser, token: Token) Error!Value {
        const before = self.before orelse return .unknown;
        const word = token.of(self.text);
        if (self.names.get(word)) |index| {
            const number = self.seen.items[index].number;
            const local = before.locals.items[number];
            return self.reach(if (local.assigned) local.value else self.learned.locals.items[number].value);
        }
        if (before.globals.get(word)) |value| {
            _ = try self.oldCallback(token);
            return self.reach(value);
        }
        return self.api("", .at(token, self.text), token.start);
    }

    // ─── Expressions ────────────────────────────────────────────────────

    /// One value for each expression; there is one at least.
    fn expressions(self: *Parser) Error![]const Value {
        var values: std.ArrayList(Value) = .empty;
        while (true) {
            try values.append(self.arena, try self.expression());
            if (!self.accept(",")) return values.items;
        }
    }

    fn expression(self: *Parser) Error!Value {
        return self.operation(0);
    }

    const Holds = struct { left: u8, right: u8 };

    fn holds(on_left: u8, on_right: u8) Holds {
        return .{ .left = on_left, .right = on_right };
    }

    /// How tightly each sign between two values holds them, as Lua's manual
    /// orders them.
    const binary = std.StaticStringMap(Holds).initComptime(.{
        .{ "or", holds(1, 1) },   .{ "and", holds(2, 2) },
        .{ "<", holds(3, 3) },    .{ ">", holds(3, 3) },
        .{ "<=", holds(3, 3) },   .{ ">=", holds(3, 3) },
        .{ "~=", holds(3, 3) },   .{ "==", holds(3, 3) },
        .{ "|", holds(4, 4) },    .{ "~", holds(5, 5) },
        .{ "&", holds(6, 6) },    .{ "<<", holds(7, 7) },
        .{ ">>", holds(7, 7) },   .{ "..", holds(9, 8) },
        .{ "+", holds(10, 10) },  .{ "-", holds(10, 10) },
        .{ "*", holds(11, 11) },  .{ "/", holds(11, 11) },
        .{ "//", holds(11, 11) }, .{ "%", holds(11, 11) },
        .{ "^", holds(14, 13) },
    });
    const unary = 12;

    fn operation(self: *Parser, limit: u8) Error!Value {
        try self.enter();
        defer self.leave();
        var value: Value = .unknown;
        if (self.accept("not") or self.accept("-") or self.accept("#") or self.accept("~")) {
            _ = try self.operation(unary);
        } else value = try self.simple();
        while (true) {
            const token = self.now();
            if (token.kind != .sign and token.kind != .keyword) return value;
            const word = token.of(self.text);
            const sign = binary.get(word) orelse return value;
            if (sign.left <= limit) return value;
            self.at += 1;
            const right = try self.operation(sign.right);
            if (std.mem.eql(u8, word, "and")) {
                // `coin and coin:get("Tag")`: the second, when there is
                // anything to read from.
                value = right;
            } else if (std.mem.eql(u8, word, "or")) {
                // `grip.shape or "none"` holds an old word where the field does.
                const stands_in = value == .field and right == .text and self.oldWord(value.field, right.text) == null;
                if (!stands_in) value = value.either(right);
            } else {
                if (std.mem.eql(u8, word, "==") or std.mem.eql(u8, word, "~=")) try self.compare(value, right);
                value = .unknown;
            }
        }
    }

    fn simple(self: *Parser) Error!Value {
        const token = self.now();
        switch (token.kind) {
            .number => {
                self.at += 1;
                return .unknown;
            },
            .string => {
                self.at += 1;
                return .{ .text = .{ .token = token } };
            },
            else => {},
        }
        if (self.accept("nil") or self.accept("false")) return .nothing;
        if (self.accept("true") or self.accept("...")) return .unknown;
        if (self.is("{")) return self.constructor();
        if (self.accept("function")) {
            try self.functionBody(false, .unknown);
            return .unknown;
        }
        return (try self.suffixed()).value;
    }

    /// An expression that may be called, asked for a member or given a value:
    /// what it stands for, and which name or member it is.
    const Reached = struct {
        value: Value,
        name: ?Token = null,
        object: Value = .unknown,
        member: ?Member = null,
        /// How many fields the file read before this member (`words`).
        words: usize = 0,
    };

    fn suffixed(self: *Parser) Error!Reached {
        var reached: Reached = undefined;
        if (self.accept("(")) {
            reached = .{ .value = kept(try self.expression()) };
            try self.expect(")");
        } else {
            const token = try self.takeName();
            reached = .{ .value = try self.named(token), .name = token };
        }
        while (true) {
            if (self.accept(".")) {
                reached = try self.memberOf(reached.value, .at(try self.takeName(), self.text));
            } else if (self.accept("[")) {
                const key = try self.expression();
                const end = self.now().end;
                try self.expect("]");
                reached = if (self.keySaid(key)) |word|
                    try self.memberOf(reached.value, .in(key.text.token, word, end))
                else
                    .{ .value = switch (reached.value) {
                        .entities => .entity,
                        .made => |made| if (made.what == .rows) made.part(.{ .row = made.what.rows }) else .unknown,
                        else => .unknown,
                    } };
            } else if (self.accept(":")) {
                const token = try self.takeName();
                const values = try self.arguments();
                reached = .{ .value = try self.methodCall(reached.value, .at(token, self.text), values) };
            } else if (self.is("(") or self.is("{") or self.now().kind == .string) {
                const values = try self.arguments();
                reached = .{ .value = try self.call(reached.value, values) };
            } else return reached;
        }
    }

    /// The name in `["name"]`, when it is written out there.
    fn keySaid(self: *const Parser, key: Value) ?[]const u8 {
        return if (key == .text and !key.text.by_name) key.text.token.says(self.text) else null;
    }

    fn arguments(self: *Parser) Error![]const Value {
        if (self.now().kind == .string) return self.arena.dupe(Value, &.{.{ .text = .{ .token = self.take() } }});
        if (self.is("{")) return self.arena.dupe(Value, &.{try self.constructor()});
        try self.expect("(");
        if (self.accept(")")) return &.{};
        const values = try self.expressions();
        try self.expect(")");
        return values;
    }

    fn constructor(self: *Parser) Error!Value {
        try self.expect("{");
        var members: std.ArrayList(Member) = .empty;
        while (!self.is("}")) {
            const token = self.now();
            if (token.kind == .name and self.isThe(self.tokens[self.at + 1], "=")) {
                self.at += 2;
                var member: Member = .at(token, self.text);
                member.value = try self.expression();
                try members.append(self.arena, member);
            } else if (self.accept("[")) {
                const key = try self.expression();
                const end = self.now().end;
                try self.expect("]");
                try self.expect("=");
                const value = try self.expression();
                if (self.keySaid(key)) |word| {
                    var member: Member = .in(key.text.token, word, end);
                    member.value = value;
                    try members.append(self.arena, member);
                }
            } else _ = try self.expression();
            if (!self.accept(",") and !self.accept(";")) break;
        }
        try self.expect("}");
        const number = self.tables;
        self.tables += 1;
        if (number == self.learned.tables.items.len) try self.learned.tables.append(self.arena, .{});
        for (members.items) |member| {
            try self.defines(member.name);
            try self.putMember(&self.learned.tables.items[number], member, member.value);
        }
        return .{ .table = number };
    }

    // ─── What a name stands for ─────────────────────────────────────────

    fn memberOf(self: *Parser, object: Value, member: Member) Error!Reached {
        const words = self.words.items.len;
        const value: Value = switch (object) {
            .api => |table| try self.api(table.path, member, table.from),
            .made => |made| try self.fieldRead(made, member),
            .unknown => unknown: {
                // It may be a component's all the same: a helper is handed one.
                for (self.worded) |field| if (isCalled(field.what, member.name)) try self.wordsOf(field);
                break :unknown .unknown;
            },
            else => .unknown,
        };
        return .{ .value = value, .object = object, .member = member, .words = words };
    }

    fn isCalled(what: *const FieldDescriptor, name: []const u8) bool {
        return std.mem.eql(u8, what.name, name) or old_name.find(what.was, name) != null;
    }

    /// The API's `<table>.<member>`, by today's name; an old one is found.
    fn api(self: *Parser, table: []const u8, member: Member, from: ?usize) Error!Value {
        const path = if (table.len == 0) member.name else try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ table, member.name });
        const row = old_lua_names.find("", path) orelse return .{ .api = .{ .path = path, .from = from } };
        const dot = std.mem.lastIndexOfScalar(u8, row.now, '.');
        if (std.mem.eql(u8, row.now[0 .. dot orelse 0], table)) {
            try self.add(old_lua_names.use(row), member, if (dot) |index| row.now[index + 1 ..] else row.now, "");
        } else if (from) |start| {
            // In another table now: the whole of it is written anew, and what
            // was found inside goes with it.
            while (self.found.items.len > 0 and self.found.items[self.found.items.len - 1].start >= start) {
                _ = self.starts.remove(self.found.pop().?.start);
            }
            var whole = member;
            whole.start = start;
            whole.end = member.whole_end;
            try self.add(old_lua_names.use(row), whole, row.now, "");
        } else try self.add(old_lua_names.use(row), member, "", left.moved);
        return .{ .api = .{ .path = row.now, .from = from } };
    }

    const Of = union(enum) { component: *const ComponentMeta, row: *const RowsDescriptor };

    /// `fieldNamed`, of a table the engine made: its words are the engine's. Of
    /// one that may be another table an old name is said, and stays.
    fn fieldRead(self: *Parser, made: Value.Made, member: Member) Error!Value {
        const count = self.found.items.len;
        const named_field = try switch (made.what) {
            .component => |meta| self.fieldNamed(meta.name, .{ .component = meta }, member),
            .row => |rows| self.fieldNamed(rows.name, .{ .row = rows }, member),
            .rows, .each_row => return .unknown,
        } orelse return .unknown;
        if (named_field.value == .field) try self.wordsOf(named_field.value.field);
        if (!made.perhaps) return named_field.value;
        self.leaveFrom(count, left.perhaps);
        return if (named_field.value == .made) made.part(named_field.value.made.what) else .unknown;
    }

    /// The file reads `field`, and with it a word of today's: each old one it
    /// says is looked at (`otherWords`).
    fn wordsOf(self: *Parser, field: Field) error{OutOfMemory}!void {
        if (field.what.old_words.len == 0) return;
        for (self.words.items) |known| if (known.what == field.what) return;
        try self.words.append(self.arena, field);
    }

    /// A field or a row table, whichever of its names was said.
    const NamedField = struct { name: []const u8, was: []const old_name.OldName, value: Value };

    /// The field or the row table `member` names; an old name of it is found.
    fn fieldNamed(self: *Parser, owner: []const u8, of: Of, member: Member) error{OutOfMemory}!?NamedField {
        var use: ?old_name.Use = null;
        const descriptor = switch (of) {
            .component => |meta| lookup(ComponentMeta.field, .{ meta, member.name }, &use),
            .row => |rows| lookup(RowsDescriptor.field, .{ rows, member.name }, &use),
        };
        const rows = if (descriptor == null and of == .component) lookup(ComponentMeta.rowTable, .{ of.component, member.name }, &use) else null;
        const answer: NamedField = if (descriptor) |what|
            .{ .name = what.name, .was = what.was, .value = if (what.field_type == .entity) .entity else .{ .field = .{ .owner = owner, .what = what } } }
        else if (rows) |table|
            .{ .name = table.name, .was = table.was, .value = .{ .made = .{ .what = .{ .rows = table } } } }
        else
            return null;
        if (use) |old| try self.add(old, member, answer.name, "") else if (self.finding) try self.today.put(self.arena, member.start, {});
        return answer;
    }

    /// `one == other`, or `one = other`: a field that takes a word, and a word.
    fn compare(self: *Parser, one: Value, other: Value) Error!void {
        if (one == .field and other == .text) return self.wordGiven(one.field, other.text, left.compared);
        if (other == .field and one == .text) return self.wordGiven(other.field, one.text, left.compared);
    }

    /// `text` as a word of the field `of`; it stays, for the reason `by_name`,
    /// when it came through one.
    fn wordGiven(self: *Parser, of: Field, text: Value.Text, by_name: []const u8) error{OutOfMemory}!void {
        const old = self.oldWord(of, text) orelse return;
        const said = text.token.says(self.text).?;
        try self.add(try self.ofField(old, of), .in(text.token, said, text.token.end), old.now, if (text.by_name) by_name else "");
    }

    /// What `text` is when it is an old word of the field `of`.
    fn oldWord(self: *const Parser, of: Field, text: Value.Text) ?old_name.Use {
        var use: ?old_name.Use = null;
        _ = lookup(FieldDescriptor.word, .{ of.what, text.token.says(self.text) orelse return null }, &use);
        return use;
    }

    /// `use` of a word, with whose it is.
    fn ofField(self: *Parser, use: old_name.Use, of: Field) error{OutOfMemory}!old_name.Use {
        var whole = use;
        whole.owner = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ of.owner, of.what.name });
        return whole;
    }

    // ─── Calls ──────────────────────────────────────────────────────────

    fn call(self: *Parser, callee: Value, values: []const Value) Error!Value {
        if (callee != .api or values.len == 0) return if (callee == .api) answerOf(callee.api.path) else .unknown;
        const path = callee.api.path;
        if (std.mem.eql(u8, path, "ipairs") or std.mem.eql(u8, path, "pairs")) return switch (values[0]) {
            .entities => .each_entity,
            .made => |made| if (made.what == .rows) made.part(.{ .each_row = made.what.rows }) else .unknown,
            else => .unknown,
        };
        for (takes) |one| {
            if (!std.mem.eql(u8, one.path, path) or values.len < one.component) continue;
            const meta = try self.componentNamed(values[(if (one.component == last) values.len else one.component) - 1], "") orelse continue;
            if (one.field == 0 or values.len < one.field or values[one.field - 1] != .text) continue;
            const text = values[one.field - 1].text;
            const said = text.token.says(self.text) orelse continue;
            const count = self.found.items.len;
            _ = try self.fieldNamed(meta.name, .{ .component = meta }, .in(text.token, said, text.token.end));
            if (text.by_name) self.leaveFrom(count, left.variable);
        }
        return answerOf(path);
    }

    fn answerOf(path: []const u8) Value {
        for (gives) |one| if (std.mem.eql(u8, one.path, path)) return switch (one.value) {
            .entity => .entity,
            .entities => .entities,
            .handle => .handle,
        };
        return .unknown;
    }

    fn methodCall(self: *Parser, object: Value, member: Member, values: []const Value) Error!Value {
        switch (object) {
            .entity, .unknown => {},
            .handle => {
                if (old_lua_names.find("handle:", member.name)) |row| try self.add(old_lua_names.use(row), member, row.now["handle:".len..], "");
                return .unknown;
            },
            else => return .unknown,
        }
        // Something else may have a method of that name, if a script makes one.
        const doubt: []const u8 = if (object == .unknown and self.own.has(member.name)) left.own else "";
        var today = member.name;
        if (old_lua_names.find("entity:", member.name)) |row| {
            today = row.now["entity:".len..];
            const either = object == .unknown and old_lua_names.find("handle:", member.name) != null;
            try self.add(old_lua_names.use(row), member, today, if (either) left.own else doubt);
        } else if (object == .unknown) if (old_lua_names.find("handle:", member.name)) |row| {
            try self.add(old_lua_names.use(row), member, row.now["handle:".len..], doubt);
            return .unknown;
        };
        const Method = enum { has, get, set, add, remove, parent, find_child, children };
        const known = std.meta.stringToEnum(Method, today) orelse return .unknown;
        const sure = doubt.len == 0;
        switch (known) {
            .parent, .find_child => return if (sure) .entity else .unknown,
            .children => return if (sure) .entities else .unknown,
            .has, .get, .set, .add, .remove => {},
        }
        if (values.len == 0) return .unknown;
        const meta = try self.componentNamed(values[0], doubt) orelse return .unknown;
        if (!sure) return .unknown;
        if ((known == .set or known == .add) and values.len > 1 and values[1] == .table) {
            self.learned.tables.items[values[1].table].handed += 1;
            if (self.finding) try self.handed.append(self.arena, .{ .meta = meta, .table = values[1].table });
        }
        return if (known == .get or known == .add) .{ .made = .{ .what = .{ .component = meta } } } else .unknown;
    }

    /// The component a string names; an old name of it is found, and stays for
    /// the reason `doubt` when there is one.
    fn componentNamed(self: *Parser, value: Value, doubt: []const u8) Error!?*const ComponentMeta {
        if (value != .text) return null;
        const registry = self.registry orelse return null;
        const said = value.text.token.says(self.text) orelse return null;
        var use: ?old_name.Use = null;
        const meta = lookup(ComponentRegistry.getMetaByName, .{ registry, said }, &use) orelse return null;
        const why = if (doubt.len == 0 and value.text.by_name) left.variable else doubt;
        if (use) |old| try self.add(old, .in(value.text.token, said, value.text.token.end), meta.name, why);
        return meta;
    }

    // ─── What is found ──────────────────────────────────────────────────

    fn add(self: *Parser, use: old_name.Use, member: Member, with: []const u8, why_left: []const u8) error{OutOfMemory}!void {
        if (!self.finding) return;
        if ((try self.starts.getOrPut(self.arena, member.start)).found_existing) return;
        try self.found.append(self.arena, .{ .use = use, .line = member.line, .start = member.start, .end = member.end, .with = with, .left = why_left });
    }

    /// What was found since there were `count` stays, for the reason `why`.
    fn leaveFrom(self: *Parser, count: usize, why: []const u8) void {
        for (self.found.items[count..]) |*one| one.left = why;
    }

    /// The members of each table that was handed over as a component's fields.
    fn handedOver(self: *Parser) error{OutOfMemory}!void {
        for (self.handed.items) |one| {
            const table = &self.learned.tables.items[one.table];
            const read_too = table.reached > table.written + table.handed;
            for (table.given.items) |member| {
                const count = self.found.items.len;
                const field = try self.fieldNamed(one.meta.name, .{ .component = one.meta }, member) orelse continue;
                const said = self.text[member.start..member.end];
                if (self.found.items.len > count and old_name.isSaidAnew(table.names, said, field.name, field.was)) self.leaveFrom(count, left.said_too);
                if (field.value == .field and member.value == .text) try self.wordGiven(field.value.field, member.value.text, left.variable);
                if (read_too) self.leaveFrom(count, left.read_too);
            }
        }
        for (self.found.items) |*one| if (self.today.contains(one.start)) {
            one.left = left.elsewhere;
        };
    }

    /// The old words of a field the file reads, wherever else it says one.
    fn otherWords(self: *Parser) error{OutOfMemory}!void {
        if (self.words.items.len == 0) return;
        for (self.tokens, 0..) |token, index| {
            const said = switch (token.kind) {
                .string => token.says(self.text) orelse continue,
                .name => if (self.isKey(index)) token.of(self.text) else continue,
                else => continue,
            };
            for (self.words.items) |of| for (of.what.old_words) |old| {
                if (!std.mem.eql(u8, old.word, said)) continue;
                const use: old_name.Use = .{ .kind = .word, .was = old.word, .now = old.now, .since = old.since };
                try self.add(try self.ofField(use, of), if (token.kind == .string) .in(token, said, token.end) else .at(token, self.text), "", left.compared);
            };
        }
    }

    /// Whether the name at `index` is a key: `{ cube = 1 }`, `sizes.cube`.
    fn isKey(self: *const Parser, index: usize) bool {
        if (index == 0) return false;
        const before = self.tokens[index - 1];
        if (self.isThe(before, ".")) return true;
        return (self.isThe(before, "{") or self.isThe(before, ",") or self.isThe(before, ";")) and self.isThe(self.tokens[index + 1], "=");
    }

    fn sorted(self: *Parser) error{OutOfMemory}![]const Found {
        try self.handedOver();
        try self.otherWords();
        std.mem.sort(Found, self.found.items, {}, struct {
            fn before(_: void, one: Found, other: Found) bool {
                return one.start < other.start;
            }
        }.before);
        return self.found.items;
    }
};

/// What `function` answers for `arguments`, and the old name it went through.
fn lookup(comptime function: anytype, arguments: anytype, use: *?old_name.Use) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    defer _ = old_name.listen(before);
    const found = @call(.auto, function, arguments);
    use.* = if (heard.len == 0) null else heard.uses()[0];
    return found;
}

test {
    _ = @import("lua_lexer.zig");
    _ = @import("lua_old_names_tests.zig");
}
