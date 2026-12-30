/// Shadow system — the matrices every shadow pass renders with.
///
/// Directional light (the sun): one to four stabilised orthographic cascades
/// (`Light.shadow_cascades`), each fitted to the bounding sphere of a slice of the
/// camera frustum out to `Light.shadow_distance` (`SUN_SHADOW_DISTANCE` by default). A
/// sphere rather than the frustum's own box, because a sphere's radius does not change
/// when the camera turns, so the fitted box keeps its size and the shadow edges do not
/// crawl; its centre is then snapped to whole shadow texels for the same reason. With
/// more than one cascade, each covers the far end of the one before (`cascade_blend`)
/// so the shader can fade across the split (docs/RENDERING.md → "Cascades").
///
/// Local lights: point lights get 6 cubemap faces and spot lights one perspective
/// map in a 2D depth array; a per-frame budget for each (`MAX_SHADOW_CASTING_LIGHTS`,
/// `MAX_SPOT_SHADOWS`), filled by importance, keeps the pass count bounded.
///
/// Everything here is pure math over `GpuLight`s and a camera; `forward_pipeline.zig`
/// turns it into render passes and `pbr.wgsl` samples the results.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const constants = @import("constants.zig");
const light_mod = @import("../scene/light/light.zig");

const Vec = math.Vec;
const Mat = math.Mat;
const GpuLight = light_mod.GpuLight;
pub const LightKind = light_mod.LightKind;

const MAX_SHADOW_CASTING_LIGHTS = constants.MAX_SHADOW_CASTING_LIGHTS;
const MAX_SPOT_SHADOWS = constants.MAX_SPOT_SHADOWS;
const MAX_SUN_CASCADES = constants.MAX_SUN_CASCADES;
const SUN_CASTER_EXTENT = constants.SUN_CASTER_EXTENT;
const POINT_SHADOW_NEAR = constants.POINT_SHADOW_NEAR;
const SPOT_SHADOW_NEAR = constants.SPOT_SHADOW_NEAR;

// ─── The sun's cascade ──────────────────────────────────────────────────────

/// The directional light's shadow map for one frame.
pub const SunShadow = struct {
    /// World to light clip space. Depth lands in [0, 1] (WebGPU convention).
    view_proj: Mat,
    /// Side of one shadow texel in world metres — the shader's normal-offset unit.
    texel_world: f32,
    /// far minus near of the orthographic box, in metres. Turns a world-space bias
    /// into the NDC depth units `textureSampleCompare` works in.
    depth_range: f32,
    /// Side of the whole map in world metres (the box's width) — turns a
    /// world-space penumbra into a fraction of the map.
    window_world: f32 = 1.0,
    /// What it was made from: the light's own frame, the middle of the window
    /// in whole texels of it, half its side, and where its depth begins and ends.
    view: Mat = zm.identity(),
    grid: [2]f32 = .{ 0, 0 },
    radius: f32 = 0,
    near: f32 = 0,
    far: f32 = 0,
    direction: Vec = math.vec3(0, -1, 0),
    /// The middle of what it is fitted around.
    center: Vec = math.vec3(0, 0, 0),
    /// How far along the light its eye stands, from the world's origin.
    along: f32 = 0,

    /// The same map `across` and `up` whole windows further.
    pub fn neighbour(self: *const SunShadow, across: i32, up: i32) Mat {
        if (across == 0 and up == 0) return self.view_proj;
        return zm.mul(self.view, sunWindow(self.grid, self.texel_world, self.radius, self.near, self.far, across, up));
    }

    /// The same map, its window moved by whole texels.
    pub fn slid(self: *const SunShadow, grid: [2]f32) SunShadow {
        var out = self.*;
        if (grid[0] == self.grid[0] and grid[1] == self.grid[1]) return out;
        out.grid = grid;
        out.view_proj = zm.mul(self.view, sunWindow(grid, self.texel_world, self.radius, self.near, self.far, 0, 0));
        return out;
    }

    /// The texel of the light's plane the middle of a window around `center` is.
    pub fn texelOf(self: *const SunShadow, center: Vec) [2]f32 {
        const place = zm.mul(math.vec4(center[0], center[1], center[2], 1.0), self.view);
        return gridAt(place, self.texel_world);
    }

    /// A cascade that shadows nothing (used when the scene has no directional light).
    pub fn none() SunShadow {
        return .{ .view_proj = zm.identity(), .texel_world = 1.0, .depth_range = 1.0 };
    }
};

