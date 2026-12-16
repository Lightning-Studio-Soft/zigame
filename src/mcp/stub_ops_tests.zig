const std = @import("std");
const api = @import("../ops/api.zig");
const stub_ops = @import("stub_ops.zig");
const StubOps = stub_ops.StubOps;

const Fixture = struct {
    stub: *StubOps,
    ops: api.Ops,
    arena_state: std.heap.ArenaAllocator,

    fn init() !Fixture {
        const stub = try StubOps.create(std.testing.allocator, std.testing.io);
        return .{ .stub = stub, .ops = stub.ops(), .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.stub.destroy();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn componentsOf(self: *Fixture, entity: api.Entity) !std.json.ObjectMap {
        const detail = try self.ops.getEntity(self.arena(), entity);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, self.arena(), detail.components_json, .{});
        return value.object;
    }
};

/// `.zig-cache/tmp/<random>/<name>`, the string form of a `TmpDir` entry.
fn tmpPath(arena: std.mem.Allocator, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
}

test "the stub seeds three named entities with components" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entities = try fixture.ops.listEntities(fixture.arena());
    try std.testing.expectEqual(3, entities.len);
    try std.testing.expectEqualStrings("Main Camera", entities[0].name);
    try std.testing.expectEqual(2, entities[0].components.len);
    try std.testing.expectEqualStrings("Crate", entities[2].name);
    try std.testing.expectEqual(3, entities[2].components.len);
}

test "spawn merges the given fields over the component defaults" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entity = try fixture.ops.spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    try std.testing.expectEqual(4, entity);
    const components = try fixture.componentsOf(entity);
    const transform = components.get("Transform").?.object;
    try std.testing.expectEqual(3, transform.get("position").?.array.items.len);
    try std.testing.expectEqual(2, transform.get("position").?.array.items[1].integer);
    try std.testing.expectEqual(1, transform.get("scale").?.array.items[0].integer);
    const detail = try fixture.ops.getEntity(fixture.arena(), entity);
    try std.testing.expectEqualStrings("Ball", detail.name);
    try std.testing.expect(detail.parent == null);
}

test "spawn with a parent records the child and destroy removes both" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const parent = try fixture.ops.spawn(.{ .name = "Group" });
    const child = try fixture.ops.spawn(.{ .name = "Child", .parent = parent });
    const detail = try fixture.ops.getEntity(fixture.arena(), parent);
    try std.testing.expectEqual(1, detail.children.len);
    try std.testing.expectEqual(child, detail.children[0]);
    try fixture.ops.destroy(parent);
    try std.testing.expectError(error.NotFound, fixture.ops.getEntity(fixture.arena(), child));
    try std.testing.expectEqual(3, fixture.stub.entityCount());
}

test "set_component is a partial update and adds a missing component with defaults" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops.setComponent(.{ .entity = 3, .component = "Transform", .fields_json = "{\"scale\":[2,2,2]}" });
    var components = try fixture.componentsOf(3);
    const transform = components.get("Transform").?.object;
    try std.testing.expectEqual(2, transform.get("scale").?.array.items[0].integer);
    try std.testing.expectEqual(0.5, transform.get("position").?.array.items[1].float);

    try fixture.ops.setComponent(.{ .entity = 3, .component = "Light", .fields_json = "{\"intensity\":7}" });
    components = try fixture.componentsOf(3);
    const light = components.get("Light").?.object;
    try std.testing.expectEqual(7, light.get("intensity").?.integer);
    try std.testing.expectEqual(4, light.get("color").?.array.items.len);
}

test "the stub refuses unknown components, unknown fields, bad JSON and missing entities" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try std.testing.expectError(error.InvalidComponent, fixture.ops.spawn(.{ .name = "x", .components_json = "{\"Nope\":{}}" }));
    try std.testing.expectError(error.InvalidField, fixture.ops.spawn(.{ .name = "x", .components_json = "{\"Transform\":{\"colour\":1}}" }));
    try std.testing.expectError(error.InvalidField, fixture.ops.spawn(.{ .name = "x", .components_json = "{\"Transform\":5}" }));
    try std.testing.expectError(error.InvalidJson, fixture.ops.spawn(.{ .name = "x", .components_json = "[]" }));
    try std.testing.expectError(error.InvalidJson, fixture.ops.spawn(.{ .name = "x", .components_json = "{oops" }));
    try std.testing.expectError(error.NotFound, fixture.ops.spawn(.{ .name = "x", .parent = 99 }));
    try std.testing.expectError(error.NotFound, fixture.ops.setComponent(.{ .entity = 99, .component = "Transform", .fields_json = "{}" }));
    try std.testing.expectError(error.NotFound, fixture.ops.removeComponent(1, "Light"));
    try std.testing.expectError(error.NotFound, fixture.ops.destroy(99));
    try std.testing.expectError(error.InvalidComponent, fixture.ops.schema(fixture.arena(), "Nope"));
    try std.testing.expectEqual(3, fixture.stub.entityCount());
}

test "remove_component drops just that component" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops.removeComponent(3, "Spinner");
    const components = try fixture.componentsOf(3);
    try std.testing.expect(components.get("Spinner") == null);
    try std.testing.expect(components.get("MeshRenderer") != null);
}

test "screenshot writes a PNG with the signature and IHDR" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(fixture.arena(), &tmp, "shots/frame.png");
    try fixture.ops.screenshot(.{ .path = path, .width = 640, .height = 360, .camera = .editor });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, fixture.arena(), .limited(4096));
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", bytes[0..8]);
    try std.testing.expectEqualStrings("IHDR", bytes[12..16]);
    try std.testing.expectEqual(stub_ops.png_width, std.mem.readInt(u32, bytes[16..20], .big));
    try std.testing.expectEqual(stub_ops.png_height, std.mem.readInt(u32, bytes[20..24], .big));
    try std.testing.expectEqualStrings("IEND", bytes[bytes.len - 8 .. bytes.len - 4]);
    try std.testing.expectError(error.InvalidField, fixture.ops.screenshot(.{ .path = path, .width = 0 }));
}

