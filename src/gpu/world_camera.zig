//! The game camera and what it asks of the frame: `EntityCamera`, the active
//! `Camera` entity (`gameCamera`, and `gameCameraAt` between two fixed steps), and
//! the composite pass's parameters from that camera's `PostProcess` or the
//! project's fallback (`activePostParams`, `activePostParamsWithSettings`). Pure
//! over the World. Re-exported by `world_renderer.zig`.

const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const forward = @import("forward_pipeline.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const fight_camera = @import("../fighting/camera.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const film_lens = @import("../story/film_lens.zig");
const film_stage = @import("../story/film_stage.zig");
const material_file = @import("../assets/material_file.zig");
const post_pipeline_mod = @import("post_pipeline.zig");
const post_effects_mod = @import("post_effects.zig");
const Vec = math.Vec;
const Mat = math.Mat;
const Camera = camera_mod.Camera;

const world_renderer = @import("world_renderer.zig");
const z_near = world_renderer.z_near;
const z_far = world_renderer.z_far;

/// A camera described by an entity's `Transform` + `Camera` component: it looks
/// down its transform's -Z with the transform's +Y up.
pub const EntityCamera = struct {
    pos: Vec,
    forward: Vec,
    up: Vec,
    fov_y: f32,
    near: f32,
    far: f32,
    mode: components.ProjectionMode = .perspective,
    ortho_size: f32 = 10.0,
    /// What a film's camera has besides: how much of its shot any window shows.
    lens: film_lens.Lens = .{},

    /// The view of `camera` placed by `transform`, with presentation-only shake applied.
    pub fn fromTransform(transform: Transform, component: components.CameraComponent) EntityCamera {
        const shake = component.shakeOffset();
        const right = transform.right();
        const up = transform.up();
        const pos = transform.position +
            right * math.splat3(shake[0]) +
            up * math.splat3(shake[1]);
        return .{
            .pos = pos,
            .forward = transform.forward(),
            .up = up,
            .fov_y = math.toRadians(std.math.clamp(component.fov, 1.0, 179.0)),
            .near = @max(component.near, 0.001),
            .far = @max(component.far, component.near + 0.01),
            .mode = component.mode,
            .ortho_size = component.ortho_size,
        };
    }

    /// The view used when a scene has no camera: the editor's default vantage.
    pub fn fallback() EntityCamera {
        return lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0));
    }

    /// A perspective camera at `pos` aimed at `target`.
    pub fn lookingAt(pos: Vec, target: Vec) EntityCamera {
        return .{
            .pos = pos,
            .forward = math.normalize3(target - pos),
            .up = math.vec3_up,
            .fov_y = math.toRadians(55.0),
            .near = z_near,
            .far = z_far,
        };
    }

    pub fn camera(self: *const EntityCamera) Camera {
        return Camera.init(self, &vtable);
    }

    pub fn viewMatrix(self: *const EntityCamera) Mat {
        return math.lookAtRh(self.pos, self.pos + self.forward, self.up);
    }

    pub fn projectionMatrix(self: *const EntityCamera, aspect: f32) Mat {
        const half = self.ortho_size * self.lens.taller(aspect);
        return switch (self.mode) {
            .perspective => math.perspectiveFovRh(self.lens.angleIn(self.fov_y, aspect), aspect, self.near, self.far),
            // ⚠ `orthographicOffCenterRh` takes (left, right, TOP, BOTTOM) —
            // not glOrtho's (left, right, bottom, top). Passing them the other
            // way negates the y scale, and an orthographic scene renders
            // vertically MIRRORED with no error, no warning and nothing on
            // screen that says so (`editor/preview_scene.zig` pins the
            // convention with "the orthographic projection is not mirrored").
            .orthographic => math.orthographicOffCenterRh(-half * aspect, half * aspect, half, -half, self.near, self.far),
        };
    }

    pub fn position(self: *const EntityCamera) Vec {
        return self.pos;
    }

    const vtable = Camera.vtableFor(EntityCamera);
};

/// The entity `gameCamera` would pick: the active `CameraComponent` with the
/// highest priority (lowest id on ties), or null when the scene has none.
/// Shared with `activePostParams`, which needs the entity id itself (not just
/// the `EntityCamera` `gameCamera` resolves it to) to look up that entity's
/// `PostProcess`.
pub fn activeCameraEntity(world: *const World) ?Entity {
    // One rule, shared with the debug draw's frustum (`components/camera.zig`).
    return components.camera_mod.activeEntity(world);
}

