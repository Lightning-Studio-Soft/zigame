//! The HUD's draw half: one dedicated `dvui.Window` whose only job is to
//! paint `hud.Item`s over a colour target that has already been rendered.
//!
//! How it works, and why each piece is the way it is:
//!
//! - **A second encoder with `loadOp = Load`.** The world pass finishes and
//!   submits its own encoder (`ForwardPipeline.render`), so the HUD opens a new
//!   one on the same view that *loads* what the world wrote and stores the
//!   result. Nothing about the world renderer changes.
//! - **The renderer is created with the world's target format.** dvui's wgpu
//!   pipeline is built for exactly one colour format; handing it a view of
//!   another is a wgpu panic, not swapped channels. Hosts pass
//!   `world_renderer.target_format` (the preview target, and the frame
//!   `zigame run` draws — the swapchain or its offscreen stand-in,
//!   docs/RENDERING.md -> "The swapchain"); `targetFormat` says which.
//! - **Its own hidden window.** `dvui.Backend`'s platform implementation is
//!   chosen at *compile* time and is a single type, so a second `dvui.Window`
//!   cannot report a size of its own — it would inherit the OS window's, which
//!   is the wrong size for a 640×360 preview target and does not exist at all
//!   in the headless screenshot path. The overlay therefore owns a hidden 64×64
//!   SDL window purely so dvui has a backend for clocks, and then states the
//!   layout size itself (see `beginFrame`). One code path for all three hosts.
//! - **No event routing.** `addAllEvents` is never called for this window, so
//!   every key stays with the game and the editor's own dvui window.
//!
//! Cost is one draw call per label (plus the pass), ~0.1–0.2 ms of CPU for a
//! handful of labels; `last_draw_ns` reports it. See `docs/HUD.md`.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const passes = @import("passes.zig");
const sdl3 = @import("sdl3");
const platform = @import("../platform/window_sdl3.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const hud = @import("hud.zig");
const button_pictures = @import("button_pictures.zig");
const ColorPass = @import("color_pass.zig").ColorPass;
const color_vision = @import("../runtime/color_vision.zig");
const ui_layout = @import("../ui/layout.zig");
const asset_path = @import("../assets/asset_path.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const components = @import("../components/mod.zig");
const project_fonts = @import("../project/fonts.zig");
const text_outline = @import("text_outline.zig");
const paint = @import("paint.zig");
const marks = @import("../ui/marks.zig");
const ModelViews = @import("model_views.zig").ModelViews;

const log = @import("../util/log.zig").scoped(.hud);

/// The hidden window exists only so dvui has a platform backend; nothing is
/// ever laid out against its size (`beginFrame` overrides that), so it is as
/// small as SDL will take.
const hidden_window_size: usize = 64;

pub const Error = error{
    /// SDL could not give us the hidden window the dvui backend needs.
    PlatformUnavailable,
    /// dvui's wgpu renderer or window could not be created.
    BackendError,
    OutOfMemory,
};

/// A `dvui.Window` dedicated to HUD text, plus the wgpu renderer it draws with.
///
/// Heap-allocated (`create`) because `dvui.Window` stores pointers to the two
/// backends living inside this struct: it must never move afterwards.
pub const HudOverlay = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The hidden SDL window backing `platform` (see the file header).
    window: sdl3.video.Window,
    platform: dvui.backend,
    renderer: dvui.render_backend,
    win: dvui.Window,
    /// Reused between frames so a HUD costs no allocation once warm.
    items: std.ArrayList(hud.Item) = .empty,
    /// The `project_fonts.generation()` this window's dvui font database was last
    /// brought up to date with. Registering a face is idempotent but not free,
    /// so it happens when the registry actually moved and not every frame.
    fonts_generation: u32 = 0,
    /// Whether any project font has been registered yet (generation 0 is a
    /// legitimate value, so a flag rather than a sentinel).
    fonts_registered: bool = false,
    /// CPU nanoseconds the last `draw` took (0 when it drew nothing).
    last_draw_ns: u64 = 0,
    /// The screens' widgets for this frame, appended by `drawScreens` before
    /// the labels. Reused between frames like `items`.
    nodes: std.ArrayList(ui_layout.Node) = .empty,
    /// Where a screen's `Image` files are read from (the project root); empty
    /// until a host sets it, in which case an `Image` draws as its tint.
    asset_root: []const u8 = "",
    /// Same GPU views as a material, borrowed for one screen draw.
    photos: ?*@import("../assets/cache.zig").AssetCache = null,
    /// Each `Image` file's bytes, read once and kept at ONE address while the
    /// file is unchanged on disk. dvui caches an
    /// `imageFile` texture by the bytes' POINTER: read fresh every frame (and
    /// freed after the draw) the file was re-read — up to 16 MB — sixty times a
    /// second, and a second image whose bytes landed at the first one's freed
    /// address was drawn with the first one's texture. Keys are owned paths.
    images: std.StringHashMapUnmanaged(ImageFile) = .empty,
    /// How many times an `Image` file was read from disk (the test seam: a
    /// still screen reads each file once, not once a frame).
    image_reads: u64 = 0,
    /// Whether Hebrew and Arabic `Label`s are read from the right; a host says so
    /// (`Theme.draws_as_written`).
    turns_words: bool = true,
    /// The pictures of the 3D models on the screens: `prepare` them before the nodes
    /// that show them are drawn.
    models: ModelViews,
    /// Those that are painted in this frame, as textures of dvui's.
    lent: std.ArrayList(Lent) = .empty,
    /// A player's own change of the colours, made when one is first asked for.
    colors: ?ColorPass = null,

    const Lent = struct { picture: u32, texture: dvui.Texture };

    /// Create the overlay on `device`. `target_format` must be the format of
    /// every view later passed to `draw`. `init_design_system` asks for
    /// `ds.init(default_theme)`: hosts that have already themed the design
    /// system (the editor) pass false so the HUD inherits their theme.
    pub fn create(
        allocator: std.mem.Allocator,
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        target_format: wgpu.WGPUTextureFormat,
        init_design_system: bool,
    ) Error!*HudOverlay {
        // SDL's subsystem refcount makes this safe next to a host that already
        // initialised video (the editor, `zigame run`); the matching `quit` in
        // `destroy` only decrements.
        platform.startSdl(.{ .video = true }) catch |err| {
            log.warn("HUD text unavailable: SDL video ({s})", .{@errorName(err)});
            return error.PlatformUnavailable;
        };
        errdefer sdl3.quit(.{ .video = true });

        const window = sdl3.video.Window.init("zigame HUD", hidden_window_size, hidden_window_size, .{
            .hidden = true,
            .utility = true,
            .borderless = true,
        }) catch |err| {
            log.warn("HUD text unavailable: hidden window ({s})", .{@errorName(err)});
            return error.PlatformUnavailable;
        };
        errdefer window.deinit();

        const self = try allocator.create(HudOverlay);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .window = window,
            .platform = undefined,
            .renderer = undefined,
            .win = undefined,
            .models = .init(allocator, device, queue),
        };

        self.platform = dvui.backend.init(allocator, window, 1.0);
        errdefer self.platform.deinit();

        self.renderer = dvui.render_backend.init(allocator, device, queue, target_format) catch |err| {
            log.err("HUD renderer not created: {s}", .{@errorName(err)});
            return error.BackendError;
        };
        errdefer self.renderer.deinit();

        if (init_design_system) ds.init(ds.tokens.default_theme);
        self.win = dvui.Window.init(@src(), allocator, dvui.Backend.init(&self.platform, &self.renderer), .{
            .theme = ds.tokens.dvuiTheme(),
        }) catch |err| {
            log.err("HUD window not created: {s}", .{@errorName(err)});
            return error.BackendError;
        };
        // Not the app's window: `dvui.debug` is a global that only the primary
        // window may reset and free.
        self.win.is_primary = false;
        return self;
    }

    /// The one colour format this overlay can draw into (`create`'s
    /// `target_format`). A host checks it against the view it is about to
    /// hand `draw`: a mismatch is an abort in wgpu-native, not a wrong picture.
    pub fn targetFormat(self: *const HudOverlay) wgpu.WGPUTextureFormat {
        return self.renderer.surface_format;
    }

    pub fn destroy(self: *HudOverlay) void {
        var images = self.images.iterator();
        while (images.next()) |entry| {
            entry.value_ptr.free(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.images.deinit(self.allocator);
        self.lent.deinit(self.allocator);
        self.models.deinit();
        if (self.colors) |*pass| pass.deinit();
        self.nodes.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.win.deinit();
        self.renderer.deinit();
        self.platform.deinit();
        self.window.deinit();
        sdl3.quit(.{ .video = true });
        self.allocator.destroy(self);
    }

    /// Collect `world`'s labels for a `width × height` target and draw them into
    /// `view`. A world with nothing to show costs one iteration and no GPU work.
    pub fn drawWorld(
        self: *HudOverlay,
        world: *const @import("../ecs/world.zig").World,
        view: wgpu.WGPUTextureView,
        width: u32,
        height: u32,
    ) void {
        self.drawWorldAndScreens(world, &.{}, view, width, height);
    }

    /// **A game's screens, over the same frame** (docs/UI.md). The nodes come
    /// from the pure layout pass (`ui/layout.zig`), so what is drawn here is
    /// exactly what `screen_layout`, the lint and the editor's hit test see —
    /// there is no second idea of where a button is.
    ///
    /// It is one more list on the same dvui window and the same second encoder
    /// the labels already use, which is what D14 said the HUD would grow into:
    /// "no panels, bars or icons yet — additions to `hud_dvui.zig`, not a
    /// rewrite".
    pub fn drawScreens(
        self: *HudOverlay,
        nodes: []const ui_layout.Node,
        view: wgpu.WGPUTextureView,
        width: u32,
        height: u32,
    ) void {
        if (nodes.len == 0) return;
        self.drawWorldAndScreens(null, nodes, view, width, height);
    }

    /// **The finished frame in `view` through a player's change of its colours**
    /// (docs/CONTROLS.md → "Colours"), after everything else is in it.
    pub fn changeColors(self: *HudOverlay, view: wgpu.WGPUTextureView, width: u32, height: u32, matrix: *const color_vision.Matrix) void {
        if (self.colors == null) self.colors = ColorPass.init(self.device, self.queue) catch |err| {
            return log.err("the player's colours are not shown: {s}", .{@errorName(err)});
        };
        self.colors.?.apply(view, width, height, matrix);
    }

    /// Paint the game's Labels and its screens in one frame. Labels belong
    /// to the game underneath: an opaque menu covers them and a dimmer dims
    /// them along with the world. Keeping one frame also retains both sets
    /// of widgets in dvui's state and measures the whole overlay's cost.
    pub fn drawWorldAndScreens(
        self: *HudOverlay,
        world: ?*const @import("../ecs/world.zig").World,
        nodes: []const ui_layout.Node,
        view: wgpu.WGPUTextureView,
        width: u32,
        height: u32,
    ) void {
        self.nodes.clearRetainingCapacity();
        self.nodes.appendSlice(self.allocator, nodes) catch {
            log.err("screens not drawn: out of memory", .{});
            return;
        };
        self.items.clearRetainingCapacity();
        if (world) |live| hud.collect(self.allocator, live, width, height, &self.items) catch |err| {
            log.err("HUD not collected: {s}", .{@errorName(err)});
            return;
        };
        self.drawInner(view, width, height, self.items.items);
    }

    /// Draw `items` over whatever is already in `view`. Failures are logged and
    /// swallowed: a missing HUD must never take the frame down.
    pub fn draw(self: *HudOverlay, view: wgpu.WGPUTextureView, width: u32, height: u32, items: []const hud.Item) void {
        self.nodes.clearRetainingCapacity();
        self.drawInner(view, width, height, items);
    }

    fn drawInner(self: *HudOverlay, view: wgpu.WGPUTextureView, width: u32, height: u32, items: []const hud.Item) void {
        self.last_draw_ns = 0;
        if ((items.len == 0 and self.nodes.items.len == 0) or width == 0 or height == 0) return;
        const started = self.platform.nanoTime();

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = .{ .data = "hud", .length = 3 },
        }) orelse {
            log.err("HUD encoder not created", .{});
            return;
        };
        // A stretch of the encoder, not one pass: dvui may swap the pass below
        // for passes of its own.
        const timed = passes.beginScope(encoder, "hud");
        const writes = if (timed) |scope| scope.writes else null;
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            // Load: the world pass already wrote this view on its own encoder.
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = .{ .data = "hud", .length = 3 },
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = if (writes) |*stamps| stamps else null,
        });
        // Held to the end, so no pass dvui begins can have its address.
        wgpu.wgpuRenderPassEncoderAddRef(pass);
        defer wgpu.wgpuRenderPassEncoderRelease(pass);
        var only_first = true;

        // The projection dvui's vertices are transformed by: the target, never
        // the hidden window. It is also the scissor for anything unclipped.
        self.renderer.setViewportSize(.{
            .width = @floatFromInt(width),
            .height = @floatFromInt(height),
        });
        self.renderer.setRenderPass(pass);
        self.renderer.setCommandEncoder(encoder, view);

        self.frame(width, height, items) catch |err| log.err("HUD frame failed: {s}", .{@errorName(err)});

        // dvui may have swapped the active pass (a render target); end whichever
        // one is live, exactly like the editor's own frame does.
        if (self.renderer.current_pass) |active| {
            only_first = active == pass;
            wgpu.wgpuRenderPassEncoderEnd(active);
            wgpu.wgpuRenderPassEncoderRelease(active);
            self.renderer.current_pass = null;
        } else {
            wgpu.wgpuRenderPassEncoderEnd(pass);
            wgpu.wgpuRenderPassEncoderRelease(pass);
        }
        self.renderer.command_encoder = null;
        if (timed) |*scope| scope.end(encoder, only_first);

        submit.submitEncoder(self.queue, encoder, "hud");
        for (self.lent.items) |lent| self.renderer.textureUnwrap(lent.texture);
        self.lent.clearRetainingCapacity();

        const elapsed = self.platform.nanoTime() - started;
        self.last_draw_ns = if (elapsed > 0) @intCast(elapsed) else 0;
    }

    /// Bring this window's font database up to date with the project's fonts
    /// (docs/ASSETS.md -> "Fonts"). dvui keeps the bytes by pointer, and the
    /// registry never frees them while the process runs, so passing `null` for
    /// the owning allocator is correct: dvui must not free them either.
    ///
    /// ⚠ dvui keeps what a font name resolved to for as long as a label on
    /// screen uses it, the fallback included: a face that arrives while its
    /// label is drawn (a merge, a hot reload) was never seen. So a window that
    /// gains a face forgets the resolved ones, all of which are made again
    /// from the bytes as they are drawn.
    fn syncProjectFonts(self: *HudOverlay) void {
        const generation = project_fonts.generation();
        if (self.fonts_registered and self.fonts_generation == generation) return;
        self.fonts_generation = generation;
        self.fonts_registered = true;
        var forgotten = false;
        for (project_fonts.all()) |face| {
            const replaced = self.projectSource(face.name);
            if (replaced) |index| {
                const bytes = self.win.fonts.database.items[index].bytes;
                if (bytes.ptr == face.bytes.ptr or isOwnFace(bytes)) continue;
            }
            if (!forgotten) {
                // The first pass drops the faces no frame used since the last
                // one and marks the rest unused; the second drops those.
                self.win.fonts.reset(self.win.gpa, self.win.backend);
                self.win.fonts.reset(self.win.gpa, self.win.backend);
                forgotten = true;
            }
            self.win.addFont(face.name, face.bytes, null) catch |err| {
                log.warn("font \"{s}\" not usable ({s}); labels naming it {s}", .{ face.name, @errorName(err), if (replaced != null) "keep the face they had" else "fall back to the UI face" });
                continue;
            };
            // dvui takes the first source of a name: the old cut goes.
            if (replaced) |index| _ = self.win.fonts.database.orderedRemove(index);
        }
    }

    /// Whether `bytes` is one of the design system's faces: a project font of
    /// the same name never takes its place, since the engine's labels use it.
    fn isOwnFace(bytes: []const u8) bool {
        for (ds.tokens.embeddedFonts()) |*source| {
            if (source.bytes.ptr == bytes.ptr) return true;
        }
        return false;
    }

    /// Where `name`'s face is in this window's dvui font database.
    fn projectSource(self: *const HudOverlay, name: []const u8) ?usize {
        const family = dvui.Font.array(name);
        for (self.win.fonts.database.items, 0..) |*source, index| {
            if (std.mem.eql(u8, &source.family, &family)) return index;
        }
        return null;
    }

    /// A 3D model's picture as dvui paints it, until this frame is submitted.
    fn modelTexture(self: *HudOverlay, picture: u32) ?dvui.Texture {
        const target = self.models.at(picture) orelse return null;
        return self.borrow(picture, target);
    }

    fn borrow(self: *HudOverlay, picture: u32, target: anytype) ?dvui.Texture {
        for (self.lent.items) |lent| if (lent.picture == picture) return lent.texture;
        self.lent.ensureUnusedCapacity(self.allocator, 1) catch return null;
        const texture = self.renderer.textureWrap(target.view, target.width, target.height, .linear) catch return null;
        self.lent.appendAssumeCapacity(.{ .picture = picture, .texture = texture });
        return texture;
    }

    /// How wide and how tall this painter draws `text`, in pixels: what the
    /// layout's own measure (`ui/font_metrics.zig`) is held against.
    pub fn measure(self: *HudOverlay, face: []const u8, size_px: u16, bold: bool, text: []const u8) !dvui.Size {
        try self.win.begin(self.platform.nanoTime());
        self.syncProjectFonts();
        self.beginFrame(64, 64);
        const measured = styledFont(face, size_px, bold).textSize(text);
        _ = try self.win.end(.{ .manage_backend = false });
        return measured;
    }

    /// One dvui frame: begin, state the layout size, paint, end.
    fn frame(self: *HudOverlay, width: u32, height: u32, items: []const hud.Item) !void {
        // The editor may draw this in the middle of a frame of its own that is
        // being captured (`editor/ui_dump.zig`): the end of any window's frame
        // ends the capture, and what the game shows is not the editor's.
        const captured = dvui.debug.capturing;
        dvui.debug.capturing = false;
        defer dvui.debug.capturing = captured;
        try self.win.begin(self.platform.nanoTime());
        self.syncProjectFonts();
        self.beginFrame(width, height);
        outline_pictures_left = outline_picture_budget;
        for (self.nodes.items) |*node| node.text = drawable(node.text);
        drawItems(width, height, items, self.turns_words);
        drawNodes(self, width, height, self.nodes.items);
        _ = try self.win.end(.{ .manage_backend = false });
    }

    /// Make the HUD window describe the **render target**, not the hidden SDL
    /// window `dvui.Window.begin` just measured. Three assignments, and each is
    /// load-bearing:
    ///
    /// - `natural_scale = 1` makes one dvui unit one pixel of the target, which
    ///   is what lets `hud.Item` be expressed in plain pixels and what keeps a
    ///   HiDPI editor from drawing the HUD at 175 %.
    /// - `rect_pixels` is what children are placed against (`Window.rectScale`).
    /// - the clip is what becomes a wgpu scissor. Leaving the hidden window's
    ///   64×64 clip would erase all but the top-left corner of the HUD; a clip
    ///   *larger* than the target would be an invalid scissor. It must be the
    ///   target exactly.
    fn beginFrame(self: *HudOverlay, width: u32, height: u32) void {
        const rect: dvui.Rect.Physical = .{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(width),
            .h = @floatFromInt(height),
        };
        self.win.natural_scale = 1.0;
        self.win.rect_pixels = rect;
        self.win.data().rect = .{ .x = 0, .y = 0, .w = rect.w, .h = rect.h };
        dvui.clipSet(rect);
    }
};

