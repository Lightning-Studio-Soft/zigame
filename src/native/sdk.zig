//! **zigame's native SDK** — what a project's `src/root.zig` imports as
//! `zigame` (docs/PROJECT_FORMAT.md -> "Native code").
//!
//! This one file is two things at once, on purpose:
//!
//! - **The project's API.** The engine writes it into the project's
//!   `.zigame/native/zigame.zig` and compiles `src/` against it: `describe` a
//!   component, name a `system`, and reach entities through a `Context`.
//! - **The ABI.** The engine `@import`s this same file for the `extern struct`s
//!   it reads out of the compiled library, so the two sides of the boundary are
//!   one declaration and cannot drift.
//!
//! It therefore imports nothing but `std` and `builtin`: it is compiled on its
//! own inside the project's build.
//!
//! ```zig
//! const std = @import("std");
//! const zigame = @import("zigame");
//!
//! pub const Wobble = struct {
//!     amplitude: f32 = 0.5,
//!     elapsed: f32 = 0, // runtime only: no descriptor, never saved
//!
//!     pub const component = zigame.describe(@This(), .{ .name = "Wobble" }, &.{
//!         .{ .name = "amplitude", .field_type = .float, .min = 0, .tooltip = "Metres." },
//!     });
//! };
//!
//! pub const components = .{Wobble};
//! pub const systems = .{zigame.system("wobble", wobble)};
//!
//! fn wobble(ctx: *zigame.Context) void {
//!     for (ctx.query(Wobble)) |entity| {
//!         const state = ctx.get(entity, Wobble) orelse continue;
//!         const transform = ctx.get(entity, zigame.Transform) orelse continue;
//!         state.elapsed += ctx.dt();
//!         transform.position[1] = @sin(state.elapsed) * state.amplitude;
//!     }
//! }
//! ```
const std = @import("std");
const builtin = @import("builtin");

/// The version of the boundary below. The engine refuses a library built
/// against another one; a change to any `extern struct` in this file bumps it.
pub const abi_version: u32 = 1;

/// The one symbol a native library exports: `fn () callconv(.c) *const Module`.
pub const entry_symbol = "zigame_native_module";

/// The largest component alignment the engine's stores accept (`math.Vec`
/// needs 16), as `component_meta.max_component_alignment` says.
pub const max_alignment: usize = 16;

// ─── What a project writes with ─────────────────────────────────────────────

/// A vector or colour field: four `f32` lanes, the engine's `math.Vec`. A
/// `.vec3` uses the first three, a `.vec2` the first two.
pub const Vec = @Vector(4, f32);

/// An entity id, as every tool and scene file prints it.
pub const Entity = u32;

/// The type of one described field — the engine's `component_meta.FieldType`,
/// in the same order (a test holds the two lists equal).
pub const FieldType = enum(u32) {
    float,
    int,
    bool,
    vec2,
    vec3,
    vec4,
    color,
    string,
    enum_field,
    entity,
};

/// One field a component exposes to the inspector, the scene file, the schema,
/// Lua and the MCP tools: the engine's `FieldDescriptor` without the layout,
/// which `describe` measures from the struct. A struct field with no `Field` is
/// runtime state — never saved, never in the schema or the digest.
pub const Field = struct {
    /// The struct field's name (a mismatch is a compile error).
    name: []const u8,
    /// What the inspector shows; empty uses `name`.
    display_name: []const u8 = "",
    field_type: FieldType,
    /// Numeric range, enforced on load and by `set_component`.
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    /// Drag speed in the inspector.
    speed: f32 = 0.1,
    /// The inspector's tooltip and the schema's description.
    tooltip: []const u8 = "",
    /// `.enum_field`: the variant names; empty takes them from the enum.
    enum_names: []const []const u8 = &.{},
    /// `.string`: the sibling `u8` field holding the length.
    len_field: ?[]const u8 = null,
    /// `.vec4`: the lanes are a rotation quaternion (the inspector shows degrees).
    quaternion: bool = false,
};

/// The non-layout facts of a component.
pub const Info = struct {
    /// The JSON key in a scene file and the name every tool uses. Never a
    /// built-in's name (the engine refuses the library).
    name: []const u8,
    /// Where "Add component" lists it.
    category: []const u8 = "Native",
    /// One sentence: the inspector's tooltip and the schema's description.
    description: []const u8 = "",
};