/// Whether the scene has a camera of its own (`gameCamera` would not fall
/// back) — what the editor's Play asks before it shows the game's view.
pub fn hasActiveCamera(world: *const World) bool {
    return activeCameraEntity(world) != null;
}

/// The scene's own camera: the active `Camera` entity with the highest priority
/// (lowest id on ties), or `EntityCamera.fallback()` when there is none.
pub fn gameCamera(world: *const World) EntityCamera {
    return gameCameraAt(world, null);
}

/// `gameCamera` as a window host's frame draws it: where the camera stands
/// between the last two fixed steps (`Session.presentation`, docs/RENDERING.md
/// -> "Smooth motion"), so the view moves as evenly as what it looks at. A
/// `FollowCamera` moves the camera inside the step; drawn where the step left
/// it, the whole picture judders even when everything in it is smooth. Null
/// is `gameCamera` exactly.
pub fn gameCameraAt(world: *const World, presentation: ?smooth_motion.Presentation) EntityCamera {
    const entity = activeCameraEntity(world) orelse return EntityCamera.fallback();
    var cam = world.getComponent(entity, components.CameraComponent).?.*;
    // The camera's WORLD transform: a camera parented to the player has to
    // follow it, and this is a free function every host calls outside
    // `render`, so it takes the stateless door rather than the frame pass.
    var transform = smooth_motion.transformOf(world, presentation, entity);
    // As much of the shake as whoever looks has asked for.
    const share = world.viewer.shake;
    if (share != 1) {
        cam.shake_intensity *= share;
        if (fight_camera.shownAt(world, entity, share)) |calmer| transform = calmer;
    }
    const film = film_lens.of(world, entity);
    if (film) |lens| transform = lens.shownAt(transform, share, if (presentation) |between| between.alphaOf(world, entity) else 1);
    var seen = EntityCamera.fromTransform(transform, cam);
    if (film) |lens| {
        seen.lens = lens;
        // A film's zoom is drawn between two steps as its travel is.
        if (presentation) |between| switch (cam.mode) {
            .perspective => seen.fov_y = math.toRadians(std.math.clamp(lens.before + (cam.fov - lens.before) * between.alpha, 1.0, 179.0)),
            .orthographic => seen.ortho_size = lens.before + (cam.ortho_size - lens.before) * between.alpha,
        };
    }
    // An effect near it may shake the picture (docs/EFFECTS.md -> "Shakes").
    return @import("world_effects.zig").shaken(seen, world, presentation);
}

/// The camera whose look the picture has when `camera` is the active one, its
/// `PostProcess` and its colours: that one, or under a film's camera the one the shot is
/// seen through, else the player's own. A film looks like the game it is in.
fn lookOf(world: *const World, camera: ?Entity) ?Entity {
    const active = camera orelse return null;
    const lens = film_lens.of(world, active) orelse return active;
    if (world.hasComponent(active, components.PostProcess)) return active;
    if (world.isAlive(lens.look) and world.hasComponent(lens.look, components.PostProcess)) return lens.look;
    return film_stage.playersCamera(world) orelse active;
}

/// The active camera's `PostProcess`, converted for `post_pipeline.PostPipeline`,
/// or null when there is no active camera, it carries no `PostProcess`, or the
/// component's own `enabled` is false — `render` then takes exactly the path
/// that predates this feature: no HDR intermediate, no extra pass, no cost
/// (docs/RENDERING.md → "Post-processing"). Applies regardless of which
/// `Camera` the caller actually renders with (the editor's fly camera included)
/// — post-processing is a property of the scene's active camera entity, not
/// of the view currently being rendered.
pub fn activePostParams(world: *const World, time: f32) ?post_pipeline_mod.Params {
    return activePostParamsWithSettings(world, time, .{});
}

/// A camera component overrides the whole project fallback, even when disabled.
/// Without a camera component (or an active camera), use the saved defaults. The
/// focus of a film's camera is on top of either.
pub fn activePostParamsWithSettings(world: *const World, time: f32, settings: rendering_settings.Settings) ?post_pipeline_mod.Params {
    return postParamsOf(world, activeCameraEntity(world), time, settings);
}

/// The same when `camera` is the active one.
pub fn postParamsOf(world: *const World, camera: ?Entity, time: f32, settings: rendering_settings.Settings) ?post_pipeline_mod.Params {
    var params = focused(world, camera, postParams(world, lookOf(world, camera), time, settings)) orelse return null;
    params.impact_share = std.math.clamp(finite(world.viewer.flash, 1), 0, 1);
    return params;
}

