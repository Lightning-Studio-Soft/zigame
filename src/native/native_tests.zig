//! The native tier without a compiler: the SDK's descriptors
//! against the engine's own `describe`, and a module LINKED into this test
//! binary (`sdk.moduleEntry`) registered, ticked, faulted and swapped through
//! the same `Native` a compiled library goes through. The compiled library —
//! the pinned Zig run over a project's `src/` — is `native_build_tests.zig`.
const std = @import("std");
const native = @import("native.zig");
const sdk = native.sdk;
const component_meta = @import("../ecs/component_meta.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const schema = @import("../schema/schema.zig");
const serialization = @import("../scene/serialization.zig");
const digest = @import("../harness/digest.zig");
const field_access = @import("../ecs/field_access.zig");
const Transform = @import("../math/transform.zig").Transform;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const ComponentRegistry = registry_mod.ComponentRegistry;
const World = world_mod.World;

test {
    _ = @import("diagnostics_tests.zig");
    _ = @import("native_build_tests.zig");
}

// ─── The SDK describes a struct exactly as the engine does ──────────────────

const Kind = enum(u8) { first, second, third };

/// Every field type there is, plus runtime state with no descriptor.
const Sample = struct {
    speed: f32 = 2.5,
    wide: f64 = -1,
    count: i32 = -3,
    small: u8 = 7,
    on: bool = true,
    direction: sdk.Vec = .{ 1, 0, 0, 0 },
    tint: sdk.Vec = .{ 1, 0.5, 0.25, 1 },
    turn: sdk.Vec = .{ 0, 0, 0, 1 },
    flat: sdk.Vec = .{ 3, 4, 0, 0 },
    label: [16]u8 = component_meta.fixedString(16, "hello"),
    label_len: u8 = 5,
    kind: Kind = .second,
    target: u32 = 9,
    /// Runtime only.
    hidden: f32 = 1,
};

const engine_fields = [_]component_meta.FieldDescriptor{
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0, .max = 10, .speed = 0.5, .tooltip = "Metres per second." },
    .{ .name = "wide", .field_type = .float, .tooltip = "A double." },
    .{ .name = "count", .field_type = .int, .min = -100, .max = 100, .tooltip = "Signed." },
    .{ .name = "small", .field_type = .int, .tooltip = "Unsigned." },
    .{ .name = "on", .field_type = .bool, .tooltip = "A flag." },
    .{ .name = "direction", .field_type = .vec3, .tooltip = "Three lanes." },
    .{ .name = "tint", .field_type = .color, .tooltip = "RGBA." },
    .{ .name = "turn", .field_type = .vec4, .quaternion = true, .tooltip = "A rotation." },
    .{ .name = "flat", .field_type = .vec2, .tooltip = "Two lanes." },
    .{ .name = "label", .field_type = .string, .len_field = "label_len", .tooltip = "Words." },
    .{ .name = "kind", .field_type = .enum_field, .tooltip = "One of three." },
    .{ .name = "target", .field_type = .entity, .tooltip = "Another entity." },
};

const native_fields = [_]sdk.Field{
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0, .max = 10, .speed = 0.5, .tooltip = "Metres per second." },
    .{ .name = "wide", .field_type = .float, .tooltip = "A double." },
    .{ .name = "count", .field_type = .int, .min = -100, .max = 100, .tooltip = "Signed." },
    .{ .name = "small", .field_type = .int, .tooltip = "Unsigned." },
    .{ .name = "on", .field_type = .bool, .tooltip = "A flag." },
    .{ .name = "direction", .field_type = .vec3, .tooltip = "Three lanes." },
    .{ .name = "tint", .field_type = .color, .tooltip = "RGBA." },
    .{ .name = "turn", .field_type = .vec4, .quaternion = true, .tooltip = "A rotation." },
    .{ .name = "flat", .field_type = .vec2, .tooltip = "Two lanes." },
    .{ .name = "label", .field_type = .string, .len_field = "label_len", .tooltip = "Words." },
    .{ .name = "kind", .field_type = .enum_field, .tooltip = "One of three." },
    .{ .name = "target", .field_type = .entity, .tooltip = "Another entity." },
};