/// How the scene's sun wants its shadow cut up, from its `Light` component
/// (docs/RENDERING.md → "Cascades"). The defaults are the single map every
/// scene had before cascades existed.
pub const SunSettings = struct {
    /// 1..`MAX_SUN_CASCADES` (clamped).
    cascades: u32 = 1,
    /// How far the shadow reaches, in metres.
    distance: f32 = constants.SUN_SHADOW_DISTANCE,
    /// The fraction of each cascade, at its far end, that fades into the next.
    blend: f32 = 0.1,
    /// The sun's angular diameter in degrees for contact-hardening shadows
    /// (docs/RENDERING.md → "Soft shadows"); 0 = the fixed tent filter.
    softness: f32 = 0,
    /// Whether a shadow meets what throws it (`shaders/sun_meets.wgsl`; the
    /// lamps' too), or is found with 1.0's bias.
    meets: bool = true,

    /// The settings with every value a file could hold made usable.
    pub fn sanitized(self: SunSettings) SunSettings {
        return .{
            .cascades = std.math.clamp(self.cascades, 1, MAX_SUN_CASCADES),
            .distance = if (std.math.isFinite(self.distance)) std.math.clamp(self.distance, 1.0, 100_000.0) else constants.SUN_SHADOW_DISTANCE,
            .blend = if (std.math.isFinite(self.blend)) std.math.clamp(self.blend, 0.0, 0.5) else 0.1,
            .softness = if (std.math.isFinite(self.softness)) std.math.clamp(self.softness, 0.0, 10.0) else 0,
            .meets = self.meets,
        };
    }

    /// The widest sun, in degrees, whose shadow meets what throws it in every map, and the widest that does in all but the smallest
    /// (`low`'s). A wider one's filter reaches round walls that a coarse map draws too thin.
    pub const widest_in_every_map = 1.4;
    pub const widest_in_most_maps = 3.0;

    /// Whether the sun's shadow too meets what throws it, in maps of `map_size` texels a side, or keeps 1.0's bias.
    pub fn sunMeets(self: SunSettings, map_size: u32) bool {
        const settings = self.sanitized();
        // A hair more, so that a sun of just that width is on this side however its number was come by.
        const fine = settings.cascades >= 3 and map_size >= constants.CSM_CASCADE_SIZE;
        const widest: f32 = if (2 * map_size >= constants.CSM_CASCADE_SIZE) widest_in_most_maps else widest_in_every_map;
        return settings.meets and (fine or settings.softness <= widest + 0.001);
    }

    /// How wide the filter gets with every metre the light travels past a caster, from its middle to its rim: half of the
    /// penumbra, `tan(diameter / 2)`, or 0 without softness. 1.0 took the whole penumbra for that half, so an edge was twice
    /// as wide as the sun makes it, and a project from then keeps it.
    pub fn penumbraPerMetre(self: SunSettings) f32 {
        if (self.softness <= 0) return 0;
        const half = @tan(std.math.degreesToRadians(self.softness) * 0.5);
        return if (self.meets) half else 2.0 * half;
    }
};

/// The camera the cascade is fitted around. `view_proj` and its inverse come from the
/// renderer, which already builds both.
pub const CameraView = struct {
    position: Vec,
    forward: Vec,
    view_proj: Mat,
    inv_view_proj: Mat,
};

/// A ball that contains a slice of the camera frustum.
pub const BoundingSphere = struct {
    center: Vec,
    radius: f32,
};

/// The direction the view matrix looks along.
///
/// `zm.lookToRh` stores the negated forward axis in the third column of the rotation
/// part, which in zmath's row-major memory is `(m[0][2], m[1][2], m[2][2])`.
pub fn viewForward(view: Mat) Vec {
    return math.normalize3(math.vec3(-view[0][2], -view[1][2], -view[2][2]));
}

/// The NDC depth a point `distance` metres straight ahead of the camera projects to,
/// clamped into the visible range. Works for any projection because it asks the
/// camera's own matrix instead of assuming near and far.
pub fn splitDepthNdc(camera: CameraView, distance: f32) f32 {
    const probe = camera.position + math.normalize3(camera.forward) * math.splat3(distance);
    const clip = zm.mul(math.vec4(probe[0], probe[1], probe[2], 1.0), camera.view_proj);
    if (@abs(clip[3]) < 1e-6) return 1.0;
    return std.math.clamp(clip[2] / clip[3], 0.001, 1.0);
}

/// The ball around the frustum slice between the near plane and `ndc_far`.
///
/// The radius depends only on the projection's shape, so it is constant while the
/// camera merely moves or turns — which is what keeps the fitted cascade stable.
pub fn frustumSphere(inv_view_proj: Mat, ndc_far: f32) BoundingSphere {
    return frustumSliceSphere(inv_view_proj, 0.0, ndc_far);
}

/// The ball around the frustum slice between NDC depths `ndc_near` and `ndc_far`
/// (one cascade's share of the view).
pub fn frustumSliceSphere(inv_view_proj: Mat, ndc_near: f32, ndc_far: f32) BoundingSphere {
    var corners: [8]Vec = undefined;
    var index: usize = 0;
    for ([2]f32{ ndc_near, ndc_far }) |depth| {
        for ([2]f32{ -1, 1 }) |ndc_y| {
            for ([2]f32{ -1, 1 }) |ndc_x| {
                const homogeneous = zm.mul(math.vec4(ndc_x, ndc_y, depth, 1.0), inv_view_proj);
                const inv_w = 1.0 / homogeneous[3];
                corners[index] = math.vec4(
                    homogeneous[0] * inv_w,
                    homogeneous[1] * inv_w,
                    homogeneous[2] * inv_w,
                    1.0,
                );
                index += 1;
            }
        }
    }

    var center = math.vec3(0, 0, 0);
    for (corners) |corner| center = center + math.vec3(corner[0], corner[1], corner[2]);
    center = center / math.splat3(8.0);

    var radius: f32 = 0.0;
    for (corners) |corner| {
        const offset = math.vec3(corner[0], corner[1], corner[2]) - center;
        radius = @max(radius, math.length3(offset)[0]);
    }
    return .{ .center = math.vec4(center[0], center[1], center[2], 1.0), .radius = radius };
}

