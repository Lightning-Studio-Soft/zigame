//! Move, rotate and scale handles drawn on the rendered frame (DECISIONS
//! **D17**, the plan).
//!
//! Everything here is **pure**: matrices, a pointer position and a handful of
//! state in, geometry and a `Delta` out. Nothing in this file touches the GPU,
//! dvui, the `World` or `ops` — `editor/preview_pane.zig` owns all of that, and
//! `gizmo_tests.zig` drives the whole feature against known cameras with no
//! window and no device. That split is deliberate: hit-testing and drag maths
//! are exactly the parts that are wrong by a pixel or a sign, and a unit test
//! catches that where a screenshot does not.
//!
//! Four pieces, in the order the file defines them:
//!
//! 1. **`View`** — the camera bundle (view/projection/viewport) plus the four
//!    operations everything else is written in terms of: project a world point
//!    to a pixel, unproject a pixel to a ray, measure how many world units one
//!    pixel spans at a given depth (this is what makes the handles a constant
//!    size on screen), and tell perspective from orthographic.
//! 2. **`Frame`** — where the gizmo is and which way its axes point: the
//!    selection's centroid, an orthonormal basis (world axes, or the primary
//!    entity's own rotation in local space) and the world size of one pixel
//!    there. In an orthographic view it also carries which two axes are in the
//!    view plane, which is what makes the 2D gizmo planar.
//! 3. **Hit-testing and drag maths** — `hitTest` picks the handle under the
//!    pointer; `dragDelta` turns pointer motion into a `Delta`, and
//!    `applyDelta` turns a `Delta` plus an entity's transform at the moment of
//!    the press into its transform now. One drag frame is one `setComponent`.
//! 4. **`build`** — the geometry, appended to a `gpu/overlay_pipeline.Batch`.
//!
//! **A drag never reads the world.** The caller snapshots each selected
//! entity's `Transform` on press and applies `applyDelta(start, …)` every frame
//! after, so a drag is exactly reproducible, Esc restores by applying a zero
//! delta, and rounding never accumulates.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const overlay = @import("../gpu/overlay_pipeline.zig");
const Transform = @import("../math/transform.zig").Transform;

const Vec = math.Vec;
const Mat = math.Mat;
const Batch = overlay.Batch;

/// A world-space ray; `direction` is unit length. Owned here rather than in
/// `inspect_drawer.zig` (which re-exports it) so this file compiles with
/// nothing but the maths module behind it.
pub const Ray = struct {
    origin: Vec,
    direction: Vec,
};

/// The ray through pixel (`x`, `y`) of a `viewport_width` × `viewport_height`
/// render of `view` × `proj`. Pixel coordinates are relative to the viewport's
/// top-left corner, y down.
///
/// Orthographic cameras need no special case: both ends come from the inverse
/// matrix, at NDC depth 0 (the near plane) and 1 (the far plane), which is what
/// the engine's D3D-style right-handed projections produce.
pub fn rayThroughPixel(view: Mat, proj: Mat, viewport_width: f32, viewport_height: f32, x: f32, y: f32) Ray {
    const ndc_x = if (viewport_width > 0) 2.0 * (x / viewport_width) - 1.0 else 0;
    // Clip space is y-up, the viewport y-down.
    const ndc_y = if (viewport_height > 0) 1.0 - 2.0 * (y / viewport_height) else 0;
    const inverse = zm.inverse(math.mul(view, proj));
    const near = unproject(inverse, ndc_x, ndc_y, 0);
    const far = unproject(inverse, ndc_x, ndc_y, 1);
    return .{ .origin = near, .direction = math.normalize3(far - near) };
}

// ─── Sizes, in screen pixels ────────────────────────────────────────────────
// Every one of these is a PIXEL count: `Frame.unit` converts to world metres at
// the gizmo's own depth, which is what keeps a handle the same size whether the
// object is one metre away or fifty.

/// Length of a translate arrow / scale axis, tip included.
pub const handle_length_px: f32 = 88;
/// Where a shaft starts, so the three axes do not fuse into a blob at the origin.
pub const handle_start_px: f32 = 12;
/// Width of a shaft ribbon.
pub const shaft_width_px: f32 = 4;
/// Length of a translate arrow's head.
pub const arrow_head_px: f32 = 20;
/// Half-width of a translate arrow's head.
pub const arrow_half_width_px: f32 = 8;
/// Inner corner of a plane square, measured along each of its two axes.
pub const plane_start_px: f32 = 26;
/// Side of a plane square.
pub const plane_size_px: f32 = 26;
/// Radius of a rotation ring about an axis.
pub const ring_radius_px: f32 = 82;
/// Radius of the camera-facing rotation ring, outside the three axis rings.
pub const view_ring_radius_px: f32 = 100;
/// Width of a ring ribbon.
pub const ring_width_px: f32 = 3.5;
/// Enough segments to keep a 175% rotation ring's silhouette below one pixel.
pub const ring_segments: usize = 96;
/// Half-side of the cube at the tip of a scale axis.
pub const scale_box_px: f32 = 6;
/// Half-side of the uniform-scale cube at the centre.
pub const uniform_box_px: f32 = 9;
/// **How close the pointer must come to a handle to grab it**, in logical
/// pixels, measured from the handle's CENTRELINE.
///
/// It is the drawn keyline's half-width plus `grab_slop_px`, not a bare number:
/// what a person aims at is the thing they can see, and the thing they can see
/// is the shaft plus its outline (`shaft_width_px / 2 + outline_px`). The old
/// value was a flat 9, i.e. a 4 px shaft with 7 px of air around it — a grab
/// 30 px off the shaft did nothing at all, with nothing on screen to say why
/// (gate run 2026-09-04). Widening it costs nothing: the CLOSEST handle still
/// wins, so overlapping slops resolve to the one actually aimed at.
pub const pick_slop_px: f32 = shaft_width_px / 2 + outline_px + grab_slop_px;

/// How much air around a handle's drawn edge still counts as grabbing it. A
/// mouse is not a pen and a gizmo is not a menu; this is the number to tune.
pub const grab_slop_px: f32 = 14;

/// How far PAST a shaft's ends the grab still reaches, in logical pixels. Small
/// on purpose: the generous `pick_slop_px` is sideways air, and letting it run
/// lengthwise too would close the gap at the origin that makes the middle of a
/// translate gizmo click through to the scene, and would grab a handle from
/// beyond its arrow head.
pub const end_slop_px: f32 = 3;
/// Cells drawn either side of the origin on the snapping grid.
pub const grid_half_cells: i32 = 12;

// ─── Colours (display-referred RGBA — see gpu/overlay_pipeline.zig) ─────────