/// `text` as a font can take it. A script may have cut a line by bytes
/// (`line:sub(2)`), and dvui measures nothing but whole letters: what is none
/// is a mark in its place.
fn drawable(text: []const u8) []const u8 {
    return dvui.toUtf8(dvui.currentWindow().arena(), text) catch "";
}

/// The widgets. A single overlay with an explicit rect (never `.expand`, which
/// would ask the window how big it is) holding one label per item, each placed
/// by hand so `Label.anchor`/`offset` mean exactly what they say.
fn drawItems(width: u32, height: u32, items: []const hud.Item, turns_words: bool) void {
    var overlay = dvui.overlay(@src(), .{
        .rect = .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = @floatFromInt(height) },
        .padding = .{},
        .margin = .{},
        .border = .{},
    });
    defer overlay.deinit();

    for (items, 0..) |item, index| {
        const font = styledFont(item.font, item.size_px, item.bold);
        const text = drawable(if (turns_words) paint.standing(font, item.text) else item.text);
        const style: TextStyle = .{
            .color = item.color,
            .outline = item.outline,
            .outline_color = item.outline_color,
            .shadow = item.shadow,
            .shadow_color = item.shadow_color,
        };
        // A group per label, grown by the stroke on every side, so an outline
        // or a shadow is never cut off by the label's own box and the outline
        // kept for it has an id of its own (`paintLine`).
        const margin = style.margin();
        // Measure, then place: the item's alignment says which corner of the
        // text box sits on its anchor point.
        const measured = button_pictures.textSize(font, text);
        const corner = hud.corner(item, .{ measured.w, measured.h }, margin, width, height);
        // A pixel of slack: `ellipsize` is off, but a rect a hair under the
        // measured width would still clip the last glyph.
        const box: dvui.Rect = .{ .x = corner[0], .y = corner[1], .w = measured.w + 1, .h = measured.h + 1 };
        var group = dvui.overlay(@src(), .{
            .id_extra = index,
            .rect = .{ .x = box.x - margin, .y = box.y - margin, .w = box.w + margin * 2, .h = box.h + margin * 2 },
            .padding = .{},
            .margin = .{},
            .border = .{},
        });
        defer group.deinit();
        paintLine(0, text, font, .{ .x = margin, .y = margin, .w = box.w, .h = box.h }, style);
    }
}