/// Fit the sun's orthographic cascade to `sphere`.
///
/// The light is placed `radius + SUN_CASTER_EXTENT` back along its own direction, so a
/// caster standing up to `SUN_CASTER_EXTENT` metres above the shadowed volume still
/// renders into the map. The projection window is snapped to whole texels.
pub fn buildSunShadow(light_dir: Vec, sphere: BoundingSphere, map_size: u32) SunShadow {
    return buildSunShadowWith(light_dir, sphere, map_size, 0);
}

/// `buildSunShadow` with `slack` metres more in front of it and behind it: a map
/// that is kept while its camera moves along the light (`gpu/shadow_keep.zig`).
pub fn buildSunShadowWith(light_dir: Vec, sphere: BoundingSphere, map_size: u32, slack: f32) SunShadow {
    const radius = @max(sphere.radius, 0.5);
    const direction = math.normalize3(light_dir);
    // A light pointing (almost) straight down needs a different up vector or the
    // look-at basis is degenerate.
    const up = if (@abs(direction[1]) > 0.99) math.vec3(0, 0, 1) else math.vec3(0, 1, 0);

    const texels: f32 = @floatFromInt(@max(map_size, 1));
    const texel_world = 2.0 * radius / texels;

    const back = radius + SUN_CASTER_EXTENT + slack;
    const eye = sphere.center - direction * math.splat3(back);
    var view = zm.lookToRh(
        math.vec4(eye[0], eye[1], eye[2], 1.0),
        math.vec4(direction[0], direction[1], direction[2], 0.0),
        math.vec4(up[0], up[1], up[2], 0.0),
    );

    // Snap the projection window to the texel grid in light space: without it a
    // sub-texel camera move shifts every shadow edge by a fraction of a texel and the
    // whole image shimmers.
    // Keep the light's XY basis anchored to the world. A view translated to the
    // sphere makes its centre always zero, so snapping that centre did nothing.
    // Z still follows the sphere to preserve the existing caster depth range.
    view[3][0] = 0;
    view[3][1] = 0;
    const center_ls = zm.mul(math.vec4(sphere.center[0], sphere.center[1], sphere.center[2], 1.0), view);
    const grid = gridAt(center_ls, texel_world);

    // Right-handed light space looks down its own -Z, so near and far are positive
    // distances in front of the eye. Feeding the raw (negative) view-space z bounds
    // here pushes every caster past the depth clip and the map stays empty.
    const near: f32 = 0.05;
    const far = back + radius + slack;
    return .{
        .view_proj = zm.mul(view, sunWindow(grid, texel_world, radius, near, far, 0, 0)),
        .texel_world = texel_world,
        .depth_range = far - near,
        .window_world = 2.0 * radius,
        .view = view,
        .grid = grid,
        .radius = radius,
        .near = near,
        .far = far,
        .direction = direction,
        .center = sphere.center,
        .along = math.dot3(eye, direction)[0],
    };
}

/// The texel of the light's plane next to `place`, every second one alone: a map
/// of the same window with half as many texels (the undercoats' in
/// `ForwardPipeline.CoatMaps`) has its own on the same places too, wherever the
/// window is. ⚠ With an odd texel here they lie half a texel off, and a shadow on
/// fur took another shape when the camera went away and came back.
fn gridAt(place: Vec, texel_world: f32) [2]f32 {
    return .{ 2 * @round(place[0] / (2 * texel_world)), 2 * @round(place[1] / (2 * texel_world)) };
}

/// The projection of the window whose middle is the texel `grid` of the light's
/// plane, `across` and `up` whole windows from there.
fn sunWindow(grid: [2]f32, texel_world: f32, radius: f32, near: f32, far: f32, across: i32, up: i32) Mat {
    const snapped_x = grid[0] * texel_world + 2.0 * radius * @as(f32, @floatFromInt(across));
    const snapped_y = grid[1] * texel_world + 2.0 * radius * @as(f32, @floatFromInt(up));
    return math.orthographicOffCenterRh(
        snapped_x - radius,
        snapped_x + radius,
        snapped_y + radius, // top
        snapped_y - radius, // bottom
        near,
        far,
    );
}

/// Where each cascade ends, in metres ahead of the camera: the "practical"
/// split, halfway between an even split and a logarithmic one, so the near
/// cascade is small (sharp) without starving the far ones. The last is always
/// `distance`; entries past `count` are `distance` too.
pub fn cascadeSplits(near: f32, distance: f32, count: u32) [MAX_SUN_CASCADES]f32 {
    var splits: [MAX_SUN_CASCADES]f32 = @splat(distance);
    const start = std.math.clamp(near, 0.05, distance * 0.5);
    const cascades: f32 = @floatFromInt(@max(count, 1));
    for (0..@max(count, 1) - 1) |index| {
        const fraction = @as(f32, @floatFromInt(index + 1)) / cascades;
        const even = start + (distance - start) * fraction;
        const logarithmic = start * std.math.pow(f32, distance / start, fraction);
        splits[index] = 0.5 * even + 0.5 * logarithmic;
    }
    return splits;
}