/// X red, Y green, Z blue: the convention every 3D tool shares.
pub const axis_colors = [3][4]f32{
    .{ 0.91, 0.29, 0.35, 1.0 },
    .{ 0.45, 0.81, 0.33, 1.0 },
    .{ 0.29, 0.56, 0.95, 1.0 },
};
/// The handle under the pointer, and the one being dragged.
pub const hover_color = [4]f32{ 1.0, 0.82, 0.24, 1.0 };
/// The camera-facing ring and the uniform-scale cube: no axis, no axis colour.
pub const screen_color = [4]f32{ 0.86, 0.87, 0.90, 1.0 };
/// The snapping grid.
pub const grid_color = [4]f32{ 0.62, 0.65, 0.70, 0.40 };
/// Alpha the handles that are NOT being dragged drop to, so the live one reads.
pub const inactive_alpha: f32 = 0.22;
/// **The keyline every handle is drawn on.** The overlay's second pass — the
/// part behind geometry — is drawn at a fraction of its alpha, and a blue axis
/// at a fraction of its alpha over a blue crate is nothing at all (seen live,
/// 2026-09-04). A near-black ribbon slightly wider than the handle, drawn
/// first, gives every shaft, ring and box a contrasting edge that survives the
/// fade whatever colour is behind it.
pub const outline_color = [4]f32{ 0.03, 0.03, 0.05, 1.0 };
/// How far the keyline stands out past the handle, in logical pixels per side.
pub const outline_px: f32 = 1.5;
/// Alpha of a plane square's fill (its outline is drawn full strength).
pub const plane_fill_alpha: f32 = 0.32;

// ─── Modes and handles ──────────────────────────────────────────────────────

/// Which gizmo is showing. `none` (`Q`) hides it without clearing the selection.
pub const Mode = enum { none, translate, rotate, scale };

/// Whether the handles follow the world axes or the primary entity's rotation
/// (`X` toggles). Scale is always local — scaling a rotated object along a
/// world axis is a shear, which a `Transform` cannot represent.
pub const Space = enum { world, local };

/// One of the three basis directions.
pub const Axis = enum(u2) {
    x = 0,
    y = 1,
    z = 2,

    pub fn index(self: Axis) usize {
        return @backingInt(self);
    }

    pub fn label(self: Axis) []const u8 {
        return switch (self) {
            .x => "X",
            .y => "Y",
            .z => "Z",
        };
    }
};

/// A handle the pointer can grab.
pub const Handle = union(enum) {
    /// The arrow (translate), the axis bar (scale) or the ring (rotate).
    axis: Axis,
    /// The square that drags in the plane PERPENDICULAR to this axis.
    plane: Axis,
    /// The camera-facing ring (rotate) or the centre cube (uniform scale).
    screen,

    pub fn eql(self: Handle, other: Handle) bool {
        return switch (self) {
            .axis => |axis| other == .axis and other.axis == axis,
            .plane => |axis| other == .plane and other.plane == axis,
            .screen => other == .screen,
        };
    }
};

/// Snapping steps, held while `Ctrl` is down: `project.json` → `editor.snap`
/// (`project/editor_settings.zig` owns the type, its bounds and both the
/// lenient read and the strict write). The preview re-reads it from the live
/// manifest every frame, so a step applied in `/settings`, by `zigame snap`
/// through the same session or by the agent's `set_snap_settings` is the next
/// drag's step.
pub const Snap = @import("../project/editor_settings.zig").Snap;

/// Read `editor.snap` out of a project manifest's raw JSON — the lenient read,
/// field by field (`editor_settings.snapOf`): unknown keys and a missing or
/// malformed `editor` block are the defaults, and a zero, negative,
/// non-finite or out-of-range step never turns snapping into a divide by zero.
pub fn snapFromManifestJson(json: []const u8) Snap {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch return .{};
    if (parsed != .object) return .{};
    return @import("../project/editor_settings.zig").snapOf(parsed.object.get("editor"));
}

/// Round to the nearest multiple of `step`. A step of zero or less is "no
/// snapping", which is what a project that sets one to 0 means.
pub fn snapTo(value: f32, step: f32) f32 {
    if (!(step > 0) or !std.math.isFinite(value)) return value;
    return @round(value / step) * step;
}

// ─── 1. The camera bundle ───────────────────────────────────────────────────

/// A pixel in the viewport (top-left origin, y down) — the same convention
/// `inspect_drawer.projectSphere` uses.
pub const ScreenPoint = struct { x: f32, y: f32 };

/// Everything the gizmo needs to know about the camera this frame.
pub const View = struct {
    view: Mat,
    proj: Mat,
    /// Viewport size in PHYSICAL pixels — what `project` answers in, and what
    /// a pointer position arrives in.
    width: f32,
    height: f32,
    /// Physical pixels per logical pixel (`dvui.windowNaturalScale`). Every
    /// `*_px` size in this file is a LOGICAL pixel count, so a handle is the
    /// same size on a 175 % display as on a 100 % one; without this the whole
    /// gizmo came out at 57 % of its intended size on the person's screen
    /// (88 physical px for a handle meant to be 88 logical, 2026-09-04).
    scale: f32 = 1,

    /// The camera's world position, recovered from the inverse view matrix —
    /// so this works for the editor fly camera and the scene's own camera alike.
    pub fn eye(self: View) Vec {
        const inverse = zm.inverse(self.view);
        return math.vec3(inverse[3][0], inverse[3][1], inverse[3][2]);
    }

    /// Unit direction the camera looks along.
    pub fn forward(self: View) Vec {
        const inverse = zm.inverse(self.view);
        // The view matrix's third basis row points BACK along the eye direction
        // in a right-handed system, so the look direction is its negation.
        return math.normalize3(math.vec3(-inverse[2][0], -inverse[2][1], -inverse[2][2]));
    }

    pub fn viewProj(self: View) Mat {
        return math.mul(self.view, self.proj);
    }

    /// True for an orthographic projection: its last row is `(0, 0, k, 1)`,
    /// where a perspective one has `w = 0` there and `-1` in `m[2][3]`. This is
    /// what puts the gizmo into 2D mode for the top-down and platformer
    /// templates without the editor having to be told which it is.
    pub fn isOrthographic(self: View) bool {
        return @abs(self.proj[3][3] - 1.0) < 1e-5;
    }

    /// Where `point` lands in the viewport, or null when it is behind the eye.
    pub fn project(self: View, point: Vec) ?ScreenPoint {
        const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), self.viewProj());
        if (clip[3] <= 1e-6) return null;
        const ndc_x = clip[0] / clip[3];
        const ndc_y = clip[1] / clip[3];
        return .{
            .x = (ndc_x * 0.5 + 0.5) * self.width,
            .y = (1.0 - (ndc_y * 0.5 + 0.5)) * self.height,
        };
    }

    /// The world ray through a viewport pixel.
    pub fn ray(self: View, pixel_x: f32, pixel_y: f32) Ray {
        return rayThroughPixel(self.view, self.proj, self.width, self.height, pixel_x, pixel_y);
    }

    /// How many world units one pixel spans at `origin`'s depth — the number
    /// that makes a gizmo the same size on screen at any distance.
    ///
    /// Measured, not derived from a camera model: project the origin, step one
    /// pixel sideways in NDC at the SAME depth, unproject, and take the
    /// distance. That is correct for perspective and orthographic alike (an
    /// orthographic view simply returns the same number everywhere), and it
    /// needs no field of view, no near plane and no special case.
    pub fn worldPerPixel(self: View, origin: Vec) f32 {
        if (self.width <= 0) return 0;
        const view_proj = self.viewProj();
        const clip = math.mul(math.vec4(origin[0], origin[1], origin[2], 1), view_proj);
        if (@abs(clip[3]) < 1e-6) return 0;
        const ndc_x = clip[0] / clip[3];
        const ndc_y = clip[1] / clip[3];
        const ndc_z = clip[2] / clip[3];
        const inverse = zm.inverse(view_proj);
        const here = unproject(inverse, ndc_x, ndc_y, ndc_z);
        const one_pixel = unproject(inverse, ndc_x + 2.0 / self.width, ndc_y, ndc_z);
        return math.length3(one_pixel - here)[0];
    }
};

