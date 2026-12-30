//! What the preview pane renders: the session's live `World` (what the agent
//! edits through the ops is what you see) drawn by the shared `WorldRenderer`
//! into an offscreen colour target the pane wraps as a dvui texture. Holds the
//! editor's fly camera; the game camera comes from the scene. Play / Pause /
//! Stop go through the ops so the overlay and the agent share one state.
//!
//! HUD text is drawn into the **same** target right after the world pass,
//! by an overlay this scene owns: what the pane shows and what `ops.screenshot`
//! writes are one picture, so the agent sees the HUD it asked for.
//!
//! Colour space: see `gpu/world_renderer.zig` (RGBA8Unorm, display-referred).
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const ops_mod = @import("../ops/ops.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const world_water = @import("../gpu/world_water.zig");
const headless = @import("../gpu/headless.zig");
const hud_dvui = @import("../gpu/hud_dvui.zig");
const pipeline_share = @import("../gpu/pipeline_share.zig");
const debug_overlay = @import("../gpu/debug_overlay.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const preview_measure = @import("preview_measure.zig");

const Vec = math.Vec;
const Mat = math.Mat;
const Camera = camera_mod.Camera;
const WorldRenderer = world_renderer.WorldRenderer;
const ColorTarget = world_renderer.ColorTarget;
const log = @import("../util/log.zig").scoped(.preview);

/// Which view matrix the pipeline uses.
pub const CameraKind = enum { editor, game };

/// Format of the offscreen colour target.
pub const target_format = world_renderer.target_format;

const z_near = world_renderer.z_near;
const z_far = world_renderer.z_far;

/// The editor's free-flying camera: yaw/pitch around a position, right-handed, Y up.
pub const FlyCamera = struct {
    pos: Vec,
    /// Radians around +Y; 0 looks down −Z.
    yaw: f32,
    /// Radians above the horizon.
    pitch: f32,
    fov_y: f32 = math.toRadians(55.0),
    near: f32 = z_near,
    far: f32 = z_far,

    /// Orthographic when the project is 2D (`PreviewScene.syncProjection`
    /// copies it from the scene's own camera): the editor must show a top-down
    /// or side-scrolling game the way the game does, and there is no third axis
    /// worth flying along in one.
    mode: components.ProjectionMode = .perspective,
    /// Half-height of the orthographic view, in metres. The wheel edits this
    /// (zoom) instead of moving the camera when `mode` is orthographic.
    ortho_size: f32 = 10.0,
    /// Fly speed multiplier, wound by the wheel while a look-drag is held —
    /// the standard "the wheel changes how fast you fly" of every 3D editor.
    speed_scale: f32 = 1.0,

    pub const look_sensitivity: f32 = 0.0035;
    pub const move_speed: f32 = 4.0;
    pub const boost_factor: f32 = 3.0;
    pub const dolly_step: f32 = 0.6;
    /// One wheel notch of fly-speed change, and the range it stays inside.
    pub const speed_step: f32 = 1.25;
    pub const min_speed_scale: f32 = 0.05;
    pub const max_speed_scale: f32 = 40.0;
    /// Zoom limits for the orthographic (2D) mode.
    pub const min_ortho_size: f32 = 0.25;
    pub const max_ortho_size: f32 = 5000.0;
    /// How far in front of a perspective camera `lookPoint` sits — where the
    /// add palette drops a new entity. Far enough to see it whole, near enough
    /// to reach with one drag.
    pub const placement_distance: f32 = 6.0;
    const pitch_limit: f32 = math.toRadians(89.0);

    /// Below this, a direction's horizontal part is nothing and its yaw is
    /// undefined — a camera pointing straight up or straight down. One part in
    /// 10⁴ of a unit vector: far above float noise, far below a pitch anyone
    /// can aim by hand.
    const vertical_epsilon: f32 = 1e-4;

    /// A camera at `pos` aimed at `target`.
    ///
    /// ⚠ **A straight-up or straight-down target keeps yaw 0**, it does not
    /// take `atan2`'s answer. `atan2(-0.0, -0.0)` is **-pi** in IEEE, so a
    /// camera aimed at a point directly below itself used to come out facing
    /// backwards — which for a top-down project is the game's picture rotated
    /// 180 degrees. `aim` is the door that can say which way is up in that
    /// case; this one has nothing to go on and stays level.
    pub fn lookingAt(pos: Vec, target: Vec) FlyCamera {
        const dir = math.normalize3(target - pos);
        const horizontal = @sqrt(dir[0] * dir[0] + dir[2] * dir[2]);
        return .{
            .pos = pos,
            .yaw = if (horizontal > vertical_epsilon) std.math.atan2(-dir[0], -dir[2]) else 0,
            .pitch = std.math.asin(std.math.clamp(dir[1], -1.0, 1.0)),
        };
    }

    /// Point the camera along `direction`, with `up_hint` deciding which way is
    /// up **when the direction is vertical** and yaw alone cannot say. The
    /// position is not touched.
    ///
    /// This is the one thing a yaw/pitch camera cannot express and a scene's
    /// `Camera` entity can: straight down leaves a whole degree of freedom
    /// open, and which way the world's `-z` lies on screen is exactly it.
    pub fn aim(self: *FlyCamera, direction: Vec, up_hint: Vec) void {
        const dir = math.normalize3(direction);
        if (!std.math.isFinite(dir[0])) return;
        self.pitch = std.math.asin(std.math.clamp(dir[1], -1.0, 1.0));
        const horizontal = @sqrt(dir[0] * dir[0] + dir[2] * dir[2]);
        if (horizontal > vertical_epsilon) {
            self.yaw = std.math.atan2(-dir[0], -dir[2]);
            return;
        }
        // Straight up or down. `up()` at pitch ±90° is (∓sin yaw, 0, ∓cos yaw),
        // so the yaw that puts `up_hint` at the top of the screen is the
        // `atan2` of that — mirrored when the camera looks UP rather than down.
        const flip: f32 = if (dir[1] < 0) 1 else -1;
        const hint_horizontal = @sqrt(up_hint[0] * up_hint[0] + up_hint[2] * up_hint[2]);
        if (hint_horizontal <= vertical_epsilon) return; // nothing to go on: keep the yaw
        self.yaw = std.math.atan2(-flip * up_hint[0], -flip * up_hint[2]);
    }

    /// Unit view direction.
    pub fn forward(self: *const FlyCamera) Vec {
        const cos_pitch = @cos(self.pitch);
        return math.vec3(-@sin(self.yaw) * cos_pitch, @sin(self.pitch), -@cos(self.yaw) * cos_pitch);
    }

    /// Unit right vector — **arithmetic, not a cross product**.
    ///
    /// It is `cross3(forward(), vec3_up)` normalised for every pitch off the
    /// poles, and it is still defined AT them: at pitch ±90° that cross product
    /// is a vector of length 4e-8 whose direction is float noise.
    pub fn right(self: *const FlyCamera) Vec {
        return math.vec3(@cos(self.yaw), 0, -@sin(self.yaw));
    }

    /// The camera's own up: the world up rotated into the view, i.e. which way
    /// is the top of the picture.
    ///
    /// `cross3(right(), forward())`, spelled out. It is `vec3_up` exactly while
    /// the camera is level, always a unit vector, and **always perpendicular to
    /// `forward()`** — including straight down, which is the whole reason
    /// `viewMatrix` uses it instead of `vec3_up`.
    pub fn up(self: *const FlyCamera) Vec {
        const sin_pitch = @sin(self.pitch);
        return math.vec3(@sin(self.yaw) * sin_pitch, @cos(self.pitch), @cos(self.yaw) * sin_pitch);
    }

    /// **Come up seeing what the game sees when the project turns out to be 2D.**
    ///
    /// Called every frame by `PreviewScene.syncProjection`; only the SWITCH of
    /// projection does anything, so the zoom and the angle the user then chooses
    /// are theirs and are not reset under them. On the switch INTO orthographic
    /// the editor camera takes the scene camera's whole pose — position,
    /// direction, which way is up, and the orthographic size — because "the
    /// editor shows a top-down game the way the game does" is a statement about
    /// the vantage and not only about the projection: aiming a camera left at
    /// (4.2, 3.0, 5.2) straight down shows a corner of the level at best.
    pub fn adoptProjection(self: *FlyCamera, game: world_renderer.EntityCamera) void {
        if (self.mode == game.mode) return;
        self.mode = game.mode;
        if (game.mode != .orthographic) return;
        self.pos = game.pos;
        self.ortho_size = game.ortho_size;
        self.aim(game.forward, game.up);
    }

    /// Turn by mouse deltas in pixels (right = positive x, down = positive y).
    pub fn look(self: *FlyCamera, dx: f32, dy: f32) void {
        self.yaw -= dx * look_sensitivity;
        self.pitch = std.math.clamp(self.pitch - dy * look_sensitivity, -pitch_limit, pitch_limit);
    }

    /// Move in camera space by `distance` metres along each axis weight.
    pub fn moveLocal(self: *FlyCamera, fwd: f32, strafe: f32, rise: f32, distance: f32) void {
        const motion = self.forward() * math.splat3(fwd) + self.right() * math.splat3(strafe) + math.vec3_up * math.splat3(rise);
        if (math.length3(motion)[0] < 0.0001) return;
        self.pos = self.pos + math.normalize3(motion) * math.splat3(distance);
    }

    /// Wheel dolly: positive `steps` moves forward.
    pub fn dolly(self: *FlyCamera, steps: f32) void {
        self.pos = self.pos + self.forward() * math.splat3(steps * dolly_step);
    }

    /// Type-erased camera for the renderer.
    pub fn camera(self: *const FlyCamera) Camera {
        return Camera.init(self, &vtable);
    }

    /// ⚠ **`lookToRh` with the camera's OWN up, never `lookAtRh(pos, pos +
    /// forward, vec3_up)`.** Both halves of that expression fail on a top-down
    /// project, and the failure is a silently black picture:
    ///
    ///  - `pos + forward()` rounds back in f32 (4.2 + 3.8e-15 IS 4.2), so the
    ///    `eye - focus` inside `lookAtRh` recovers exactly (0, 1, 0);
    ///  - which is parallel to `vec3_up`, so `normalize3(cross3(up, az))` is
    ///    `normalize3` of the zero vector — NaN, spread across all sixteen
    ///    entries, and nothing downstream rasterises.
    ///
    /// `up()` is perpendicular to `forward()` at every pitch, and it agrees
    /// with `vec3_up` to the last float whenever the camera is off the poles,
    /// so this is the same matrix the perspective view always had
    /// (`preview_2d_tests.zig` pins both halves).
    pub fn viewMatrix(self: *const FlyCamera) Mat {
        return math.lookToRh(self.pos, self.forward(), self.up());
    }

    pub fn projectionMatrix(self: *const FlyCamera, aspect: f32) Mat {
        return switch (self.mode) {
            .perspective => math.perspectiveFovRh(self.fov_y, aspect, self.near, self.far),
            // `orthographicOffCenterRh` takes TOP before BOTTOM (not glOrtho's
            // order): top must be the larger number or the whole image is
            // mirrored vertically and nothing says so.
            .orthographic => math.orthographicOffCenterRh(
                -self.ortho_size * aspect,
                self.ortho_size * aspect,
                self.ortho_size,
                -self.ortho_size,
                self.near,
                self.far,
            ),
        };
    }

    /// Orbit around `pivot`, keeping the distance to it: the same yaw/pitch a
    /// look-drag applies, with the position swung back onto the new direction.
    /// `Alt + drag`.
    pub fn orbit(self: *FlyCamera, dx: f32, dy: f32, pivot: Vec) void {
        const offset = self.pos - pivot;
        const distance = math.length3(offset)[0];
        self.look(dx, dy);
        // A camera sitting exactly on the pivot has no orbit to do; back it off
        // to a sane distance rather than dividing by zero.
        const radius = if (distance > 0.001) distance else 1.0;
        self.pos = pivot - self.forward() * math.splat3(radius);
    }

    /// Slide the camera in its own screen plane by a pixel delta — middle-drag.
    /// `world_per_pixel` comes from the caller, which knows the viewport.
    pub fn panScreen(self: *FlyCamera, dx: f32, dy: f32, world_per_pixel: f32) void {
        const screen_up = math.normalize3(math.cross3(self.right(), self.forward()));
        self.pos = self.pos - self.right() * math.splat3(dx * world_per_pixel) + screen_up * math.splat3(dy * world_per_pixel);
    }

    /// Wheel dolly along an arbitrary direction — the ray through the pointer,
    /// so the wheel moves toward what is under the cursor rather than toward
    /// the centre of the screen. Orthographic mode zooms instead (see `zoom`).
    pub fn dollyAlong(self: *FlyCamera, direction: Vec, steps: f32) void {
        const unit = math.normalize3(direction);
        if (!std.math.isFinite(unit[0])) return;
        self.pos = self.pos + unit * math.splat3(steps * dolly_step * self.speed_scale);
    }

    /// Orthographic zoom about a world point under the cursor: shrink the view
    /// and slide the camera so that point stays where it is on screen.
    pub fn zoomAt(self: *FlyCamera, focus: Vec, steps: f32) void {
        const before = self.ortho_size;
        const factor = std.math.pow(f32, 1.0 / 1.2, steps);
        self.ortho_size = std.math.clamp(before * factor, min_ortho_size, max_ortho_size);
        const ratio = self.ortho_size / before;
        // The focus point keeps its screen position when the camera moves the
        // same fraction of the way toward it as the view shrank.
        const offset = self.pos - focus;
        const flattened = offset - self.forward() * math.splat3(math.dot3(offset, self.forward())[0]);
        self.pos = self.pos - flattened * math.splat3(1.0 - ratio);
    }

    /// Wind the fly speed up or down (the wheel during a look-drag).
    pub fn nudgeSpeed(self: *FlyCamera, steps: f32) void {
        const factor = std.math.pow(f32, speed_step, steps);
        self.speed_scale = std.math.clamp(self.speed_scale * factor, min_speed_scale, max_speed_scale);
    }

    /// Frame a bounding sphere: keep the current direction, back off far enough
    /// for the sphere to fit the vertical field of view (with a little air), and
    /// aim at its centre. `F` and `Home`.
    pub fn frameSphere(self: *FlyCamera, center: Vec, radius: f32) void {
        const safe_radius = @max(radius, 0.25);
        switch (self.mode) {
            .orthographic => {
                self.ortho_size = std.math.clamp(safe_radius * 1.2, min_ortho_size, max_ortho_size);
                // Stay on the same side, just centred and far enough not to clip.
                self.pos = center - self.forward() * math.splat3(@max(safe_radius * 4, self.near + safe_radius));
            },
            .perspective => {
                const half_fov = @max(self.fov_y * 0.5, 0.05);
                const distance = safe_radius / @sin(half_fov) * 1.15;
                self.pos = center - self.forward() * math.splat3(distance);
            },
        }
    }

    pub fn position(self: *const FlyCamera) Vec {
        return self.pos;
    }

    /// **Where a new entity should land**: the point the camera is looking at,
    /// handed to the drawer's add palette every frame
    /// (`InspectDrawer.setPlacement`) so a spawned cube appears in view instead
    /// of at the origin behind the reader.
    ///
    /// Perspective: `placement_distance` metres along the view direction.
    /// Orthographic (a 2D project): the point on the view ray **closest to the
    /// world origin** — a side-scroller's content is the z = 0 plane and a
    /// top-down game's the y = 0 one, and a fixed distance along a view axis
    /// that starts `radius × 4` back would drop things in front of both.
    pub fn lookPoint(self: *const FlyCamera) Vec {
        const direction = self.forward();
        if (self.mode == .orthographic) {
            const along = -math.dot3(self.pos, direction)[0];
            return self.pos + direction * math.splat3(along);
        }
        return self.pos + direction * math.splat3(placement_distance);
    }

    const vtable = Camera.vtableFor(FlyCamera);
};

pub const PreviewScene = struct {
    device: wgpu.WGPUDevice,
    instance: wgpu.WGPUInstance,
    /// What the device's pipelines are made from is kept for this one (`gpu/pipeline_share.zig`).
    keeps_pipelines: bool,
    session: *Session,
    renderer: WorldRenderer,
    target: ?ColorTarget = null,
    editor_camera: FlyCamera,
    active_camera: CameraKind = .editor,
    /// The HUD layer over the preview target, or null when dvui could not be
    /// given a window (the preview then simply shows no `Label`s).
    overlay: ?*hud_dvui.HudOverlay = null,
    /// The overlay bar's HUD toggle: off skips the collect entirely.
    show_hud: bool = true,
    /// The debug-draw layers a `screenshot` asks for, built for the
    /// screenshot's own camera and size (`gpu/debug_overlay.zig`). The live
    /// picture's are in the pane's own batch, beside the gizmo.
    debug: debug_overlay.DebugOverlay,
    /// What a measured picture is drawn into (`preview_measure.zig`), from a
    /// report's first to the next live one.
    measured: ?ColorTarget = null,

    /// Create the shared renderer over the editor's device (no target yet),
    /// pointed at the session's project for `assets/`.
    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, instance: wgpu.WGPUInstance, session: *Session) PreviewScene {
        // Light that bounces comes in behind the frames through what is kept there
        // (`gpu/light_behind.zig`).
        const keeps_pipelines = !pipeline_share.isKept(device);
        if (keeps_pipelines) pipeline_share.enable(device, instance) catch {};
        var renderer = WorldRenderer.init(allocator, device, queue);
        renderer.setAssetRoot(session.project.root);
        // The procedural worlds stream in the Session's pump around the camera
        // this pane draws with; the renderer draws what has landed.
        renderer.chunk_source = &session.procgen.registry;
        // The preview target's format, not the swapchain's: dvui's pipeline is
        // built for exactly one. `false` keeps the editor's own design-system
        // theme (the HUD inherits it rather than resetting it to the default).
        const overlay = hud_dvui.HudOverlay.create(allocator, device, queue, target_format, false) catch null;
        return .{
            .device = device,
            .instance = instance,
            .session = session,
            .keeps_pipelines = keeps_pipelines,
            .renderer = renderer,
            .editor_camera = FlyCamera.lookingAt(math.vec3(4.2, 3.0, 5.2), math.vec3(0, 0.6, 0)),
            .overlay = overlay,
            .debug = .init(allocator),
        };
    }

    /// Release the target, the HUD and the renderer (the session outlives the preview).
    pub fn deinit(self: *PreviewScene) void {
        if (self.overlay) |live| live.destroy();
        self.overlay = null;
        if (self.target) |*target| target.deinit();
        self.target = null;
        preview_measure.release(self);
        self.debug.deinit();
        self.renderer.deinit();
        if (self.keeps_pipelines) pipeline_share.disable(self.device);
    }

    /// (Re)create the colour target at `width × height` pixels. The caller must
    /// have unwrapped the previous view from dvui first.
    pub fn recreateTarget(self: *PreviewScene, width: u32, height: u32) !void {
        if (self.target) |*target| target.deinit();
        self.target = null;
        self.target = try ColorTarget.create(self.device, width, height);
        log.info("preview target {d}x{d}", .{ width, height });
    }

    /// The colour view dvui samples, once a target exists.
    pub fn targetView(self: *const PreviewScene) ?wgpu.WGPUTextureView {
        const target = self.target orelse return null;
        return target.view;
    }

    pub fn playState(self: *const PreviewScene) api.PlayState {
        return self.session.play_state;
    }

    pub fn play(self: *PreviewScene) void {
        self.setPlayState(.playing);
    }

    pub fn pause(self: *PreviewScene) void {
        self.setPlayState(.paused);
    }

    /// Stop and restore the world to its state before Play.
    pub fn stop(self: *PreviewScene) void {
        self.setPlayState(.stopped);
    }

    fn setPlayState(self: *PreviewScene, state: api.PlayState) void {
        self.session.ops().setPlayState(state) catch |err| log.err("{s} failed: {s}", .{ @tagName(state), @errorName(err) });
    }

    pub fn toggleCamera(self: *PreviewScene) void {
        self.active_camera = if (self.active_camera == .editor) .game else .editor;
    }

    /// Keep the editor's own camera in the project's projection: a scene whose
    /// camera is orthographic is a 2D game (the top-down and platformer
    /// templates), and the editor has to show it the way the game does — flying
    /// a perspective camera around a 2D level is meaningless, and the gizmo's
    /// planar mode keys off the projection rather than off a mode flag anyone
    /// has to set (`gizmo.Frame`).
    ///
    /// Only the SWITCH does anything: the zoom, the pan and the angle the user
    /// then chooses are theirs, and are not reset every frame. Called once per
    /// frame from the preview pane's settle pass. The rule itself is
    /// `FlyCamera.adoptProjection`, which is pure and testable without a device
    /// (`preview_2d_tests.zig`).
    pub fn syncProjection(self: *PreviewScene) void {
        self.editor_camera.adoptProjection(world_renderer.gameCamera(&self.session.world));
    }

    /// Live entity count for the status strip.
    pub fn entityCount(self: *const PreviewScene) usize {
        return self.session.world.entityCount();
    }

    /// Have made what the session's scene is drawn through
    /// (`WorldRenderer.warmScene`), once for each scene.
    pub fn warm(self: *PreviewScene, wait: bool) void {
        self.renderer.warmScene(&self.session.world, &self.session.prefabs, self.session.project.manifest().rendering orelse .{}, wait);
    }

    /// Render the session's world into the target, then the HUD over it. No-op
    /// until `recreateTarget` ran.
    pub fn render(self: *PreviewScene) !void {
        const target = self.target orelse return;
        preview_measure.release(self);
        // **Between the last two fixed steps** (docs/RENDERING.md -> "Smooth
        // motion"): the bodies, the game camera and the scene clock drawn at
        // one moment, a step behind real time and as even as it. Null while
        // stopped or paused, which draws the world exactly as it is.
        const presentation = self.session.presentation();
        var game_camera = world_renderer.gameCameraAt(&self.session.world, presentation);
        const camera: Camera = switch (self.active_camera) {
            .editor => self.editor_camera.camera(),
            .game => game_camera.camera(),
        };
        const eye = camera.position();
        self.session.setProcgenFocus(.{ eye[0], eye[1], eye[2] });
        // For this render only: a screenshot through the same renderer draws
        // the last step exactly.
        self.renderer.presentation = presentation;
        defer self.renderer.presentation = null;
        // A scene opened meanwhile, or played, keeps nobody waiting.
        self.warm(false);
        // What the picture costs, in its place, while somebody looks at that:
        // the screens over it would be in the way.
        self.renderer.views.shown = self.session.debug_view;
        defer self.renderer.views.shown = .none;
        self.renderer.assets.showPhotos(&self.session.photos.album);
        try self.renderer.renderWithSettings(&self.session.world, camera, &target, self.session.shownElapsed(presentation), self.session.project.manifest().rendering orelse .{});
        if (self.session.debug_view == .none) self.drawHud(target.view, target.width, target.height);
    }

    /// View and projection of the active camera (the same choice `render`
    /// makes), at `aspect`. What the inspect drawer's picking unprojects the
    /// pointer through (`inspect_drawer.rayThroughPixel`) and what the
    /// selection outline projects back onto — the drawer never touches the
    /// renderer directly, only these two matrices.
    pub const CameraMatrices = struct { view: Mat, proj: Mat };

    pub fn cameraMatrices(self: *const PreviewScene, aspect: f32) CameraMatrices {
        // The camera the frame was drawn from, so a click picks what it shows.
        var game_camera = world_renderer.gameCameraAt(&self.session.world, self.session.presentation());
        const camera: Camera = switch (self.active_camera) {
            .editor => self.editor_camera.camera(),
            .game => game_camera.camera(),
        };
        return .{ .view = camera.viewMatrix(), .proj = camera.projectionMatrix(aspect) };
    }

    /// The HUD pass over an already-rendered target, when the toggle is on.
    fn drawHud(self: *PreviewScene, view: wgpu.WGPUTextureView, width: u32, height: u32) void {
        if (!self.show_hud) return;
        const overlay = self.overlay orelse return;
        self.session.ui_width = width;
        self.session.ui_height = height;
        @import("../gpu/screen_overlay.zig").draw(self.session, overlay, &self.renderer, view, width, height);
    }

    /// The overlay bar's HUD button.
    pub fn toggleHud(self: *PreviewScene) void {
        self.show_hud = !self.show_hud;
    }

    /// The screenshot backend for the session: renders at the requested size
    /// with the live editor camera or the scene's camera and reads back.
    pub fn sessionRenderer(self: *PreviewScene) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &renderer_vtable };
    }

    const renderer_vtable = ops_mod.Renderer.VTable{ .render = renderForSession, .isMaking = isMaking, .renderSession = renderSessionScreens, .invalidateAsset = invalidateForSession, .expectAsset = expectForSession, .renderPose = renderPoseScreens, .renderFrame = preview_measure.renderFrame, .describeFrame = preview_measure.describeFrame, .describeMemory = preview_measure.describeMemory, .compileNs = preview_measure.compileNs, .followPaths = followPathsForSession };

    /// Whether a picture of `world` would wait for its screen shader or a water's now.
    fn isMaking(ctx: *anyopaque, world: *const @import("../ecs/world.zig").World) bool {
        const self: *PreviewScene = @ptrCast(@alignCast(ctx));
        return self.renderer.screen_shaders.isMaking(&self.renderer, world) or world_water.isMaking(&self.renderer, world);
    }

    /// Go on with the path-traced picture the agent waits for, between two frames.
    fn followPathsForSession(ctx: *anyopaque, nanoseconds: u64) anyerror!bool {
        const self: *PreviewScene = @ptrCast(@alignCast(ctx));
        return headless.followPaths(&self.renderer, nanoseconds);
    }

    /// A saved camera view, through the preview's own renderer and HUD — what
    /// the agent's `screenshot` with a bookmark draws while the editor is open.
    fn renderPoseScreens(ctx: *anyopaque, allocator: std.mem.Allocator, session: *Session, pose: api.CameraPose, width: u32, height: u32) anyerror![]u8 {
        const self: *PreviewScene = @ptrCast(@alignCast(ctx));
        var camera = headless.poseCamera(pose);
        return self.renderShot(allocator, session, camera.camera(), width, height);
    }

    /// A screenshot of `session` from `camera`: the HUD when the toggle is on,
    /// and the debug-draw layers the op asked for — never the pane's own
    /// overlay (its gizmo is sized for the preview's camera, not this one).
    fn renderShot(self: *PreviewScene, allocator: std.mem.Allocator, session: *Session, camera: Camera, width: u32, height: u32) anyerror![]u8 {
        const saved = debug_overlay.swapOverlay(&self.renderer, self.debug.prepare(session, session.render_debug_draw, camera, width, height, 1));
        defer _ = debug_overlay.swapOverlay(&self.renderer, saved);
        // One whose light is path-traced has none of this.
        if (session.window_light.takes and session.render_path_traced == null) {
            const environment = @import("../components/environment.zig").active(&session.world);
            // As much of it as the window makes: a lower picture quality makes less than the scene asks for.
            const level = self.renderer.frame_rate.levelOf(self.session.project.manifest().rendering orelse .{});
            const bounced = if (environment) |component| level.bounces(component.bounced_light) else .off;
            self.renderer.bounced.as_window = !@import("../gpu/light_behind.zig").reaches(&self.renderer, bounced);
            session.window_light.lacks = self.renderer.bounced.as_window;
        }
        defer self.renderer.bounced.as_window = false;
        return headless.renderSessionToPixels(allocator, &self.renderer, self.instance, session, camera, width, height, if (self.show_hud or session.picture == .player) self.overlay else null);
    }

    fn invalidateForSession(ctx: *anyopaque, path: []const u8) void {
        const self: *PreviewScene = @ptrCast(@alignCast(ctx));
        self.renderer.invalidateAsset(path);
    }

    fn expectForSession(ctx: *anyopaque, path: []const u8, box: gltf.Bounds) void {
        const self: *PreviewScene = @ptrCast(@alignCast(ctx));
        self.renderer.expectAsset(path, box);
    }

    fn renderForSession(ctx: *anyopaque, allocator: std.mem.Allocator, world: *const @import("../ecs/world.zig").World, choice: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        const self: *PreviewScene = @ptrCast(@alignCast(ctx));
        var game_camera = world_renderer.gameCamera(world);
        const camera: Camera = switch (choice) {
            .editor => self.editor_camera.camera(),
            .game => game_camera.camera(),
        };
        // The screenshot renders the HUD too, at the requested size — the
        // overlay lays out per target, so a 4K shot is not a scaled 720p one.
        const overlay = if (self.show_hud) self.overlay else null;
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, self.instance, world, camera, width, height, time, overlay, self.session.project.manifest().rendering orelse .{});
    }

    fn renderSessionScreens(ctx: *anyopaque, allocator: std.mem.Allocator, session: *Session, choice: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        const self: *PreviewScene = @ptrCast(@alignCast(ctx));
        var game_camera = world_renderer.gameCamera(&session.world);
        const camera: Camera = switch (choice) {
            .editor => self.editor_camera.camera(),
            .game => game_camera.camera(),
        };
        return self.renderShot(allocator, session, camera, width, height);
    }
};