/// **How a line of text is painted**: its colour, then optionally an outline
/// and a shadow. One struct for a HUD `Label` and a screen's `Text` alike, so
/// the two are styled by the same numbers and drawn by the same code.
pub const TextStyle = struct {
    color: [4]f32,
    /// Thickness in the target's pixels; 0 is none.
    outline: f32 = 0,
    outline_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// Offset in the target's pixels, down and to the right; 0 is none.
    shadow: f32 = 0,
    shadow_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// A button in the line is painted as its outline filled in, with nothing
    /// on it: what a glow lights.
    filled: bool = false,

    /// How far outside the text box this style paints: the outline with its
    /// soft edge (`outlineMargin`), then the shadow.
    pub fn margin(self: TextStyle) f32 {
        const outline: f32 = if (self.outline > 0) outlineMargin(outlineRadius(self.outline, 1)) else 0;
        return outline + @ceil(@max(self.shadow, 0));
    }
};

/// The eight directions the fallback outline is stamped in.
const outline_directions = [_][2]f32{ .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 }, .{ 1, 0 }, .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 } };

/// **The one text painter** (docs/HUD.md → "Style", docs/UI.md): the shadow
/// first, then the outline (`paintOutline`), then the text itself on top.
/// `rect` is relative to the caller's parent widget; `id` tells its lines apart,
/// for the outline kept for each.
fn paintLine(id: usize, text: []const u8, font: dvui.Font, rect: dvui.Rect, style: TextStyle) void {
    if (style.shadow > 0 and style.shadow_color[3] > 0) {
        paint.letters(text, font, movedBy(rect, style.shadow, style.shadow), style.shadow_color, .outside);
    }
    if (style.outline > 0 and style.outline_color[3] > 0) {
        paintOutline(id, text, font, rect, style.outline_color, style.outline);
    }
    paint.letters(text, font, rect, style.color, if (style.filled) .outside else .whole);
}

fn movedBy(rect: dvui.Rect, dx: f32, dy: f32) dvui.Rect {
    return .{ .x = rect.x + dx, .y = rect.y + dy, .w = rect.w, .h = rect.h };
}

// ---------------------------------------------------------------------------
// Outline (docs/HUD.md -> "Weight, outline and shadow")
// ---------------------------------------------------------------------------

/// One line's outline, kept between frames: its letters grown by a disc of the
/// outline's thickness, in white, redrawn as one quad tinted the outline's
/// colour until what it was made from changes (`key`).
const OutlinePicture = struct {
    texture: ?dvui.Texture = null,
    key: u64 = 0,
};

/// dvui frees a held outline once its line stops being drawn.
fn releaseOutline(pointer: *anyopaque) void {
    const held: *OutlinePicture = @ptrCast(@alignCast(pointer));
    if (held.texture) |texture| dvui.textureDestroyLater(texture);
    held.* = undefined;
}

/// An outline `thickness` units thick, in whole pixels at `scale`: never
/// rounded to nothing, never past `text_outline.max_radius`.
fn outlineRadius(thickness: f32, scale: f32) u32 {
    const pixels = thickness * scale;
    if (!(pixels > 0)) return 0;
    return @intFromFloat(@max(1, @min(@round(pixels), @as(f32, @floatFromInt(text_outline.max_radius)))));
}

/// How far past the letters an outline of `radius` pixels paints: its
/// copies reach at most one pixel past `radius` (`text_outline_tests.zig`),
/// and the letters' soft edge one more.
fn outlineMargin(radius: u32) f32 {
    return @floatFromInt(radius + 2);
}

/// The pictures outlines may draw into in one frame. dvui's wgpu backend has
/// a projection for 255 a frame (past them, later pictures share one and come
/// out wrong), and a glow needs some too. A line past this budget is stamped
/// for the frame and grown on a later one.
const outline_picture_budget: u32 = 128;

/// What is left of `outline_picture_budget` this frame; `HudOverlay.frame`
/// fills it again.
var outline_pictures_left: u32 = outline_picture_budget;