/// How far ahead of the camera its near plane is.
fn nearDistance(camera: CameraView) f32 {
    const homogeneous = zm.mul(math.vec4(0, 0, 0, 1), camera.inv_view_proj);
    if (@abs(homogeneous[3]) < 1e-9) return 0.1;
    const point = math.vec3(homogeneous[0] / homogeneous[3], homogeneous[1] / homogeneous[3], homogeneous[2] / homogeneous[3]);
    return @max(math.dot3(point - camera.position, math.normalize3(camera.forward))[0], 0.0);
}

// ─── Point light cubemaps ───────────────────────────────────────────────────

/// 6 cubemap face directions (+X, -X, +Y, -Y, +Z, -Z).
pub const CubeFace = enum(u32) {
    pos_x = 0,
    neg_x = 1,
    pos_y = 2,
    neg_y = 3,
    pos_z = 4,
    neg_z = 5,
};

/// Shadow data for a single local light.
pub const LocalShadowData = struct {
    /// Index into the GpuLight array.
    light_index: u32,
    /// One view-projection per cubemap face.
    face_view_projs: [6]Mat,
    /// How many of those faces the pipeline must render.
    face_count: u32,
    /// Distance from camera (for priority sorting).
    camera_distance: f32,
    /// Light range (the cubemap's far plane).
    range: f32,
};

/// One spot light's shadow map for one frame: a single perspective projection
/// down the cone (docs/RENDERING.md → "Spot lights").
pub const SpotShadowData = struct {
    /// Index into the GpuLight array.
    light_index: u32,
    /// World to the spot's clip space; depth in [0, 1].
    view_proj: Mat,
    /// Near and far of the projection, in metres (far = the light's range).
    near: f32,
    far: f32,
    /// `tan` of half the projection's field of view — with the map size, how
    /// wide one texel is at a given distance (the shader's normal-offset unit).
    tan_half_fov: f32,
    /// The light's radius in metres for contact-hardening shadows
    /// (`Light.shadow_softness`, carried in `GpuLight.param_w`); 0 = hard.
    radius: f32 = 0,
};

/// Complete shadow frame data — everything needed to render all shadow passes.
pub const ShadowFrameData = struct {
    /// The sun's cascade (meaningless unless `has_directional`).
    sun: SunShadow,
    /// Local shadow-casting lights (sorted by priority, capped at MAX).
    local_shadows: [MAX_SHADOW_CASTING_LIGHTS]LocalShadowData,
    /// How many local lights actually cast shadows this frame.
    local_shadow_count: u32,
    /// Whether a shadow-casting directional light exists (`sun` valid).
    has_directional: bool,
    /// Spot lights with a shadow map this frame (sorted by priority).
    spot_shadows: [MAX_SPOT_SHADOWS]SpotShadowData = undefined,
    /// How many of `spot_shadows` are valid.
    spot_shadow_count: u32 = 0,
    /// Every cascade of the sun, near first; `cascades[0]` is `sun`.
    cascades: [MAX_SUN_CASCADES]SunShadow = @splat(SunShadow.none()),
    /// Where in its layer each cascade's first corner is, as a part of the
    /// layer: a kept map goes round (`gpu/shadow_keep.zig`).
    cascade_offsets: [MAX_SUN_CASCADES][2]f32 = @splat(.{ 0, 0 }),
    /// How many of `cascades` the sun uses (1 unless `SunSettings.cascades`).
    cascade_count: u32 = 1,
    /// Where each cascade ends, metres ahead of the camera (`cascadeSplits`).
    cascade_splits: [MAX_SUN_CASCADES]f32 = @splat(0),
    /// The blend band as a fraction of each cascade (`SunSettings.blend`).
    cascade_blend: f32 = 0,
    /// The camera's forward axis: view depth is `dot(p - camera, forward)`.
    camera_forward: Vec = math.vec3(0, 0, -1),
    /// Half of the sun's penumbra per metre (`SunSettings.penumbraPerMetre`); 0 = hard.
    sun_penumbra: f32 = 0,
    /// `SunSettings.meets`, for the lamps too.
    meets: bool = false,
    /// And the sun's own (`SunSettings.sunMeets`).
    sun_meets: bool = false,
    /// The additional depth below the high casters, when the shadow pass draws it.
    under: ?Under = null,

    pub const Under = struct {
        // Height bands stay in their own quadrant as the camera moves. The
        // actual shadow projection snaps to texels, the fade follows the eye.
        matrices: [4]Mat,
        fade: [4][4]f32,
    };

    /// Reserve the layer for as long as these shadow settings need it. At
    /// sunset the projection can go away without evicting the lamps beside it.
    pub fn needsUnder(self: *const ShadowFrameData, side: u32) bool {
        return self.has_directional and self.sun_meets and self.sun_penumbra > 0 and side > constants.SPOT_SHADOW_SIZE;
    }

    /// Four overlapping height bands share one page. A receiver chooses a band
    /// in world space, independent of the eye. Clipping discards overhead
    /// casters in each band. The same projection works for every cascade.
    pub fn underProjection(self: *const ShadowFrameData, eye: Vec, side: u32) ?Under {
        const tilt = self.camera_forward[1];
        const middle = eye[1] + 8 * tilt;
        if (!self.needsUnder(side) or self.sun.direction[1] >= -0.05 or !std.math.isFinite(middle)) return null;
        var result: Under = undefined;
        const base = @floor(middle / 5);
        for (0..4) |tile| {
            // Choose the copy of this band nearest the middle of the view.
            const band = base - 1 + @mod(@as(f32, @floatFromInt(tile)) - (base - 1), 4);
            const height = band * 5;
            // Follow the intersection with the view axis. Draw the centre
            // a third of the way back toward six metres at shallow angles.
            // Ease that preference on steep views and keep the result
            // finite even when the view is parallel to the floor.
            const preference = std.math.clamp(0.5 * tilt * tilt, 0.025, 0.08);
            const ahead = std.math.clamp(((height - eye[1]) * tilt + 6 * preference) / (tilt * tilt + preference), 4, 16);
            const focus = eye + self.camera_forward * math.splat3(ahead);
            // Project onto the horizontal plane through the centre of this band.
            // A small turn of the sun then moves a post's footprint only by
            // its height times the change in slope, anywhere in the world.
            const ray = self.sun.direction;
            var matrix = zm.identity();
            var fade: [4]f32 = .{ 0, 0, std.math.clamp((10 - @abs(middle - height)) / 2.5, 0, 1), 0 };
            inline for (.{ 0, 2 }, 0..) |component, axis| {
                const scale: f32 = if (axis == 0) 0.25 else -0.25;
                const slope = ray[component] / ray[1];
                matrix[0][axis] = 0;
                matrix[2][axis] = 0;
                matrix[component][axis] = scale;
                matrix[1][axis] = -scale * slope;
                const center = (focus[component] - (focus[1] - height) * slope) * scale;
                const snapped = @round(center * 16) / 16;
                matrix[3][axis] = height * slope * scale - snapped;
                fade[axis] = snapped - center;
            }
            matrix[0][2] = 0;
            matrix[1][2] = -1.0 / 8.0;
            matrix[2][2] = 0;
            matrix[3][2] = (height + 3.5) / 8.0;
            result.matrices[tile] = matrix;
            result.fade[tile] = fade;
        }
        return result;
    }
};