test "fly camera aims at its target" {
    const cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    const dir = cam.forward();
    try std.testing.expectApproxEqAbs(@as(f32, 0), dir[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), dir[1], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, -1), dir[2], 0.0001);

    const side = FlyCamera.lookingAt(math.vec3(5, 0, 0), math.vec3(0, 0, 0));
    try std.testing.expectApproxEqAbs(@as(f32, -1), side.forward()[0], 0.0001);
}

test "fly camera orbits around a pivot without changing its distance" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    const pivot = math.vec3(0, 0, 0);
    const before = math.length3(cam.pos - pivot)[0];
    cam.orbit(120, 40, pivot);
    const after = math.length3(cam.pos - pivot)[0];
    try std.testing.expectApproxEqAbs(before, after, 1e-3);
    // Still looking at the pivot, from somewhere else.
    const to_pivot = math.normalize3(pivot - cam.pos);
    const facing = cam.forward();
    try std.testing.expect(math.dot3(to_pivot, facing)[0] > 0.999);
    try std.testing.expect(@abs(cam.pos[0]) > 0.01);
}

test "fly camera pans in its own screen plane" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    cam.panScreen(100, 0, 0.01);
    // Dragging right moves the camera LEFT, so the scene slides right with the
    // pointer.
    try std.testing.expectApproxEqAbs(@as(f32, -1), cam.pos[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 5), cam.pos[2], 1e-4);
    cam.panScreen(0, 100, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1), cam.pos[1], 1e-4);
}