const SampleProject = struct {
    pub const Holder = struct {
        pub const component = sdk.describe(Sample, .{ .name = "Sample", .category = "Test", .description = "Every field type." }, &native_fields);
    };
    pub const components = .{Holder};
};

test "a native descriptor reads back as the ComponentMeta the engine's own describe builds for the same struct" {
    const engine = component_meta.describe(Sample, .{ .name = "Sample", .category = "Test", .description = "Every field type." }, &engine_fields);
    const module = sdk.moduleEntry(SampleProject)();
    var refusal: native.module.Refusal = .{};
    var declared = try native.module.read(std.testing.allocator, module, native.module.transformLayout(&components.transform_meta), &refusal);
    defer declared.deinit();
    const read = declared.meta("Sample").?;

    try expectEqualStrings(engine.name, read.name);
    try expectEqualStrings(engine.category, read.category);
    try expectEqualStrings(engine.description, read.description);
    try expectEqual(engine.size, read.size);
    try expectEqual(engine.alignment, read.alignment);
    try expectEqual(engine.fields.len, read.fields.len);
    for (engine.fields, read.fields) |want, got| {
        try expectEqualStrings(want.name, got.name);
        try expectEqualStrings(want.display_name, got.display_name);
        try expectEqualStrings(want.tooltip, got.tooltip);
        try expectEqual(want.field_type, got.field_type);
        try expectEqual(want.offset, got.offset);
        try expectEqual(want.size, got.size);
        try expectEqual(want.min, got.min);
        try expectEqual(want.max, got.max);
        try expectEqual(want.speed, got.speed);
        try expectEqual(want.signed, got.signed);
        try expectEqual(want.capacity, got.capacity);
        try expectEqual(want.len_offset, got.len_offset);
        try expectEqual(want.quaternion, got.quaternion);
        if (want.len_field) |name| try expectEqualStrings(name, got.len_field.?) else try expect(got.len_field == null);
        try expectEqual(want.enum_names.len, got.enum_names.len);
        for (want.enum_names, got.enum_names) |want_name, got_name| try expectEqualStrings(want_name, got_name);
        // The defaults: every described field's bytes (padding is nobody's).
        try std.testing.expectEqualSlices(u8, engine.default_bytes.?[want.offset..][0..want.size], read.default_bytes.?[got.offset..][0..got.size]);
    }
    // …and the generic readers agree on what those bytes say.
    try expectEqualStrings("hello", field_access.readString(read.default_bytes.?.ptr, read.field("label").?));
    try expectEqualStrings("second", field_access.readEnumName(read.default_bytes.?.ptr, read.field("kind").?).?);
    // The JSON Schema is the built-in's, byte for byte.
    const want_schema = try schema.componentSchema(std.testing.allocator, &engine);
    defer std.testing.allocator.free(want_schema);
    const got_schema = try schema.componentSchema(std.testing.allocator, read);
    defer std.testing.allocator.free(got_schema);
    try expectEqualStrings(want_schema, got_schema);
}

test "the library's descriptors are copies: nothing the registry keeps points into the module" {
    const module = sdk.moduleEntry(SampleProject)();
    var refusal: native.module.Refusal = .{};
    var declared = try native.module.read(std.testing.allocator, module, native.module.transformLayout(&components.transform_meta), &refusal);
    defer declared.deinit();
    const read = declared.meta("Sample").?;
    const source = module.components[0];
    try expect(read.name.ptr != source.name.ptr);
    try expect(read.fields[0].name.ptr != source.fields[0].name.ptr);
    try expect(read.default_bytes.?.ptr != source.default_bytes);
}