fn unproject(inverse_view_proj: Mat, ndc_x: f32, ndc_y: f32, depth: f32) Vec {
    const clip = math.vec4(ndc_x, ndc_y, depth, 1);
    const point = math.mul(clip, inverse_view_proj);
    if (@abs(point[3]) < 1e-8) return math.vec3(point[0], point[1], point[2]);
    return math.vec3(point[0] / point[3], point[1] / point[3], point[2] / point[3]);
}

// ─── 2. Where the gizmo is ──────────────────────────────────────────────────

/// The gizmo's placement for one frame.
pub const Frame = struct {
    /// The selection's centroid: what a drag moves, rotates and scales about.
    origin: Vec,
    /// Orthonormal, unit length. World axes in `Space.world`; the primary
    /// entity's rotation applied to them in `Space.local`.
    basis: [3]Vec = .{ math.vec3_right, math.vec3_up, math.vec3_back },
    /// World metres per PHYSICAL screen pixel at `origin` (`View.worldPerPixel`).
    unit: f32,
    /// Physical pixels per logical pixel, from the view (`View.scale`).
    scale: f32 = 1,
    /// In an orthographic view, the two basis axes that lie in the view plane;
    /// null in a perspective one. This is the whole of "2D mode": the gizmo
    /// offers those two axes, the plane between them and the ring about the
    /// third, because the third is the one you cannot see or aim along.
    planar: ?[2]Axis = null,

    /// A world-space frame at `origin` for the given view.
    pub fn world(origin: Vec, view: View) Frame {
        return finish(.{
            .origin = origin,
            .unit = view.worldPerPixel(origin),
            .scale = view.scale,
        }, view);
    }

    /// A frame oriented by `rotation` (the primary entity's), for local space.
    pub fn local(origin: Vec, rotation: math.Quat, view: View) Frame {
        return finish(.{
            .origin = origin,
            .basis = .{
                math.normalize3(math.rotate(rotation, math.vec3_right)),
                math.normalize3(math.rotate(rotation, math.vec3_up)),
                math.normalize3(math.rotate(rotation, math.vec3_back)),
            },
            .unit = view.worldPerPixel(origin),
            .scale = view.scale,
        }, view);
    }

    /// Fill in `planar` from the view: the basis axis most aligned with the
    /// camera's look direction is the one pointing into the screen, and the
    /// other two are the plane the user is actually working in.
    fn finish(frame: Frame, view: View) Frame {
        var out = frame;
        if (!view.isOrthographic()) return out;
        const look = view.forward();
        var depth_axis: usize = 0;
        var best: f32 = -1;
        for (out.basis, 0..) |axis, index| {
            const alignment = @abs(math.dot3(axis, look)[0]);
            if (alignment > best) {
                best = alignment;
                depth_axis = index;
            }
        }
        var pair: [2]Axis = undefined;
        var count: usize = 0;
        for (0..3) |index| {
            if (index == depth_axis) continue;
            pair[count] = @fromBackingInt(@intCast(index));
            count += 1;
        }
        out.planar = pair;
        return out;
    }

    /// World length of `pixels` **logical** screen pixels at this frame's
    /// depth — the one place the display's scale enters the gizmo's geometry.
    pub fn px(self: Frame, pixels: f32) f32 {
        return pixels * self.scale * self.unit;
    }

    /// A logical pixel count as PHYSICAL pixels, for comparing against a
    /// distance `View.project` produced (the hit-test slops).
    pub fn slop(self: Frame, pixels: f32) f32 {
        return pixels * self.scale;
    }

    pub fn axisDir(self: Frame, axis: Axis) Vec {
        return self.basis[axis.index()];
    }

    /// True when `axis` is one the gizmo offers (always, in 3D; only the two
    /// view-plane ones in an orthographic view).
    pub fn offersAxis(self: Frame, axis: Axis) bool {
        const pair = self.planar orelse return true;
        return pair[0] == axis or pair[1] == axis;
    }

    /// The one axis pointing into the screen in 2D mode (the rotation ring's
    /// axis, and the normal of the only plane handle), or null in 3D.
    pub fn depthAxis(self: Frame) ?Axis {
        const pair = self.planar orelse return null;
        for (0..3) |index| {
            const axis: Axis = @fromBackingInt(@intCast(index));
            if (pair[0] != axis and pair[1] != axis) return axis;
        }
        return null;
    }
};

/// The centroid of a set of world positions — where a multi-selection's gizmo
/// sits, and the pivot everything rotates and scales about. Empty is the origin.
pub fn centroid(positions: []const Vec) Vec {
    if (positions.len == 0) return math.vec3(0, 0, 0);
    var total = math.vec3(0, 0, 0);
    for (positions) |position| total += math.vec3(position[0], position[1], position[2]);
    return total / math.splat3(@floatFromInt(positions.len));
}

// ─── 3. Hit-testing ─────────────────────────────────────────────────────────

/// Distance in pixels from `point` to the segment `from`–`to`, and how far the
/// point lies BEYOND either end along the segment (0 when it is between them).
///
/// The two are separate because a handle's grab area is wider than the handle
/// SIDEWAYS but not longer: `pick_slop_px` of air around a shaft must not also
/// reach past its tip into the scene, nor back over the gap at the origin —
/// that gap is what makes the middle of a translate gizmo clickable.
pub fn segmentOffset(from: ScreenPoint, to: ScreenPoint, point: ScreenPoint) struct { across: f32, beyond: f32 } {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const length_squared = dx * dx + dy * dy;
    if (length_squared < 1e-9) {
        return .{ .across = segmentDistance(from, to, point), .beyond = 0 };
    }
    const raw = ((point.x - from.x) * dx + (point.y - from.y) * dy) / length_squared;
    const parameter = std.math.clamp(raw, 0, 1);
    const length = @sqrt(length_squared);
    // `across` is measured to the LINE, not the segment: a point past the tip
    // is rejected by `beyond`, and mixing the overshoot into the sideways
    // distance would make a handle harder to grab near its own ends.
    const foot_x = from.x + raw * dx;
    const foot_y = from.y + raw * dy;
    const across = @sqrt((point.x - foot_x) * (point.x - foot_x) + (point.y - foot_y) * (point.y - foot_y));
    return .{ .across = across, .beyond = @abs(raw - parameter) * length };
}