test "fly camera dollies along an arbitrary direction and refuses a zero one" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    cam.dollyAlong(math.vec3(1, 0, 0), 2);
    try std.testing.expectApproxEqAbs(2 * FlyCamera.dolly_step, cam.pos[0], 1e-4);
    const held = cam.pos;
    cam.dollyAlong(math.vec3(0, 0, 0), 2);
    try std.testing.expectApproxEqAbs(held[0], cam.pos[0], 1e-6);
}

test "the palette's placement point is in front of the camera, and on the plane in 2D" {
    // Perspective: a fixed distance along the view direction.
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    const point = cam.lookPoint();
    try std.testing.expectApproxEqAbs(@as(f32, 0), point[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 5 - FlyCamera.placement_distance), point[2], 1e-4);

    // Orthographic (a 2D project): the point on the view ray closest to the
    // world origin, so a spawned entity lands on the plane the game is on —
    // z = 0 here — however far back the camera sits.
    cam.mode = .orthographic;
    cam.pos = math.vec3(3, 2, 40);
    const planar = cam.lookPoint();
    try std.testing.expectApproxEqAbs(@as(f32, 3), planar[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2), planar[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), planar[2], 1e-3);
}

test "fly speed winds up and down between bounds" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 1), cam.speed_scale, 1e-6);
    cam.nudgeSpeed(2);
    try std.testing.expectApproxEqAbs(FlyCamera.speed_step * FlyCamera.speed_step, cam.speed_scale, 1e-4);
    cam.nudgeSpeed(-100);
    try std.testing.expectApproxEqAbs(FlyCamera.min_speed_scale, cam.speed_scale, 1e-6);
    cam.nudgeSpeed(1000);
    try std.testing.expectApproxEqAbs(FlyCamera.max_speed_scale, cam.speed_scale, 1e-6);
}