/// Describe a component struct `T`: every `Field` gets its offset, size,
/// string capacity, length offset, enum names and signedness from the struct,
/// and the defaults come from `T{}` — the rules of the engine's own
/// `component_meta.describe`, so a descriptor naming a field that does not
/// exist, or of the wrong type, is a compile error here too.
///
/// Put the result in the struct as `pub const component`, and list the struct
/// in the root's `pub const components`.
pub fn describe(comptime T: type, comptime info: Info, comptime fields: []const Field) ComponentDesc {
    comptime {
        if (@typeInfo(T) != .@"struct") @compileError(@typeName(T) ++ ": a component is a struct");
        if (@sizeOf(T) == 0) @compileError(@typeName(T) ++ ": a component needs at least one field");
        if (@alignOf(T) > max_alignment) @compileError(@typeName(T) ++ " is over-aligned for the engine's stores (max 16)");
        if (info.name.len == 0) @compileError(@typeName(T) ++ ": a component needs a name");
        for (fields, 0..) |field, index| {
            for (fields[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.name, field.name)) @compileError(@typeName(T) ++ "." ++ field.name ++ " is described twice");
            }
        }
    }
    const Holder = struct {
        const descs = resolveFields(T, fields);
        const instance: T = .{};
        /// Where the engine writes the id it registered `T` under, so
        /// `Context.get(entity, T)` needs no lookup.
        var type_id: u64 = 0;
    };
    return .{
        .name = .of(info.name),
        .category = .of(info.category),
        .description = .of(info.description),
        .size = @sizeOf(T),
        .alignment = @alignOf(T),
        .fields = &Holder.descs,
        .field_count = fields.len,
        .default_bytes = std.mem.asBytes(&Holder.instance),
        .type_id_out = &Holder.type_id,
    };
}

/// Name a system: `run` is `fn (ctx: *Context) void` or `fn (ctx: *Context)
/// !void`, called once per fixed step while the scene plays, after the
/// engine's own behaviours and before the scripts, in the order the root's
/// `pub const systems` lists them. An error it returns stops the module like a
/// panic does (the log and `check` say which system and which error).
pub fn system(comptime name: []const u8, comptime run: anytype) SystemDesc {
    comptime {
        if (name.len == 0) @compileError("a system needs a name");
        const info = @typeInfo(@TypeOf(run));
        if (info != .@"fn" or info.@"fn".param_types.len != 1 or (info.@"fn".param_types[0] orelse void) != *Context) {
            @compileError("system \"" ++ name ++ "\": expected fn (ctx: *zigame.Context) void or !void");
        }
    }
    const Thunk = struct {
        fn call(raw: *const RawContext) callconv(.c) void {
            // Not restored after the call: a failure never comes back here,
            // and the next call on this thread sets its own.
            current_host = raw.host;
            var context: Context = .{ .raw = raw };
            const Return = @typeInfo(@TypeOf(run)).@"fn".return_type.?;
            if (@typeInfo(Return) == .error_union) {
                run(&context) catch |err| failWithError(name, err);
            } else {
                run(&context);
            }
        }
    };
    return .{ .name = .of(name), .run = &Thunk.call };
}

/// The engine's `Transform`, as a native system reads and writes it:
/// `ctx.get(entity, zigame.Transform)`. The engine checks this layout against
/// its own when it loads the library.
pub const Transform = struct {
    position: Vec = .{ 0, 0, 0, 0 },
    /// A quaternion (x, y, z, w).
    rotation: Vec = .{ 0, 0, 0, 1 },
    scale: Vec = .{ 1, 1, 1, 0 },
};