/// Distance in pixels from `point` to the segment `from`–`to`.
pub fn segmentDistance(from: ScreenPoint, to: ScreenPoint, point: ScreenPoint) f32 {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const length_squared = dx * dx + dy * dy;
    if (length_squared < 1e-9) return @sqrt((point.x - from.x) * (point.x - from.x) + (point.y - from.y) * (point.y - from.y));
    var parameter = ((point.x - from.x) * dx + (point.y - from.y) * dy) / length_squared;
    parameter = std.math.clamp(parameter, 0, 1);
    const nearest_x = from.x + parameter * dx;
    const nearest_y = from.y + parameter * dy;
    return @sqrt((point.x - nearest_x) * (point.x - nearest_x) + (point.y - nearest_y) * (point.y - nearest_y));
}

/// The handle under the pointer, or null. The rule is one number — the pointer's
/// distance in PIXELS to each handle — so a distant gizmo is no harder to grab
/// than a near one, and the closest handle wins rather than the frontmost.
/// A plane square the pointer is actually inside scores zero, so it beats an
/// axis passing behind it.
pub fn hitTest(mode: Mode, frame: Frame, view: View, pixel_x: f32, pixel_y: f32) ?Handle {
    const pointer = ScreenPoint{ .x = pixel_x, .y = pixel_y };
    var best: ?Handle = null;
    // Distances here come from `View.project`, i.e. PHYSICAL pixels, so every
    // slop is converted from its logical constant first.
    var best_score: f32 = frame.slop(pick_slop_px);

    switch (mode) {
        .none => return null,
        .translate, .scale => {
            // The centre cube: uniform scale only (translate has no such handle).
            if (mode == .scale) {
                if (view.project(frame.origin)) |center| {
                    const distance = @max(@abs(pointer.x - center.x), @abs(pointer.y - center.y));
                    if (distance <= frame.slop(uniform_box_px + 2) and distance < best_score) {
                        best_score = distance;
                        best = .screen;
                    }
                }
            }
            for (0..3) |index| {
                const axis: Axis = @fromBackingInt(@intCast(index));
                if (!frame.offersAxis(axis)) continue;
                if (axisScore(frame, view, axis, pointer)) |score| {
                    if (score < best_score) {
                        best_score = score;
                        best = .{ .axis = axis };
                    }
                }
            }
            // Plane squares are translate-only: a "scale in a plane" handle
            // would need two factors and there is nowhere to show them.
            if (mode == .translate) {
                for (0..3) |index| {
                    const normal: Axis = @fromBackingInt(@intCast(index));
                    if (!offersPlane(frame, normal)) continue;
                    if (planeScore(frame, view, normal, pixel_x, pixel_y)) |score| {
                        if (score < best_score) {
                            best_score = score;
                            best = .{ .plane = normal };
                        }
                    }
                }
            }
        },
        .rotate => {
            for (0..3) |index| {
                const axis: Axis = @fromBackingInt(@intCast(index));
                // In 2D only the ring you can actually see edge-on-free is offered.
                if (frame.planar != null and frame.depthAxis() != axis) continue;
                const score = ringScore(frame, view, frame.axisDir(axis), frame.px(ring_radius_px), pointer);
                if (score) |value| {
                    if (value < best_score) {
                        best_score = value;
                        best = .{ .axis = axis };
                    }
                }
            }
            if (frame.planar == null) {
                const facing = math.normalize3(view.eye() - frame.origin);
                if (ringScore(frame, view, facing, frame.px(view_ring_radius_px), pointer)) |value| {
                    if (value < best_score) {
                        best_score = value;
                        best = .screen;
                    }
                }
            }
        },
    }
    return best;
}

/// Whether the plane whose normal is `normal` is offered: in 3D all three, in
/// an orthographic view only the one you are looking straight at.
fn offersPlane(frame: Frame, normal: Axis) bool {
    if (frame.planar == null) return true;
    return frame.depthAxis() == normal;
}

fn axisScore(frame: Frame, view: View, axis: Axis, pointer: ScreenPoint) ?f32 {
    const direction = frame.axisDir(axis);
    const from = view.project(frame.origin + direction * math.splat3(frame.px(handle_start_px))) orelse return null;
    const to = view.project(frame.origin + direction * math.splat3(frame.px(handle_length_px))) orelse return null;
    const offset = segmentOffset(from, to, pointer);
    // Wide across the shaft, barely long past its ends: `pick_slop_px` is the
    // air a person may miss sideways by, not licence for the gizmo to claim the
    // scene beyond its tip or the clickable gap at its origin.
    if (offset.beyond > frame.slop(end_slop_px)) return null;
    return offset.across;
}

/// Zero when the pointer's ray lands inside the square, null when it misses the
/// plane entirely or the square. A plane handle is either grabbed or it is not:
/// there is no "nearly", because the two axes bounding it already cover that.
fn planeScore(frame: Frame, view: View, normal: Axis, pixel_x: f32, pixel_y: f32) ?f32 {
    const axes = planeAxes(frame, normal);
    const ray = view.ray(pixel_x, pixel_y);
    const hit = rayPlane(ray, frame.origin, frame.axisDir(normal)) orelse return null;
    const local_point = hit - frame.origin;
    const start = frame.px(plane_start_px);
    const end = start + frame.px(plane_size_px);
    for (axes) |axis| {
        const along = math.dot3(local_point, frame.axisDir(axis))[0];
        if (along < start or along > end) return null;
    }
    return 0;
}

/// The two axes spanning the plane whose normal is `normal`, in a fixed order.
fn planeAxes(frame: Frame, normal: Axis) [2]Axis {
    _ = frame;
    return switch (normal) {
        .x => .{ .y, .z },
        .y => .{ .z, .x },
        .z => .{ .x, .y },
    };
}

/// Closest pixel distance from the pointer to a ring of `radius` about `axis`,
/// approximated by its `ring_segments` chords — which is exactly the geometry
/// that is drawn, so what you can hit is what you can see.
fn ringScore(frame: Frame, view: View, axis: Vec, radius: f32, pointer: ScreenPoint) ?f32 {
    const basis = ringBasis(axis);
    var best: f32 = std.math.inf(f32);
    var previous: ?ScreenPoint = null;
    var first: ?ScreenPoint = null;
    for (0..ring_segments + 1) |step| {
        const angle = std.math.tau * @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(ring_segments));
        const point = frame.origin + (basis[0] * math.splat3(@cos(angle) * radius)) + (basis[1] * math.splat3(@sin(angle) * radius));
        const projected = view.project(point) orelse {
            previous = null;
            continue;
        };
        if (first == null) first = projected;
        if (previous) |from| best = @min(best, segmentDistance(from, projected, pointer));
        previous = projected;
    }
    if (!std.math.isFinite(best)) return null;
    return best;
}

/// Two unit vectors spanning the plane perpendicular to `axis`.
fn ringBasis(axis: Vec) [2]Vec {
    const normal = math.normalize3(axis);
    // Any vector not parallel to the normal will do; picking the world axis the
    // normal is LEAST aligned with keeps the cross product well conditioned.
    const helper = if (@abs(normal[1]) < 0.9) math.vec3_up else math.vec3_right;
    const first = math.normalize3(math.cross3(helper, normal));
    const second = math.normalize3(math.cross3(normal, first));
    return .{ first, second };
}

