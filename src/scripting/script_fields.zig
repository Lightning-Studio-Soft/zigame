//! **Script fields** — `zigame.fields { speed = { 5, min = 0, max = 20, desc =
//! "metres per second" } }` at the top of a Lua file (docs/SCRIPTING.md).
//!
//! A behaviour an agent writes gets a slider the moment it exists: the declared
//! fields become **`FieldDescriptor`s of that entity's `Script` component**, so
//! everything generic already knows what to do with them — the drawer draws
//! them through its ordinary field path, the scene file holds their values, the
//! JSON Schema describes them, `set_component` validates them against the
//! declared range, and the state digest covers them.
//!
//! Three facts make that work:
//!
//! - **The values live in the component**, in `ScriptComponent.values`: an
//!   opaque byte buffer this file lays out. A descriptor's `offset` points into
//!   it, so `field_access` reads and writes a script field exactly as it does
//!   `Transform.position`. Nothing is stored in the script, ever.
//! - **The layout is derived from the file**, and the file may change, so the
//!   declaration is keyed by script path and re-read when the file does
//!   (`invalidate`, then `rebind` moves every live value across by name).
//! - **The order is alphabetical.** A Lua table has no order to read back, so
//!   the fields sort by name; that keeps the layout — and therefore the bytes of
//!   every saved scene — identical on every machine and every run.
//!
//! The declaration is read WITHOUT running the script: the `zigame.fields {…}`
//! table is found in the source and evaluated on its own in an empty
//! environment. A drawer that had to run a game's code to know what to draw
//! would be a drawer nobody could open safely.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const log = @import("../util/log.zig").scoped(.script);
const blocking_io = @import("../util/blocking_io.zig");
const runtime_paths = @import("runtime.zig");

const Lua = zlua.Lua;
const Allocator = std.mem.Allocator;

/// How many fields one script may declare: a whole controller's tunables (at
/// eight, run 6's controller kept the rest as Lua constants). The drawer gives
/// each declared field its own widget keys inside its card, and those hold 32
/// (`drawer_field_rows.script_field_max`).
pub const max_fields: usize = 32;
/// Bytes of `ScriptComponent.values` a declaration may lay out: the
/// component's own buffer, read from it so the two cannot disagree.
pub const values_capacity: usize = @sizeOf(@FieldType(core.components.ScriptComponent, "values"));
/// Longest field name.
pub const max_name_len: usize = 23;
/// Longest description.
pub const max_desc_len: usize = 95;
/// Bytes a declared string field can hold (including its NUL).
pub const string_capacity: usize = 32;

/// What a declared field is. A subset of `FieldType`: the kinds a person can
/// sensibly tweak in a drawer, and nothing whose storage needs more than a few
/// bytes.
pub const Kind = enum {
    number,
    boolean,
    text,
    color,
    entity,
    vec2,
    vec3,

    /// The registry's field type for this kind.
    pub fn fieldType(self: Kind) core.ecs.FieldType {
        return switch (self) {
            .number => .float,
            .boolean => .bool,
            .text => .string,
            .color => .color,
            .entity => .entity,
            .vec2 => .vec2,
            .vec3 => .vec3,
        };
    }

    /// Bytes one value of this kind takes in the values buffer (a string also
    /// takes one more for its length field).
    pub fn size(self: Kind) usize {
        return switch (self) {
            .number => 4,
            .boolean => 1,
            .text => string_capacity,
            .color, .vec2, .vec3 => 16,
            .entity => 4,
        };
    }

    /// The name a `kind = "..."` in the declaration spells.
    pub fn parse(text: []const u8) ?Kind {
        if (std.mem.eql(u8, text, "number")) return .number;
        if (std.mem.eql(u8, text, "bool") or std.mem.eql(u8, text, "boolean")) return .boolean;
        if (std.mem.eql(u8, text, "string") or std.mem.eql(u8, text, "text")) return .text;
        if (std.mem.eql(u8, text, "color") or std.mem.eql(u8, text, "colour")) return .color;
        if (std.mem.eql(u8, text, "entity")) return .entity;
        if (std.mem.eql(u8, text, "vec2")) return .vec2;
        if (std.mem.eql(u8, text, "vec3")) return .vec3;
        return null;
    }
};