/// **The outline**: the line's letters grown by a disc `thickness` pixels
/// wide (`text_outline.plan`), in `color`, under the letters. Round wherever
/// the letters are round, as far out at a corner as along a side, and with no
/// gap where a stroke is thinner than the outline — what eight stamped copies
/// could not be. The grown picture is made once (`growOutline`) and kept until
/// the words, the face or the thickness change, so a still line pays one quad
/// a frame for it. It is placed on the whole pixel dvui snaps the letters to,
/// so it stays on them wherever the line moves. Where no picture can be made
/// (no texture targets, or too many lines changed this frame) the outline is
/// eight stamped copies for that frame.
fn paintOutline(id: usize, text: []const u8, font: dvui.Font, rect: dvui.Rect, color: [4]f32, thickness: f32) void {
    const parent = dvui.parentGet();
    const scale = parent.data().contentRectScale();
    const radius = outlineRadius(thickness, scale.s);
    if (radius == 0) return;
    const margin = outlineMargin(radius);
    const line = scale.rectToPhysical(rect);
    const area: dvui.Rect.Physical = .{ .x = @round(line.x) - margin, .y = @round(line.y) - margin, .w = @ceil(line.w) + margin * 2, .h = @ceil(line.h) + margin * 2 };

    var hasher = dvui.fnv.init();
    hasher.update(text);
    hasher.update(std.mem.asBytes(&font.hash()));
    hasher.update(std.mem.asBytes(&[_]f32{ @floatFromInt(radius), area.w, area.h, scale.s }));
    const wanted = hasher.final();

    const held_id = parent.extendId(@src(), id);
    const held = dvui.dataGetPtrDefault(null, held_id, "zigame_outline", OutlinePicture, .{});
    dvui.dataSetDeinitFunction(null, held_id, "zigame_outline", &releaseOutline);
    if (held.texture == null or held.key != wanted) {
        const plan = text_outline.plan(radius);
        const stamps = plan.stamped();
        const steps = plan.items()[stamps.passes_done..];
        // The letters' picture, one per pass, and the two ways back into a
        // glow's picture when the line is drawn inside one.
        const pictures: u32 = @intCast(1 + steps.len + 2);
        const made = if (pictures <= outline_pictures_left) grown: {
            outline_pictures_left -= pictures;
            break :grown growOutline(text, font, line, area, scale.s, &stamps, steps);
        } else null;
        const texture = made orelse {
            for (outline_directions) |direction| {
                paint.letters(text, font, movedBy(rect, direction[0] * thickness, direction[1] * thickness), color, .outside);
            }
            return;
        };
        if (held.texture) |old| dvui.textureDestroyLater(old);
        held.texture = texture;
        held.key = wanted;
    }
    const texture = held.texture orelse return;
    dvui.renderTexture(texture, paint.placed(.{ .r = area, .s = scale.s }), .{ .colormod = paint.tintOf(color) }) catch {};
}

/// The line's letters drawn white into a picture covering `area`, once at
/// each of `stamps` (`text_outline.Stamped`), then grown by the passes left
/// (`steps`). Null when the backend cannot draw into a texture.
fn growOutline(text: []const u8, font: dvui.Font, line: dvui.Rect.Physical, area: dvui.Rect.Physical, scale: f32, stamps: *const text_outline.Stamped, steps: []const text_outline.Pass) ?dvui.Texture {
    var picture = dvui.Picture.start(area) orelse return null;
    {
        // All of the picture, even where it is off the frame: it is kept, and
        // must still be whole once the line moves into view.
        const clip = dvui.clipGet();
        dvui.clipSet(area);
        defer dvui.clipSet(clip);
        const size = button_pictures.textSize(font, text);
        const shown: dvui.Size.Physical = .{ .w = @min(line.w, size.w * scale), .h = @min(line.h, size.h * scale) };
        for (stamps.items()) |offset| {
            paint.lettersAt(text, font, .{
                .x = line.x + @as(f32, @floatFromInt(offset.x)),
                .y = line.y + @as(f32, @floatFromInt(offset.y)),
                .w = shown.w,
                .h = shown.h,
            }, scale, dvui.Color.white, .outside);
        }
    }
    picture.stop();
    const letters = dvui.textureFromTarget(picture.texture) catch return null;
    return dilated(letters, steps);
}

/// `source` (consumed) through every one of `steps`: each draws the picture
/// so far once per offset, whole pixels off, into a fresh texture of its size.
/// Whole pixels keep every copy exact; drawing over is the union, since the
/// picture is white. The target the caller had is restored.
fn dilated(source: dvui.Texture, steps: []const text_outline.Pass) ?dvui.Texture {
    const rendering = dvui.renderingSet(true);
    defer _ = dvui.renderingSet(rendering);
    const clip = dvui.clipGet();
    defer dvui.clipSet(clip);
    var restore: ?dvui.RenderTarget = null;
    defer if (restore) |target| {
        _ = dvui.renderTarget(target);
    };

    var current = source;
    for (steps) |*pass| {
        current = copiedAt(current, pass.items(), &restore) orelse return null;
    }
    return current;
}

/// One pass of `dilated`: `source` (consumed) drawn at each of `offsets` into a
/// new texture of its size.
fn copiedAt(source: dvui.Texture, offsets: []const text_outline.Offset, restore: *?dvui.RenderTarget) ?dvui.Texture {
    defer dvui.textureDestroyLater(source);
    const target = beginStep(source.width, source.height, restore) orelse return null;
    const width: f32 = @floatFromInt(source.width);
    const height: f32 = @floatFromInt(source.height);
    for (offsets) |offset| {
        const placed: dvui.Rect.Physical = .{ .x = @floatFromInt(offset.x), .y = @floatFromInt(offset.y), .w = width, .h = height };
        dvui.renderTexture(source, .{ .r = placed }, .{}) catch {};
    }
    return dvui.textureFromTarget(target) catch null;
}

/// **One screen's widgets**, in the order the layout produced them (parents
/// first), each placed by its own rectangle. Everything is an explicit `rect`
/// in the target's pixels — never `.expand` — for exactly the reason the labels
/// are: this window is not the OS window and must not be asked how big it is.
fn drawNodes(
    self: *HudOverlay,
    width: u32,
    height: u32,
    nodes: []const ui_layout.Node,
) void {
    if (nodes.len == 0) return;
    var overlay = dvui.overlay(@src(), .{
        .rect = .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = @floatFromInt(height) },
        .padding = .{},
        .margin = .{},
        .border = .{},
    });
    defer overlay.deinit();

    for (nodes, 0..) |*node, index| {
        if (!node.isSeen()) continue;
        const drawn = &node.drawn;
        if (!(drawn.zoom > 0) or !(drawn.seen > 0)) continue;
        const whole = dvui.clipGet();
        defer dvui.clipSet(whole);
        if (node.clip) |clip| _ = dvui.clip(paint.onTarget(boxOf(clip)).r);
        const before = paint.move(paint.movedInOpen(drawn.zoom, drawn.by, drawn.seen));
        defer _ = paint.move(before);
        const id = idOf(nodes, index);
        const box = boxOf(node.rect);
        switch (node.kind) {
            // The screen root is the dim behind everything it holds.
            .screen => if (node.dim > 0) paint.fill(box, node.color, 0),
            .panel, .list, .field, .slider, .tabs => drawFrame(self, id, box, node),
            .toggle, .dropdown => {
                drawFrame(self, id, box, node);
                drawLabel(id, box, node, node.align_x);
                drawMark(node);
            },
            .bar => {
                drawFrame(self, id, box, node);
                if (node.fill_rect.w > 0 and node.fill_rect.h > 0) paint.fill(boxOf(node.fill_rect), node.border_color, node.radius);
            },
            .image => drawImage(self, box, node),
            .model => drawModel(self, id, box, node),
            .button => {
                if (node.color[3] > 0) paint.fill(box, node.color, node.radius);
                if (node.texture.len > 0) drawPanelImage(self, box, node);
                if (node.border > 0 and node.border_color[3] > 0) paint.stroke(box, node.border_color, node.border, node.radius);
                drawLabel(id, box, node, 0.5);
            },
            .text => if (!node.words_apart) drawLabel(id, box, node, node.align_x),
            // The slot picker's rows are buttons of their own; the widget
            // itself paints only the editor's placeholder (an outline and its
            // line), which a filled-in list leaves empty. The level select,
            // a setting and the credits are the same: widgets the Session
            // makes when the screen is shown.
            .save_slots, .level_select, .setting, .credits, .settings_page => {
                if (node.border > 0 and node.border_color[3] > 0) paint.stroke(box, node.border_color, node.border, node.radius);
                drawLabel(id, box, node, node.align_x);
            },
            .part => switch (node.part) {
                .none => {},
                .row, .row_ring, .header, .scroll_track, .scroll_thumb, .track, .filled, .knob, .popup, .tip, .held => drawFrame(self, id, box, node),
                .chosen, .underline, .caret => paint.fill(box, node.color, 0),
                .picture => drawImage(self, box, node),
                .box => {
                    drawFrame(self, id, box, node);
                    drawMark(node);
                },
                .tab, .option, .title_bar, .window_button, .window_grip => {
                    drawFrame(self, id, box, node);
                    drawLabel(id, box, node, node.align_x);
                    drawMark(node);
                },
                .words, .link => drawLabel(id, box, node, node.align_x),
                .cell, .header_cell, .empty => {
                    if (node.border > 0 and node.border_color[3] > 0) paint.stroke(box, node.border_color, node.border, node.radius);
                    drawLabel(id, box, node, node.align_x);
                    drawMark(node);
                },
            },
        }
    }
}