/// Where `ray` meets the plane through `point` with normal `normal`, or null
/// when the ray is parallel to it (or would meet it behind the eye).
pub fn rayPlane(ray: Ray, point: Vec, normal: Vec) ?Vec {
    const denominator = math.dot3(ray.direction, normal)[0];
    if (@abs(denominator) < 1e-6) return null;
    const distance = math.dot3(point - ray.origin, normal)[0] / denominator;
    if (distance < 0) return null;
    return ray.origin + ray.direction * math.splat3(distance);
}

/// How far along `axis` from `origin` the point closest to `ray` lies — the
/// classic closest-approach of two skew lines. Null when the axis points
/// (almost) straight at the camera, where "along the axis" has no meaning on
/// screen and a drag would jump by kilometres for a pixel of motion.
pub fn axisParam(ray: Ray, origin: Vec, axis: Vec) ?f32 {
    const direction = math.normalize3(axis);
    const between = ray.origin - origin;
    const along = math.dot3(ray.direction, direction)[0];
    const denominator = 1.0 - along * along;
    if (@abs(denominator) < 1e-4) return null;
    const ray_dot = math.dot3(ray.direction, between)[0];
    const axis_dot = math.dot3(direction, between)[0];
    return (axis_dot - along * ray_dot) / denominator;
}

/// The pointer's angle around the gizmo's projected centre, in radians,
/// measured counter-clockwise on screen (screen y is down, so the y term is
/// negated). Null when the centre is behind the camera.
pub fn screenAngle(view: View, origin: Vec, pixel_x: f32, pixel_y: f32) ?f32 {
    const center = view.project(origin) orelse return null;
    const dx = pixel_x - center.x;
    const dy = pixel_y - center.y;
    if (dx * dx + dy * dy < 1e-6) return null;
    return std.math.atan2(-dy, dx);
}

/// `+1` when a positive rotation about `axis` reads counter-clockwise from
/// where the camera is, `-1` when the axis points away and the screen sense
/// flips. Without this a ring on the far side of an object turns backwards.
pub fn rotationSign(view: View, origin: Vec, axis: Vec) f32 {
    return if (math.dot3(axis, view.eye() - origin)[0] >= 0) 1.0 else -1.0;
}

/// `angle` brought into (−π, π], so an accumulator crossing the 180° seam does
/// not jump by a full turn.
pub fn wrapAngle(angle: f32) f32 {
    var wrapped = angle;
    while (wrapped > std.math.pi) wrapped -= std.math.tau;
    while (wrapped <= -std.math.pi) wrapped += std.math.tau;
    return wrapped;
}

// ─── The drag ───────────────────────────────────────────────────────────────

/// What a drag has done so far, relative to the transforms captured on press.
/// The caller re-applies this to those transforms every frame — it is never
/// integrated, so a slow drag and a fast one over the same path agree exactly.
pub const Delta = union(enum) {
    /// A world-space offset.
    translate: Vec,
    /// A rotation about `axis` (unit, world space) through the frame's origin.
    rotate: struct { axis: Vec, radians: f32, label: []const u8 },
    /// A factor along `axis` of the frame's basis, or on every lane when null.
    scale: struct { axis: ?Axis, factor: f32 },

    /// True when applying this would not move anything — the first frames of a
    /// drag, before the pointer has travelled, and the "Esc restores" case.
    pub fn isIdentity(self: Delta) bool {
        return switch (self) {
            .translate => |offset| math.length3(offset)[0] < 1e-7,
            .rotate => |turn| @abs(turn.radians) < 1e-7,
            .scale => |factor| @abs(factor.factor - 1.0) < 1e-7,
        };
    }
};

/// A drag in progress. The frame is captured at the press: the gizmo must not
/// slide out from under the pointer as the object it is attached to moves.
pub const Drag = struct {
    handle: Handle,
    frame: Frame,
    /// The pixel the press landed on.
    start_x: f32,
    start_y: f32,
    /// Axis / scale drags: the axis parameter under the press. Plane drags:
    /// unused. Rotate: the screen angle at the press.
    start_param: f32 = 0,
    /// Plane drags: the world point under the press.
    start_point: Vec = math.vec3(0, 0, 0),
    /// Rotate drags: the accumulated, unwrapped screen angle.
    turned: f32 = 0,
    /// The press could not be turned into a usable start value (a view-aligned
    /// axis); the drag runs but produces nothing rather than teleporting.
    degenerate: bool = false,
};

