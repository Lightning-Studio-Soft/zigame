//! **Property tests for the formats the engine writes** (docs/TESTING.md ->
//! "Fuzzing"): not "this file loads" but "for EVERY value the engine can hold,
//! what it writes it reads back". Each test draws hundreds of random cases
//! from a fixed seed (so a failure names its case and reproduces anywhere):
//!
//! - scene JSON: random worlds built from the Component Registry's
//!   descriptors (`world_gen.zig`), saved, loaded, saved again — the same
//!   bytes and the same state digest;
//! - the prefab pair: random prefabs instanced, overridden, pruned and added
//!   to, collapsed to a file, expanded, collapsed again;
//! - PNG: random pictures encoded and decoded, every pixel back;
//! - `.replay`: random recordings written and read, every row back.
const std = @import("std");
const world_gen = @import("world_gen.zig");
const serialization = @import("../scene/serialization.zig");
const prefab = @import("../scene/prefab.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const replay = @import("../harness/replay.zig");
const input = @import("../harness/input.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;

/// Where every property run starts: one number to reproduce a failure.
/// `ZIGAME_FUZZ_SEED` moves it, and `ZIGAME_FUZZ_ITERATIONS` makes every run
/// longer (a fifth as many cases as variants), as CI's `zig build fuzz` does.
const default_seed: u64 = 0x2160_0919;

const Run = struct {
    seed: u64,
    scale: usize,

    /// `default` cases, or more when the environment asks for a long run.
    fn cases(self: Run, default: usize) usize {
        return @max(default, self.scale);
    }
};

fn run() Run {
    var out = Run{ .seed = default_seed, .scale = 0 };
    if (std.testing.environ.getAlloc(allocator, "ZIGAME_FUZZ_SEED")) |text| {
        defer allocator.free(text);
        out.seed = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n"), 0) catch default_seed;
    } else |_| {}
    if (std.testing.environ.getAlloc(allocator, "ZIGAME_FUZZ_ITERATIONS")) |text| {
        defer allocator.free(text);
        out.scale = (std.fmt.parseInt(usize, std.mem.trim(u8, text, " \r\n"), 0) catch 0) / 5;
    } else |_| {}
    return out;
}

fn builtinRegistry() !ComponentRegistry {
    var registry = ComponentRegistry.init(allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

/// Print the first difference of two texts, around where it is.
fn showDifference(case: usize, what: []const u8, first: []const u8, second: []const u8) void {
    var at: usize = 0;
    while (at < first.len and at < second.len and first[at] == second[at]) at += 1;
    const from = at -| 120;
    std.debug.print("\nproperty case {d}: {s} (first difference at byte {d})\n--- written ---\n{s}\n--- rewritten ---\n{s}\n", .{
        case,                                   what,                                                       at,
        first[from..@min(first.len, at + 120)], second[@min(from, second.len)..@min(second.len, at + 120)],
    });
}

// ─── Scene JSON ────────────────────────────────────────────────────────────

/// Save `world`, load the save, save again: answers the first save, or an
/// error after printing what went wrong.
fn sceneRoundTrip(case: usize, world: *const World, registry: *const ComponentRegistry) ![]u8 {
    const first = try serialization.worldToJson(allocator, world, registry);
    errdefer allocator.free(first);
    var again = World.init(allocator);
    defer again.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(allocator, &again, registry, first, &diag) catch |err| {
        std.debug.print("\nproperty case {d}: the engine refused the scene it wrote: {s}\n{s}\n", .{ case, diag.message(), first });
        return err;
    };
    const second = try serialization.worldToJson(allocator, &again, registry);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) {
        showDifference(case, "saving the reloaded world wrote different bytes", first, second);
        return error.TestUnexpectedResult;
    }
    if (digest.worldDigest(world, registry) != digest.worldDigest(&again, registry)) {
        std.debug.print("\nproperty case {d}: the reloaded world is another state (digest)\n{s}\n", .{ case, first });
        return error.TestUnexpectedResult;
    }
    return first;
}

test "property: every random world saves, loads and saves again to the same bytes and state" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const settings = run();
    var prng = std.Random.DefaultPrng.init(settings.seed);
    for (0..settings.cases(400)) |case| {
        var world = World.init(allocator);
        defer world.deinit();
        try world_gen.populate(prng.random(), &world, &registry, .{});
        const saved = try sceneRoundTrip(case, &world, &registry);
        allocator.free(saved);
    }
}

test "property: a world holding bytes that are not UTF-8 still saves as a scene the engine loads" {
    // A script's `string.char(255)`, or a name cut inside a character, leaves
    // bytes JSON cannot carry: whatever the writer does with them, the file
    // must load and the next save must be the same bytes.
    var registry = try builtinRegistry();
    defer registry.deinit();
    const settings = run();
    var prng = std.Random.DefaultPrng.init(settings.seed ^ 0xBAD);
    for (0..settings.cases(200)) |case| {
        var world = World.init(allocator);
        defer world.deinit();
        try world_gen.populate(prng.random(), &world, &registry, .{ .text = .bytes });
        const first = try serialization.worldToJson(allocator, &world, &registry);
        defer allocator.free(first);
        var again = World.init(allocator);
        defer again.deinit();
        var diag = serialization.Diag{};
        serialization.worldFromJsonDiag(allocator, &again, &registry, first, &diag) catch |err| {
            std.debug.print("\nproperty case {d}: the engine refused the scene it wrote: {s}\n{s}\n", .{ case, diag.message(), first });
            return err;
        };
        const second = try serialization.worldToJson(allocator, &again, &registry);
        defer allocator.free(second);
        if (!std.mem.eql(u8, first, second)) {
            showDifference(case, "saving the reloaded world wrote different bytes", first, second);
            return error.TestUnexpectedResult;
        }
    }
}

// ─── Prefabs: collapse and expand ──────────────────────────────────────────

/// Prefab texts by path, the library's reader.
const Files = struct {
    map: std.StringHashMap([]const u8),

    fn read(context: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *Files = @ptrCast(@alignCast(context));
        const text = self.map.get(path) orelse return error.FileNotFound;
        return gpa.dupe(u8, text);
    }
};

/// A random prefab: one root, children and grandchildren, random components
/// (never a `Prefab` link: a prefab file holding links is not what is tested).
fn randomPrefab(random: std.Random, registry: *const ComponentRegistry) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    const root = try world.createNamedEntity("Root");
    var members: std.ArrayList(Entity) = .empty;
    defer members.deinit(allocator);
    try members.append(allocator, root);
    for (0..random.uintAtMost(usize, 6)) |_| {
        const parent = members.items[random.uintLessThan(usize, members.items.len)];
        const entity = try world.createEntity();
        var name_buffer: [world_mod.Name.max_len]u8 = undefined;
        try world.setName(entity, world_gen.randomText(random, &name_buffer, .utf8));
        world.setParent(entity, parent) catch continue;
        try members.append(allocator, entity);
    }
    for (members.items) |entity| try addRandomComponents(random, &world, registry, entity, 3);
    return serialization.worldToJson(allocator, &world, registry);
}

fn addRandomComponents(random: std.Random, world: *World, registry: *const ComponentRegistry, entity: Entity, count: usize) !void {
    const metas = registry.allMetas();
    for (0..random.uintAtMost(usize, count)) |_| {
        const meta = &metas[random.uintLessThan(usize, metas.len)];
        if (std.mem.eql(u8, meta.name, "Prefab")) continue;
        const ptr = try world.ensureComponentByMeta(entity, meta);
        world_gen.randomizeComponent(random, meta, ptr, .utf8);
    }
}

/// Delete `entity` and everything under it, the way the editor deletes.
fn destroySubtree(world: *World, entity: Entity) !void {
    const doomed = try hierarchy.subtree(allocator, world, &.{entity});
    defer allocator.free(doomed);
    for (doomed) |member| world.destroyEntity(member);
}

test "property: a scene of random prefab instances, overridden and pruned, collapses and expands to the same file" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const settings = run();
    var prng = std.Random.DefaultPrng.init(settings.seed ^ 0x9F4B);
    const random = prng.random();
    for (0..settings.cases(150)) |case| {
        var files = Files{ .map = std.StringHashMap([]const u8).init(allocator) };
        defer files.map.deinit();
        const prefab_text = try randomPrefab(random, &registry);
        defer allocator.free(prefab_text);
        try files.map.put("prefabs/random.json", prefab_text);
        var library = prefab.Library.init(allocator, &registry, .{ .ctx = &files, .read = Files.read });
        defer library.deinit();
        var notes = prefab.Notes.init(allocator);
        defer notes.deinit();

        var world = World.init(allocator);
        defer world.deinit();
        const camera = try world.createNamedEntity("Camera");
        var diag = prefab.Diag{};
        var roots: std.ArrayList(Entity) = .empty;
        defer roots.deinit(allocator);
        for (0..1 + random.uintLessThan(usize, 3)) |_| {
            const parent: ?Entity = if (random.boolean()) camera else null;
            const root = prefab.instantiate(allocator, &library, &world, "prefabs/random.json", parent, null, &diag) catch |err| {
                std.debug.print("\nproperty case {d}: instantiate failed: {s}\n{s}\n", .{ case, diag.message(), prefab_text });
                return err;
            };
            try roots.append(allocator, root);
        }
        // What a person does to instances: override fields, add and remove
        // components, rename, delete a member, add an entity under one.
        for (roots.items) |root| {
            const members = try hierarchy.subtree(allocator, &world, &.{root});
            defer allocator.free(members);
            for (members) |member| {
                if (!world.isAlive(member)) continue;
                switch (random.uintLessThan(u8, 8)) {
                    0, 1 => for (registry.allMetas()) |*meta| {
                        if (std.mem.eql(u8, meta.name, "Prefab")) continue;
                        const ptr = world.getComponentByMetaMut(member, meta) orelse continue;
                        if (meta.fields.len == 0) continue;
                        world_gen.randomizeField(random, &meta.fields[random.uintLessThan(usize, meta.fields.len)], ptr, .utf8);
                        break;
                    },
                    2 => try addRandomComponents(random, &world, &registry, member, 1),
                    3 => for (registry.allMetas()) |*meta| {
                        if (std.mem.eql(u8, meta.name, "Prefab")) continue;
                        if (!world.hasComponentByMeta(member, meta)) continue;
                        world.removeComponentByMeta(member, meta);
                        break;
                    },
                    4 => {
                        var name_buffer: [world_mod.Name.max_len]u8 = undefined;
                        try world.setName(member, world_gen.randomText(random, &name_buffer, .utf8));
                    },
                    5 => if (member != root) try destroySubtree(&world, member),
                    6 => {
                        const added = try world.createNamedEntity("Added");
                        world.setParent(added, member) catch world.destroyEntity(added);
                    },
                    else => {},
                }
            }
        }

        const first = try prefab.writeDocument(allocator, &library, &world, &notes);
        defer allocator.free(first);
        var again = World.init(allocator);
        defer again.deinit();
        prefab.loadText(&library, &again, first, &diag, &notes) catch |err| {
            std.debug.print("\nproperty case {d}: the engine refused the scene it wrote: {s}\n{s}\n--- prefab ---\n{s}\n", .{ case, diag.message(), first, prefab_text });
            return err;
        };
        const second = try prefab.writeDocument(allocator, &library, &again, &notes);
        defer allocator.free(second);
        if (!std.mem.eql(u8, first, second)) {
            showDifference(case, "collapsing the re-expanded scene wrote different bytes", first, second);
            return error.TestUnexpectedResult;
        }
        if (digest.worldDigest(&world, &registry) != digest.worldDigest(&again, &registry)) {
            std.debug.print("\nproperty case {d}: the re-expanded world is another state (digest)\n{s}\n--- prefab ---\n{s}\n", .{ case, first, prefab_text });
            return error.TestUnexpectedResult;
        }
    }
}

