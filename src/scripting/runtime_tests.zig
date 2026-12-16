//! Frame behaviour of the runtime: the callback lifecycle, error capture, hot
//! reload, timers, coroutines and events. Every assertion is made from Zig
//! against the ECS, so nothing is proven by the script's own word.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");
const runtime_mod = @import("runtime.zig");

const Harness = support.Harness;
const Transform = support.Transform;
const Spinner = support.components.Spinner;
const ScriptComponent = support.components.ScriptComponent;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

test "a script moves a Transform every tick" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/mover.lua",
        \\function on_start(self)
        \\  self:set("Transform", { position = { y = 5 } })
        \\end
        \\
        \\function on_update(self, dt)
        \\  local transform = self:get("Transform")
        \\  self:set("Transform", { position = { x = transform.position.x + dt } })
        \\end
    );
    const entity = try harness.spawnScript("Mover", "scripts/mover.lua");
    try harness.world.setComponent(entity, Transform, .{});

    harness.runtime.update(0.5);
    try harness.expectNoErrors();
    harness.runtime.update(0.5);
    try harness.expectNoErrors();

    const transform = harness.world.getComponent(entity, Transform).?;
    try expectApprox(@as(f32, 1.0), transform.position[0], 1e-6);
    try expectApprox(@as(f32, 5.0), transform.position[1], 1e-6);
    try expectEqual(@as(usize, 1), harness.runtime.instanceCount());
}

test "a runtime error is captured with its phase, line and traceback" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/bad.lua",
        \\function on_update(self, dt)
        \\  local missing = nil
        \\  missing.field = 1
        \\end
    );
    _ = try harness.spawnScript("Bad", "scripts/bad.lua");

    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expectEqual(runtime_mod.Phase.update, failure.phase);
    try expectEqual(@as(?u32, 3), failure.line);
    try expect(std.mem.indexOf(u8, failure.message, "scripts/bad.lua:3:") != null);
    try expect(std.mem.indexOf(u8, failure.traceback, "stack traceback:") != null);

    const drained = harness.runtime.takeErrors();
    defer harness.runtime.freeErrors(drained);
    try expectEqual(@as(usize, 1), drained.len);
    try expectEqual(@as(usize, 0), harness.runtime.errorCount());
}

test "a failed script runs once and is skipped afterwards" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/explodes.lua",
        \\runs = 0
        \\
        \\function on_update(self, dt)
        \\  runs = runs + 1
        \\  self:set("Spinner", { degrees_per_second = runs })
        \\  error("boom")
        \\end
    );
    const entity = try harness.spawnScript("Explodes", "scripts/explodes.lua");
    try harness.world.setComponent(entity, Spinner, .{});

    harness.runtime.update(0.016);
    harness.runtime.update(0.016);
    harness.runtime.update(0.016);

    try expectEqual(@as(usize, 1), harness.runtime.errorCount());
    const spinner = harness.world.getComponent(entity, Spinner).?;
    try expectApprox(@as(f32, 1.0), spinner.degrees_per_second, 1e-6);
}

test "a missing file is a load error, not a crash" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    _ = try harness.spawnScript("Ghost", "scripts/not_here.lua");

    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expectEqual(runtime_mod.Phase.load, failure.phase);
    try expect(std.mem.indexOf(u8, failure.message, "FileNotFound") != null);
}

test "a syntax error is reported against the file and line" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/syntax.lua",
        \\function on_update(self)
        \\  this is not lua
        \\end
    );
    _ = try harness.spawnScript("Broken", "scripts/syntax.lua");

    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expectEqual(runtime_mod.Phase.load, failure.phase);
    try expect(std.mem.indexOf(u8, failure.message, "scripts/syntax.lua:2:") != null);
}

test "on_destroy runs when the entity dies, and when the script is disabled" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/farewell.lua",
        \\function on_destroy(self)
        \\  local witness = zigame.world.find("Witness")
        \\  local spinner = witness:get("Spinner")
        \\  witness:set("Spinner", { degrees_per_second = spinner.degrees_per_second + 1 })
        \\end
    );
    const witness = try harness.world.createNamedEntity("Witness");
    try harness.world.setComponent(witness, Spinner, .{ .degrees_per_second = 0 });

    const first = try harness.spawnScript("First", "scripts/farewell.lua");
    harness.runtime.update(0.016);
    harness.world.destroyEntity(first);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 1.0), harness.world.getComponent(witness, Spinner).?.degrees_per_second, 1e-6);
    try expectEqual(@as(usize, 0), harness.runtime.instanceCount());

    const second = try harness.spawnScript("Second", "scripts/farewell.lua");
    harness.runtime.update(0.016);
    try expectEqual(@as(usize, 1), harness.runtime.instanceCount());
    harness.world.getComponentMut(second, ScriptComponent).?.enabled = false;
    harness.runtime.update(0.016);
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(witness, Spinner).?.degrees_per_second, 1e-6);
    try expectEqual(@as(usize, 0), harness.runtime.instanceCount());
}