/// The whole feature's state, owned by `editor/preview_pane.zig`.
pub const Gizmo = struct {
    mode: Mode = .translate,
    space: Space = .world,
    snap: Snap = .{},
    /// The handle under the pointer this frame (null while dragging: the drag's
    /// own handle is what is highlighted).
    hover: ?Handle = null,
    drag: ?Drag = null,

    pub fn isDragging(self: *const Gizmo) bool {
        return self.drag != null;
    }

    /// `W` / `E` / `R` / `Q`. Changing mode cancels nothing: a mode change
    /// during a drag is not reachable, since the drag owns the pointer.
    pub fn setMode(self: *Gizmo, mode: Mode) void {
        if (self.drag != null) return;
        self.mode = mode;
    }

    /// `X`. Scale ignores it (see `Space`).
    pub fn toggleSpace(self: *Gizmo) void {
        if (self.drag != null) return;
        self.space = if (self.space == .world) .local else .world;
    }

    /// Update `hover` from the pointer. Ignored while a drag is under way.
    pub fn updateHover(self: *Gizmo, frame: Frame, view: View, pixel_x: f32, pixel_y: f32) void {
        if (self.drag != null) return;
        self.hover = hitTest(self.mode, frame, view, pixel_x, pixel_y);
    }

    /// Start a drag on the handle under the pointer, if there is one. Returns
    /// true when the press was consumed by the gizmo (so the caller must not
    /// also treat it as a click-to-pick or the start of a box select).
    pub fn beginDrag(self: *Gizmo, frame: Frame, view: View, pixel_x: f32, pixel_y: f32) bool {
        if (self.drag != null) return true;
        const handle = hitTest(self.mode, frame, view, pixel_x, pixel_y) orelse return false;
        var drag = Drag{ .handle = handle, .frame = frame, .start_x = pixel_x, .start_y = pixel_y };
        const ray = view.ray(pixel_x, pixel_y);
        // A labelled block, not early returns: every failure below means "this
        // press cannot be turned into a start value", and the drag still has to
        // exist so the pointer stays captured until the button comes up.
        setup: {
            switch (handle) {
                .axis => |axis| {
                    if (self.mode == .rotate) {
                        drag.start_param = screenAngle(view, frame.origin, pixel_x, pixel_y) orelse {
                            drag.degenerate = true;
                            break :setup;
                        };
                    } else {
                        drag.start_param = axisParam(ray, frame.origin, frame.axisDir(axis)) orelse {
                            drag.degenerate = true;
                            break :setup;
                        };
                    }
                },
                .plane => |normal| {
                    drag.start_point = rayPlane(ray, frame.origin, frame.axisDir(normal)) orelse {
                        drag.degenerate = true;
                        break :setup;
                    };
                },
                .screen => {
                    if (self.mode == .rotate) {
                        drag.start_param = screenAngle(view, frame.origin, pixel_x, pixel_y) orelse {
                            drag.degenerate = true;
                            break :setup;
                        };
                    } else {
                        // Uniform scale: the pointer's distance from the centre.
                        const center = view.project(frame.origin) orelse {
                            drag.degenerate = true;
                            break :setup;
                        };
                        const dx = pixel_x - center.x;
                        const dy = pixel_y - center.y;
                        drag.start_param = @sqrt(dx * dx + dy * dy);
                        if (drag.start_param < 4) drag.degenerate = true;
                    }
                },
            }
        }
        self.drag = drag;
        self.hover = handle;
        return true;
    }

    /// Where the drag stands now. `snapping` is `Ctrl` being held. Null when no
    /// drag is under way; an identity `Delta` when it is but has produced
    /// nothing yet (the caller still writes it: that is what makes Esc, which
    /// applies exactly this, restore the start values).
    pub fn dragDelta(self: *Gizmo, view: View, pixel_x: f32, pixel_y: f32, snapping: bool) ?Delta {
        if (self.drag == null) return null;
        const drag = &self.drag.?;
        const frame = drag.frame;
        if (drag.degenerate) return identityFor(self.mode, frame, drag.handle);
        const ray = view.ray(pixel_x, pixel_y);

        switch (self.mode) {
            .none => return null,
            .translate => switch (drag.handle) {
                .axis => |axis| {
                    const direction = frame.axisDir(axis);
                    const now = axisParam(ray, frame.origin, direction) orelse return .{ .translate = math.vec3(0, 0, 0) };
                    var distance = now - drag.start_param;
                    if (snapping) {
                        // Snap the RESULT to the grid, not the travel, so a
                        // snapped object sits on grid lines rather than a grid
                        // offset from wherever it started.
                        const target = math.dot3(frame.origin, direction)[0] + distance;
                        distance = snapTo(target, self.snap.grid) - math.dot3(frame.origin, direction)[0];
                    }
                    return .{ .translate = direction * math.splat3(distance) };
                },
                .plane => |normal| {
                    const now = rayPlane(ray, frame.origin, frame.axisDir(normal)) orelse return .{ .translate = math.vec3(0, 0, 0) };
                    var offset = now - drag.start_point;
                    if (snapping) {
                        const axes = planeAxes(frame, normal);
                        var snapped = math.vec3(0, 0, 0);
                        for (axes) |axis| {
                            const direction = frame.axisDir(axis);
                            const target = math.dot3(frame.origin + offset, direction)[0];
                            const distance = snapTo(target, self.snap.grid) - math.dot3(frame.origin, direction)[0];
                            snapped += direction * math.splat3(distance);
                        }
                        offset = snapped;
                    }
                    return .{ .translate = offset };
                },
                .screen => return .{ .translate = math.vec3(0, 0, 0) },
            },
            .rotate => {
                const now = screenAngle(view, frame.origin, pixel_x, pixel_y) orelse return identityFor(self.mode, frame, drag.handle);
                drag.turned += wrapAngle(now - drag.start_param);
                drag.start_param = now;
                const axis: Vec = switch (drag.handle) {
                    .axis => |axis| frame.axisDir(axis),
                    else => math.normalize3(view.eye() - frame.origin),
                };
                var radians = drag.turned * rotationSign(view, frame.origin, axis);
                if (snapping) radians = math.toRadians(snapTo(math.toDegrees(radians), self.snap.angle_degrees));
                const label: []const u8 = switch (drag.handle) {
                    .axis => |axis_tag| axis_tag.label(),
                    else => "the view axis",
                };
                return .{ .rotate = .{ .axis = axis, .radians = radians, .label = label } };
            },
            .scale => {
                var factor: f32 = 1;
                switch (drag.handle) {
                    .axis => |axis| {
                        const now = axisParam(ray, frame.origin, frame.axisDir(axis)) orelse return identityFor(self.mode, frame, drag.handle);
                        factor = ratio(now, drag.start_param);
                    },
                    .screen => {
                        const center = view.project(frame.origin) orelse return identityFor(self.mode, frame, drag.handle);
                        const dx = pixel_x - center.x;
                        const dy = pixel_y - center.y;
                        factor = ratio(@sqrt(dx * dx + dy * dy), drag.start_param);
                    },
                    .plane => return identityFor(self.mode, frame, drag.handle),
                }
                if (snapping) factor = snapTo(factor, self.snap.scale_step);
                // Never zero and never mirrored: a `Transform` with a zero lane
                // has no inverse and a negative one flips the winding.
                factor = @max(factor, self.snap.scale_step * 0.5);
                return .{ .scale = .{ .axis = switch (drag.handle) {
                    .axis => |axis| axis,
                    else => null,
                }, .factor = factor } };
            },
        }
    }

    /// End the drag. The caller has already written the final transforms.
    pub fn endDrag(self: *Gizmo) void {
        self.drag = null;
    }

    /// The frame a live drag was started against, for the caller's re-apply.
    pub fn dragFrame(self: *const Gizmo) ?Frame {
        const drag = self.drag orelse return null;
        return drag.frame;
    }
};

fn identityFor(mode: Mode, frame: Frame, handle: Handle) Delta {
    return switch (mode) {
        .translate, .none => .{ .translate = math.vec3(0, 0, 0) },
        .rotate => .{ .rotate = .{
            .axis = switch (handle) {
                .axis => |axis| frame.axisDir(axis),
                else => math.vec3_up,
            },
            .radians = 0,
            .label = switch (handle) {
                .axis => |axis| axis.label(),
                else => "the view axis",
            },
        } },
        .scale => .{ .scale = .{ .axis = switch (handle) {
            .axis => |axis| axis,
            else => null,
        }, .factor = 1 } },
    };
}

fn ratio(now: f32, start: f32) f32 {
    if (@abs(start) < 1e-4) return 1;
    const value = now / start;
    if (!std.math.isFinite(value)) return 1;
    return value;
}

/// Apply `delta` to the transform an entity had when the drag started.
/// `pivot` is the gizmo frame's origin (the selection's centroid), `basis` its
/// axes — so a rotation of a multi-selection swings the whole set about one
/// point and a scale spreads it, exactly as the handles promise.
pub fn applyDelta(start: Transform, pivot: Vec, basis: [3]Vec, delta: Delta) Transform {
    var out = start;
    switch (delta) {
        .translate => |offset| out.position = start.position + offset,
        .rotate => |turn| {
            if (@abs(turn.radians) < 1e-9) return out;
            const rotation = math.quatFromAxisAngle(math.normalize3(turn.axis), turn.radians);
            out.position = pivot + math.rotate(rotation, start.position - pivot);
            // zmath's `qmul(a, b)` is "a then b", so the entity's own rotation
            // happens first and the gizmo's world-space turn on top of it.
            out.rotation = math.qmul(start.rotation, rotation);
        },
        .scale => |factor| {
            if (factor.axis) |axis| {
                const direction = basis[axis.index()];
                // A `@Vector` cannot be indexed by a runtime value on this Zig;
                // go through an array copy.
                var lanes: [4]f32 = start.scale;
                lanes[axis.index()] *= factor.factor;
                out.scale = lanes;
                // Spread a multi-selection along the axis; a lone entity sits on
                // the pivot, so this term is zero for it.
                const along = math.dot3(start.position - pivot, direction)[0];
                out.position = start.position + direction * math.splat3(along * (factor.factor - 1.0));
            } else {
                out.scale = start.scale * math.splat3(factor.factor);
                out.position = pivot + (start.position - pivot) * math.splat3(factor.factor);
            }
        },
    }
    return out;
}