// ─── PNG ───────────────────────────────────────────────────────────────────

test "property: every random picture encodes and decodes to the same pixels" {
    const settings = run();
    var prng = std.Random.DefaultPrng.init(settings.seed ^ 0x9A6);
    const random = prng.random();
    const filters = [_]png.Filter{ .none, .sub, .up, .average, .paeth };
    for (0..settings.cases(120)) |case| {
        const width = 1 + random.uintLessThan(u32, if (case % 10 == 0) 300 else 40);
        const height = 1 + random.uintLessThan(u32, 40);
        const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
        defer allocator.free(rgba);
        switch (random.uintLessThan(u8, 3)) {
            0 => random.bytes(rgba),
            1 => @memset(rgba, random.int(u8)),
            else => for (rgba, 0..) |*byte, index| {
                byte.* = @truncate(index / 7);
            },
        }
        const options = png.EncodeOptions{
            .filter = filters[random.uintLessThan(usize, filters.len)],
            .compression = if (random.boolean()) .fastest else .default,
        };
        const encoded = try png.encodeRgbaOptions(allocator, width, height, rgba, options);
        defer allocator.free(encoded);
        var image = try png.decode(allocator, encoded);
        defer image.deinit(allocator);
        try std.testing.expectEqual(width, image.width);
        try std.testing.expectEqual(height, image.height);
        if (!std.mem.eql(u8, rgba, image.rgba)) {
            std.debug.print("\nproperty case {d}: {d}x{d} {s} lost pixels\n", .{ case, width, height, @tagName(options.filter) });
            return error.TestUnexpectedResult;
        }
    }
}