/// One declared field, before it becomes a descriptor.
pub const Spec = struct {
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    kind: Kind = .number,
    desc: [max_desc_len + 1]u8 = @splat(0),
    desc_len: u8 = 0,
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    step: f32 = 0.1,
    /// The declared default, in the same bytes the values buffer holds.
    default: [16]u8 = @splat(0),
    /// A `text` field's default, and its length.
    default_text: [string_capacity]u8 = @splat(0),
    default_text_len: u8 = 0,

    pub fn getName(self: *const Spec) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn getDesc(self: *const Spec) []const u8 {
        return self.desc[0..self.desc_len];
    }
};

/// What one script file declares: the descriptors (pointing into
/// `ScriptComponent.values`) and the default bytes of that buffer.
pub const Declaration = struct {
    /// The script this belongs to, project-relative.
    path: []u8,
    /// Descriptors in alphabetical order, offsets relative to the COMPONENT.
    descriptors: []core.ecs.FieldDescriptor,
    /// The values buffer as the declaration's defaults leave it.
    defaults: [values_capacity]u8 = @splat(0),
    /// What the parse had to say (empty when it went fine). `zigame check` and
    /// the log show it; a broken declaration is never silently no fields.
    problem: []u8 = &.{},

    pub fn deinit(self: *Declaration, allocator: Allocator) void {
        for (self.descriptors) |descriptor| allocator.free(@constCast(descriptor.name));
        for (self.descriptors) |descriptor| allocator.free(@constCast(descriptor.tooltip));
        allocator.free(self.descriptors);
        allocator.free(self.path);
        if (self.problem.len != 0) allocator.free(self.problem);
    }

    /// The descriptor of one declared field.
    pub fn field(self: *const Declaration, name: []const u8) ?*const core.ecs.FieldDescriptor {
        for (self.descriptors) |*descriptor| {
            if (std.mem.eql(u8, descriptor.name, name)) return descriptor;
        }
        return null;
    }
};

/// Where the values buffer starts inside a `ScriptComponent`.
pub fn valuesOffset() usize {
    return @offsetOf(core.components.ScriptComponent, "values");
}

// ─── Building a declaration ────────────────────────────────────────────────

/// Turn parsed specs into a declaration: alphabetical order, offsets assigned
/// in that order, defaults written into the buffer. Caller owns the result.
pub fn build(allocator: Allocator, path: []const u8, specs: []Spec) !Declaration {
    std.mem.sort(Spec, specs, {}, lessByName);
    var declaration = Declaration{
        .path = try allocator.dupe(u8, path),
        .descriptors = &.{},
    };
    errdefer allocator.free(declaration.path);

    var descriptors = try allocator.alloc(core.ecs.FieldDescriptor, specs.len);
    var built: usize = 0;
    errdefer {
        for (descriptors[0..built]) |descriptor| {
            allocator.free(@constCast(descriptor.name));
            allocator.free(@constCast(descriptor.tooltip));
        }
        allocator.free(descriptors);
    }

    var cursor: usize = 0;
    for (specs) |*spec| {
        const size = spec.kind.size();
        const needs = size + @as(usize, if (spec.kind == .text) 1 else 0);
        if (cursor + needs > values_capacity) {
            declaration.problem = try std.fmt.allocPrint(allocator, "{s}: the declared fields do not fit {d} bytes; \"{s}\" and the ones after it are ignored", .{ path, values_capacity, spec.getName() });
            break;
        }
        const name = try allocator.dupe(u8, spec.getName());
        errdefer allocator.free(name);
        const tooltip = try allocator.dupe(u8, spec.getDesc());
        errdefer allocator.free(tooltip);
        const base = valuesOffset() + cursor;
        descriptors[built] = .{
            .name = name,
            .display_name = name,
            .field_type = spec.kind.fieldType(),
            .offset = base,
            .size = size,
            .min = spec.min,
            .max = spec.max,
            .speed = spec.step,
            .tooltip = tooltip,
            .signed = true,
        };
        if (spec.kind == .text) {
            descriptors[built].capacity = string_capacity;
            descriptors[built].len_offset = base + size;
        }
        built += 1;
        // The default goes straight into the buffer at the same offset.
        switch (spec.kind) {
            .text => {
                const text = spec.default_text[0..spec.default_text_len];
                @memcpy(declaration.defaults[cursor..][0..text.len], text);
                declaration.defaults[cursor + text.len] = 0;
                declaration.defaults[cursor + size] = @intCast(text.len);
            },
            else => @memcpy(declaration.defaults[cursor..][0..size], spec.default[0..size]),
        }
        cursor += needs;
    }
    declaration.descriptors = descriptors[0..built];
    if (built != specs.len) {
        // The tail was dropped; shrink the allocation the honest way.
        declaration.descriptors = allocator.realloc(descriptors, built) catch descriptors[0..built];
    }
    return declaration;
}

