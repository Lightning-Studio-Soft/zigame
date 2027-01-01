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
const SurfaceWear = components.SurfaceWear;

/// Rounds of one picture without each suspect, and more than one with everything
/// (`betweenWhole`). Other programs use the GPU too, and they only ever make a
/// picture take longer: of each, the quickest counts. The rounds go on until the
/// two quickest of each agree, so a quiet card is asked a few times and a busy
/// one more often.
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
    /// Lights are put out. Only what is lit is counted.
    light,
    /// Models are hidden. What is told by another name is left out of the
    /// count, though it goes with them: the shadows they cast are the lights',
    /// and what lies on them is the decals'.
    model,
    /// Models wear a plain grey.
    material,
    /// Models wear their own material without its pictures. What gives it its
    /// depth stays: that is told by itself.
    texture,
    /// Models and grounds wear their own material without the depth in it.
    depth,
    /// Models and grounds have nothing of a `SurfaceWear` on them.
    wear,
};

pub const Suspect = struct {
    kind: Kind,
    /// Empty: there is nothing to take away, and no picture is drawn for it.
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
    const between = betweenWhole(suspects);
    const began = clock.now();
    for (0..most_rounds) |round| {
        if (round >= fewest_rounds and (allAgree(taken) or clock.now() - began > time_limit_ns)) break;
        var tried: usize = 0;
        for (removals, taken[1..]) |*removal, *without| {
            if (removal.members.len == 0) continue;
            if (tried % between == 0) taken[0].add(try draw(stage));
            tried += 1;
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

/// How many pictures without a suspect are drawn between two with everything.
/// All of them are held against that one picture: on a card so slow that it is
/// drawn three times, each time while another program ran, everything in it
/// looks dear. So it is drawn the most often: against n others, about √n times
/// as often as any one of them.
fn betweenWhole(suspects: []const Suspect) usize {
    var tried: usize = 0;
    for (suspects) |*suspect| tried += @intFromBool(suspect.members.len != 0);
    return @max(std.math.sqrt(tried), 1);
}

fn allAgree(taken: []const Taken) bool {
    for (taken) |*one| if (!one.lit.agree() or !one.own.agree()) return false;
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
        if (std.math.isInf(self.first)) return true;
        return self.apart() <= @max(self.first * agreement, agreement_ns);
    }
};

/// The pictures drawn one way.
const Taken = struct {
    lit: Quickest = .{},
    own: Quickest = .{},

    fn add(self: *Taken, cost: Cost) void {
        self.lit.add(cost.lit_ns);
        self.own.add(cost.own_ns);
    }

    fn of(self: *const Taken, kind: Kind) *const Quickest {
        return if (kind == .light) &self.lit else &self.own;
    }
};

/// What one picture took the GPU, in the passes that a suspect has a part in: the
/// ups and downs of the others are not laid on it. Nor is the light that bounces
/// in it: it is learned over many pictures, more of it after whatever was taken
/// away.
const Cost = struct {
    /// Those with light in them, and the shadows.
    lit_ns: f64 = 0,
    /// Those that are told by no name but a model's.
    own_ns: f64 = 0,
};

/// The moment twice, and the second one's cost: what was just changed is
/// still being set up during the first.
fn draw(stage: *const Stage) anyerror!Cost {
    const clock = stage.session.perfClock();
    _ = try stage.renderer.renderFrame(stage.session, stage.width, stage.height);
    const began = clock.now();
    const stats = try stage.renderer.renderFrame(stage.session, stage.width, stage.height);
    const waited = @as(f64, @floatFromInt(clock.now() - began)) - @as(f64, @floatFromInt((stats.encode_ns orelse 0) + stats.aside_ns));
    const unsplit = Cost{ .lit_ns = waited, .own_ns = waited };
    const frame = stats.gpu orelse return unsplit;
    var cost = Cost{};
    var all_ns: f64 = 0;
    for (frame.slice()) |*pass| {
        if (words.followsRays(pass.name.slice())) continue;
        const ns: f64 = @floatFromInt(pass.ns);
        all_ns += ns;
        if (words.isLit(pass.name.slice())) cost.lit_ns += ns;
        if (!words.hasOwnName(pass.name.slice())) cost.own_ns += ns;
    }
    return if (all_ns == 0) unsplit else cost;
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
    /// And no SurfaceWear.
    wears: []?SurfaceWear = &.{},
    /// For those that wear a material file: what is in it, without what is
    /// taken away.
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
        if (suspect.kind == .wear) {
            self.wears = try scratch.alloc(?SurfaceWear, suspect.members.len);
            for (suspect.members, self.wears) |entity, *wear| {
                wear.* = if (world.getComponent(entity, SurfaceWear)) |worn| worn.* else null;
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
        if (suspect.kind == .material) return self;
        // Drawn alike, they all wear the one file.
        self.file = for (suspect.members, self.materials) |entity, *material| {
            if (material.* != null) continue;
            const named = materialOf(world, entity);
            if (material_file.isMaterialFile(named)) break try scratch.dupe(u8, named);
        } else return self;
        self.from_file = readMaterial(scratch, session, self.file);
        if (self.from_file) |*worn| if (suspect.kind == .depth) {
            worn.depth = 0;
        } else withoutPictures(worn);
        return self;
    }

    /// `putBack` undoes it, also when it failed half way.
    fn takeAway(self: *const Removal) error{OutOfMemory}!void {
        const world = &self.session.world;
        for (self.members) |entity| {
            switch (self.kind) {
                .light => if (world.getComponentMut(entity, components.LightComponent)) |light| {
                    light.intensity = 0;
                },
                .model => if (world.getComponentMut(entity, MeshRenderer)) |renderer| {
                    renderer.visible = false;
                },
                .material => {
                    const renderer = world.getComponentMut(entity, MeshRenderer) orelse continue;
                    renderer.setMaterial(plain_color);
                    if (world.getComponentMut(entity, Material)) |worn| worn.* = .{};
                },
                .depth => if (world.getComponentMut(entity, Material)) |worn| {
                    worn.depth = 0;
                } else if (self.from_file) |worn| {
                    if (std.mem.eql(u8, materialOf(world, entity), self.file)) world.setComponent(entity, Material, worn) catch return error.OutOfMemory;
                },
                // One of its own that is 0 throughout keeps it clean, also of
                // what everything under its parent wears.
                .wear => world.setComponent(entity, SurfaceWear, .{}) catch return error.OutOfMemory,
                .texture => {
                    const renderer = world.getComponentMut(entity, MeshRenderer) orelse continue;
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
        for (self.members[0..self.wears.len], self.wears) |entity, wear| {
            if (wear) |own| {
                if (world.getComponentMut(entity, SurfaceWear)) |worn| worn.* = own;
            } else world.removeComponent(entity, SurfaceWear);
        }
    }
};

/// The material `entity` names: its mesh's, or its ground's.
fn materialOf(world: *const World, entity: Entity) []const u8 {
    if (world.getComponent(entity, MeshRenderer)) |renderer| return renderer.getMaterial();
    if (world.getComponent(entity, components.Terrain)) |ground| return ground.getMaterial();
    return "";
}

/// The heights stay: with none there is no depth, and that is told by itself.
fn withoutPictures(material: *Material) void {
    material.setBaseColorTexture("");
    material.setMetallicRoughnessTexture("");
    if (material.depth <= 0 or material.height_texture_len != 0) material.setNormalTexture("");
    material.setOcclusionTexture("");
    material.setEmissiveTexture("");
    material.setDetailNormalTexture("");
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