/// `look` with the focus of a film's camera on top.
fn focused(world: *const World, camera: ?Entity, look: ?post_pipeline_mod.Params) ?post_pipeline_mod.Params {
    const lens = film_lens.of(world, camera orelse return look) orelse return look;
    if (!(lens.blur > 0)) return look;
    // Where nothing else is done to the picture, only the focus is: the defaults
    // are the picture without a post pass.
    var params: post_pipeline_mod.Params = look orelse .{};
    params.depth_of_field = std.math.clamp(finite(lens.blur, 0), 0, 1);
    params.focus_distance = std.math.clamp(finite(lens.focus, 10), 0.05, 10000);
    params.focus_range = lens.depth();
    return params;
}

fn postParams(world: *const World, camera: ?Entity, time: f32, settings: rendering_settings.Settings) ?post_pipeline_mod.Params {
    if (camera) |entity| {
        if (world.getComponent(entity, components.PostProcess)) |post| return cameraPostParams(post, time);
    }
    const defaults = settings.post_process orelse return null;
    const post: components.PostProcess = .{
        .enabled = defaults.enabled,
        .exposure = defaults.exposure,
        .tonemap = switch (defaults.tonemap) {
            .aces => .aces,
            .reinhard => .reinhard,
            .none => .none,
        },
        .bloom = defaults.bloom,
        .bloom_threshold = defaults.bloom_threshold,
        .vignette = defaults.vignette,
        .saturation = defaults.saturation,
        .contrast = defaults.contrast,
        .color_tint = .{ defaults.color_tint[0], defaults.color_tint[1], defaults.color_tint[2], 1 },
        .chromatic_aberration = defaults.chromatic_aberration,
        .film_grain = defaults.film_grain,
        .grain_seed = defaults.grain_seed,
        .fxaa = defaults.fxaa,
        .ssao = defaults.ssao,
        .ssao_radius = defaults.ssao_radius,
        .ssr = defaults.ssr,
        .ssr_distance = defaults.ssr_distance,
        .ssr_thickness = defaults.ssr_thickness,
        .ssr_max_roughness = defaults.ssr_max_roughness,
        .depth_of_field = defaults.depth_of_field,
        .focus_distance = defaults.focus_distance,
        .focus_range = defaults.focus_range,
        .motion_blur = defaults.motion_blur,
        .taa = defaults.taa,
        // The stylized stages an art style writes (docs/RENDERING.md -> "Art
        // styles"); each default is the component's own no-op.
        .edges = defaults.edges,
        .edge_color = .{ defaults.edge_color[0], defaults.edge_color[1], defaults.edge_color[2], 1 },
        .edge_thickness = defaults.edge_thickness,
        .pixelate = defaults.pixelate,
        .posterize = defaults.posterize,
        .dither = defaults.dither,
        .halftone = defaults.halftone,
        .halftone_size = defaults.halftone_size,
        .painterly = defaults.painterly,
        .crt = defaults.crt,
        .crt_curvature = defaults.crt_curvature,
        .god_rays = defaults.god_rays,
        .god_rays_density = defaults.god_rays_density,
    };
    return cameraPostParams(&post, time);
}