// ─── Captions ───────────────────────────────────────────────────────────────

/// The one-line summary a completed drag leaves behind: the checkpoint's commit
/// subject, the chat pane's "what the human just did" context, and the status
/// strip's confirmation, all the same words.
///
/// `name` is the primary entity's name; `count` the size of the selection, so a
/// group edit reads "Moved 3 entities …" instead of naming one of them.
pub fn writeCaption(writer: *std.Io.Writer, delta: Delta, name: []const u8, count: usize) !void {
    switch (delta) {
        .translate => |offset| {
            try writer.writeAll("Moved ");
            try writeSubject(writer, name, count);
            try writer.print(" by ({d:.2}, {d:.2}, {d:.2})", .{ offset[0], offset[1], offset[2] });
        },
        .rotate => |turn| {
            try writer.writeAll("Rotated ");
            try writeSubject(writer, name, count);
            try writer.print(" by {d:.0}° about {s}", .{ math.toDegrees(turn.radians), turn.label });
        },
        .scale => |factor| {
            try writer.writeAll("Scaled ");
            try writeSubject(writer, name, count);
            if (factor.axis) |axis| {
                try writer.print(" ×{d:.2} on {s}", .{ factor.factor, axis.label() });
            } else {
                try writer.print(" ×{d:.2}", .{factor.factor});
            }
        },
    }
}

fn writeSubject(writer: *std.Io.Writer, name: []const u8, count: usize) !void {
    if (count > 1) {
        try writer.print("{d} entities", .{count});
    } else if (name.len > 0) {
        try writer.writeAll(name);
    } else {
        try writer.writeAll("the selection");
    }
}

// ─── 4. The geometry ────────────────────────────────────────────────────────

/// Append this frame's gizmo to `batch`. Nothing is drawn in `Mode.none`.
///
/// `active` is the handle being dragged (null when not dragging): it stays lit
/// while everything else fades to `inactive_alpha`, so during a drag the screen
/// says which axis is moving without a caption.
pub fn build(batch: *Batch, mode: Mode, frame: Frame, view: View, hover: ?Handle, active: ?Handle) !void {
    if (mode == .none) return;
    const eye = view.eye();
    switch (mode) {
        .none => {},
        .translate => try buildTranslate(batch, frame, eye, hover, active),
        .rotate => try buildRotate(batch, frame, view, eye, hover, active),
        .scale => try buildScale(batch, frame, view, eye, hover, active),
    }
}

/// The colour a handle draws in: the hover/drag highlight, else its axis
/// colour, faded when another handle owns the drag.
fn colorFor(handle: Handle, base: [4]f32, hover: ?Handle, active: ?Handle) [4]f32 {
    var color = base;
    const lit = (active != null and active.?.eql(handle)) or (active == null and hover != null and hover.?.eql(handle));
    if (lit) {
        color = hover_color;
    } else if (active != null) {
        color[3] *= inactive_alpha;
    }
    return color;
}

/// The keyline colour for a handle drawn in `color`, keeping its alpha (a
/// faded inactive handle gets a faded outline).
fn outlineFor(color: [4]f32) [4]f32 {
    return .{ outline_color[0], outline_color[1], outline_color[2], outline_color[3] * color[3] };
}

fn buildTranslate(batch: *Batch, frame: Frame, eye: Vec, hover: ?Handle, active: ?Handle) !void {
    const shaft = frame.px(shaft_width_px);
    const shaft_outline = frame.px(shaft_width_px + outline_px * 2);
    // Inset all three triangle edges by the keyline width. Merely widening
    // the outer base makes the border taper to zero at a shared tip. Keep
    // the outer tip at handle_length_px so drawing and picking still agree.
    const head_half_width = arrow_half_width_px + outline_px;
    const side_length = @sqrt(arrow_head_px * arrow_head_px + head_half_width * head_half_width);
    const tip_inset = outline_px * side_length / head_half_width;
    const fill_half_width = head_half_width - outline_px * (side_length + head_half_width) / arrow_head_px;
    for (0..3) |index| {
        const axis: Axis = @fromBackingInt(@intCast(index));
        if (!frame.offersAxis(axis)) continue;
        const handle: Handle = .{ .axis = axis };
        const color = colorFor(handle, axis_colors[index], hover, active);
        const direction = frame.axisDir(axis);
        const from = frame.origin + direction * math.splat3(frame.px(handle_start_px));
        const tip = frame.origin + direction * math.splat3(frame.px(handle_length_px));
        const neck = frame.origin + direction * math.splat3(frame.px(handle_length_px - arrow_head_px));
        const fill_neck = neck + direction * math.splat3(frame.px(outline_px));
        const fill_tip = tip - direction * math.splat3(frame.px(tip_inset));
        try batch.addRibbon(from, neck, shaft_outline, eye, outlineFor(color));
        try addArrowHead(batch, neck, tip, direction, frame.px(head_half_width), eye, outlineFor(color));
        // Carry the coloured shaft through the inset base, without a dark seam.
        try batch.addRibbon(from, fill_neck, shaft, eye, color);
        try addArrowHead(batch, fill_neck, fill_tip, direction, frame.px(fill_half_width), eye, color);
    }
    for (0..3) |index| {
        const normal: Axis = @fromBackingInt(@intCast(index));
        if (!offersPlane(frame, normal)) continue;
        const handle: Handle = .{ .plane = normal };
        const color = colorFor(handle, axis_colors[index], hover, active);
        try addPlaneSquare(batch, frame, normal, color);
    }
}

/// A camera-facing triangle standing in for a cone: three vertices cost what a
/// cone's dozens would, and at 20 px on screen nobody can tell.
fn addArrowHead(batch: *Batch, neck: Vec, tip: Vec, direction: Vec, half_width: f32, eye: Vec, color: [4]f32) !void {
    const to_eye = eye - neck;
    const side = math.cross3(direction, to_eye);
    if (math.length3(side)[0] < 1e-9) return;
    const offset = math.normalize3(side) * math.splat3(half_width);
    try batch.addTriangle(tip, neck + offset, neck - offset, color);
}

fn addPlaneSquare(batch: *Batch, frame: Frame, normal: Axis, color: [4]f32) !void {
    const axes = planeAxes(frame, normal);
    const first = frame.axisDir(axes[0]);
    const second = frame.axisDir(axes[1]);
    const start = frame.px(plane_start_px);
    const end = start + frame.px(plane_size_px);
    const corners = [4]Vec{
        frame.origin + first * math.splat3(start) + second * math.splat3(start),
        frame.origin + first * math.splat3(end) + second * math.splat3(start),
        frame.origin + first * math.splat3(end) + second * math.splat3(end),
        frame.origin + first * math.splat3(start) + second * math.splat3(end),
    };
    var fill = color;
    fill[3] *= plane_fill_alpha;
    try batch.addQuad(corners[0], corners[1], corners[2], corners[3], fill);
    // The outline is a hairline, not a ribbon: a square this small reads better
    // with a crisp edge than with a thick one.
    for (0..4) |index| {
        try batch.addLine(corners[index], corners[(index + 1) % 4], color);
    }
}