fn boxOf(rect: ui_layout.Rect) dvui.Rect {
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

/// What tells a node from the others for what is kept for it between frames: a
/// glow, an outline. Its place among them, unless it is in a list's row: rows
/// come and go before it as the list is scrolled, and what is kept goes with it.
/// There it is its place in the row, or in the menu over it.
fn idOf(nodes: []const ui_layout.Node, index: usize) usize {
    const node = &nodes[index];
    if (node.row == 0) return index;
    var head = index;
    while (nodes[head].parent) |parent| {
        if (nodes[parent].row != node.row or nodes[parent].list != node.list) break;
        head = parent;
    }
    const place = index - head;
    var hasher = dvui.fnv.init();
    hasher.update(std.mem.asBytes(&node.list));
    hasher.update(std.mem.asBytes(&node.row));
    hasher.update(std.mem.asBytes(&node.entity));
    hasher.update(node.name);
    hasher.update(@tagName(node.part));
    hasher.update(std.mem.asBytes(&node.piece));
    hasher.update(@tagName(nodes[head].part));
    hasher.update(std.mem.asBytes(&place));
    // A list in a list's row may show the same row in several of those.
    var around = nodes[head].parent;
    while (around) |parent| : (around = nodes[parent].parent) if (nodes[parent].part == .row) {
        hasher.update(std.mem.asBytes(&nodes[parent].list));
        hasher.update(std.mem.asBytes(&nodes[parent].row));
    };
    return @truncate(hasher.final());
}

/// A 3D model: its picture, which has nothing where the model is not. Where there is none,
/// the editor's design view says whose it is.
fn drawModel(self: *HudOverlay, id: usize, box: dvui.Rect, node: *const ui_layout.Node) void {
    if (self.modelTexture(node.picture)) |texture| {
        paint.picture(texture, box, .{ .w = 1, .h = 1 }, .{});
    } else drawLabel(id, box, node, node.align_x);
    if (node.border > 0 and node.border_color[3] > 0) paint.stroke(box, node.border_color, node.border, node.radius);
}

/// The box of a panel, a list or a row: its glow, its fill, its picture and its
/// border, in that order.
fn drawFrame(self: *HudOverlay, id: usize, box: dvui.Rect, node: *const ui_layout.Node) void {
    if (node.shape != .bar) {
        const round = node.content;
        if (node.color[3] > 0) paint.arc(.{
            .box = .{ round.x, round.y, round.w, round.h },
            .radius = node.radius,
            .thickness = node.thickness,
            .from = node.turns[0],
            .to = node.turns[1],
            .rounded = node.rounded,
        }, node.color);
        return;
    }
    // A glow first, so the fill and the border sit on top of it.
    if (node.glow > 0 and node.glow_color[3] > 0) {
        const shape: GlowShape = .{ .box = box, .node = node };
        drawGlow(id, box, node, shape.key(), shape);
    }
    if (node.color[3] > 0) paint.fill(box, node.color, node.radius);
    if (node.texture.len > 0) drawPanelImage(self, box, node);
    if (node.border > 0 and node.border_color[3] > 0) paint.stroke(box, node.border_color, node.border, node.radius);
}

/// The small drawing beside a node's words, in their colour.
fn drawMark(node: *const ui_layout.Node) void {
    const way: paint.Way = switch (node.mark) {
        .none => return,
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .tick => return paint.tick(boxOf(node.mark_rect), node.text_color),
        .cross, .lock, .unlock, .grip => {
            for (marks.linesOf(node.mark)) |*line| paint.line(boxOf(node.mark_rect), line.points, line.thick, node.text_color);
            return;
        },
    };
    paint.triangle(boxOf(node.mark_rect), way, node.text_color);
}

/// **A node's words, line by line**: where its layout put them (`Node.runs`),
/// else broken here to fit its box.
const Words = struct {
    node: *const ui_layout.Node,
    box: dvui.Rect,
    align_x: f32,
    font: dvui.Font,
    broken: TextLines = .{},

    const Line = struct {
        text: []const u8,
        /// From the box's left and top.
        rect: dvui.Rect,
    };

    fn of(node: *const ui_layout.Node, box: dvui.Rect, align_x: f32) Words {
        const size: u16 = @intFromFloat(std.math.clamp(node.text_size, @as(f32, @floatFromInt(hud.min_size_px)), 65535));
        var words: Words = .{ .node = node, .box = box, .align_x = align_x, .font = styledFont(node.font, size, node.bold) };
        if (node.runs.len == 0) words.broken = textLines(words.font, node.text, if (node.wrap) box.w else std.math.inf(f32));
        return words;
    }

    /// Line `number`, or null once there is no more to see.
    fn line(self: *const Words, number: usize) ?Line {
        if (self.node.runs.len == 0) {
            if (number >= self.broken.len) return null;
            const placed = placeLine(self.font, &self.broken, number, self.box, self.align_x) orelse return null;
            return .{ .text = self.broken.items[number], .rect = placed };
        }
        if (number >= self.node.runs.len) return null;
        const run = &self.node.runs[number];
        const text = drawable(run.text);
        return .{ .text = text, .rect = .{ .x = run.x, .y = run.y, .w = button_pictures.textSize(self.font, text).w + 1, .h = self.font.textHeight() + 1 } };
    }
};

fn drawLabel(id: usize, box: dvui.Rect, node: *const ui_layout.Node, align_x: f32) void {
    if (node.text.len == 0 or box.w <= 0 or box.h <= 0) return;
    // A `Text`'s shadow is drawn in its outline colour (one colour field on
    // the widget); a `Label` has a colour for each.
    const style: TextStyle = .{
        .color = node.text_color,
        .outline = node.outline,
        .outline_color = node.outline_color,
        .shadow = node.shadow,
        .shadow_color = node.outline_color,
    };
    const words = Words.of(node, box, align_x);
    // The glow goes under everything else the words draw.
    if (node.glow > 0 and node.glow_color[3] > 0) {
        const lit: GlowWords = .{ .id = id, .words = &words };
        drawGlow(id, box, node, lit.key(), lit);
    }
    // The words are clipped to their box grown by what the style paints past
    // the letters: a line too long still stops there, and its outline and
    // shadow are never cut off at the box's edge.
    const reach = style.margin();
    const clip = dvui.clip(paint.onTarget(.{ .x = box.x - reach, .y = box.y - reach, .w = box.w + reach * 2, .h = box.h + reach * 2 }).r);
    defer dvui.clipSet(clip);
    // Lines drawn plain need nothing kept for them; an outline is kept under an
    // id of this node's, however many lines a paragraph wraps to.
    if (style.outline <= 0 or style.outline_color[3] <= 0) {
        var number: usize = 0;
        while (words.line(number)) |line| : (number += 1) paintLine(0, line.text, words.font, movedBy(line.rect, box.x, box.y), style);
        return;
    }
    var group = dvui.overlay(@src(), .{ .id_extra = id, .rect = box, .padding = .{}, .margin = .{}, .border = .{} });
    defer group.deinit();
    var number: usize = 0;
    while (words.line(number)) |line| : (number += 1) paintLine(number, line.text, words.font, line.rect, style);
}

/// Where line `number` of `lines` sits in `box` (relative to it), or null
/// once the lines run past its bottom: the block is centred vertically and
/// each line placed by `align_x`.
fn placeLine(font: dvui.Font, lines: *const TextLines, number: usize, box: dvui.Rect, align_x: f32) ?dvui.Rect {
    const line_height = font.textHeight();
    const total_height = line_height * @as(f32, @floatFromInt(lines.len));
    const top = @max(0, (box.h - total_height) / 2);
    const measured = button_pictures.textSize(font, lines.items[number]);
    const placed: dvui.Rect = .{ .x = align_x * @max(0, box.w - measured.w), .y = top + @as(f32, @floatFromInt(number)) * line_height, .w = measured.w + 1, .h = line_height + 1 };
    if (placed.y >= box.h) return null;
    return placed;
}

// ---------------------------------------------------------------------------
// Glow (docs/UI.md -> "Styles and glow")
// ---------------------------------------------------------------------------

/// One glow's blurred picture, kept between frames and redrawn as one quad
/// until what it was made from changes (`key`).
const GlowPicture = struct {
    texture: ?dvui.Texture = null,
    key: u64 = 0,
};

/// dvui frees a held glow once its node stops being drawn.
fn releaseGlow(pointer: *anyopaque) void {
    const held: *GlowPicture = @ptrCast(@alignCast(pointer));
    if (held.texture) |texture| dvui.textureDestroyLater(texture);
    held.* = undefined;
}

/// How far past the lit shape a glow of `radius` pixels is still drawn: the
/// blur below spreads about `radius`, and a picture cut short shows its edge.
fn glowMargin(radius: f32) f32 {
    return @ceil(radius * 2);
}

/// The most times a glow's picture is drawn over itself (`glow_strength`).
const max_glow_draws: f32 = 4;

/// **A glow**: `shape.draw(grown)` draws the lit shape in the glow's colour
/// into a picture of its own (never onto the screen), which is blurred by
/// about `node.glow` pixels and drawn behind what the caller draws next,
/// `node.glow_strength` times over (the last time at the fraction left). The
/// blurred picture is kept until `key`, the size or the radius change, so a
/// still screen pays one quad a frame for it.
fn drawGlow(id_extra: usize, box: dvui.Rect, node: *const ui_layout.Node, key: u64, shape: anytype) void {
    const radius = node.glow;
    const strength = node.glow_strength;
    if (!(radius > 0) or !(strength > 0) or box.w <= 0 or box.h <= 0) return;
    const margin = glowMargin(radius);
    const grown: dvui.Rect = .{ .x = box.x - margin, .y = box.y - margin, .w = box.w + margin * 2, .h = box.h + margin * 2 };
    const parent = dvui.parentGet();
    const scale = parent.data().contentRectScale();
    const area = pixelAligned(scale.rectToPhysical(grown));
    if (area.w < 1 or area.h < 1) return;

    var hasher = dvui.fnv.init();
    hasher.update(std.mem.asBytes(&key));
    hasher.update(std.mem.asBytes(&[3]f32{ area.w, area.h, radius }));
    const wanted = hasher.final();

    const id = parent.extendId(@src(), id_extra);
    const held = dvui.dataGetPtrDefault(null, id, "zigame_glow", GlowPicture, .{});
    dvui.dataSetDeinitFunction(null, id, "zigame_glow", &releaseGlow);
    if (held.texture == null or held.key != wanted) {
        // What is scrolled or on its way comes into sight a piece at a time and its
        // picture is kept, so all of it is drawn; elsewhere what is off the frame is not.
        const seen = if (node.clip != null or paint.isMoved()) area else dvui.clipGet().intersect(area);
        // The picture is of the widget at rest.
        const way = paint.move(.{});
        defer _ = paint.move(way);
        if (captureGlow(area, seen, grown, radius, shape)) |texture| {
            if (held.texture) |old| dvui.textureDestroyLater(old);
            held.texture = texture;
            held.key = wanted;
        }
    }
    const texture = held.texture orelse return;
    var left = @min(strength, max_glow_draws);
    while (left > 0) : (left -= 1) {
        dvui.renderTexture(texture, paint.placed(.{ .r = area, .s = scale.s }), .{ .colormod = dvui.Color.white.opacity(@min(1, left) * paint.seen()) }) catch {};
    }
}

/// `rect` grown out to whole pixels, as `dvui.Picture.start` grows it.
fn pixelAligned(rect: dvui.Rect.Physical) dvui.Rect.Physical {
    const x = @floor(rect.x);
    const y = @floor(rect.y);
    return .{ .x = x, .y = y, .w = @round(@ceil(rect.x + rect.w) - x), .h = @round(@ceil(rect.y + rect.h) - y) };
}

/// Draw what is in `seen` of the lit shape into a picture covering `area` and
/// blur it. Null when the backend cannot draw into a texture: the glow is then
/// left out.
fn captureGlow(area: dvui.Rect.Physical, seen: dvui.Rect.Physical, grown: dvui.Rect, radius: f32, shape: anytype) ?dvui.Texture {
    var picture = dvui.Picture.start(area) orelse return null;
    {
        const clip = dvui.clipGet();
        dvui.clipSet(seen);
        defer dvui.clipSet(clip);
        shape.draw(grown);
    }
    picture.stop();
    const sharp = dvui.textureFromTarget(picture.texture) catch return null;
    return blurred(sharp, radius);
}

/// `source` (consumed) blurred by about `radius` pixels, in three parts, each
/// draw into a fresh texture:
///
/// 1. halved down, one bilinear draw a step, until a texel is `radius`/4
///    pixels wide: a halving draw averages each 2x2 block exactly, however
///    transparent the picture is. Stopping there keeps a thin line within
///    `radius`/8 of where it was: a coarser grid moves the light to its texel's
///    centre, up to `radius`/2 off the shape it glows around;
/// 2. spread by two Kawase passes, each the picture drawn four times, half a
///    texel and then a texel and a half out diagonally, at a quarter strength.
///    Over-blending four quarters is the average where the picture is faint,
///    which a glow's halo is, and a little under it where it is solid (under
///    the shape itself). Equal quarters matter: `dvui.BlurBackdrop`'s running
///    weights are an average only over opaque pixels, and on a glow's mostly
///    clear picture they pile up until the whole box is solid;
/// 3. doubled back up, one bilinear draw a step.
///
/// The target the caller had is restored at the end.
fn blurred(source: dvui.Texture, radius: f32) ?dvui.Texture {
    const rendering = dvui.renderingSet(true);
    defer _ = dvui.renderingSet(rendering);
    const clip = dvui.clipGet();
    defer dvui.clipSet(clip);
    var restore: ?dvui.RenderTarget = null;
    defer if (restore) |target| {
        _ = dvui.renderTarget(target);
    };

    const full_w = source.width;
    const full_h = source.height;
    const factor = 1.0 / @max(1.0, radius / 4);
    const small_w: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(full_w)) * factor))));
    const small_h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(full_h)) * factor))));
    var current = source;
    while (current.width > small_w or current.height > small_h) {
        current = resampled(current, @max(small_w, current.width / 2), @max(small_h, current.height / 2), &restore) orelse return null;
    }
    for ([_]f32{ 0.5, 1.5 }) |reach| {
        current = spread(current, reach, &restore) orelse return null;
    }
    while (current.width < full_w or current.height < full_h) {
        current = resampled(current, @min(full_w, current.width * 2), @min(full_h, current.height * 2), &restore) orelse return null;
    }
    return current;
}