fn cameraPostParams(post: *const components.PostProcess, time: f32) ?post_pipeline_mod.Params {
    if (!post.enabled) return null;
    return .{
        // Every number below reaches the shader from scene JSON, which the
        // schema only type-checks — it never range-checks, and JSON has no
        // way to spell NaN but an editor drag, a Lua write or a hand-edited
        // float certainly does. `finite` is the choke point: it turns a NaN
        // or an infinity into the field's own no-op value, and the clamps do
        // the rest. Unbounded values matter as much as NaN here: `exp2(200)`
        // is `inf`, and `inf * 0` in the composite is NaN, which spreads to
        // the whole channel and renders a black (or garbage) frame with no
        // error anywhere.
        .exposure = std.math.clamp(finite(post.exposure, 0.0), min_exposure_ev, max_exposure_ev),
        .tonemap = switch (post.tonemap) {
            .aces => .aces,
            .reinhard => .reinhard,
            .none => .none,
        },
        .bloom = std.math.clamp(finite(post.bloom, 0.0), 0.0, 1.0),
        .bloom_threshold = std.math.clamp(finite(post.bloom_threshold, 1.0), 0.0, max_bloom_threshold),
        .vignette = std.math.clamp(finite(post.vignette, 0.0), 0.0, 1.0),
        .saturation = std.math.clamp(finite(post.saturation, 1.0), 0.0, max_grade_gain),
        .contrast = std.math.clamp(finite(post.contrast, 1.0), 0.0, max_grade_gain),
        .color_tint = .{
            std.math.clamp(finite(post.color_tint[0], 1.0), 0.0, max_grade_gain),
            std.math.clamp(finite(post.color_tint[1], 1.0), 0.0, max_grade_gain),
            std.math.clamp(finite(post.color_tint[2], 1.0), 0.0, max_grade_gain),
        },
        .chromatic_aberration = std.math.clamp(finite(post.chromatic_aberration, 0.0), 0.0, 1.0),
        .film_grain = std.math.clamp(finite(post.film_grain, 0.0), 0.0, 1.0),
        // `time` is the engine's own clock, but `grain_seed` is authored.
        .grain_time = time + std.math.clamp(finite(post.grain_seed, 0.0), -max_grain_seed, max_grain_seed),
        .fxaa = post.fxaa,
        .ssao = std.math.clamp(finite(post.ssao, 0.0), 0.0, 1.0),
        .ssao_radius = std.math.clamp(finite(post.ssao_radius, 0.5), 0.05, 5.0),
        .ssr = std.math.clamp(finite(post.ssr, 0.0), 0.0, 1.0),
        .ssr_distance = std.math.clamp(finite(post.ssr_distance, 30.0), 0.1, 1000.0),
        .ssr_thickness = std.math.clamp(finite(post.ssr_thickness, 0.25), 0.01, 10.0),
        .ssr_max_roughness = std.math.clamp(finite(post.ssr_max_roughness, 0.5), 0.05, 1.0),
        .depth_of_field = std.math.clamp(finite(post.depth_of_field, 0.0), 0.0, 1.0),
        .focus_distance = std.math.clamp(finite(post.focus_distance, 10.0), 0.05, 10000.0),
        .focus_range = std.math.clamp(finite(post.focus_range, 3.0), 0.01, 10000.0),
        .motion_blur = std.math.clamp(finite(post.motion_blur, 0.0), 0.0, 1.0),
        .taa = post.taa,
        // The stylized set (docs/RENDERING.md → "Stylized post"), each
        // sanitised the same way.
        .edges = std.math.clamp(finite(post.edges, 0.0), 0.0, 1.0),
        .edge_color = .{
            std.math.clamp(finite(post.edge_color[0], 0.0), 0.0, max_grade_gain),
            std.math.clamp(finite(post.edge_color[1], 0.0), 0.0, max_grade_gain),
            std.math.clamp(finite(post.edge_color[2], 0.0), 0.0, max_grade_gain),
        },
        .edge_thickness = std.math.clamp(finite(post.edge_thickness, 1.5), 1.0, 4.0),
        .lut_strength = if (post.lut_len > 0) std.math.clamp(finite(post.lut_strength, 1.0), 0.0, 1.0) else 0.0,
        .pixelate = std.math.clamp(finite(post.pixelate, 0.0), 0.0, 64.0),
        .posterize = std.math.clamp(finite(post.posterize, 0.0), 0.0, 32.0),
        .dither = std.math.clamp(finite(post.dither, 0.0), 0.0, 1.0),
        .halftone = std.math.clamp(finite(post.halftone, 0.0), 0.0, 1.0),
        .halftone_size = std.math.clamp(finite(post.halftone_size, 6.0), 2.0, 32.0),
        .painterly = std.math.clamp(finite(post.painterly, 0.0), 0.0, 8.0),
        .crt = std.math.clamp(finite(post.crt, 0.0), 0.0, 1.0),
        .crt_curvature = std.math.clamp(finite(post.crt_curvature, 0.0), 0.0, 1.0),
        .god_rays = std.math.clamp(finite(post.god_rays, 0.0), 0.0, 1.0),
        .god_rays_density = std.math.clamp(finite(post.god_rays_density, 0.9), 0.5, 1.0),
        .speed_lines = std.math.clamp(finite(post.speed_lines, 0.0), 0.0, 1.0),
        .impact = post.impact_frames > 0,
        .impact_style = @backingInt(post.impact_style),
    };
}