test "save_scene then load_scene round-trips the entities" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(fixture.arena(), &tmp, "scenes/main.json");
    const spawned = try fixture.ops.spawn(.{ .name = "Saved", .components_json = "{\"Spinner\":{\"degrees_per_second\":10}}" });
    try fixture.ops.saveScene(path);
    try fixture.ops.destroy(spawned);
    try std.testing.expectEqual(3, fixture.stub.entityCount());

    try fixture.ops.loadScene(path);
    try std.testing.expectEqual(4, fixture.stub.entityCount());
    const detail = try fixture.ops.getEntity(fixture.arena(), spawned);
    try std.testing.expectEqualStrings("Saved", detail.name);
    const components = try fixture.componentsOf(spawned);
    try std.testing.expectEqual(10, components.get("Spinner").?.object.get("degrees_per_second").?.integer);
    try std.testing.expectError(error.NotFound, fixture.ops.loadScene("no/such/scene.json"));
}

test "the log records calls, newest last, capped by max" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.ops.spawn(.{ .name = "Logged" });
    const lines = try fixture.ops.logs(fixture.arena(), 100);
    try std.testing.expectEqual(2, lines.len);
    try std.testing.expectEqualStrings("stub", lines[1].scope);
    try std.testing.expect(std.mem.find(u8, lines[1].text, "Logged") != null);
    const one = try fixture.ops.logs(fixture.arena(), 1);
    try std.testing.expectEqual(1, one.len);
    try std.testing.expectEqualStrings(lines[1].text, one[0].text);
}

test "checkpoint reports the mutations since the previous one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const nothing = try fixture.ops.checkpoint(fixture.arena(), .{ .summary = "noop" });
    try std.testing.expectEqual(0, nothing.files_changed);
    try std.testing.expectEqual(0, nothing.commit.len);
    _ = try fixture.ops.spawn(.{ .name = "A" });
    _ = try fixture.ops.spawn(.{ .name = "B" });
    const result = try fixture.ops.checkpoint(fixture.arena(), .{ .summary = "two spawns" });
    try std.testing.expectEqual(2, result.files_changed);
    try std.testing.expectEqual(40, result.commit.len);
}

test "play state round-trips and check reports ok" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try std.testing.expectEqual(api.PlayState.stopped, fixture.ops.getPlayState());
    try fixture.ops.setPlayState(.playing);
    try std.testing.expectEqual(api.PlayState.playing, fixture.ops.getPlayState());
    try fixture.ops.step(3);
    const result = try fixture.ops.check(fixture.arena());
    try std.testing.expect(result.ok);
    try std.testing.expectEqual(1, result.diagnostics.len);
}

test "schema returns a component schema or the whole scene schema" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const transform = try fixture.ops.schema(fixture.arena(), "Transform");
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, fixture.arena(), transform, .{});
    try std.testing.expectEqualStrings("Transform", parsed.object.get("title").?.string);
    try std.testing.expect(parsed.object.get("properties").?.object.get("position") != null);
    const scene = try fixture.ops.schema(fixture.arena(), null);
    const scene_parsed = try std.json.parseFromSliceLeaky(std.json.Value, fixture.arena(), scene, .{});
    try std.testing.expectEqual(stub_ops.component_specs.len, scene_parsed.object.get("$defs").?.object.count());
}

test "the stub PNG encoder is deterministic and self-consistent" {
    var first: [2048]u8 = undefined;
    var first_writer: std.Io.Writer = .fixed(&first);
    try stub_ops.encodeStubPng(&first_writer);
    var second: [2048]u8 = undefined;
    var second_writer: std.Io.Writer = .fixed(&second);
    try stub_ops.encodeStubPng(&second_writer);
    try std.testing.expectEqualSlices(u8, first_writer.buffered(), second_writer.buffered());
    // IDAT length = zlib header + stored block header + raw scanlines + adler.
    const raw_len = stub_ops.png_height * (1 + stub_ops.png_width * 4);
    const idat_len = std.mem.readInt(u32, first[33..37], .big);
    try std.testing.expectEqual(2 + 5 + raw_len + 4, idat_len);
}

test "the stub implements every op the contract has" {
    // The vtable literal in `stub_ops.zig` already fails to COMPILE when a
    // field is missing — but only in a target that compiles this file, and for
    // one release that was `test:all` alone (2026-09-05: `spawn_now` landed
    // green and broke the slow target). `src/core.zig` now compiles the stub in
    // the fast target, and this says out loud what that is for: adding a field
    // to `api.Ops.VTable` means implementing it in FOUR places — the Session
    // (`ops/ops.zig`), the mailbox proxy (`ops/mailbox.zig`), the mailbox test
    // stub (`ops/mailbox_tests.zig`) and this stub — and adding a row to
    // `api.tools` if an agent should be able to call it.
    const fields = @typeInfo(api.Ops.VTable).@"struct".field_names;
    comptime {
        for (fields) |name| {
            if (!@hasField(api.Ops.VTable, name)) @compileError("vtable field " ++ name ++ " vanished");
        }
    }
    // Every one of them is a real function pointer in the stub's own table: a
    // `Ops` built from it can be called for anything without a null deref.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    inline for (fields) |name| {
        try std.testing.expect(@intFromPtr(@field(fixture.ops.vtable, name)) != 0);
    }
}