/// Bind a new `width` x `height` texture as the target, clipped to all of it,
/// and remember the caller's target the first time.
fn beginStep(width: u32, height: u32, restore: *?dvui.RenderTarget) ?dvui.TextureTarget {
    const target = dvui.textureCreateTarget(.{ .width = width, .height = height }) catch return null;
    const previous = dvui.renderTarget(.{ .texture = target, .offset = .{} });
    if (restore.* == null) restore.* = previous;
    // The clip is in the window's pixels; this texture's start at its corner.
    dvui.clipSet(.{ .w = @floatFromInt(width), .h = @floatFromInt(height) });
    return target;
}

/// A halving or doubling step of `blurred`: `source` (consumed) drawn whole,
/// once, into a new `width` x `height` texture.
fn resampled(source: dvui.Texture, width: u32, height: u32, restore: *?dvui.RenderTarget) ?dvui.Texture {
    defer dvui.textureDestroyLater(source);
    const target = beginStep(width, height, restore) orelse return null;
    dvui.renderTexture(source, .{ .r = .{ .w = @floatFromInt(width), .h = @floatFromInt(height) } }, .{}) catch {};
    return dvui.textureFromTarget(target) catch null;
}

/// A Kawase step of `blurred`: `source` (consumed) drawn four times into a
/// texture of its own size, `reach` texels out on each diagonal, a quarter
/// each.
fn spread(source: dvui.Texture, reach: f32, restore: *?dvui.RenderTarget) ?dvui.Texture {
    defer dvui.textureDestroyLater(source);
    const target = beginStep(source.width, source.height, restore) orelse return null;
    const u = reach / @as(f32, @floatFromInt(source.width));
    const v = reach / @as(f32, @floatFromInt(source.height));
    const whole: dvui.RectScale = .{ .r = .{ .w = @floatFromInt(source.width), .h = @floatFromInt(source.height) } };
    for ([4][2]f32{ .{ -u, -v }, .{ u, -v }, .{ -u, v }, .{ u, v } }) |tap| {
        dvui.renderTexture(source, whole, .{ .uv = .{ .x = tap[0], .y = tap[1], .w = 1, .h = 1 }, .colormod = dvui.Color.white.opacity(0.25) }) catch {};
    }
    return dvui.textureFromTarget(target) catch null;
}