fn lessByName(_: void, left: Spec, right: Spec) bool {
    return std.mem.order(u8, left.getName(), right.getName()) == .lt;
}

// ─── Reading one from a Lua table ──────────────────────────────────────────

/// Read `zigame.fields { … }` from the table at `index` into specs. Any entry
/// it cannot make sense of is skipped with a message rather than guessed at.
pub fn specsFromTable(lua: *Lua, index: i32, out: *std.ArrayList(Spec), allocator: Allocator, problem: *?[]u8) !void {
    const table = lua.absIndex(index);
    if (lua.typeOf(table) != .table) {
        problem.* = try allocator.dupe(u8, "zigame.fields needs a table of fields");
        return;
    }
    lua.pushNil();
    while (lua.next(table)) {
        defer lua.pop(1);
        if (lua.typeOf(-2) != .string) continue;
        const name = lua.toString(-2) catch continue;
        if (name.len == 0 or name.len > max_name_len) {
            problem.* = try std.fmt.allocPrint(allocator, "field name \"{s}\" is longer than {d} bytes", .{ name, max_name_len });
            continue;
        }
        if (out.items.len >= max_fields) {
            problem.* = try std.fmt.allocPrint(allocator, "a script declares at most {d} fields", .{max_fields});
            break;
        }
        var spec = Spec{};
        @memcpy(spec.name[0..name.len], name);
        spec.name_len = @intCast(name.len);
        if (!readSpecValue(lua, &spec)) {
            problem.* = try std.fmt.allocPrint(allocator, "field \"{s}\" has no value the engine understands", .{name});
            continue;
        }
        try out.append(allocator, spec);
    }
}