/// Cubemap face view directions and up vectors.
const CUBE_FACE_DIRS = [6]struct { dir: Vec, up: Vec }{
    .{ .dir = math.vec3(1, 0, 0), .up = math.vec3(0, -1, 0) }, // +X
    .{ .dir = math.vec3(-1, 0, 0), .up = math.vec3(0, -1, 0) }, // -X
    .{ .dir = math.vec3(0, 1, 0), .up = math.vec3(0, 0, 1) }, // +Y
    .{ .dir = math.vec3(0, -1, 0), .up = math.vec3(0, 0, -1) }, // -Y
    .{ .dir = math.vec3(0, 0, 1), .up = math.vec3(0, -1, 0) }, // +Z
    .{ .dir = math.vec3(0, 0, -1), .up = math.vec3(0, -1, 0) }, // -Z
};

/// Build 6 view-projection matrices for a point light's cubemap shadow.
/// `pbr.wgsl` rebuilds the same depth encoding from `POINT_SHADOW_NEAR` and the range.
///
/// ⚠ The face table (up = -Y on the side faces) is the OpenGL recipe, and it
/// only works there because a GL framebuffer is stored bottom-up. WebGPU draws
/// NDC +Y into row 0 — the row its cube sampler reads for the face's `t = 0` —
/// so the projection flips Y, or every face comes out upside down and a floor
/// fragment is compared against the depth of whatever hangs ABOVE the light
/// (no point-light shadow ever showed until this was measured on a device).
pub fn buildPointLightMatrices(position: Vec, range: f32) [6]Mat {
    var projection = zm.perspectiveFovRh(std.math.pi / 2.0, 1.0, POINT_SHADOW_NEAR, @max(range, 0.2));
    for (0..4) |row| projection[row][1] = -projection[row][1];

    var matrices: [6]Mat = undefined;
    for (CUBE_FACE_DIRS, 0..) |face, index| {
        const target = position + face.dir;
        const view = zm.lookAtRh(
            math.vec4(position[0], position[1], position[2], 1.0),
            math.vec4(target[0], target[1], target[2], 1.0),
            math.vec4(face.up[0], face.up[1], face.up[2], 0.0),
        );
        matrices[index] = zm.mul(view, projection);
    }

    return matrices;
}

/// The widest cone a spot shadow covers, in radians of HALF angle: past ~80°
/// a single perspective projection wastes nearly all its texels on the edge.
const max_spot_half_angle: f32 = std.math.degreesToRadians(80.0);