/// What a system is handed each step.
pub const Context = struct {
    raw: *const RawContext,

    /// Seconds this step simulates (the fixed 1/60, times nothing: a speed
    /// setting runs more steps, never longer ones).
    pub fn dt(self: *const Context) f32 {
        return self.raw.dt;
    }

    /// Frames since Play (0 on the first).
    pub fn frame(self: *const Context) u64 {
        return self.raw.frame;
    }

    /// Simulated seconds since Play.
    pub fn time(self: *const Context) f64 {
        return self.raw.time;
    }

    /// Every entity carrying `T` (a component of this library, or
    /// `Transform`), in store order. Valid until a component of that type is
    /// added or removed — which no system can do in ABI 1.
    pub fn query(self: *const Context, comptime T: type) []const Entity {
        var len: usize = 0;
        const entities = self.raw.api.entities(self.raw.world, typeIdOf(self, T), &len);
        return entities[0..len];
    }

    /// The entity's `T`, to read and write in place, or null when it has none.
    /// Use the pointer right away: another `get` may be handed out next.
    pub fn get(self: *const Context, entity: Entity, comptime T: type) ?*T {
        const bytes = self.raw.api.get(self.raw.world, entity, typeIdOf(self, T)) orelse return null;
        return @ptrCast(@alignCast(bytes));
    }

    /// Whether the entity carries the component called `name` — any
    /// component, built-in or native (`"RigidBody"`, `"Health"`).
    pub fn has(self: *const Context, entity: Entity, name: []const u8) bool {
        const type_id = self.raw.api.find(self.raw.world, .of(name));
        if (type_id == 0) return false;
        return self.raw.api.get(self.raw.world, entity, type_id) != null;
    }

    /// A line in the engine's log (the editor's log drawer, `zigame run`'s
    /// console), cut at 512 bytes.
    pub fn log(self: *const Context, comptime format: []const u8, args: anytype) void {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch buffer[0..];
        self.raw.api.log(self.raw.world, 0, .of(text));
    }

    /// Raise a named event about `entity` on the behaviour bus, as a script's
    /// `zigame.emit` does: the entity's `Reactions` rows answering `name` run
    /// at the start of the next frame, and the event trace records it.
    pub fn emit(self: *const Context, name: []const u8, entity: Entity, number: f32) void {
        self.raw.api.emit(self.raw.world, .of(name), entity, number);
    }

    fn typeIdOf(self: *const Context, comptime T: type) u64 {
        if (T == Transform) return self.raw.transform_id;
        if (!@hasDecl(T, "component")) @compileError(@typeName(T) ++ " is not a component: describe it (pub const component = zigame.describe(...)) or use zigame.Transform");
        return T.component.type_id_out.*;
    }
};

// ─── The boundary (ABI 1) ───────────────────────────────────────────────────

/// Bytes and a length: every string that crosses the boundary.
pub const Str = extern struct {
    ptr: [*]const u8,
    len: usize,

    /// Borrow a slice (the slice must outlive the use).
    pub fn of(text: []const u8) Str {
        return .{ .ptr = text.ptr, .len = text.len };
    }

    /// The bytes again.
    pub fn slice(self: Str) []const u8 {
        return self.ptr[0..self.len];
    }
};

/// Flag bits of `FieldDesc.flags`.
pub const field_signed: u32 = 1 << 0;
pub const field_quaternion: u32 = 1 << 1;
pub const field_has_len: u32 = 1 << 2;

/// One described field, laid out (`describe` fills it).
pub const FieldDesc = extern struct {
    name: Str,
    display_name: Str,
    tooltip: Str,
    field_type: FieldType,
    /// `field_signed | field_quaternion | field_has_len`.
    flags: u32,
    offset: u32,
    size: u32,
    /// `.string`: the buffer's capacity (the longest value is one less).
    capacity: u32,
    /// `.string` with `field_has_len`: where the `u8` length is, and its name.
    len_offset: u32,
    len_field: Str,
    min: f64,
    max: f64,
    speed: f32,
    enum_count: u32,
    enum_names: [*]const Str,
};

/// One component, laid out.
pub const ComponentDesc = extern struct {
    name: Str,
    category: Str,
    description: Str,
    size: u32,
    alignment: u32,
    field_count: u32,
    fields: [*]const FieldDesc,
    /// Exactly `size` bytes: `T{}`.
    default_bytes: [*]const u8,
    /// The engine writes the id it registered the component under here.
    type_id_out: *u64,
};

/// One system.
pub const SystemDesc = extern struct {
    name: Str,
    run: *const fn (context: *const RawContext) callconv(.c) void,
};

/// Where the library believes `Transform`'s fields are (checked at load).
pub const TransformLayout = extern struct {
    size: u32,
    position: u32,
    rotation: u32,
    scale: u32,
};

/// Everything a library declares: what `entry_symbol` returns.
pub const Module = extern struct {
    abi_version: u32,
    component_count: u32,
    system_count: u32,
    transform: TransformLayout,
    /// The compiler that built the library (`builtin.zig_version_string`).
    zig_version: Str,
    components: [*]const ComponentDesc,
    systems: [*]const SystemDesc,
};

/// The engine's half of the boundary, handed over with every system call
/// (never kept by the library between calls: two sessions in one process load
/// the same library once, and each call must fail back to its own session).
pub const Host = extern struct {
    abi_version: u32,
    ctx: *anyopaque,
    /// A system failed (a panic, or an error it returned): the engine takes
    /// the message and does not come back here while a system call is under
    /// way. It returns only when nothing is running, and then the library stops
    /// the process.
    fail: *const fn (ctx: *anyopaque, message: Str) callconv(.c) void,
};

