//! **With it and without it**: what one thing in a picture costs the GPU,
//! found by drawing the same moment both ways in turns (docs/TESTING.md →
//! "Why is it slow?"). The pass timers say what drawing the whole scene
//! takes; only taking a thing away says how much of that is the thing's.
//!
//! For a session nobody sees (`replay_run.zig`): fields of its world are
//! changed between two pictures and put back after them.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const material_file = @import("../assets/material_file.zig");
const harness = @import("../harness/harness.zig");
const words = @import("../harness/frame_report_words.zig");

const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const MeshRenderer = components.MeshRenderer;
const Material = components.MaterialComponent;

/// Rounds of one picture with everything and one without each suspect. Other
/// programs use the GPU too, and they only ever make a picture take longer: of
/// each, the quickest counts. The rounds go on until the two quickest of each
/// agree, so a quiet card is asked a few times and a busy one more often.
const fewest_rounds = 3;
const most_rounds = 64;

/// How long the rounds after the fewest may go on.
const time_limit_ns = 2 * std.time.ns_per_s;

/// Two pictures agree when the slower took no more than this part longer, or
/// this long: what a small picture's time goes up and down by.
const agreement = 0.02;
const agreement_ns = 10 * std.time.ns_per_us;

/// The colour of a plain material: neither the cheapest nor the dearest.
pub const plain_color = "#808080";

/// What is taken away.
pub const Kind = enum {
    /// Lights are put out.
    light,
    /// Models are hidden. The shadows they cast are left out of the count:
    /// those are the lights'.
    model,
    /// Models wear a plain grey.
    material,
    /// Models wear their own material without its pictures.
    texture,
};

pub const Suspect = struct {
    kind: Kind,
    members: []const u32,
    /// What the GPU's frame is quicker by without them. 0: no more than the
    /// frame's own ups and downs.
    ms: f64 = 0,
};

/// The moment that is drawn, over and over.
pub const Stage = struct {
    session: *Session,
    renderer: ops_mod.Renderer,
    width: u32,
    height: u32,
};

/// Give every suspect its `ms`. `scratch` is freed by the caller.
pub fn measure(scratch: Allocator, stage: *const Stage, suspects: []Suspect) anyerror!void {
    if (suspects.len == 0) return;
    const clock = stage.session.perfClock();
    const removals = try scratch.alloc(Removal, suspects.len);
    for (suspects, removals) |*suspect, *removal| removal.* = try .init(scratch, stage.session, suspect);
    // The first of them with everything, then one without each suspect.
    const taken = try scratch.alloc(Taken, suspects.len + 1);
    @memset(taken, .{});
    const began = clock.now();
    for (0..most_rounds) |round| {
        if (round >= fewest_rounds and (allAgree(taken) or clock.now() - began > time_limit_ns)) break;
        taken[0].add(try draw(stage));
        for (removals, taken[1..]) |*removal, *without| {
            defer removal.putBack();
            try removal.takeAway();
            without.add(try draw(stage));
        }
    }
    for (suspects, taken[1..]) |*suspect, *without| {
        const with = taken[0].of(suspect.kind);
        const saved = with.first - without.of(suspect.kind).first;
        suspect.ms = if (saved > with.apart()) saved / std.time.ns_per_ms else 0;
    }
}

fn allAgree(taken: []const Taken) bool {
    for (taken) |*one| if (!one.all.agree() or !one.without_shadows.agree()) return false;
    return true;
}

/// What the pictures of one kind took: the two quickest of them.
const Quickest = struct {
    first: f64 = std.math.inf(f64),
    second: f64 = std.math.inf(f64),

    fn add(self: *Quickest, ns: f64) void {
        if (ns < self.first) {
            self.second = self.first;
            self.first = ns;
        } else self.second = @min(self.second, ns);
    }

    /// What is less than this cannot be told from the frame's own ups and
    /// downs.
    fn apart(self: *const Quickest) f64 {
        return self.second - self.first;
    }

    fn agree(self: *const Quickest) bool {
        return self.apart() <= @max(self.first * agreement, agreement_ns);
    }
};

/// The pictures drawn one way: whole, and without what their shadows took.
const Taken = struct {
    all: Quickest = .{},
    without_shadows: Quickest = .{},

    fn add(self: *Taken, cost: Cost) void {
        self.all.add(cost.all_ns);
        self.without_shadows.add(cost.all_ns - cost.shadows_ns);
    }

    fn of(self: *const Taken, kind: Kind) *const Quickest {
        return if (kind == .light) &self.all else &self.without_shadows;
    }
};

/// What one picture took the GPU.
const Cost = struct {
    all_ns: f64 = 0,
    shadows_ns: f64 = 0,
};

