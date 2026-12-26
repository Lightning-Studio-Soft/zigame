//! **Ready before the first one** (docs/EFFECTS.md -> "Ready before the first
//! one"): what the effects a game may play are drawn with, made in the first
//! picture after they are read, which is while a level loads. A pipeline takes
//! the graphics driver tens of milliseconds and a sheet of smoke as long to
//! unpack; the first blast of a fight must not stop the picture for that.
//!
//! A game without effects makes nothing.
const std = @import("std");
const wgpu = @import("wgpu");
const effects_half = @import("effects_half.zig");
const world_effects = @import("world_effects.zig");
const world_renderer = @import("world_renderer.zig");
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const System = @import("../effects/system.zig").System;
const Definition = @import("../effects/definition.zig").Definition;

const WorldEffects = world_effects.WorldEffects;
const WorldRenderer = world_renderer.WorldRenderer;

pub const Ahead = struct {
    /// What it was made ready for last: whose effects, how many of them had
    /// been read, and what kind of picture they are drawn onto.
    system: u64 = 0,
    read: u32 = 0,
    format: wgpu.WGPUTextureFormat = wgpu.WGPUTextureFormat_Undefined,
    simple: bool = false,
    leaves_small: bool = false,
    bounces: bool = false,

    /// Make what the effects `system` has read are drawn with onto a picture
    /// of `format`, which leaves the small particles for later or does not.
    /// Nothing when there is none that is new.
    pub fn getReady(self: *Ahead, own: *WorldEffects, renderer: *WorldRenderer, system: *const System, format: wgpu.WGPUTextureFormat, leaves_small: bool) void {
        const now: Ahead = .{ .system = system.id, .read = system.library.read_count, .format = format, .simple = system.isSimple(), .leaves_small = leaves_small, .bounces = renderer.bounced.used != null };
        if (now.read == 0 or std.meta.eql(self.*, now)) return;
        self.* = now;
        const simple = now.simple;
        var needs: Needs = .{ .small = leaves_small, .bounces = now.bounces };
        var each = system.library.entries.valueIterator();
        while (each.next()) |entry| needs.add(own, renderer, entry.*.definition);
        if (simple) {
            needs.air = false;
            needs.bends = false;
        }
        needs.small = needs.small and needs.sprites;
        needs.make(own, format);
    }
};

/// What a list of effects is drawn with, kind by kind: all of them together are
/// every pipeline the effects have (`d3d12_fxc_pipelines_tests.zig`).
pub const Needs = struct {
    sprites: bool = false,
    lines: bool = false,
    air: bool = false,
    bends: bool = false,
    veils: bool = false,
    /// The scene is drawn smaller than the picture (`effects_small.zig`).
    small: bool = false,
    /// Light bounces (`Environment.bounced_light`): they are lit by its probes.
    bounces: bool = false,

    /// What `definition` needs; its pictures and its models are read at once.
    fn add(self: *Needs, own: *WorldEffects, renderer: *WorldRenderer, definition: *const Definition) void {
        const assets = &renderer.assets;
        for (definition.emitters) |*from| {
            switch (from.draw) {
                .sprite => self.sprites = true,
                .trail => self.lines = true,
                .mesh => {
                    askForModel(assets, from.mesh.slice());
                    askForModel(assets, from.shape.mesh.slice());
                    continue;
                },
            }
            askForModel(assets, from.shape.mesh.slice());
            self.bends = self.bends or from.distort > 0;
            _ = own.pictures.of(assets, from.sprite.slice(), from.normal.slice(), from.sheet.columns, from.sheet.rows);
            // (A trail of dots is drawn as a beam.)
            if (from.draw == .trail) _ = own.pictures.of(assets, "beam", "", 1, 1);
        }
        for (definition.beams) |*part| _ = own.pictures.of(assets, part.sprite.slice(), "", 1, 1);
        for (definition.ribbons) |*part| {
            self.bends = self.bends or part.distort > 0;
            _ = own.pictures.of(assets, part.sprite.slice(), "", 1, 1);
        }
        for (definition.decals) |*part| _ = own.pictures.markOf(assets, part.sprite.slice());
        self.lines = self.lines or definition.beams.len > 0 or definition.ribbons.len > 0;
        self.air = self.air or definition.fluids.len > 0;
        self.veils = self.veils or definition.screens.len > 0;
    }

    /// The model `name` is on its way from now on: a chunk of a wall is not to
    /// be loaded as the wall breaks.
    fn askForModel(assets: *asset_cache.AssetCache, name: []const u8) void {
        if (asset_path.isAssetRef(name)) _ = assets.mesh(asset_path.parseRef(name).path);
    }

    /// Make it, for a picture of `format`.
    pub fn make(self: *const Needs, own: *WorldEffects, format: wgpu.WGPUTextureFormat) void {
        if (self.sprites or self.lines or self.air) own.facing.prepare();
        if (self.sprites) {
            own.simulation.prepare();
            own.drawing.prepareLight(self.bounces);
            _ = own.drawing.pipelineFor(format);
            _ = own.drawing.pipelineFor(effects_half.format);
        }
        if (self.small) {
            _ = own.small.largeFor(&own.drawing, format);
            _ = own.small.smallFor(own.device, format);
        }
        if (self.sprites) _ = own.small.withinFor(own.device, format);
        if (self.sprites or self.air) _ = own.half.pipelineFor(format);
        if (self.lines) _ = own.strips.pipelineFor(format);
        if (self.air) {
            own.airs.prepareLight(self.bounces);
            own.airs.solver.prepare();
            _ = own.airs.pipelineFor(format);
            _ = own.airs.pipelineFor(effects_half.format);
        }
        if (self.bends) own.screen.prepareBend(format);
        if (self.veils) own.screen.prepareVeils(format);
    }
};

test {
    _ = @import("effects_ahead_tests.zig");
}