/// What each system call carries (`Context` wraps it).
pub const RawContext = extern struct {
    dt: f32,
    frame: u64,
    time: f64,
    transform_id: u64,
    world: *anyopaque,
    api: *const WorldApi,
    host: *const Host,
};

/// The engine's world, as a system reaches it.
pub const WorldApi = extern struct {
    /// Entities with the component `type_id`; `len` gets the count.
    entities: *const fn (world: *anyopaque, type_id: u64, len: *usize) callconv(.c) [*]const Entity,
    /// The entity's component bytes (write access), or null.
    get: *const fn (world: *anyopaque, entity: Entity, type_id: u64) callconv(.c) ?*anyopaque,
    /// The id of the component called `name`, or 0.
    find: *const fn (world: *anyopaque, name: Str) callconv(.c) u64,
    /// A log line; `level` 0 info, 1 warning, 2 error.
    log: *const fn (world: *anyopaque, level: u32, message: Str) callconv(.c) void,
    /// A named event about `entity` on the behaviour bus.
    emit: *const fn (world: *anyopaque, name: Str, entity: Entity, number: f32) callconv(.c) void,
};

// ─── What the generated root calls ──────────────────────────────────────────

/// Export `project`'s module under `entry_symbol`. The root the engine
/// generates (`.zigame/native/entry.zig`) is exactly:
///
/// ```zig
/// comptime { @import("zigame").exportModule(@import("project")); }
/// pub const panic = @import("zigame").Panic;
/// ```
pub fn exportModule(comptime project: type) void {
    @export(&moduleEntry(project), .{ .name = entry_symbol });
}

/// The entry function `exportModule` exports, for a build that links the
/// project in instead of loading it (the browser, D30 (9); the engine's tests).
pub fn moduleEntry(comptime project: type) fn () callconv(.c) *const Module {
    const Holder = struct {
        const component_list = componentsOf(project);
        const system_list = systemsOf(project);
        const module: Module = .{
            .abi_version = abi_version,
            .component_count = component_list.len,
            .system_count = system_list.len,
            .transform = .{
                .size = @sizeOf(Transform),
                .position = @offsetOf(Transform, "position"),
                .rotation = @offsetOf(Transform, "rotation"),
                .scale = @offsetOf(Transform, "scale"),
            },
            .zig_version = .of(builtin.zig_version_string),
            .components = &component_list,
            .systems = &system_list,
        };
        fn entry() callconv(.c) *const Module {
            return &module;
        }
    };
    return Holder.entry;
}

/// The panic handler the generated root installs: a panic inside a system goes
/// back to the engine (D30 (6)) instead of ending the process.
pub const Panic = std.debug.FullPanic(panicHandler);

/// The host of the system call running on this thread (set by every system's
/// thunk from `RawContext.host`), which is where a panic goes.
threadlocal var current_host: ?*const Host = null;

fn panicHandler(message: []const u8, first_trace_address: ?usize) noreturn {
    _ = first_trace_address;
    if (current_host) |engine| engine.fail(engine.ctx, .of(message));
    // Nothing to return to: a panic outside any system call.
    std.process.abort();
}

threadlocal var failure_buffer: [256]u8 = undefined;

fn failWithError(comptime name: []const u8, err: anyerror) void {
    const text = std.fmt.bufPrint(&failure_buffer, "system \"" ++ name ++ "\" returned error.{s}", .{@errorName(err)}) catch failure_buffer[0..];
    if (current_host) |engine| engine.fail(engine.ctx, .of(text));
}

fn componentsOf(comptime project: type) [countOf(project, "components")]ComponentDesc {
    const list = if (@hasDecl(project, "components")) project.components else .{};
    var out: [countOf(project, "components")]ComponentDesc = undefined;
    inline for (list, 0..) |T, index| {
        if (@TypeOf(T) != type) @compileError("pub const components lists types: .{ Wobble, Spin }");
        if (!@hasDecl(T, "component") or @TypeOf(T.component) != ComponentDesc) {
            @compileError(@typeName(T) ++ " has no `pub const component = zigame.describe(...)`");
        }
        out[index] = T.component;
        for (out[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name.slice(), T.component.name.slice())) {
                @compileError("two components are called \"" ++ T.component.name.slice() ++ "\"");
            }
        }
    }
    return out;
}