/// An upper bound on the styles a frame of `world` can make (docs/RENDERING.md
/// → "Toon shading"): the PBR entry, one per entity with a toon `Material` or
/// a `FaceShading`, and one per `MeshRenderer` wearing a material file (which
/// may be toon). Cheap: a scene with none of them counts to 1.
pub fn styleBound(world: *const World) u32 {
    var count: u32 = 1;
    for (world.entitiesWith(components.MaterialComponent)) |entity| {
        const material = world.getComponent(entity, components.MaterialComponent) orelse continue;
        if (material.isToon()) count += 1;
    }
    count += @intCast(world.entitiesWith(components.FaceShading).len);
    for (world.entitiesWith(components.MeshRenderer)) |entity| {
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (material_file.isMaterialFile(renderer.getMaterial())) count += 1;
    }
    return count;
}

/// The shader belongs to the same camera as the LUT, including a film's borrowed look.
pub fn activeScreen(world: *const World) ?*const components.PostProcess {
    const entity = lookOf(world, activeCameraEntity(world)) orelse return null;
    const post = world.getComponent(entity, components.PostProcess) orelse return null;
    return if (post.enabled and post.shader_len != 0) post else null;
}

/// The active camera's `PostProcess.lut`, or "" (docs/RENDERING.md →
/// "Stylized post"): the project fallback names no LUT.
pub fn activeLutPath(world: *const World) []const u8 {
    const entity = lookOf(world, activeCameraEntity(world)) orelse return "";
    const post = world.getComponent(entity, components.PostProcess) orelse return "";
    return post.getLut();
}

/// Where the first directional light stands on screen, for the god rays: a
/// point far along the light's direction behind everything, projected; null
/// when there is no such light or it is behind the camera.
pub fn sunOnScreen(lights: []const @import("../scene/light/light.zig").GpuLight, camera_pos: Vec, view_proj: Mat) ?post_effects_mod.Sun {
    for (lights) |light| {
        if (light.dir_w != 0) continue;
        const direction = math.normalize3(math.vec3(light.dir_x, light.dir_y, light.dir_z));
        const far_point = camera_pos - direction * math.splat(500.0);
        const clip = zm.mul(math.vec4(far_point[0], far_point[1], far_point[2], 1.0), view_proj);
        if (clip[3] <= 1e-4) return null;
        const ndc_x = clip[0] / clip[3];
        const ndc_y = clip[1] / clip[3];
        const intensity = light.col_w;
        return .{
            .uv = .{ ndc_x * 0.5 + 0.5, 1.0 - (ndc_y * 0.5 + 0.5) },
            .color = .{ light.col_r * intensity, light.col_g * intensity, light.col_b * intensity },
        };
    }
    return null;
}

/// `value`, or `fallback` when it is NaN or infinite.
///
/// ⚠ **A clamp does not sanitise a NaN, it launders it into the WORST value.**
/// `std.math.clamp` on this Zig is `@max(lower, @min(val, upper))`, and
/// `@max`/`@min` return the non-NaN operand — so `clamp(NaN, 0, 1)` is **1**,
/// the upper bound. Every clamped field here would have taken its maximum: a
/// NaN `bloom` became full bloom, a NaN `vignette` a black frame edge, a NaN
/// `chromatic_aberration` maximum fringing. (`@max(x, 0)`, which the old code
/// used for `saturation`/`contrast`, goes the other way and lands on 0 — a
/// fully desaturated frame.) Neither is the field's no-op, which is what this
/// picks; and neither catches an infinity at all.
pub fn finite(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

/// Exposure bounds, in stops. ±32 EV is a factor of 4 billion either way —
/// past any look and comfortably inside `f32` once `exp2` is applied, so the
/// composite can never produce an infinity from this input.
const min_exposure_ev: f32 = -32.0;
const max_exposure_ev: f32 = 32.0;
/// Upper bound on the bloom threshold. Above this nothing in a tone-mapped
/// scene ever crosses it, so it is "bloom off" with extra steps; the cap
/// exists so `luma - threshold` cannot be `inf - inf` (NaN).
const max_bloom_threshold: f32 = 1.0e6;
/// Upper bound on the multiplicative grade fields (`saturation`, `contrast`,
/// each `color_tint` channel). The composite saturates to 0..1 right after
/// them, so anything past a few hundred is already indistinguishable from
/// clipping; the cap only keeps the arithmetic finite.
const max_grade_gain: f32 = 1024.0;
/// Bound on `grain_seed`. It is added to the frame time and then multiplied
/// by 37 inside a `fract` hash, where a huge value loses all its mantissa and
/// freezes the grain into a static pattern.
const max_grain_seed: f32 = 1.0e6;

test {
    _ = @import("world_camera_tests.zig");
    _ = @import("world_camera_render_tests.zig");
}