/// The moment twice, and the second one's cost: what was just changed is
/// still being set up during the first.
fn draw(stage: *const Stage) anyerror!Cost {
    const clock = stage.session.perfClock();
    _ = try stage.renderer.renderFrame(stage.session, stage.width, stage.height);
    const began = clock.now();
    const stats = try stage.renderer.renderFrame(stage.session, stage.width, stage.height);
    const waited = @as(f64, @floatFromInt(clock.now() - began)) - @as(f64, @floatFromInt(stats.encode_ns orelse 0));
    const frame = stats.gpu orelse return .{ .all_ns = waited };
    var cost = Cost{};
    for (frame.slice()) |*pass| {
        const ns: f64 = @floatFromInt(pass.ns);
        cost.all_ns += ns;
        if (words.workOf(pass.name.slice()) == .shadows) cost.shadows_ns += ns;
    }
    return if (cost.all_ns == 0) .{ .all_ns = waited } else cost;
}

/// One suspect taken away and put back, as often as it is drawn without: what
/// its members were is read once.
const Removal = struct {
    session: *Session,
    kind: Kind,
    members: []const u32,
    lights: []f32 = &.{},
    models: []?MeshRenderer = &.{},
    /// Null in it: the entity had no Material of its own.
    materials: []?Material = &.{},
    /// For those that wear a material file: what is in it, without its
    /// pictures.
    file: []const u8 = "",
    from_file: ?Material = null,

    fn init(scratch: Allocator, session: *Session, suspect: *const Suspect) error{OutOfMemory}!Removal {
        const world = &session.world;
        var self = Removal{ .session = session, .kind = suspect.kind, .members = suspect.members };
        if (suspect.kind == .light) {
            self.lights = try scratch.alloc(f32, suspect.members.len);
            for (suspect.members, self.lights) |entity, *intensity| {
                intensity.* = if (world.getComponent(entity, components.LightComponent)) |light| light.intensity else 0;
            }
            return self;
        }
        self.models = try scratch.alloc(?MeshRenderer, suspect.members.len);
        for (suspect.members, self.models) |entity, *model| {
            model.* = if (world.getComponent(entity, MeshRenderer)) |renderer| renderer.* else null;
        }
        if (suspect.kind == .model) return self;
        self.materials = try scratch.alloc(?Material, suspect.members.len);
        for (suspect.members, self.materials) |entity, *material| {
            material.* = if (world.getComponent(entity, Material)) |worn| worn.* else null;
        }
        if (suspect.kind != .texture) return self;
        // Drawn alike, they all wear the one file.
        self.file = for (self.models, self.materials) |*model, *material| {
            if (material.* != null or model.* == null) continue;
            if (material_file.isMaterialFile(model.*.?.getMaterial())) break model.*.?.getMaterial();
        } else return self;
        self.from_file = readMaterial(scratch, session, self.file);
        if (self.from_file) |*worn| withoutPictures(worn);
        return self;
    }

    /// `putBack` undoes it, also when it failed half way.
    fn takeAway(self: *const Removal) error{OutOfMemory}!void {
        const world = &self.session.world;
        for (self.members) |entity| {
            if (self.kind == .light) {
                if (world.getComponentMut(entity, components.LightComponent)) |light| light.intensity = 0;
                continue;
            }
            const renderer = world.getComponentMut(entity, MeshRenderer) orelse continue;
            switch (self.kind) {
                .light => unreachable,
                .model => renderer.visible = false,
                .material => {
                    renderer.setMaterial(plain_color);
                    if (world.getComponentMut(entity, Material)) |worn| worn.* = .{};
                },
                .texture => {
                    if (world.getComponentMut(entity, Material)) |worn| {
                        withoutPictures(worn);
                    } else if (self.from_file) |worn| {
                        if (std.mem.eql(u8, renderer.getMaterial(), self.file)) {
                            world.setComponent(entity, Material, worn) catch return error.OutOfMemory;
                            continue;
                        }
                    }
                    if (std.mem.startsWith(u8, renderer.getMaterial(), "assets/")) renderer.setMaterial(plain_color);
                },
            }
        }
    }

    fn putBack(self: *const Removal) void {
        const world = &self.session.world;
        for (self.members[0..self.lights.len], self.lights) |entity, intensity| {
            if (world.getComponentMut(entity, components.LightComponent)) |light| light.intensity = intensity;
        }
        for (self.members[0..self.models.len], self.models) |entity, model| {
            if (world.getComponentMut(entity, MeshRenderer)) |renderer| renderer.* = model orelse continue;
        }
        for (self.members[0..self.materials.len], self.materials) |entity, material| {
            if (material) |own| {
                if (world.getComponentMut(entity, Material)) |worn| worn.* = own;
            } else world.removeComponent(entity, Material);
        }
    }
};

fn withoutPictures(material: *Material) void {
    material.setBaseColorTexture("");
    material.setMetallicRoughnessTexture("");
    material.setNormalTexture("");
    material.setOcclusionTexture("");
    material.setEmissiveTexture("");
}

/// A material file as the renderer reads it, or null: it wears a plain one then.
fn readMaterial(scratch: Allocator, session: *Session, path: []const u8) ?Material {
    const full = session.resolveInside(path) catch return null;
    defer session.allocator.free(full);
    const json = std.Io.Dir.cwd().readFileAlloc(session.io, full, scratch, .limited(material_file.max_bytes)) catch return null;
    var diag: material_file.Diag = .{};
    return material_file.parse(scratch, json, &diag) catch null;
}

test {
    _ = @import("frame_trial_tests.zig");
}