fn systemsOf(comptime project: type) [countOf(project, "systems")]SystemDesc {
    const list = if (@hasDecl(project, "systems")) project.systems else .{};
    var out: [countOf(project, "systems")]SystemDesc = undefined;
    inline for (list, 0..) |entry, index| {
        if (@TypeOf(entry) != SystemDesc) @compileError("pub const systems lists zigame.system(\"name\", fn) values");
        out[index] = entry;
    }
    return out;
}

fn countOf(comptime project: type, comptime decl: []const u8) usize {
    if (!@hasDecl(project, decl)) return 0;
    return @field(project, decl).len;
}

fn resolveFields(comptime T: type, comptime specs: []const Field) [specs.len]FieldDesc {
    var out: [specs.len]FieldDesc = undefined;
    inline for (specs, 0..) |spec, index| out[index] = resolveField(T, spec);
    return out;
}

fn resolveField(comptime T: type, comptime spec: Field) FieldDesc {
    const where = @typeName(T) ++ "." ++ spec.name;
    if (!@hasField(T, spec.name)) @compileError("component " ++ @typeName(T) ++ " has no field '" ++ spec.name ++ "'");
    if (spec.min > spec.max) @compileError(where ++ ": min is above max");
    const FieldT = @FieldType(T, spec.name);
    var out: FieldDesc = .{
        .name = .of(spec.name),
        .display_name = .of(spec.display_name),
        .tooltip = .of(spec.tooltip),
        .field_type = spec.field_type,
        .flags = if (spec.quaternion) field_quaternion else 0,
        .offset = @offsetOf(T, spec.name),
        .size = @sizeOf(FieldT),
        .capacity = 0,
        .len_offset = 0,
        .len_field = .of(""),
        .min = spec.min,
        .max = spec.max,
        .speed = spec.speed,
        .enum_count = 0,
        .enum_names = &no_names,
    };
    switch (spec.field_type) {
        .float => if (FieldT != f32 and FieldT != f64) @compileError(where ++ ": a .float field must be f32 or f64"),
        .int => switch (@typeInfo(FieldT)) {
            .int => |int_info| {
                if (int_info.bits != 8 and int_info.bits != 16 and int_info.bits != 32 and int_info.bits != 64) {
                    @compileError(where ++ ": an .int field must be 8, 16, 32 or 64 bits wide");
                }
                if (int_info.signedness == .signed) out.flags |= field_signed;
            },
            else => @compileError(where ++ ": an .int field must be an integer"),
        },
        .bool => if (FieldT != bool) @compileError(where ++ ": a .bool field must be bool"),
        .vec2, .vec3, .vec4, .color => if (FieldT != Vec) @compileError(where ++ ": vector and colour fields must be zigame.Vec (@Vector(4, f32))"),
        .string => switch (@typeInfo(FieldT)) {
            .array => |array_info| {
                if (array_info.child != u8) @compileError(where ++ ": a .string field must be a [N]u8 buffer");
                out.capacity = array_info.len;
                if (spec.len_field) |len_name| {
                    if (!@hasField(T, len_name)) @compileError(where ++ ": len_field '" ++ len_name ++ "' does not exist");
                    if (@FieldType(T, len_name) != u8) @compileError(where ++ ": len_field '" ++ len_name ++ "' must be u8");
                    out.len_offset = @offsetOf(T, len_name);
                    out.len_field = .of(len_name);
                    out.flags |= field_has_len;
                }
            },
            else => @compileError(where ++ ": a .string field must be a [N]u8 buffer"),
        },
        .enum_field => switch (@typeInfo(FieldT)) {
            .@"enum" => |enum_info| {
                if (enum_info.mode != .exhaustive) @compileError(where ++ ": enum fields must be exhaustive");
                for (enum_info.field_values, 0..) |value, index| {
                    if (value != index) @compileError(where ++ ": enum tag values must be 0..n-1 in declaration order");
                }
                if (spec.enum_names.len != 0 and spec.enum_names.len != enum_info.field_names.len) {
                    @compileError(where ++ ": enum_names count does not match the enum");
                }
                const Names = struct {
                    const list = namesOf(if (spec.enum_names.len != 0) spec.enum_names else enum_info.field_names);
                };
                out.enum_names = &Names.list;
                out.enum_count = Names.list.len;
            },
            else => @compileError(where ++ ": an .enum_field field must be an enum"),
        },
        .entity => if (FieldT != u32) @compileError(where ++ ": an .entity field must be a zigame.Entity (u32)"),
    }
    return out;
}

const no_names = [_]Str{};

fn namesOf(comptime names: anytype) [names.len]Str {
    var out: [names.len]Str = undefined;
    for (names, 0..) |name, index| out[index] = .of(name);
    return out;
}