test "a module is refused, with a sentence, for another ABI, another Transform, or a descriptor that lies" {
    const good = sdk.moduleEntry(SampleProject)().*;
    const layout = native.module.transformLayout(&components.transform_meta);
    var refusal: native.module.Refusal = .{};

    var wrong_abi = good;
    wrong_abi.abi_version = sdk.abi_version + 1;
    try std.testing.expectError(error.Refused, native.module.read(std.testing.allocator, &wrong_abi, layout, &refusal));
    try expect(std.mem.indexOf(u8, refusal.message(), "ABI") != null);

    var moved_layout = layout;
    moved_layout.scale += 16;
    try std.testing.expectError(error.Refused, native.module.read(std.testing.allocator, &good, moved_layout, &refusal));
    try expect(std.mem.indexOf(u8, refusal.message(), "Transform") != null);

    // A field whose bytes run past the struct.
    var fields: [native_fields.len]sdk.FieldDesc = good.components[0].fields[0..native_fields.len].*;
    fields[0].offset = 4096;
    var component = good.components[0];
    component.fields = &fields;
    var lying = good;
    lying.components = @ptrCast(&component);
    try std.testing.expectError(error.Refused, native.module.read(std.testing.allocator, &lying, layout, &refusal));
    try expect(std.mem.indexOf(u8, refusal.message(), "outside") != null);

    // A float that is not four or eight bytes.
    fields = good.components[0].fields[0..native_fields.len].*;
    fields[0].size = 3;
    try std.testing.expectError(error.Refused, native.module.read(std.testing.allocator, &lying, layout, &refusal));
    try expect(std.mem.indexOf(u8, refusal.message(), "float") != null);
}

test "a native type id depends on the name and the layout, never on the process" {
    const module = sdk.moduleEntry(SampleProject)();
    var refusal: native.module.Refusal = .{};
    var first = try native.module.read(std.testing.allocator, module, native.module.transformLayout(&components.transform_meta), &refusal);
    defer first.deinit();
    var second = try native.module.read(std.testing.allocator, module, native.module.transformLayout(&components.transform_meta), &refusal);
    defer second.deinit();
    try expectEqual(first.metas[0].type_id, second.metas[0].type_id);
    const renamed = native.module.typeIdOf("Other", @intCast(first.metas[0].size), @intCast(first.metas[0].alignment), first.metas[0].fields);
    try expect(renamed != first.metas[0].type_id);
    const shorter = native.module.typeIdOf("Sample", @intCast(first.metas[0].size), @intCast(first.metas[0].alignment), first.metas[0].fields[1..]);
    try expect(shorter != first.metas[0].type_id);
}

// ─── A linked module through `Native` ───────────────────────────────────────

/// The example's component and system, compiled into this test binary.
const Bob = struct {
    amplitude: f32 = 1,
    frequency: f32 = 1,
    fail_on_frame: i32 = -1,
    elapsed: f32 = 0,
    origin: sdk.Vec = .{ 0, 0, 0, 0 },
    started: bool = false,

    pub const component = sdk.describe(@This(), .{ .name = "Bob", .description = "Bobs up and down." }, &.{
        .{ .name = "amplitude", .field_type = .float, .min = 0, .tooltip = "Metres." },
        .{ .name = "frequency", .field_type = .float, .tooltip = "Hz." },
        .{ .name = "fail_on_frame", .field_type = .int, .tooltip = "Return an error on that frame (-1 never)." },
    });
};

const BobError = error{AskedToFail};

fn bob(ctx: *sdk.Context) BobError!void {
    for (ctx.query(Bob)) |entity| {
        const state = ctx.get(entity, Bob) orelse continue;
        if (state.fail_on_frame >= 0 and ctx.frame() == @as(u64, @intCast(state.fail_on_frame))) return error.AskedToFail;
        const transform = ctx.get(entity, sdk.Transform) orelse continue;
        if (!state.started) {
            state.origin = transform.position;
            state.started = true;
        }
        state.elapsed += ctx.dt();
        transform.position[1] = state.origin[1] + @sin(state.elapsed * state.frequency * std.math.tau) * state.amplitude;
    }
}

const BobProject = struct {
    pub const components = .{Bob};
    pub const systems = .{sdk.system("bob", bob)};
};