/// The value side of one entry: a bare default, or a table with the default
/// first and `min`/`max`/`step`/`desc`/`kind` beside it.
fn readSpecValue(lua: *Lua, spec: *Spec) bool {
    switch (lua.typeOf(-1)) {
        .number => {
            spec.kind = .number;
            writeFloat(spec, lua.toNumber(-1) catch 0);
            return true;
        },
        .boolean => {
            spec.kind = .boolean;
            spec.default[0] = @intFromBool(lua.toBoolean(-1));
            return true;
        },
        .string => {
            spec.kind = .text;
            setDefaultText(spec, lua.toString(-1) catch "");
            return true;
        },
        .table => {},
        else => return false,
    }
    const table = lua.getTop();
    // `kind` first: it decides how the default is read.
    var declared: ?Kind = null;
    if (lua.getField(table, "kind") == .string) {
        declared = Kind.parse(lua.toString(-1) catch "");
    }
    lua.pop(1);
    if (lua.getField(table, "desc") == .string) {
        const text = lua.toString(-1) catch "";
        const copy_len = @min(text.len, max_desc_len);
        @memcpy(spec.desc[0..copy_len], text[0..copy_len]);
        spec.desc_len = @intCast(copy_len);
    }
    lua.pop(1);
    if (lua.getField(table, "min") == .number) spec.min = lua.toNumber(-1) catch spec.min;
    lua.pop(1);
    if (lua.getField(table, "max") == .number) spec.max = lua.toNumber(-1) catch spec.max;
    lua.pop(1);
    if (lua.getField(table, "step") == .number) spec.step = @floatCast(lua.toNumber(-1) catch spec.step);
    lua.pop(1);

    // The default is `[1]`, or the `default` key.
    var found = lua.getIndex(table, 1) != .nil;
    if (!found) {
        lua.pop(1);
        found = lua.getField(table, "default") != .nil;
    }
    defer lua.pop(1);
    if (!found) {
        // No default at all: the kind has to be declared, and the value is zero.
        spec.kind = declared orelse return false;
        return true;
    }
    switch (lua.typeOf(-1)) {
        .number => {
            spec.kind = declared orelse .number;
            if (spec.kind == .entity) {
                const id = lua.toNumber(-1) catch 0;
                // Clamped, never `@intFromFloat` of a stranger's number: this runs
                // on project open, before anything plays.
                std.mem.writeInt(u32, spec.default[0..4], std.math.lossyCast(u32, id), .little);
            } else {
                writeFloat(spec, lua.toNumber(-1) catch 0);
            }
            return true;
        },
        .boolean => {
            spec.kind = declared orelse .boolean;
            spec.default[0] = @intFromBool(lua.toBoolean(-1));
            return true;
        },
        .string => {
            spec.kind = declared orelse .text;
            setDefaultText(spec, lua.toString(-1) catch "");
            return true;
        },
        .table => {
            // A list of numbers: a colour or a vector, by length or by `kind`.
            var lanes: [4]f32 = @splat(0);
            var count: usize = 0;
            while (count < 4) : (count += 1) {
                const kind = lua.getIndex(-1, @intCast(count + 1));
                defer lua.pop(1);
                if (kind != .number) break;
                lanes[count] = @floatCast(lua.toNumber(-1) catch 0);
            }
            spec.kind = declared orelse switch (count) {
                2 => .vec2,
                4 => .color,
                else => .vec3,
            };
            const bytes = std.mem.asBytes(&lanes);
            @memcpy(spec.default[0..16], bytes[0..16]);
            return true;
        },
        else => return false,
    }
}

fn writeFloat(spec: *Spec, value: f64) void {
    const single: f32 = @floatCast(value);
    @memcpy(spec.default[0..4], std.mem.asBytes(&single));
}

fn setDefaultText(spec: *Spec, text: []const u8) void {
    const copy_len = @min(text.len, string_capacity - 1);
    @memcpy(spec.default_text[0..copy_len], text[0..copy_len]);
    spec.default_text_len = @intCast(copy_len);
}

// ─── Finding the declaration in a source file ──────────────────────────────

/// The `{ … }` of the first `zigame.fields` call in `source`, braces included,
/// or null when the file declares none. Strings, long strings and comments are
/// skipped, so a `--` or a `}` inside them cannot end the table early.
pub fn findTable(source: []const u8) ?[]const u8 {
    const needle = "zigame.fields";
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, source, search, needle)) |at| {
        search = at + needle.len;
        if (insideCommentOrString(source, at)) continue;
        var cursor = search;
        while (cursor < source.len and (source[cursor] == ' ' or source[cursor] == '\t' or source[cursor] == '\n' or source[cursor] == '\r')) cursor += 1;
        if (cursor < source.len and source[cursor] == '(') {
            cursor += 1;
            while (cursor < source.len and (source[cursor] == ' ' or source[cursor] == '\t' or source[cursor] == '\n' or source[cursor] == '\r')) cursor += 1;
        }
        if (cursor >= source.len or source[cursor] != '{') continue;
        const end = matchBrace(source, cursor) orelse continue;
        return source[cursor..end];
    }
    return null;
}

/// Whether `at` sits inside a comment or a string literal.
fn insideCommentOrString(source: []const u8, at: usize) bool {
    var index: usize = 0;
    while (index < at) {
        const char = source[index];
        if (char == '-' and index + 1 < source.len and source[index + 1] == '-') {
            const line_end = std.mem.indexOfScalarPos(u8, source, index, '\n') orelse source.len;
            if (at < line_end) return true;
            index = line_end;
            continue;
        }
        if (char == '"' or char == '\'') {
            const close = closeQuote(source, index) orelse return at > index;
            if (at < close) return true;
            index = close + 1;
            continue;
        }
        index += 1;
    }
    return false;
}