/// A spot light's shadow projection: from `position` down `direction`, wide
/// enough for the outer cone (`outer_cos` is its cosine, as `GpuLight.param_y`
/// carries it) plus a texel of margin so the cone's own edge is inside the map,
/// out to `range`.
pub fn buildSpotShadow(position: Vec, direction: Vec, outer_cos: f32, range: f32, map_size: u32) SpotShadowData {
    const forward = math.normalize3(direction);
    const up = if (@abs(forward[1]) > 0.99) math.vec3(0, 0, 1) else math.vec3(0, 1, 0);
    const half_angle = std.math.clamp(std.math.acos(std.math.clamp(outer_cos, -1.0, 1.0)), 0.01, max_spot_half_angle);
    const texels: f32 = @floatFromInt(@max(map_size, 1));
    // One texel of margin on each side of the cone.
    const tan_half = @tan(half_angle) * (texels + 2.0) / texels;
    const far = @max(range, SPOT_SHADOW_NEAR + 0.1);
    const view = zm.lookToRh(
        math.vec4(position[0], position[1], position[2], 1.0),
        math.vec4(forward[0], forward[1], forward[2], 0.0),
        math.vec4(up[0], up[1], up[2], 0.0),
    );
    const projection = zm.perspectiveFovRh(2.0 * std.math.atan(tan_half), 1.0, SPOT_SHADOW_NEAR, far);
    return .{
        .light_index = 0,
        .view_proj = zm.mul(view, projection),
        .near = SPOT_SHADOW_NEAR,
        .far = far,
        .tan_half_fov = tan_half,
    };
}

/// The NDC depth a point-light cubemap holds for a fragment `axis_distance` metres
/// along the face's own forward axis. Mirrors `point_shadow_depth` in `pbr.wgsl`.
pub fn pointShadowDepth(axis_distance: f32, range: f32) f32 {
    const far = @max(range, 0.2);
    if (axis_distance <= POINT_SHADOW_NEAR) return 0.0;
    return far * (axis_distance - POINT_SHADOW_NEAR) / (axis_distance * (far - POINT_SHADOW_NEAR));
}

// ─── Shadow Budget / Priority System ────────────────────────────────────────

/// Compute shadow importance for a local light.
/// Higher = more important = gets a shadow map.
/// Factors: distance to camera (inverse square), intensity, range.
pub fn shadowImportance(light: GpuLight, camera_pos: Vec) f32 {
    const light_pos = math.vec3(light.pos_x, light.pos_y, light.pos_z);
    const diff = camera_pos - light_pos;
    const dist_sq = diff[0] * diff[0] + diff[1] * diff[1] + diff[2] * diff[2];
    const intensity = light.col_w;
    const range = light.pos_w;

    // Importance: intensity * range^2 / distance^2
    // Lights that are close, bright, and large get priority
    return intensity * range * range / (dist_sq + 1.0);
}

/// Whether a light asks for a shadow map. `param_z` carries `Light.cast_shadows`
/// (1 = yes), so a light built without that field never casts.
pub fn castsShadows(light: GpuLight) bool {
    return light.param_z >= 0.5;
}

/// Build the complete shadow frame data for the current scene.
///
/// `shadow_distance` is how far the sun's cascade reaches (metres) and `map_size` its
/// resolution; both come from `constants.zig` unless a caller overrides them. One
/// cascade — `buildShadowFrameWith` takes the sun's whole `SunSettings`.
pub fn buildShadowFrame(
    gpu_lights: []const GpuLight,
    camera: CameraView,
    shadow_distance: f32,
    map_size: u32,
) ShadowFrameData {
    return buildShadowFrameWith(gpu_lights, camera, .{ .distance = shadow_distance }, map_size);
}

