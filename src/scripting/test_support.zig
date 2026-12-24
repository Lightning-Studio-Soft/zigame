//! Shared test harness: a temp project directory with a `scripts/` folder, a
//! World with the built-in components registered, and a `ScriptRuntime` over
//! both. `Harness` is initialised in place (`var harness: Harness = undefined;
//! try harness.start(.{})`) because the runtime keeps pointers to the World and
//! the registry, which must not move.
const std = @import("std");
const core = @import("../core.zig");
const runtime_mod = @import("runtime.zig");

pub const World = core.ecs.World;
pub const Entity = core.ecs.Entity;
pub const ComponentRegistry = core.ecs.ComponentRegistry;
pub const components = core.components;
pub const Transform = core.Transform;
pub const ScriptRuntime = runtime_mod.ScriptRuntime;
pub const Options = runtime_mod.Options;

pub const Harness = struct {
    tmp: std.testing.TmpDir = undefined,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
    world: World = undefined,
    registry: ComponentRegistry = undefined,
    runtime: *ScriptRuntime = undefined,

    /// Create the temp project and the runtime. Failure logging is off (the
    /// tests read `takeErrors`, and Zig's test runner counts an error log as a
    /// failed test); pass `.log_failures = true` to see them.
    pub fn start(self: *Harness, options_in: Options) !void {
        return self.startOn(std.testing.allocator, options_in);
    }

    /// `start` with the runtime's memory from `allocator` (one that counts).
    pub fn startOn(self: *Harness, allocator: std.mem.Allocator, options_in: Options) !void {
        var options = options_in;
        options.log_failures = false;
        self.tmp = std.testing.tmpDir(.{});
        self.len = try self.tmp.dir.realPath(std.testing.io, &self.buffer);
        try self.tmp.dir.createDirPath(std.testing.io, "scripts");
        self.world = World.init(std.testing.allocator);
        self.registry = ComponentRegistry.init(std.testing.allocator);
        try components.registerBuiltins(&self.registry);
        self.runtime = try ScriptRuntime.init(
            allocator,
            &self.world,
            &self.registry,
            self.root(),
            options,
        );
    }

    pub fn deinit(self: *Harness) void {
        self.runtime.deinit();
        self.registry.deinit();
        self.world.deinit();
        self.tmp.cleanup();
    }

    /// Absolute path of the temp project.
    pub fn root(self: *const Harness) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Write (or overwrite) a project file.
    pub fn write(self: *Harness, rel: []const u8, source: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = rel, .data = source });
    }

    /// Create an entity with a `Script` component pointing at `rel`.
    pub fn spawnScript(self: *Harness, name: []const u8, rel: []const u8) !Entity {
        const entity = try self.world.createNamedEntity(name);
        try self.attach(entity, rel);
        return entity;
    }

    /// Attach (or repoint) a `Script` component.
    pub fn attach(self: *Harness, entity: Entity, rel: []const u8) !void {
        var script = components.ScriptComponent{};
        script.setPath(rel);
        try self.world.setComponent(entity, components.ScriptComponent, script);
    }

    /// The first recorded failure, or null. Ownership stays with the runtime.
    pub fn firstError(self: *Harness) ?runtime_mod.ScriptError {
        if (self.runtime.failures.items.len == 0) return null;
        return self.runtime.failures.items[0];
    }

    /// Fail the test with the recorded script errors when there are any.
    pub fn expectNoErrors(self: *Harness) !void {
        if (self.runtime.failures.items.len == 0) return;
        for (self.runtime.failures.items) |failure| {
            std.debug.print("script error: {s}: {s}: {s}\n", .{ failure.path, failure.phase.name(), failure.message });
        }
        return error.ScriptFailed;
    }
};

/// The files of a game's stories, as a session has them read for its scripts: set
/// `runtime.story_hook` to `hook()`.
pub const StoryFiles = struct {
    timelines: core.story.timeline_cache.Cache,
    talks: core.story.talk_runner.Cache,
    quests: core.story.quest_control.Cache,

    pub fn init(root: []const u8) StoryFiles {
        const allocator = std.testing.allocator;
        return .{ .timelines = .init(allocator, root), .talks = .init(allocator, root), .quests = .init(allocator, root) };
    }

    pub fn deinit(self: *StoryFiles) void {
        self.timelines.deinit();
        self.talks.deinit();
        self.quests.deinit();
    }

    pub fn hook(self: *StoryFiles) ScriptRuntime.StoryHook {
        return .{ .ctx = self, .plan = plan, .script = script, .quests = &self.quests };
    }

    fn plan(ctx: *anyopaque, file: []const u8) ?*const core.story.timeline_plan.Plan {
        const self: *StoryFiles = @ptrCast(@alignCast(ctx));
        return self.timelines.get(file);
    }

    fn script(ctx: *anyopaque, file: []const u8) ?*const core.story.talk_file.Script {
        const self: *StoryFiles = @ptrCast(@alignCast(ctx));
        return self.talks.get(file);
    }
};