// ─── Replays ───────────────────────────────────────────────────────────────

/// A random name for a row: empty, short, or right at the injector's limit.
fn randomName(random: std.Random, buffer: *[replay.max_name_len]u8) []const u8 {
    return world_gen.randomText(random, buffer, .utf8);
}

/// A row as the recorder makes one: only the fields its kind carries.
fn randomRequest(random: std.Random, name_buffer: *[replay.max_name_len]u8) input.Request {
    const kind = random.enumValueWithIndex(input.Kind, u32);
    // What is typed is there at once and never let go: its row is the words alone.
    if (kind == .text) return .{ .kind = kind, .name = randomName(random, name_buffer) };
    var request = input.Request{ .kind = kind, .name = randomName(random, name_buffer), .phase = random.enumValueWithIndex(input.Phase, u32) };
    switch (kind) {
        .mouse_move, .mouse_button => {
            request.x = world_gen.randomSingle(random);
            request.y = world_gen.randomSingle(random);
        },
        .gamepad_axis => request.value = world_gen.randomSingle(random),
        else => {},
    }
    if (request.phase == .press and kind != .gamepad_axis) request.frames = 1 + random.uintAtMost(u32, 600);
    return request;
}

test "property: every random recording writes and reads back row for row" {
    const settings = run();
    var prng = std.Random.DefaultPrng.init(settings.seed ^ 0x7E9);
    const random = prng.random();
    for (0..settings.cases(300)) |case| {
        var project_buffer: [48]u8 = undefined;
        var scene_buffer: [48]u8 = undefined;
        var screen_buffers: [replay.max_initial_screens][replay.max_name_len]u8 = undefined;
        var screens: [replay.max_initial_screens][]const u8 = @splat("");
        for (screens[0..random.uintAtMost(usize, replay.max_initial_screens)], 0..) |*screen, index| {
            screen.* = "s";
            const text = randomName(random, &screen_buffers[index]);
            if (text.len > 0) screen.* = text;
        }
        var recording = try replay.Replay.init(allocator, .{
            .project = world_gen.randomText(random, &project_buffer, .utf8),
            .project_hash = random.int(u64),
            .scene = world_gen.randomText(random, &scene_buffer, .utf8),
            .seed = random.uintAtMost(u64, std.math.maxInt(i64)),
            .step = if (random.boolean()) 1.0 / 60.0 else random.float(f64),
            .engine = "0.1.0",
            .viewport = .{ 1 + random.uintAtMost(u32, 8000), 1 + random.uintAtMost(u32, 8000) },
            .screens = screens,
        });
        defer recording.deinit();
        var frame: u64 = 0;
        for (0..random.uintAtMost(usize, 40)) |_| {
            frame += random.uintAtMost(u64, 90);
            var name_buffer: [replay.max_name_len]u8 = undefined;
            switch (random.uintLessThan(u8, 6)) {
                0 => try recording.addDigest(frame, random.int(u64)),
                1 => try recording.recordViewport(frame + 1, .{ 1 + random.uintAtMost(u32, 8000), 1 + random.uintAtMost(u32, 8000) }),
                else => try recording.addInput(frame, randomRequest(random, &name_buffer)),
            }
        }
        const first = try recording.toOwnedText(allocator);
        defer allocator.free(first);
        var again = replay.parse(allocator, first) catch |err| {
            std.debug.print("\nproperty case {d}: the engine refused the replay it wrote ({s})\n{s}\n", .{ case, @errorName(err), first });
            return err;
        };
        defer again.deinit();
        const second = try again.toOwnedText(allocator);
        defer allocator.free(second);
        if (!std.mem.eql(u8, first, second)) {
            showDifference(case, "writing the re-read replay wrote different bytes", first, second);
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(recording.entries.items.len, again.entries.items.len);
        for (recording.entries.items, again.entries.items) |written, read| {
            try std.testing.expectEqual(written.frame, read.frame);
            try std.testing.expectEqual(written.has_input, read.has_input);
            try std.testing.expectEqualStrings(written.name(), read.name());
            try std.testing.expectEqual(written.digest, read.digest);
            try std.testing.expectEqual(written.viewport, read.viewport);
            if (written.has_input) {
                try std.testing.expectEqual(written.kind, read.kind);
                try std.testing.expectEqual(written.phase, read.phase);
                try std.testing.expectEqual(written.x, read.x);
                try std.testing.expectEqual(written.y, read.y);
                try std.testing.expectEqual(written.value, read.value);
            }
        }
    }
}