/// `buildShadowFrame` with the sun's cascades, reach and blend band from its
/// `Light` (`SunSettings`). One cascade computes exactly what it always did.
pub fn buildShadowFrameWith(
    gpu_lights: []const GpuLight,
    camera: CameraView,
    sun_settings: SunSettings,
    map_size: u32,
) ShadowFrameData {
    var frame = ShadowFrameData{
        .sun = SunShadow.none(),
        .local_shadows = undefined,
        .local_shadow_count = 0,
        .has_directional = false,
        .meets = sun_settings.meets,
        .sun_meets = sun_settings.sunMeets(map_size),
    };
    var settings = sun_settings.sanitized();
    // One cascade has nothing to blend into.
    if (settings.cascades == 1) settings.blend = 0;

    var candidates: [64]struct { index: u32, importance: f32 } = undefined;
    var candidate_count: u32 = 0;
    var spot_candidates: [64]struct { index: u32, importance: f32 } = undefined;
    var spot_candidate_count: u32 = 0;

    const ndc_far = splitDepthNdc(camera, settings.distance);
    const sphere = frustumSphere(camera.inv_view_proj, ndc_far);

    for (gpu_lights, 0..) |light, index| {
        if (!castsShadows(light)) continue;
        const kind: u32 = @intFromFloat(light.dir_w);

        if (kind == @backingInt(LightKind.directional)) {
            // The first shadow-casting sun wins; a scene with two is already ambiguous.
            if (frame.has_directional) continue;
            const direction = math.vec3(light.dir_x, light.dir_y, light.dir_z);
            frame.sun = buildSunShadow(direction, sphere, map_size);
            frame.has_directional = true;
            frame.cascades[0] = frame.sun;
            frame.cascade_count = settings.cascades;
            frame.cascade_blend = settings.blend;
            frame.sun_penumbra = settings.penumbraPerMetre();
            frame.camera_forward = math.normalize3(camera.forward);
            frame.cascade_splits = @splat(settings.distance);
            if (settings.cascades > 1) {
                // Cascade i covers from where cascade i-1's blend band starts to
                // its own split, so the shader always has both across the band.
                const splits = cascadeSplits(nearDistance(camera), settings.distance, settings.cascades);
                frame.cascade_splits = splits;
                var previous_end = nearDistance(camera);
                var start_ndc: f32 = 0.0;
                for (0..settings.cascades) |cascade| {
                    const end = splits[cascade];
                    const slice = frustumSliceSphere(camera.inv_view_proj, start_ndc, splitDepthNdc(camera, end));
                    frame.cascades[cascade] = buildSunShadow(direction, slice, map_size);
                    const band = settings.blend * (end - previous_end);
                    start_ndc = if (settings.blend > 0) splitDepthNdc(camera, end - band) else splitDepthNdc(camera, end);
                    previous_end = end;
                }
                frame.sun = frame.cascades[0];
            }
        } else if (kind == @backingInt(LightKind.point) and candidate_count < candidates.len) {
            candidates[candidate_count] = .{
                .index = @intCast(index),
                .importance = shadowImportance(light, camera.position),
            };
            candidate_count += 1;
        } else if (kind == @backingInt(LightKind.spot) and spot_candidate_count < spot_candidates.len) {
            spot_candidates[spot_candidate_count] = .{
                .index = @intCast(index),
                .importance = shadowImportance(light, camera.position),
            };
            spot_candidate_count += 1;
        }
    }

    // Spots: the most important first, stable on ties (a scene's order).
    std.mem.sort(@TypeOf(spot_candidates[0]), spot_candidates[0..spot_candidate_count], {}, struct {
        fn moreImportant(_: void, left: @TypeOf(spot_candidates[0]), right: @TypeOf(spot_candidates[0])) bool {
            return left.importance > right.importance;
        }
    }.moreImportant);
    const spot_count = @min(spot_candidate_count, MAX_SPOT_SHADOWS);
    for (0..spot_count) |slot| {
        const light = gpu_lights[spot_candidates[slot].index];
        var spot = buildSpotShadow(
            math.vec3(light.pos_x, light.pos_y, light.pos_z),
            math.vec3(light.dir_x, light.dir_y, light.dir_z),
            light.param_y,
            light.pos_w,
            constants.SPOT_SHADOW_SIZE,
        );
        spot.light_index = spot_candidates[slot].index;
        spot.radius = if (std.math.isFinite(light.param_w)) std.math.clamp(light.param_w, 0, 10) else 0;
        frame.spot_shadows[slot] = spot;
    }
    frame.spot_shadow_count = spot_count;

    // Sort candidates by importance (descending) — selection sort for small N
    for (0..candidate_count) |i| {
        var best = i;
        for (i + 1..candidate_count) |j| {
            if (candidates[j].importance > candidates[best].importance) {
                best = j;
            }
        }
        if (best != i) {
            const tmp = candidates[i];
            candidates[i] = candidates[best];
            candidates[best] = tmp;
        }
    }

    // Take top N lights for shadow casting
    const shadow_count = @min(candidate_count, MAX_SHADOW_CASTING_LIGHTS);
    for (0..shadow_count) |i| {
        const light_idx = candidates[i].index;
        const light = gpu_lights[light_idx];
        const position = math.vec3(light.pos_x, light.pos_y, light.pos_z);
        const range = light.pos_w;

        const cam_diff = camera.position - position;
        frame.local_shadows[i] = .{
            .light_index = light_idx,
            .face_view_projs = buildPointLightMatrices(position, range),
            .face_count = 6,
            .camera_distance = math.length3(cam_diff)[0],
            .range = range,
        };
    }
    frame.local_shadow_count = shadow_count;

    return frame;
}

// ─── GPU Upload Types ───────────────────────────────────────────────────────