test "reload keeps self.state and does not run on_start again" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/stateful.lua",
        \\function on_start(self)
        \\  self.state.starts = (self.state.starts or 0) + 1
        \\  self.state.value = 1
        \\end
        \\
        \\function on_reload(self)
        \\  self.state.value = self.state.value + 10
        \\end
        \\
        \\function on_update(self, dt)
        \\  self:set("Spinner", { degrees_per_second = self.state.starts * 100 + self.state.value })
        \\end
    );
    const entity = try harness.spawnScript("Stateful", "scripts/stateful.lua");
    try harness.world.setComponent(entity, Spinner, .{});

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 101.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.reloadPath("scripts/stateful.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    // 111 = one start, value 1 + 10 from on_reload. A second on_start would be 211.
    try expectApprox(@as(f32, 111.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "reload picks up the new file contents and clears the failed flag" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/live.lua",
        \\function on_update(self, dt)
        \\  error("first version is broken")
        \\end
    );
    const entity = try harness.spawnScript("Live", "scripts/live.lua");
    try harness.world.setComponent(entity, Spinner, .{});
    harness.runtime.update(0.016);
    try expectEqual(@as(usize, 1), harness.runtime.errorCount());

    try harness.write("scripts/live.lua",
        \\function on_update(self, dt)
        \\  self:set("Spinner", { degrees_per_second = 7 })
        \\end
    );
    // An absolute path from the file watcher matches the project-relative one.
    const absolute = try std.fs.path.join(std.testing.allocator, &.{ harness.root(), "scripts/live.lua" });
    defer std.testing.allocator.free(absolute);
    harness.runtime.reloadPath(absolute);
    harness.runtime.update(0.016);
    try expectApprox(@as(f32, 7.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "pointing the component at another file reloads the instance" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/one.lua",
        \\function on_update(self, dt)
        \\  self:set("Spinner", { degrees_per_second = 1 })
        \\end
    );
    try harness.write("scripts/two.lua",
        \\function on_update(self, dt)
        \\  self:set("Spinner", { degrees_per_second = 2 })
        \\end
    );
    const entity = try harness.spawnScript("Switcher", "scripts/one.lua");
    try harness.world.setComponent(entity, Spinner, .{});
    harness.runtime.update(0.016);
    try expectApprox(@as(f32, 1.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    try harness.attach(entity, "scripts/two.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
    try expectEqual(@as(usize, 1), harness.runtime.instanceCount());
}

test "two instances of one file do not share globals" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/counter.lua",
        \\count = 0
        \\
        \\function on_update(self, dt)
        \\  count = count + 1
        \\  self:set("Spinner", { degrees_per_second = count })
        \\end
    );
    const first = try harness.spawnScript("A", "scripts/counter.lua");
    try harness.world.setComponent(first, Spinner, .{});
    const second = try harness.spawnScript("B", "scripts/counter.lua");
    try harness.world.setComponent(second, Spinner, .{});

    harness.runtime.update(0.016);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(first, Spinner).?.degrees_per_second, 1e-6);
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(second, Spinner).?.degrees_per_second, 1e-6);
}

test "after fires once and every keeps firing until cancelled" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/timers.lua",
        \\function on_start(self)
        \\  self.state.ticks = 0
        \\  zigame.after(0.5, function()
        \\    self:set("Spinner", { degrees_per_second = 99 })
        \\  end)
        \\  self.state.handle = zigame.every(0.25, function()
        \\    self.state.ticks = self.state.ticks + 1
        \\    self:set("Transform", { position = { x = self.state.ticks } })
        \\  end)
        \\end
        \\
        \\function on_update(self, dt)
        \\  if self.state.ticks == 2 then self.state.handle:cancel() end
        \\end
    );
    const entity = try harness.spawnScript("Timers", "scripts/timers.lua");
    try harness.world.setComponent(entity, Transform, .{});
    try harness.world.setComponent(entity, Spinner, .{ .degrees_per_second = 0 });

    harness.runtime.update(0.3); // every fires (1), after still pending
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 1.0), harness.world.getComponent(entity, Transform).?.position[0], 1e-6);
    try expectApprox(@as(f32, 0.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.3); // after fires, every fires (2)
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(entity, Transform).?.position[0], 1e-6);
    try expectApprox(@as(f32, 99.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.3); // on_update cancelled the repeat; nothing moves
    harness.runtime.update(0.3);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(entity, Transform).?.position[0], 1e-6);
}