fn buildRotate(batch: *Batch, frame: Frame, view: View, eye: Vec, hover: ?Handle, active: ?Handle) !void {
    const width = frame.px(ring_width_px);
    const outline_width = frame.px(ring_width_px + outline_px * 2);
    for (0..3) |index| {
        const axis: Axis = @fromBackingInt(@intCast(index));
        if (frame.planar != null and frame.depthAxis() != axis) continue;
        const handle: Handle = .{ .axis = axis };
        const color = colorFor(handle, axis_colors[index], hover, active);
        try addRing(batch, frame.origin, frame.axisDir(axis), frame.px(ring_radius_px), outline_width, eye, outlineFor(color));
        try addRing(batch, frame.origin, frame.axisDir(axis), frame.px(ring_radius_px), width, eye, color);
    }
    if (frame.planar == null) {
        const color = colorFor(.screen, screen_color, hover, active);
        const facing = math.normalize3(view.eye() - frame.origin);
        try addRing(batch, frame.origin, facing, frame.px(view_ring_radius_px), outline_width, eye, outlineFor(color));
        try addRing(batch, frame.origin, facing, frame.px(view_ring_radius_px), width, eye, color);
    }
}

fn addRing(batch: *Batch, origin: Vec, axis: Vec, radius: f32, width: f32, eye: Vec, color: [4]f32) !void {
    const basis = ringBasis(axis);
    var previous = ringEdge(origin, basis, radius, width, eye, 0);
    for (1..ring_segments + 1) |step| {
        const angle = std.math.tau * @as(f32, @floatFromInt(step % ring_segments)) / @as(f32, @floatFromInt(ring_segments));
        const edge = ringEdge(origin, basis, radius, width, eye, angle);
        // Adjacent segments share both edge vertices. Independent ribbons had
        // wedge-shaped gaps at every join, most visible in the dark outlines.
        try batch.addQuad(previous[0], edge[0], edge[1], previous[1], color);
        previous = edge;
    }
}

fn ringEdge(origin: Vec, basis: [2]Vec, radius: f32, width: f32, eye: Vec, angle: f32) [2]Vec {
    const radial = basis[0] * math.splat3(@cos(angle)) + basis[1] * math.splat3(@sin(angle));
    const point = origin + radial * math.splat3(radius);
    const tangent = basis[1] * math.splat3(@cos(angle)) - basis[0] * math.splat3(@sin(angle));
    const facing = math.cross3(tangent, eye - point);
    const side = if (math.length3(facing)[0] > 1e-9) math.normalize3(facing) else radial;
    const offset = side * math.splat3(width * 0.5);
    return .{ point - offset, point + offset };
}

fn buildScale(batch: *Batch, frame: Frame, view: View, eye: Vec, hover: ?Handle, active: ?Handle) !void {
    const shaft = frame.px(shaft_width_px);
    const shaft_outline = frame.px(shaft_width_px + outline_px * 2);
    for (0..3) |index| {
        const axis: Axis = @fromBackingInt(@intCast(index));
        if (!frame.offersAxis(axis)) continue;
        const handle: Handle = .{ .axis = axis };
        const color = colorFor(handle, axis_colors[index], hover, active);
        const direction = frame.axisDir(axis);
        const from = frame.origin + direction * math.splat3(frame.px(handle_start_px));
        const tip = frame.origin + direction * math.splat3(frame.px(handle_length_px));
        try batch.addRibbon(from, tip, shaft_outline, eye, outlineFor(color));
        try addFacingSquare(batch, tip, view, frame.px(scale_box_px + outline_px), outlineFor(color));
        try batch.addRibbon(from, tip, shaft, eye, color);
        try addFacingSquare(batch, tip, view, frame.px(scale_box_px), color);
    }
    const color = colorFor(.screen, screen_color, hover, active);
    try addFacingSquare(batch, frame.origin, view, frame.px(uniform_box_px + outline_px), outlineFor(color));
    try addFacingSquare(batch, frame.origin, view, frame.px(uniform_box_px), color);
}

/// A camera-facing square — the "cube" at the end of a scale axis. Facing the
/// camera means it is the same size and shape from anywhere, which is what a
/// screen-space handle wants; a real cube would foreshorten.
fn addFacingSquare(batch: *Batch, center: Vec, view: View, half: f32, color: [4]f32) !void {
    const inverse = zm.inverse(view.view);
    const right = math.normalize3(math.vec3(inverse[0][0], inverse[0][1], inverse[0][2]));
    const up = math.normalize3(math.vec3(inverse[1][0], inverse[1][1], inverse[1][2]));
    const dx = right * math.splat3(half);
    const dy = up * math.splat3(half);
    try batch.addQuad(center - dx - dy, center + dx - dy, center + dx + dy, center - dx + dy, color);
}

/// The construction grid drawn while `Ctrl` is held: a `snap.grid`-spaced
/// lattice on the plane through the gizmo, perpendicular to whichever of its
/// axes points most directly at the camera — the plane you are most face-on to,
/// which is the one a drag is most likely happening in.
pub fn buildSnapGrid(batch: *Batch, frame: Frame, view: View, snap: Snap) !void {
    if (!(snap.grid > 0)) return;
    const look = view.forward();
    var normal_index: usize = 0;
    var best: f32 = -1;
    for (frame.basis, 0..) |axis, index| {
        const alignment = @abs(math.dot3(axis, look)[0]);
        if (alignment > best) {
            best = alignment;
            normal_index = index;
        }
    }
    const pair = planeAxes(frame, @fromBackingInt(@intCast(normal_index)));
    const first = frame.axisDir(pair[0]);
    const second = frame.axisDir(pair[1]);
    // Anchor the lattice to the world grid, not to the gizmo, or the lines
    // would slide with the object and stop meaning anything.
    const center = frame.origin -
        first * math.splat3(math.dot3(frame.origin, first)[0] - snapTo(math.dot3(frame.origin, first)[0], snap.grid)) -
        second * math.splat3(math.dot3(frame.origin, second)[0] - snapTo(math.dot3(frame.origin, second)[0], snap.grid));
    const extent = @as(f32, @floatFromInt(grid_half_cells)) * snap.grid;
    var step: i32 = -grid_half_cells;
    while (step <= grid_half_cells) : (step += 1) {
        const offset = @as(f32, @floatFromInt(step)) * snap.grid;
        try batch.addLine(
            center + first * math.splat3(offset) - second * math.splat3(extent),
            center + first * math.splat3(offset) + second * math.splat3(extent),
            grid_color,
        );
        try batch.addLine(
            center + second * math.splat3(offset) - first * math.splat3(extent),
            center + second * math.splat3(offset) + first * math.splat3(extent),
            grid_color,
        );
    }
}

test {
    _ = @import("gizmo_tests.zig");
}