/// A second shape of `Bob`: `frequency` gone, `phase` new — what a rebuild
/// that changed the struct hands `swap`.
const BobV2 = struct {
    amplitude: f32 = 1,
    phase: f32 = 0.25,
    fail_on_frame: i32 = -1,

    pub const component = sdk.describe(@This(), .{ .name = "Bob" }, &.{
        .{ .name = "amplitude", .field_type = .float, .min = 0, .tooltip = "Metres." },
        .{ .name = "phase", .field_type = .float, .tooltip = "Turns." },
        .{ .name = "fail_on_frame", .field_type = .int, .tooltip = "Unused." },
    });
};

const BobV2Project = struct {
    pub const components = .{BobV2};
};

const Rig = struct {
    registry: ComponentRegistry,
    world: World,
    native: *native.Native,
    frame: u64 = 0,

    fn init(project: type) !*Rig {
        const allocator = std.testing.allocator;
        const rig = try allocator.create(Rig);
        errdefer allocator.destroy(rig);
        rig.* = .{
            .registry = ComponentRegistry.init(allocator),
            .world = World.init(allocator),
            .native = try native.Native.createFor(allocator, std.testing.io, "linked", .build),
        };
        try components.registerBuiltins(&rig.registry);
        try rig.native.installLinked(null, &rig.registry, sdk.moduleEntry(project));
        return rig;
    }

    fn deinit(rig: *Rig) void {
        rig.native.destroy();
        rig.world.deinit();
        rig.registry.deinit();
        std.testing.allocator.destroy(rig);
    }

    fn spawn(rig: *Rig, height: f32, amplitude: f32) !world_mod.Entity {
        const entity = try rig.world.createEntity();
        try rig.world.setComponent(entity, Transform, .{ .position = .{ 0, height, 0, 0 } });
        const meta = rig.registry.getMetaByName("Bob").?;
        const bytes = try rig.world.ensureComponentByMeta(entity, meta);
        field_access.writeFloat(bytes, meta.field("amplitude").?, amplitude);
        return entity;
    }

    fn step(rig: *Rig, frames: usize) void {
        for (0..frames) |_| {
            rig.native.tick(.{ .world = &rig.world, .registry = &rig.registry, .frame = rig.frame, .dt = 1.0 / 60.0, .time = @as(f64, @floatFromInt(rig.frame)) / 60.0 });
            rig.frame += 1;
        }
    }

    fn y(rig: *Rig, entity: world_mod.Entity) f32 {
        return rig.world.getComponent(entity, Transform).?.position[1];
    }
};

test "a native component registers after every built-in and every generic reader sees it" {
    var rig = try Rig.init(BobProject);
    defer rig.deinit();
    const builtins = components.builtin_metas.len;
    try expectEqual(builtins + 1, rig.registry.count());
    const meta = rig.registry.getMetaByName("Bob").?;
    try expectEqual(meta, &rig.registry.allMetas()[builtins]);
    // The library learned the id it is known by.
    try expectEqual(meta.type_id, Bob.component.type_id_out.*);
    // A scene file saves it like any other component, and loads it back.
    const entity = try rig.spawn(2, 0.5);
    const json = try serialization.worldToJson(std.testing.allocator, &rig.world, &rig.registry);
    defer std.testing.allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"Bob\"") != null);
    try expect(std.mem.indexOf(u8, json, "\"amplitude\": 0.5") != null or std.mem.indexOf(u8, json, "\"amplitude\":0.5") != null);
    try expect(std.mem.indexOf(u8, json, "elapsed") == null);
    var reloaded = World.init(std.testing.allocator);
    defer reloaded.deinit();
    try serialization.worldFromJson(std.testing.allocator, &reloaded, &rig.registry, json);
    const bytes = reloaded.getComponentByMeta(entity, meta).?;
    try expectEqual(@as(f64, 0.5), field_access.readFloat(bytes, meta.field("amplitude").?));
}