test "a coroutine resumes after zigame.wait" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/sequence.lua",
        \\function on_start(self)
        \\  zigame.spawn(function()
        \\    self:set("Spinner", { degrees_per_second = 1 })
        \\    zigame.wait(0.5)
        \\    self:set("Spinner", { degrees_per_second = 2 })
        \\    zigame.wait(0.5)
        \\    self:set("Spinner", { degrees_per_second = 3 })
        \\  end)
        \\end
    );
    const entity = try harness.spawnScript("Sequence", "scripts/sequence.lua");
    try harness.world.setComponent(entity, Spinner, .{ .degrees_per_second = 0 });

    harness.runtime.update(0.1);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 1.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.4);
    try expectApprox(@as(f32, 1.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.2);
    try expectApprox(@as(f32, 2.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.6);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 3.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

test "zigame.wait outside a coroutine is an error, not a hang" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/badwait.lua",
        \\function on_update(self, dt)
        \\  zigame.wait(1)
        \\end
    );
    _ = try harness.spawnScript("BadWait", "scripts/badwait.lua");
    harness.runtime.update(0.016);
    const failure = harness.firstError() orelse return error.NoErrorRecorded;
    try expect(std.mem.indexOf(u8, failure.message, "zigame.spawn") != null);
}

test "events are delivered on the next tick, in emit order" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/emitter.lua",
        \\function on_update(self, dt)
        \\  if self.state.sent then return end
        \\  self.state.sent = true
        \\  zigame.emit("ping", { value = 1 })
        \\  zigame.emit("ping", { value = 2 })
        \\end
    );
    try harness.write("scripts/listener.lua",
        \\function on_start(self)
        \\  self.state.sum = 0
        \\  zigame.on("ping", function(payload)
        \\    self.state.sum = self.state.sum * 10 + payload.value
        \\    self:set("Spinner", { degrees_per_second = self.state.sum })
        \\  end)
        \\end
    );
    _ = try harness.spawnScript("Emitter", "scripts/emitter.lua");
    const listener = try harness.spawnScript("Listener", "scripts/listener.lua");
    try harness.world.setComponent(listener, Spinner, .{ .degrees_per_second = 0 });

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 0.0), harness.world.getComponent(listener, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 12.0), harness.world.getComponent(listener, Spinner).?.degrees_per_second, 1e-6);
}

test "stopAll runs on_destroy and empties the runtime" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/goodbye.lua",
        \\function on_destroy(self)
        \\  local witness = zigame.world.find("Witness")
        \\  witness:set("Spinner", { degrees_per_second = 5 })
        \\end
    );
    const witness = try harness.world.createNamedEntity("Witness");
    try harness.world.setComponent(witness, Spinner, .{ .degrees_per_second = 0 });
    _ = try harness.spawnScript("Goodbye", "scripts/goodbye.lua");

    harness.runtime.update(0.016);
    harness.runtime.stopAll();
    try expectEqual(@as(usize, 0), harness.runtime.instanceCount());
    try expectApprox(@as(f32, 5.0), harness.world.getComponent(witness, Spinner).?.degrees_per_second, 1e-6);
}

test "a script can destroy its own entity" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/selfdestruct.lua",
        \\function on_update(self, dt)
        \\  zigame.world.destroy(self)
        \\end
        \\
        \\function on_destroy(self)
        \\  zigame.world.find("Witness"):set("Spinner", { degrees_per_second = 8 })
        \\end
    );
    const witness = try harness.world.createNamedEntity("Witness");
    try harness.world.setComponent(witness, Spinner, .{ .degrees_per_second = 0 });
    const entity = try harness.spawnScript("Doomed", "scripts/selfdestruct.lua");

    harness.runtime.update(0.016);
    try expect(!harness.world.isAlive(entity));
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(usize, 0), harness.runtime.instanceCount());
    try expectApprox(@as(f32, 8.0), harness.world.getComponent(witness, Spinner).?.degrees_per_second, 1e-6);
}

test "script paths cannot escape the project" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.PathEscapesProject,
        runtime_mod.resolve(allocator, "/tmp/project", "../secrets.lua"),
    );
    const joined = try runtime_mod.resolve(allocator, "/tmp/project", "scripts/ok.lua");
    defer allocator.free(joined);
    try expect(std.mem.endsWith(u8, joined, "ok.lua"));
}

test "path matching accepts either separator and absolute watcher paths" {
    try expect(runtime_mod.pathMatches("scripts/a.lua", "scripts\\a.lua"));
    try expect(runtime_mod.pathMatches("scripts/a.lua", "/home/x/proj/scripts/a.lua"));
    try expect(!runtime_mod.pathMatches("scripts/a.lua", "scripts/b.lua"));
    try expect(!runtime_mod.pathMatches("scripts/a.lua", "other/scripts_a.lua"));
}