/// Shadow data uploaded to GPU for the fragment shader. Matches `ShadowData` in
/// `shaders/scene_uniforms.wgsl` byte for byte.
pub const GpuShadowData = extern struct {
    /// The sun's world to light-clip matrix (zmath memory order, see `math.matToColMajor`).
    sun_view_proj: [4][4]f32,
    /// Side of one shadow texel in world metres.
    sun_texel_world: f32,
    /// far minus near of the sun's orthographic box, in metres.
    sun_depth_range: f32,
    /// 1 when the sun's map holds this frame's depth, 0 when nothing casts.
    sun_enabled: u32,
    /// Number of local shadow-casting lights.
    local_shadow_count: u32,
    /// Per-light shadow index (which light in the lights[] array has shadow index i).
    /// Shader reads: shadow_data.light_indices[i] then lights[that_index] casts shadows.
    light_indices: [MAX_SHADOW_CASTING_LIGHTS]u32,
    /// Spot lights with a map this frame (docs/RENDERING.md → "Spot lights").
    spot_count: u32,
    /// How many layers of the sun's map hold a cascade (1..4).
    cascade_count: u32,
    /// The blend band as a fraction of each cascade.
    cascade_blend: f32,
    /// Half of the sun's penumbra per metre of light travel past a caster; 0 = the
    /// fixed filter (docs/RENDERING.md → "Soft shadows").
    sun_penumbra: f32,
    /// Which light in the lights[] array owns spot map i.
    spot_indices: [MAX_SPOT_SHADOWS]u32,
    /// World to spot-clip for each spot map (zmath memory order).
    spot_view_proj: [MAX_SPOT_SHADOWS][4][4]f32,
    /// Per spot map: .x the light's radius (0 = hard), .y near, .z far, .w tan(half fov).
    spot_params: [MAX_SPOT_SHADOWS][4]f32,
    /// Where each cascade ends, metres ahead of the camera.
    cascade_splits: [4]f32,
    /// .xyz the camera's forward axis (view depth = dot(p - camera, forward)),
    /// .w `soft_filter_taps`.
    camera_forward: [4]f32,
    /// World to light-clip, one per cascade (index 0 repeats `sun_view_proj`).
    cascade_view_proj: [MAX_SUN_CASCADES][4][4]f32,
    /// Per cascade: .x texel_world, .y depth_range, .z window_world,
    /// .w where its blocks begin (`SunBlocks.firstOf`), written as it is uploaded.
    cascade_params: [MAX_SUN_CASCADES][4]f32,
    /// Per cascade: .xy where in its layer its first corner is (it goes round).
    cascade_offsets: [MAX_SUN_CASCADES][4]f32,
    /// The clipped map, or zero when absent.
    under_view_proj: [4][4][4]f32,
    under_fade: [4][4]f32,

    comptime {
        // WGSL uniform structs are rounded up to 16 bytes; the Zig side must agree.
        std.debug.assert(@sizeOf(GpuShadowData) % 16 == 0);
        std.debug.assert(@offsetOf(GpuShadowData, "light_indices") % 16 == 0);
        std.debug.assert(@offsetOf(GpuShadowData, "spot_indices") % 16 == 0);
        std.debug.assert(@offsetOf(GpuShadowData, "spot_view_proj") % 16 == 0);
        std.debug.assert(@offsetOf(GpuShadowData, "cascade_view_proj") % 16 == 0);
        std.debug.assert(MAX_SUN_CASCADES == 4);
    }
};

/// How many taps a soft shadow's filter takes; half as many look for what
/// blocks the light. The shader reads it from here so no driver knows a loop's
/// count and unrolls it (`pcss_filter_taps` in `shaders/pbr.wgsl`).
pub const soft_filter_taps: f32 = 32;

/// Convert ShadowFrameData to GPU-uploadable format.
pub fn toGpuShadowData(frame: *const ShadowFrameData) GpuShadowData {
    var data: GpuShadowData = std.mem.zeroes(GpuShadowData);

    // zmath rows are the GPU's columns (see `math.matToColMajor`), so no transpose.
    data.sun_view_proj = @bitCast(frame.sun.view_proj);
    data.sun_texel_world = frame.sun.texel_world;
    data.sun_depth_range = frame.sun.depth_range;
    data.sun_enabled = @intFromBool(frame.has_directional);

    data.local_shadow_count = frame.local_shadow_count;
    for (0..frame.local_shadow_count) |i| {
        data.light_indices[i] = frame.local_shadows[i].light_index;
    }

    data.cascade_count = if (frame.has_directional) frame.cascade_count else 1;
    data.cascade_blend = frame.cascade_blend;
    data.sun_penumbra = if (frame.has_directional) frame.sun_penumbra else 0;
    data.cascade_splits = frame.cascade_splits;
    data.camera_forward = .{ frame.camera_forward[0], frame.camera_forward[1], frame.camera_forward[2], soft_filter_taps };
    for (frame.cascades, 0..) |cascade, index| {
        data.cascade_view_proj[index] = @bitCast(cascade.view_proj);
        data.cascade_params[index] = .{ cascade.texel_world, cascade.depth_range, cascade.window_world, 0 };
        data.cascade_offsets[index] = .{ frame.cascade_offsets[index][0], frame.cascade_offsets[index][1], @floatFromInt(@intFromBool(frame.meets)), @floatFromInt(@intFromBool(frame.sun_meets)) };
    }

    if (frame.under) |*under| {
        data.under_view_proj = @bitCast(under.matrices);
        data.under_fade = under.fade;
    }
    data.spot_count = frame.spot_shadow_count;
    for (frame.spot_shadows[0..frame.spot_shadow_count], 0..) |spot, slot| {
        data.spot_indices[slot] = spot.light_index;
        data.spot_view_proj[slot] = @bitCast(spot.view_proj);
        data.spot_params[slot] = .{ spot.radius, spot.near, spot.far, spot.tan_half_fov };
    }

    return data;
}

test {
    _ = @import("shadow_system_tests.zig");
    // Point and spot shadows measured on a device (docs/RENDERING.md -> "Shadows").
    _ = @import("local_shadow_render_tests.zig");
    // The sun's cascades on a device (docs/RENDERING.md -> "Cascades").
    _ = @import("cascade_render_tests.zig");
    // Contact-hardening shadows on a device (docs/RENDERING.md -> "Soft shadows").
    _ = @import("pcss_render_tests.zig");
    // And beside the surface itself (docs/RENDERING.md -> "The sun meets what throws the shadow").
    _ = @import("sun_hard_render_tests.zig");
    _ = @import("sun_meets_render_tests.zig");
    _ = @import("glass_shadow_render_tests.zig");
}