test "a native system moves what it describes, in the fixed step, and two runs agree on the digest" {
    var first = try Rig.init(BobProject);
    defer first.deinit();
    var second = try Rig.init(BobProject);
    defer second.deinit();
    const a = try first.spawn(1, 2);
    const b = try second.spawn(1, 2);
    const before = digest.worldDigest(&first.world, &first.registry);
    first.step(15);
    second.step(15);
    // A quarter period at 1 Hz: y went from 1 to (about) 1 + amplitude.
    try std.testing.expectApproxEqAbs(@as(f32, 3), first.y(a), 0.01);
    try expectEqual(first.y(a), second.y(b));
    const after = digest.worldDigest(&first.world, &first.registry);
    try expect(before != after);
    try expectEqual(after, digest.worldDigest(&second.world, &second.registry));
}

test "a system that fails faults the module: it stops, says which system and why, and Stop clears it" {
    var rig = try Rig.init(BobProject);
    defer rig.deinit();
    const entity = try rig.spawn(0, 1);
    const meta = rig.registry.getMetaByName("Bob").?;
    try field_access.writeInt(rig.world.getComponentByMetaMut(entity, meta).?, meta.field("fail_on_frame").?, 3);
    rig.step(6);
    const fault = rig.native.fault orelse return error.NoFault;
    try expectEqualStrings("bob", fault.system());
    try expectEqual(@as(u64, 3), fault.frame);
    try expect(std.mem.indexOf(u8, fault.message(), "AskedToFail") != null);
    // Frames 3..5 did nothing: the position is frame 2's.
    const held = rig.y(entity);
    rig.step(3);
    try expectEqual(held, rig.y(entity));
    // `check` hears about it.
    const found = try rig.native.diagnose(std.testing.allocator);
    defer native.diagnostics.free(std.testing.allocator, found);
    try expectEqual(@as(usize, 1), found.len);
    try expectEqual(@import("../ops/api.zig").Severity.err, found[0].severity);
    // Stop: the next Play runs again.
    rig.native.clearFault();
    try field_access.writeInt(rig.world.getComponentByMetaMut(entity, meta).?, meta.field("fail_on_frame").?, -1);
    rig.step(1);
    try expect(rig.y(entity) != held);
}

test "a swap to the same struct keeps every byte, runtime state included" {
    var rig = try Rig.init(BobProject);
    defer rig.deinit();
    const entity = try rig.spawn(0, 1);
    rig.step(10);
    const meta = rig.registry.getMetaByName("Bob").?;
    const before: Bob = @as(*const Bob, @ptrCast(@alignCast(rig.world.getComponentByMeta(entity, meta).?))).*;
    try rig.native.installLinked(&rig.world, &rig.registry, sdk.moduleEntry(BobProject));
    const same = rig.registry.getMetaByName("Bob").?;
    try expectEqual(meta.type_id, same.type_id);
    const after: *const Bob = @ptrCast(@alignCast(rig.world.getComponentByMeta(entity, same).?));
    try expectEqual(before.elapsed, after.elapsed);
    try expectEqual(before.started, after.started);
    try expectEqual(before.amplitude, after.amplitude);
    try expectEqual(components.builtin_metas.len + 1, rig.registry.count());
}

test "a swap to a changed struct carries every described field by name and leaves the rest of the world alone" {
    var rig = try Rig.init(BobProject);
    defer rig.deinit();
    const entity = try rig.spawn(4, 3);
    try rig.world.setName(entity, "Buoy");
    const old = rig.registry.getMetaByName("Bob").?.*;
    const transform_before = rig.world.getComponent(entity, Transform).?.*;
    try rig.native.installLinked(&rig.world, &rig.registry, sdk.moduleEntry(BobV2Project));
    const replacement = rig.registry.getMetaByName("Bob").?;
    try expect(replacement.type_id != old.type_id);
    try expect(replacement.field("frequency") == null);
    const bytes = rig.world.getComponentByMeta(entity, replacement) orelse return error.NotCarried;
    try expectEqual(@as(f64, 3), field_access.readFloat(bytes, replacement.field("amplitude").?));
    try expectEqual(@as(f64, 0.25), field_access.readFloat(bytes, replacement.field("phase").?));
    // The old store holds nothing any more, and nothing else moved.
    try expect(!rig.world.hasComponentByMeta(entity, &old));
    try expectEqualStrings("Buoy", rig.world.getName(entity).?);
    try expectEqual(transform_before.position, rig.world.getComponent(entity, Transform).?.position);
    try expectEqual(components.builtin_metas.len + 1, rig.registry.count());
}