/// A `Text`'s or a `Button`'s words as their glow lights them: every line
/// (with its outline, when it has one) in the glow's colour, clipped to the
/// box the words are clipped to, so only ink that shows is lit.
const GlowWords = struct {
    id: usize,
    words: *const Words,

    fn key(self: GlowWords) u64 {
        const node = self.words.node;
        const box = self.words.box;
        var hasher = dvui.fnv.init();
        hasher.update(node.text);
        hasher.update(node.font);
        hasher.update(std.mem.asBytes(&[_]f32{ node.text_size, node.outline, box.w, box.h, self.words.align_x }));
        hasher.update(std.mem.asBytes(&node.glow_color));
        hasher.update(std.mem.asBytes(&[2]bool{ node.bold, node.wrap }));
        return hasher.final();
    }

    fn draw(self: GlowWords, grown: dvui.Rect) void {
        const node = self.words.node;
        const box = self.words.box;
        const lit: TextStyle = .{ .color = node.glow_color, .outline = node.outline, .outline_color = node.glow_color, .filled = true };
        // The words' own clip (`drawLabel`), so only ink that shows is lit.
        const reach = lit.margin();
        const clip = dvui.clip(paint.onTarget(.{ .x = box.x - reach, .y = box.y - reach, .w = box.w + reach * 2, .h = box.h + reach * 2 }).r);
        defer dvui.clipSet(clip);
        var group = dvui.overlay(@src(), .{ .id_extra = self.id, .rect = grown, .padding = .{}, .margin = .{}, .border = .{} });
        defer group.deinit();
        var number: usize = 0;
        while (self.words.line(number)) |line| : (number += 1) {
            paintLine(number, line.text, self.words.font, movedBy(line.rect, box.x - grown.x, box.y - grown.y), lit);
        }
    }
};

/// A `Panel` as its glow lights it: its border in the glow's colour, or the
/// whole box when it has no border.
const GlowShape = struct {
    box: dvui.Rect,
    node: *const ui_layout.Node,

    fn key(self: GlowShape) u64 {
        var hasher = dvui.fnv.init();
        hasher.update(std.mem.asBytes(&[_]f32{ self.box.w, self.box.h, self.node.border, self.node.radius }));
        hasher.update(std.mem.asBytes(&self.node.glow_color));
        return hasher.final();
    }

    fn draw(self: GlowShape, grown: dvui.Rect) void {
        _ = grown;
        if (self.node.border > 0) {
            paint.stroke(self.box, self.node.glow_color, self.node.border, self.node.radius);
        } else {
            paint.fill(self.box, self.node.glow_color, self.node.radius);
        }
    }
};

/// A `Panel`'s picture, over its fill and under its border. With no
/// `image_slice` it covers the box, cropped to keep its shape and rounded
/// by the panel's corners; with one, the picture's border that many of its
/// own pixels wide is drawn `image_inset` wide and never stretched, its edges
/// stretch one way and its middle both (a nine-slice frame). A picture that
/// cannot be read draws nothing: the panel's fill still shows.
fn drawPanelImage(self: *HudOverlay, box: dvui.Rect, node: *const ui_layout.Node) void {
    if (box.w <= 0 or box.h <= 0) return;
    const picture = pictureOf(self, node.texture) orelse return;
    const texture = picture.texture;
    const image_w = picture.wide;
    const image_h = picture.tall;

    if (node.image_slice <= 0 or node.image_inset <= 0) return paint.picture(texture, box, middleOf(box, image_w, image_h), .{ .radius = if (node.as_written) node.radius else 0 });

    const slice = @min(node.image_slice, image_w / 2, image_h / 2);
    const inset = @min(node.image_inset, box.w / 2, box.h / 2);
    const xs = [4]f32{ box.x, box.x + inset, box.x + box.w - inset, box.x + box.w };
    const ys = [4]f32{ box.y, box.y + inset, box.y + box.h - inset, box.y + box.h };
    const us = [4]f32{ 0, slice / image_w, 1 - slice / image_w, 1 };
    const vs = [4]f32{ 0, slice / image_h, 1 - slice / image_h, 1 };
    for (0..3) |row| {
        for (0..3) |column| {
            const cell: dvui.Rect = .{ .x = xs[column], .y = ys[row], .w = xs[column + 1] - xs[column], .h = ys[row + 1] - ys[row] };
            if (cell.w <= 0 or cell.h <= 0) continue;
            paint.picture(texture, cell, .{ .x = us[column], .y = vs[row], .w = us[column + 1] - us[column], .h = vs[row + 1] - vs[row] }, .{});
        }
    }
}

/// The part of a picture that covers `box` in its own shape: its middle, and what is over
/// at two sides cut off.
fn middleOf(box: dvui.Rect, wide: f32, tall: f32) dvui.Rect {
    const zoom = @max(box.w / wide, box.h / tall);
    const seen_w = box.w / zoom;
    const seen_h = box.h / zoom;
    return .{ .x = (wide - seen_w) / 2 / wide, .y = (tall - seen_h) / 2 / tall, .w = seen_w / wide, .h = seen_h / tall };
}

/// Where the whole of a picture is in `box`: as big as it goes there, in the middle. With a
/// `most` it takes no more pixels than that for one of its own, at the upper left.
fn wholeIn(box: dvui.Rect, wide: f32, tall: f32, most: f32) dvui.Rect {
    const across = box.w / wide;
    const down = box.h / tall;
    const share = if (most > 0) @min(across, down, most) else @min(across, down);
    const seen_w = if (share == across) box.w else wide * share;
    const seen_h = if (share == down) box.h else tall * share;
    if (most > 0) return .{ .x = box.x, .y = box.y, .w = seen_w, .h = seen_h };
    return .{ .x = box.x + (box.w - seen_w) / 2, .y = box.y + (box.h - seen_h) / 2, .w = seen_w, .h = seen_h };
}

/// Where a game made with 1.0 has a picture (`Node.as_written`): at the upper left of `box`,
/// never bigger than its own pixels. One that is `cover` always has them all, past its box too.
fn ownSizeIn(box: dvui.Rect, wide: f32, tall: f32, fit: components.ui_common.Fit) dvui.Rect {
    const own = dvui.Rect{ .x = box.x, .y = box.y, .w = wide, .h = tall };
    return switch (fit) {
        .contain => wholeIn(box, wide, tall, 1),
        .stretch => if (wide > box.w or tall > box.h) box else own,
        .cover => own,
    };
}

const TextLines = struct { items: [256][]const u8 = undefined, len: usize = 0 };

/// Greedy word wrapping measured in the actual face. A long word can break
/// between Unicode scalars; no line ever contains a partial UTF-8 sequence.
fn textLines(font: dvui.Font, text: []const u8, width: f32) TextLines {
    var result: TextLines = .{};
    var start: usize = 0;
    while (start < text.len and result.len < result.items.len) {
        var end = start;
        var space: ?usize = null;
        while (end < text.len and text[end] != '\n') {
            // Past a whole button, when one is drawn there.
            const next = button_pictures.next(text, end);
            if (end > start and button_pictures.textSize(font, text[start..next]).w > width) {
                if (space) |word_end| {
                    if (word_end > start) end = word_end;
                }
                break;
            }
            if (text[end] == ' ' or text[end] == '\t') space = end;
            end = next;
        }
        result.items[result.len] = std.mem.trimEnd(u8, text[start..end], " \t\r");
        result.len += 1;
        start = end;
        if (start < text.len and text[start] == '\n') {
            start += 1;
        } else {
            while (start < text.len and (text[start] == ' ' or text[start] == '\t')) start += 1;
        }
    }
    return result;
}

/// One `Image` file as the overlay holds it: its bytes (null when it could
/// not be read) and the size and modified time they were read at.
const ImageFile = struct {
    bytes: ?[]u8 = null,
    /// Its pixels, in place of its bytes, when its picture is longer on a side
    /// than a texture may be.
    halved: ?Halved = null,
    size: u64,
    mtime: i96,

    /// A picture halved until it is a texture, and the size it had.
    const Halved = struct { pixels: []dvui.Color.PMA, width: u32, height: u32, whole: [2]u32 };

    /// What dvui draws, and keeps the texture of by its address; null when
    /// the file could not be read.
    pub fn source(self: *const ImageFile, name: []const u8) ?dvui.ImageSource {
        if (self.halved) |half| return .{ .pixelsPMA = .{ .rgba = half.pixels, .width = half.width, .height = half.height } };
        return .{ .imageFile = .{ .bytes = self.bytes orelse return null, .name = name } };
    }

    /// The memory it takes beside its texture.
    pub fn heldBytes(self: *const ImageFile) u64 {
        if (self.halved) |half| return std.mem.sliceAsBytes(half.pixels).len;
        return if (self.bytes) |bytes| bytes.len else 0;
    }

    fn free(self: *ImageFile, allocator: std.mem.Allocator) void {
        if (self.bytes) |bytes| allocator.free(bytes);
        if (self.halved) |half| allocator.free(half.pixels);
        self.bytes = null;
        self.halved = null;
    }
};