test "framing a sphere puts the whole sphere in front of the camera" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    cam.frameSphere(math.vec3(10, 0, 0), 2);
    // Looking the same way, at the right distance, aimed at the centre.
    const to_center = math.normalize3(math.vec3(10, 0, 0) - cam.pos);
    try std.testing.expect(math.dot3(to_center, cam.forward())[0] > 0.999);
    const distance = math.length3(math.vec3(10, 0, 0) - cam.pos)[0];
    // Far enough that the sphere subtends less than the field of view.
    try std.testing.expect(distance > 2.0 / @sin(cam.fov_y * 0.5) * 0.99);
    // A degenerate radius does not put the camera inside the object.
    cam.frameSphere(math.vec3(0, 0, 0), 0);
    try std.testing.expect(math.length3(cam.pos)[0] > 0.2);
}

test "orthographic zoom keeps the point under the cursor where it is" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    cam.mode = .orthographic;
    cam.ortho_size = 10;
    const focus = math.vec3(4, 0, 0);
    cam.zoomAt(focus, 1);
    try std.testing.expect(cam.ortho_size < 10);
    // The focus point's offset from the camera shrank by the same ratio the
    // view did, which is what "it stayed under the cursor" means.
    const ratio = cam.ortho_size / 10.0;
    try std.testing.expectApproxEqAbs(4 * ratio, focus[0] - cam.pos[0], 1e-3);
    // Zoom is bounded.
    cam.zoomAt(focus, 1000);
    try std.testing.expectApproxEqAbs(FlyCamera.min_ortho_size, cam.ortho_size, 1e-5);
}

test "the orthographic projection is not mirrored" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    cam.mode = .orthographic;
    cam.ortho_size = 10;
    const view_proj = math.mul(cam.viewMatrix(), cam.projectionMatrix(1.0));
    // A point ABOVE the origin must land in the upper half of clip space
    // (positive y). `orthographicOffCenterRh` takes top before bottom; the
    // other order silently flips the whole picture.
    const above = math.mul(math.vec4(0, 5, 0, 1), view_proj);
    try std.testing.expect(above[1] > 0);
    const right = math.mul(math.vec4(5, 0, 0, 1), view_proj);
    try std.testing.expect(right[0] > 0);
}

test "fly camera look turns right and clamps pitch" {
    var cam = FlyCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    cam.look(100, 0);
    try std.testing.expect(cam.forward()[0] > 0);
    cam.look(0, -100000);
    try std.testing.expect(cam.pitch <= math.toRadians(89.0) + 0.0001);
}

test {
    _ = preview_measure;
    _ = @import("preview_2d_tests.zig");
}