test "a component the new code no longer declares is removed from the world, and its name is free again" {
    var rig = try Rig.init(BobProject);
    defer rig.deinit();
    const entity = try rig.spawn(0, 1);
    const old = rig.registry.getMetaByName("Bob").?.*;
    try rig.native.installLinked(&rig.world, &rig.registry, sdk.moduleEntry(struct {}));
    try expect(rig.registry.getMetaByName("Bob") == null);
    try expect(!rig.world.hasComponentByMeta(entity, &old));
    try expect(rig.world.getComponent(entity, Transform) != null);
    try expectEqual(components.builtin_metas.len, rig.registry.count());
}

const Impostor = struct {
    value: f32 = 0,
    pub const component = sdk.describe(@This(), .{ .name = "Transform" }, &.{
        .{ .name = "value", .field_type = .float, .tooltip = "Pretends." },
    });
};

test "a native component may not take a built-in's name; the registry and the world are untouched" {
    const allocator = std.testing.allocator;
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const holder = try native.Native.createFor(allocator, std.testing.io, "linked", .build);
    defer holder.destroy();
    try std.testing.expectError(error.Refused, holder.installLinked(null, &registry, sdk.moduleEntry(struct {
        pub const components = .{Impostor};
    })));
    try expectEqual(components.builtin_metas.len, registry.count());
    try expectEqual(components.transform_meta.type_id, registry.getMetaByName("Transform").?.type_id);
    try expect(holder.buildFailed());
    try expect(std.mem.indexOf(u8, holder.build_diagnostics[0].message, "built-in") != null);
}

/// A side of a match, as a game had it before zigame had a `Team`.
const OwnTeam = struct {
    side: i32 = 1,
    /// The built-in one has a field of this name too.
    team: [32]u8 = @splat(0),
    team_len: u8 = 0,

    pub const component = sdk.describe(@This(), .{ .name = "Team" }, &.{
        .{ .name = "side", .field_type = .int, .tooltip = "1 or 2." },
        .{ .name = "team", .field_type = .string, .len_field = "team_len", .tooltip = "What it is called." },
    });
};

const OwnTeamProject = struct {
    pub const components = .{ Bob, OwnTeam };
};