/// The `Image` file at `path`: read on first use and again only when its size
/// or modified time changes (one `stat` a frame, not a read), at an address
/// that stays put while they are unchanged. Null draws the tint.
fn heldImage(self: *HudOverlay, path: []const u8) ?*const ImageFile {
    const io = @import("../util/blocking_io.zig").io();
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
        forgetImage(self, path);
        return null;
    };
    if (self.images.getPtr(path)) |held| {
        if (held.size == stat.size and held.mtime == stat.mtime.nanoseconds) return held;
        dropImage(self, held);
        held.* = readImage(self, io, path, stat);
        return held;
    }
    const key = self.allocator.dupe(u8, path) catch return null;
    var read = readImage(self, io, path, stat);
    const slot = self.images.getOrPut(self.allocator, key) catch {
        read.free(self.allocator);
        self.allocator.free(key);
        return null;
    };
    slot.value_ptr.* = read;
    return slot.value_ptr;
}

fn readImage(self: *HudOverlay, io: std.Io, path: []const u8, stat: std.Io.File.Stat) ImageFile {
    self.image_reads += 1;
    var file: ImageFile = .{ .size = stat.size, .mtime = stat.mtime.nanoseconds };
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(max_image_bytes)) catch return file;
    file.bytes = bytes;
    const header: dvui.ImageSource = .{ .imageFile = .{ .bytes = bytes } };
    const size = header.size() catch return file;
    const big = mip_chain.TooBig.of(@intFromFloat(size.w), @intFromFloat(size.h)) orelse return file;
    log.warn("{s}: {f}", .{ std.fs.path.basename(path), big });
    file.halved = halvedImage(self.allocator, bytes);
    // Never handed over whole: a texture that is none takes the frame with it.
    self.allocator.free(bytes);
    file.bytes = null;
    return file;
}

/// The picture in `bytes`, halved until it is a texture; null when it cannot be decoded.
fn halvedImage(allocator: std.mem.Allocator, bytes: []const u8) ?ImageFile.Halved {
    const image = dvui.Color.PMAImage.fromImageFile("image", allocator, bytes) catch return null;
    // Its colours are multiplied by its alpha already, so they are averaged as they are stored.
    var chain = mip_chain.build(allocator, @ptrCast(image.pma), image.width, image.height, .linear, false) catch return null;
    defer chain.deinit(allocator);
    const drawn = chain.levels()[0];
    const pixels = allocator.alloc(dvui.Color.PMA, @as(usize, drawn.width) * drawn.height) catch return null;
    @memcpy(std.mem.sliceAsBytes(pixels), drawn.rgba);
    return .{ .pixels = pixels, .width = drawn.width, .height = drawn.height, .whole = .{ image.width, image.height } };
}

/// Free a held picture, and first drop the texture dvui cached under its
/// address: a new one may be given the same.
fn dropImage(self: *HudOverlay, held: *ImageFile) void {
    if (held.source("")) |source| dvui.textureInvalidateCache(source.hash());
    held.free(self.allocator);
}

fn forgetImage(self: *HudOverlay, path: []const u8) void {
    const removed = self.images.fetchRemove(path) orelse return;
    var held = removed.value;
    dropImage(self, &held);
    self.allocator.free(removed.key);
}

/// A picture of the project, ready to be painted. `wide` and `tall` are its own pixels, also
/// when it is longer than a texture may be and is drawn from a halved one.
const Picture = struct { texture: dvui.Texture, wide: f32, tall: f32 };

/// The picture in a file of the project, null when there is none to read. dvui caches its
/// texture by the address of what was read (`heldImage` keeps it stable).
fn pictureOf(self: *HudOverlay, name: []const u8) ?Picture {
    if (@import("../runtime/photo_album.zig").index(name)) |slot| {
        const photo = (self.photos orelse return null).photos[slot] orelse return null;
        const texture = self.borrow(std.math.maxInt(u32) - @as(u32, @intCast(slot)), photo) orelse return null;
        return .{ .texture = texture, .wide = @floatFromInt(photo.width), .tall = @floatFromInt(photo.height) };
    }
    const path = (imagePath(self.allocator, self.asset_root, name) catch null) orelse return null;
    defer self.allocator.free(path);
    const held = heldImage(self, path) orelse return null;
    const texture = (held.source(name) orelse return null).getTexture() catch return null;
    if (texture.width == 0 or texture.height == 0) return null;
    const whole: [2]u32 = if (held.halved) |half| half.whole else .{ texture.width, texture.height };
    return .{ .texture = texture, .wide = @floatFromInt(whole[0]), .tall = @floatFromInt(whole[1]) };
}

/// An `Image` widget's picture, or the icon of a line, a menu or a tab, in its box as its
/// `fit` says, cut at its `radius`. One that cannot be read draws as its tint, so a missing
/// picture is a coloured rectangle and not an invisible hole.
fn drawImage(self: *HudOverlay, box: dvui.Rect, node: *const ui_layout.Node) void {
    if (box.w <= 0 or box.h <= 0) return;
    const picture = pictureOf(self, node.texture) orelse {
        if (node.color[3] > 0) paint.fill(box, node.color, node.radius);
        return;
    };
    const all_of_it = dvui.Rect{ .w = 1, .h = 1 };
    if (!node.as_written) return paint.picture(picture.texture, ownSizeIn(box, picture.wide, picture.tall, node.fit), all_of_it, .{ .radius = node.radius, .is_soft = false });
    const shown_in = if (node.fit == .contain) wholeIn(box, picture.wide, picture.tall, node.most) else box;
    paint.picture(picture.texture, shown_in, if (node.fit == .cover) middleOf(box, picture.wide, picture.tall) else all_of_it, .{ .radius = node.radius });
}

/// Biggest picture a screen will read (a UI image, not a texture atlas).
const max_image_bytes: usize = 16 << 20;

/// The file an `Image` widget's `texture` names under the asset root, or null
/// when there is none to read — no root, no texture, or a texture that leaves
/// the project (`asset_path.joinUnder`: a `ui/*.json` is a file a stranger may
/// have written, and `../secret.png` must draw the tint, not the file).
/// Caller frees.
pub fn imagePath(allocator: std.mem.Allocator, asset_root: []const u8, texture: []const u8) error{OutOfMemory}!?[]u8 {
    if (asset_root.len == 0) return null;
    return asset_path.joinUnder(allocator, asset_root, texture);
}

/// The face a `Label.font` name resolves to: the design system's own two, or a
/// project font registered by `syncProjectFonts`. A name nothing answers to
/// falls back to the sans face — dvui logs the miss itself. `bold` asks the
/// same family for its bold face (a family without one draws regular). The
/// design system embeds Geist Mono only as Regular and Medium, so a bold mono
/// line is drawn Medium — the heaviest real face — rather than asking dvui for
/// a Bold it does not have (a fallback warning, then Regular).
pub fn styledFont(face: []const u8, size_px: u16, bold: bool) dvui.Font {
    const mono = std.mem.eql(u8, face, components.builtin_mono);
    var font = if (face.len == 0 or std.mem.eql(u8, face, components.builtin_sans))
        ds.font(size_px)
    else if (mono)
        ds.fontMono(size_px)
    else
        dvui.Font.find(.{ .family = face, .size = size_px, .size_mode = .pixel });
    if (bold) font.weight = if (mono) .medium else .bold;
    return font;
}

comptime {
    // The layout measures what is drawn here.
    if (ui_layout.min_text_size != @as(f32, hud.min_size_px)) @compileError("the smallest text is two sizes");
}

test {
    _ = button_pictures;
    _ = paint;
    _ = @import("hud_render_tests.zig");
    // The layout's measure of words against this painter's, and lists in pixels.
    _ = @import("hud_fonts_render_tests.zig");
    _ = @import("hud_list_render_tests.zig");
    _ = @import("hud_motion_render_tests.zig");
    // Twenty parts of which one changes, beside a HUD made anew.
    _ = @import("hud_parts_render_tests.zig");
    // A game made with 1.0 beside 1.0's own painter.
    _ = @import("old_look_render_tests.zig");
    // Phase 11's one clause that needs a picture: a fixture per screen, drawn
    // through this very window (`ui/render_tests.zig`, "gate 11 step 9"). It is
    // named here rather than from `src/ui/mod.zig` because that one is compiled
    // by the core target, which has no GPU.
    _ = @import("../ui/render_tests.zig");
    // A theme edited by hand in project.json, painted (hot reload).
    _ = @import("../ui/hot_reload_render_tests.zig");
    // A style's glow around words and around a panel's border, in pixels.
    _ = @import("../ui/glow_render_tests.zig");
    // Where a round outline's copies go (no GPU), and the thickest outline
    // round a Label and a Text, measured from the letters.
    _ = text_outline;
    _ = @import("text_outline_render_tests.zig");
    // A SceneLoader's fade through the screen overlay, in pixels.
    _ = @import("scene_fade_render_tests.zig");
    // Which scene's Environment is drawn with several loaded (D19 x D20).
    _ = @import("scene_environment_render_tests.zig");
}