fn closeQuote(source: []const u8, open: usize) ?usize {
    const quote = source[open];
    var index = open + 1;
    while (index < source.len) : (index += 1) {
        if (source[index] == '\\') {
            index += 1;
            continue;
        }
        if (source[index] == quote) return index;
        if (source[index] == '\n') return null;
    }
    return null;
}

/// The index just past the `}` matching the `{` at `open`.
fn matchBrace(source: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var index = open;
    while (index < source.len) {
        const char = source[index];
        switch (char) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return index + 1;
            },
            '"', '\'' => {
                index = (closeQuote(source, index) orelse return null);
            },
            '-' => {
                if (index + 1 < source.len and source[index + 1] == '-') {
                    index = std.mem.indexOfScalarPos(u8, source, index, '\n') orelse source.len;
                    continue;
                }
            },
            else => {},
        }
        index += 1;
    }
    return null;
}

// ─── The table the registry asks ───────────────────────────────────────────

/// Every script's declaration, keyed by path, read on demand and re-read when
/// the file changes. The registry holds a pointer to one of these
/// (`ComponentRegistry.dynamic`), which is how a `Script` component grows the
/// fields its script declares wherever a `ComponentMeta` is used.
pub const Table = struct {
    allocator: Allocator,
    /// Borrowed: the state the declaration table is evaluated in (sandboxed,
    /// with an empty environment — see `evaluate`).
    lua: *Lua,
    /// Project root; script paths resolve under it.
    project_dir: []const u8,
    /// Boxed on purpose: `fieldsFor` hands out pointers into these, and an
    /// ArrayList of values would move them the next time a script is read.
    entries: std.ArrayList(*Declaration) = .empty,

    pub fn init(allocator: Allocator, lua: *Lua, project_dir: []const u8) Table {
        return .{ .allocator = allocator, .lua = lua, .project_dir = project_dir };
    }

    pub fn deinit(self: *Table) void {
        for (self.entries.items) |entry| {
            entry.deinit(self.allocator);
            self.allocator.destroy(entry);
        }
        self.entries.deinit(self.allocator);
    }

    /// The declaration for `path`, reading the file the first time it is asked
    /// for. Null only when the path is empty.
    pub fn get(self: *Table, path: []const u8) ?*const Declaration {
        if (path.len == 0) return null;
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        const loaded = self.load(path) catch |err| {
            log.warn("{s}: cannot read the script's fields ({s})", .{ path, @errorName(err) });
            return null;
        };
        const boxed = self.allocator.create(Declaration) catch {
            var doomed = loaded;
            doomed.deinit(self.allocator);
            return null;
        };
        boxed.* = loaded;
        self.entries.append(self.allocator, boxed) catch {
            boxed.deinit(self.allocator);
            self.allocator.destroy(boxed);
            return null;
        };
        return boxed;
    }

    /// Forget what `path` declared: the next `get` reads the file again. The
    /// file watcher calls this, and `rebind` moves the live values across.
    pub fn invalidate(self: *Table, path: []const u8) void {
        var index: usize = 0;
        while (index < self.entries.items.len) : (index += 1) {
            if (!std.mem.eql(u8, self.entries.items[index].path, path)) continue;
            const entry = self.entries.swapRemove(index);
            entry.deinit(self.allocator);
            self.allocator.destroy(entry);
            return;
        }
    }

    /// Read and parse one script's declaration. A file that declares none, or
    /// one that cannot be read, is still an entry: "nothing to draw" is an
    /// answer, and it stops the file being re-read every frame.
    fn load(self: *Table, path: []const u8) !Declaration {
        const empty = Declaration{ .path = try self.allocator.dupe(u8, path), .descriptors = &.{} };
        const full = runtime_paths.resolve(self.allocator, self.project_dir, path) catch return empty;
        defer self.allocator.free(full);
        const text = std.Io.Dir.cwd().readFileAlloc(
            blocking_io.io(),
            full,
            self.allocator,
            .limited(4 * 1024 * 1024),
        ) catch return empty;
        defer self.allocator.free(text);
        const table_text = findTable(text) orelse return empty;

        var specs: std.ArrayList(Spec) = .empty;
        defer specs.deinit(self.allocator);
        var problem: ?[]u8 = null;
        self.evaluate(table_text, &specs, &problem) catch |err| {
            if (problem == null) problem = std.fmt.allocPrint(self.allocator, "{s}: zigame.fields could not be read ({s})", .{ path, @errorName(err) }) catch null;
        };
        var declaration = try build(self.allocator, path, specs.items);
        if (problem) |message| {
            if (declaration.problem.len != 0) self.allocator.free(declaration.problem);
            declaration.problem = message;
        }
        if (declaration.problem.len != 0) log.warn("{s}", .{declaration.problem});
        var doomed = empty;
        doomed.deinit(self.allocator);
        return declaration;
    }

    /// Evaluate `return <table>` on its own, in an EMPTY environment: reading a
    /// declaration must never run a line of the game.
    fn evaluate(self: *Table, table_text: []const u8, out: *std.ArrayList(Spec), problem: *?[]u8) !void {
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        const chunk = try std.fmt.allocPrintSentinel(self.allocator, "return {s}", .{table_text}, 0);
        defer self.allocator.free(chunk);
        lua.loadBuffer(chunk, "=fields", .text) catch {
            problem.* = self.allocator.dupe(u8, "zigame.fields is not a table the engine can read") catch null;
            return error.BadDeclaration;
        };
        lua.newTable();
        _ = lua.setUpvalue(-2, 1) catch {};
        // Its own budget: a declaration is read on project open, before
        // anything plays.
        runtime_paths.ScriptRuntime.fromState(lua).resetBudget(lua);
        lua.protectedCall(.{ .args = 0, .results = 1 }) catch {
            problem.* = self.allocator.dupe(u8, "zigame.fields could not be evaluated") catch null;
            return error.BadDeclaration;
        };
        try specsFromTable(lua, -1, out, self.allocator, problem);
    }

    /// The registry hook: the extra descriptors of THIS `Script` component,
    /// read from the path in its own bytes.
    fn fieldsFor(ctx: *anyopaque, meta: *const core.ecs.ComponentMeta, ptr: [*]const u8) []const core.ecs.FieldDescriptor {
        const self: *Table = @ptrCast(@alignCast(ctx));
        if (meta.type_id != core.components.script_meta.type_id) return &.{};
        const descriptor = meta.field("path") orelse return &.{};
        const path = core.ecs.field_access.readString(ptr, descriptor);
        const declaration = self.get(path) orelse return &.{};
        return declaration.descriptors;
    }

    /// The registry hook again: start this component's values at whatever its
    /// script declared.
    fn defaultsFor(ctx: *anyopaque, meta: *const core.ecs.ComponentMeta, ptr: [*]u8) void {
        const self: *Table = @ptrCast(@alignCast(ctx));
        if (meta.type_id != core.components.script_meta.type_id) return;
        const descriptor = meta.field("path") orelse return;
        const path = core.ecs.field_access.readString(ptr, descriptor);
        const declaration = self.get(path) orelse return;
        const values = ptr[valuesOffset()..][0..values_capacity];
        @memcpy(values, declaration.defaults[0..values_capacity]);
    }

    /// Hand this to `ComponentRegistry.dynamic`.
    pub fn source(self: *Table) core.ecs.DynamicFields {
        return .{ .ctx = self, .fieldsFor = fieldsFor, .applyDefaults = defaultsFor };
    }

    /// Start a `Script` component's values at the declaration's defaults. The
    /// world calls this when the component is added or its path changes, so a
    /// slider starts where the script said it should.
    pub fn applyDefaults(self: *Table, path: []const u8, values: []u8) void {
        const declaration = self.get(path) orelse return;
        const length = @min(values.len, declaration.defaults.len);
        @memcpy(values[0..length], declaration.defaults[0..length]);
    }

    /// **Move the live values across a hot reload.** The layout is derived from
    /// the file, so a file that changed may have moved every offset; this reads
    /// what each field held under the OLD declaration and writes it back by
    /// name under the new one. A field that is gone is forgotten; a new one
    /// starts at its declared default.
    pub fn rebind(self: *Table, world: *core.ecs.World, path: []const u8) void {
        const before = self.get(path) orelse return;
        // Snapshot every live component's values under the old layout.
        var saved: std.ArrayList(Saved) = .empty;
        defer saved.deinit(self.allocator);
        for (world.entitiesWith(core.components.ScriptComponent)) |entity| {
            const script = world.getComponent(entity, core.components.ScriptComponent) orelse continue;
            if (!std.mem.eql(u8, script.getPath(), path)) continue;
            var record = Saved{ .entity = entity };
            for (before.descriptors, 0..) |*descriptor, index| {
                if (index >= max_fields) break;
                record.values[index] = readValue(std.mem.asBytes(script), descriptor);
                const length = @min(descriptor.name.len, max_name_len);
                @memcpy(record.names[index][0..length], descriptor.name[0..length]);
                record.lengths[index] = @intCast(length);
                record.count = @intCast(index + 1);
            }
            saved.append(self.allocator, record) catch {};
        }
        self.invalidate(path);
        const after = self.get(path) orelse return;
        for (saved.items) |record| {
            const script = world.getComponentMut(record.entity, core.components.ScriptComponent) orelse continue;
            const bytes = std.mem.asBytes(script);
            @memcpy(bytes[valuesOffset()..][0..values_capacity], after.defaults[0..values_capacity]);
            for (0..record.count) |index| {
                const descriptor = after.field(record.name(index)) orelse continue;
                writeValue(bytes, descriptor, record.values[index]);
            }
        }
    }
};