test "a project's own component keeps a name that a later built-in has: the built-in is out of reach, and check says what to rename" {
    const allocator = std.testing.allocator;
    var rig = try Rig.init(OwnTeamProject);
    defer rig.deinit();
    // One Team in every list, the project's, after the built-ins as any of its.
    const all = rig.registry.allMetas();
    try expectEqual(components.builtin_metas.len + 1, all.len);
    var seen: usize = 0;
    for (all) |*meta| seen += @intFromBool(std.mem.eql(u8, meta.name, "Team"));
    try expectEqual(@as(usize, 1), seen);
    try std.testing.expectEqualStrings("Bob", all[all.len - 2].name);
    const own = rig.registry.getMetaByName("Team").?;
    try expectEqual(&all[all.len - 1], own);
    try expect(own.field("side") != null);
    try expect(rig.registry.getMeta(components.team_meta.type_id) == null);
    // Every other built-in is where it was, and found by its name and its id.
    var place: usize = 0;
    for (&components.builtin_metas) |*meta| {
        if (std.mem.eql(u8, meta.name, "Team")) continue;
        try std.testing.expectEqualStrings(meta.name, all[place].name);
        try expectEqual(&all[place], rig.registry.getMetaByName(meta.name).?);
        try expectEqual(&all[place], rig.registry.getMeta(meta.type_id).?);
        place += 1;
    }

    // A scene keeps what the game wrote into it.
    const scene = "{\"zigame_scene\":1,\"entities\":[{\"id\":3,\"name\":\"Knight\",\"parent\":null,\"components\":{\"Transform\":{},\"Team\":{\"side\":2}}}]}";
    try serialization.worldFromJson(allocator, &rig.world, &rig.registry, scene);
    try expectEqual(@as(i64, 2), field_access.readInt(rig.world.getComponentByMeta(3, own).?, own.field("side").?));
    const json = try serialization.worldToJson(allocator, &rig.world, &rig.registry);
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"side\": 2") != null or std.mem.indexOf(u8, json, "\"side\":2") != null);

    const said = try rig.native.diagnose(allocator);
    defer native.diagnostics.free(allocator, said);
    try expectEqual(@as(usize, 1), said.len);
    try expectEqual(.info, said[0].severity);
    try expect(std.mem.indexOf(u8, said[0].message, "\"Team\"") != null and std.mem.indexOf(u8, said[0].message, "rename") != null);

    // Renamed, the built-in is back where it was.
    try rig.native.installLinked(&rig.world, &rig.registry, sdk.moduleEntry(BobProject));
    for (&components.builtin_metas, rig.registry.allMetas()[0..components.builtin_metas.len]) |*meta, *now| {
        try std.testing.expectEqualStrings(meta.name, now.name);
        try expectEqual(now, rig.registry.getMeta(meta.type_id).?);
    }
    try expectEqual(components.team_meta.type_id, rig.registry.getMetaByName("Team").?.type_id);
    const quiet = try rig.native.diagnose(allocator);
    defer native.diagnostics.free(allocator, quiet);
    try expectEqual(@as(usize, 0), quiet.len);
}

test "a scene read before the project's own code was there gives its Team to the project's" {
    // An untrusted project's scene opens when every field of it is one the
    // built-in has too; its code is loaded when the person trusts it.
    var rig = try Rig.init(BobProject);
    defer rig.deinit();
    const entity = try rig.world.createEntity();
    var side = components.Team{};
    side.setTeam("red");
    try rig.world.setComponent(entity, components.Team, side);
    try rig.native.installLinked(&rig.world, &rig.registry, sdk.moduleEntry(OwnTeamProject));
    const own = rig.registry.getMetaByName("Team").?;
    const bytes = rig.world.getComponentByMeta(entity, own).?;
    try std.testing.expectEqualStrings("red", field_access.readString(bytes, own.field("team").?));
    try expectEqual(@as(i64, 1), field_access.readInt(bytes, own.field("side").?));
    try expect(!rig.world.hasComponent(entity, components.Team));
}

test "a system's get looks each kind of component up once a frame, reading two kinds in turn" {
    const allocator = std.testing.allocator;
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.Sprite, .{});

    // What a bouncing system does: its own kind, then Transform, for every
    // entity it moves.
    var cache: native.StoreCache = .{};
    for (0..100) |_| {
        const sprites = cache.get(&world, &registry, components.sprite_meta.type_id) orelse return error.NoStore;
        const transforms = cache.get(&world, &registry, components.transform_meta.type_id) orelse return error.NoStore;
        try expect(sprites != transforms);
    }
    if (cache.misses != 2) {
        std.debug.print("200 gets of two kinds went to the registry and the world {d} times\n", .{cache.misses});
        return error.TestUnexpectedResult;
    }
}

// ─── The browser build: the module linked in, or none ───────────────────────

test "with no project linked in, the browser build's entry is null and its session opens no native code" {
    // The engine refers to the entry WEAKLY on wasm (`linkedEntry`): this test
    // binary defines none, as the engine's own `zigame.wasm` does not, so the
    // reference is null and no import appears for it (web-test runs this as
    // wasm32-wasi; docs/WEB.md -> "Native code").
    try expect(native.linkedEntry() == null);
    // A desktop build loads a library instead (the tests above).
    if (comptime native.library.supported) return;
    try expect(try native.Native.create(std.testing.allocator, std.testing.io, ".", .build) == null);
}