/// One entity's script-field values, held across a reload. The names are
/// COPIED: `invalidate` frees the old declaration, descriptors and all, so a
/// slice into it would dangle exactly when it is read (this cost one red test).
const Saved = struct {
    entity: core.ecs.Entity,
    names: [max_fields][max_name_len + 1]u8 = @splat(@splat(0)),
    lengths: [max_fields]u8 = @splat(0),
    values: [max_fields]Value = @splat(.{ .number = 0 }),
    count: u8 = 0,

    fn name(self: *const Saved, index: usize) []const u8 {
        return self.names[index][0..self.lengths[index]];
    }
};

/// A script field's value, in whichever shape it has.
pub const Value = union(enum) {
    number: f64,
    boolean: bool,
    text: struct { bytes: [string_capacity]u8, len: u8 },
    lanes: [4]f32,
    entity: core.ecs.Entity,
};

fn readValue(bytes: []const u8, descriptor: *const core.ecs.FieldDescriptor) Value {
    const access = core.ecs.field_access;
    return switch (descriptor.field_type) {
        .float => .{ .number = access.readFloat(bytes.ptr, descriptor) },
        .bool => .{ .boolean = access.readBool(bytes.ptr, descriptor) },
        .string => blk: {
            const text = access.readString(bytes.ptr, descriptor);
            var out: [string_capacity]u8 = @splat(0);
            const length = @min(text.len, string_capacity - 1);
            @memcpy(out[0..length], text[0..length]);
            break :blk .{ .text = .{ .bytes = out, .len = @intCast(length) } };
        },
        .entity => .{ .entity = access.readEntity(bytes.ptr, descriptor) },
        else => .{ .lanes = access.readLanes(bytes.ptr, descriptor) },
    };
}

fn writeValue(bytes: []u8, descriptor: *const core.ecs.FieldDescriptor, value: Value) void {
    const access = core.ecs.field_access;
    switch (value) {
        .number => |number| if (descriptor.field_type == .float) access.writeFloat(bytes.ptr, descriptor, number),
        .boolean => |flag| if (descriptor.field_type == .bool) access.writeBool(bytes.ptr, descriptor, flag),
        .text => |text| if (descriptor.field_type == .string) {
            access.writeString(bytes.ptr, descriptor, text.bytes[0..text.len]) catch {};
        },
        .entity => |entity| if (descriptor.field_type == .entity) access.writeEntity(bytes.ptr, descriptor, entity),
        .lanes => |lanes| if (descriptor.field_type.isVector()) access.writeLanes(bytes.ptr, descriptor, lanes),
    }
}

test {
    _ = @import("script_fields_tests.zig");
}
