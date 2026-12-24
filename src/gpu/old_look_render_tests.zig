//! **A game made with 1.0 is drawn as 1.0 drew it** (docs/UI.md -> "A game made with 1.0"): its
//! pictures, its styles and its right-to-left words, byte for byte as 1.0's own painter draws the
//! same widgets. That one stands below as it was, as far as these screens need it. A game made
//! today has each of them otherwise, which shows that there was something to keep.
const std = @import("std");
const wgpu = @import("wgpu");
const dvui = @import("dvui");
const headless = @import("headless.zig");
const hud = @import("hud.zig");
const hud_dvui = @import("hud_dvui.zig");
const paint = @import("paint.zig");
const screen_overlay = @import("screen_overlay.zig");
const submit = @import("submit.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const layout = @import("../ui/layout.zig");
const ops_mod = @import("../ops/ops.zig");
const png = @import("../image/png.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Session = ops_mod.Session;

/// Taller than 1080p, where a small picture has more pixels than its file.
const width: u32 = 900;
const height: u32 = 1620;
const whole = dvui.Rect{ .w = width, .h = height };

const begin = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Screen\",\"components\":{\"Screen\":{}}},";
const at = "\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"width_mode\":\"pixels\",\"height_mode\":\"pixels\",";

/// A picture of 48 by 24 in a bigger box, in a smaller one, and in one that is only narrower.
fn threeBoxes(comptime fit: []const u8) []const u8 {
    const look = "\"texture\":\"assets/card.png\",\"radius\":7,\"fit\":\"" ++ fit ++ "\",";
    return begin ++
        "{\"id\":1,\"name\":\"Big\",\"parent\":0,\"components\":{\"Image\":{" ++ at ++ look ++ "\"offset\":[40,40],\"size\":[200,160]}}}," ++
        "{\"id\":2,\"name\":\"Small\",\"parent\":0,\"components\":{\"Image\":{" ++ at ++ look ++ "\"offset\":[40,300],\"size\":[20,10]}}}," ++
        "{\"id\":3,\"name\":\"Narrow\",\"parent\":0,\"components\":{\"Image\":{" ++ at ++ look ++ "\"offset\":[40,400],\"size\":[20,90]}}}]}";
}

const File = struct { path: []const u8, text: []const u8 };
const files = [_]File{
    .{ .path = "scenes/main.json", .text =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Camera","components":{"Transform":{"position":[0,2,6]},"Camera":{}}},
    \\{"id":1,"name":"Hebrew","components":{"Label":{"text":"\u05d0\u05d1 17","size":60,"anchor":"top_left","offset":[20,20],"visible":false}}},
    \\{"id":2,"name":"Arabic","components":{"Label":{"text":"3 \u0628\u0627 of 5","size":44,"anchor":"top_right","offset":[-20,200],"visible":false}}}]}
    },
    .{ .path = "ui/contain.json", .text = threeBoxes("contain") },
    .{ .path = "ui/stretch.json", .text = threeBoxes("stretch") },
    .{ .path = "ui/cover.json", .text = threeBoxes("cover") },
    .{ .path = "ui/panels.json", .text = begin ++
        "{\"id\":1,\"name\":\"Round\",\"parent\":0,\"components\":{\"Panel\":{" ++ at ++ "\"offset\":[40,40],\"size\":[300,200],\"color\":\"none\",\"radius\":60,\"image\":\"assets/card.png\"}}}," ++
        "{\"id\":2,\"name\":\"Frame\",\"parent\":0,\"components\":{\"Panel\":{" ++ at ++ "\"offset\":[40,300],\"size\":[300,200],\"color\":\"none\",\"radius\":60,\"image\":\"assets/card.png\",\"image_slice\":6}}}]}" },
    .{ .path = "ui/buttons.json", .text = begin ++
        "{\"id\":1,\"name\":\"Play\",\"parent\":0,\"components\":{\"Button\":{" ++ at ++ "\"offset\":[40,40],\"size\":[300,80],\"label\":\"Play\",\"style\":\"seat\",\"focusable\":false}}}]}" },
    .{ .path = "ui/styles.json", .text = begin ++
        "{\"id\":1,\"name\":\"Ninth\",\"parent\":0,\"components\":{\"Text\":{" ++ at ++ "\"offset\":[40,40],\"size\":[500,100],\"text\":\"Ninth\",\"style\":\"s9\"}}}," ++
        "{\"id\":2,\"name\":\"Tenth\",\"parent\":0,\"components\":{\"Text\":{" ++ at ++ "\"offset\":[40,200],\"size\":[500,100],\"text\":\"Tenth\",\"style\":\"s10\"}}}]}" },
    .{ .path = "ui/words.json", .text = begin ++
        "{\"id\":1,\"name\":\"Hebrew\",\"parent\":0,\"components\":{\"Text\":{" ++ at ++ "\"offset\":[40,40],\"size\":[500,100],\"text\":\"\\u05d0\\u05d1 17\",\"text_align\":\"left\"}}}," ++
        "{\"id\":2,\"name\":\"Arabic\",\"parent\":0,\"components\":{\"Button\":{" ++ at ++ "\"offset\":[40,200],\"size\":[500,80],\"label\":\"3 \\u0628\\u0627 of 5\",\"focusable\":false}}}]}" },
};
/// The screens, and the `Label`s over the game with none of them.
const shown = [_][]const u8{ "contain", "stretch", "cover", "panels", "buttons", "styles", "words", "labels" };

/// 1.0 had room for the first nine.
const theme =
    \\{"styles":{"seat":{"image":"assets/card.png","image_slice":6},"s2":{"size":22},"s3":{"size":24},"s4":{"size":26},"s5":{"size":28},
    \\"s6":{"size":30},"s7":{"size":32},"s8":{"size":34},"s9":{"size":60},"s10":{"size":80,"color":"danger"}}}
;

/// The game above and its picture, made with `engine`; null is the one that runs.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn open(card: []const u8, engine: ?[]const u8) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        {
            var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Looks", .{ .git = false });
            defer project.deinit();
            if (engine) |version| try project.setManifestKey(allocator, "engine", version);
            try project.setManifestKey(allocator, "theme", theme);
            for (files) |file| try project.writeFile(file.path, file.text);
            try project.writeFile("assets/card.png", card);
        }
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = width;
        session.ui_height = height;
        try session.ops().setPlayState(.playing);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// One screen alone, or the `Label`s.
    fn show(self: *Game, name: []const u8) !void {
        self.session.screens.clear();
        const has_labels = std.mem.eql(u8, name, "labels");
        for (self.session.world.entitiesWith(components.Label)) |entity| {
            self.session.world.getComponentMut(entity, components.Label).?.visible = has_labels;
        }
        if (!has_labels) try self.session.showScreenNamed(name, false);
    }
};

const Stage = struct {
    device: *headless.HeadlessDevice,
    overlay: *hud_dvui.HudOverlay,
    renderer: *world_renderer.WorldRenderer,
    /// The bytes of the picture, always at one address: dvui knows it by that.
    card: []const u8,

    /// What a player sees. The first frame loads what the second one shows.
    fn today(self: *Stage, session: *Session) ![]u8 {
        for (0..2) |round| {
            var target = try world_renderer.ColorTarget.create(self.device.device, width, height);
            defer target.deinit();
            screen_overlay.draw(session, self.overlay, self.renderer, target.view, width, height);
            if (round == 1) return self.read(&target);
        }
        unreachable;
    }

    /// The same widgets by the painter of 1.0.
    fn before(self: *Stage, session: *Session) ![]u8 {
        var nodes: std.ArrayList(layout.Node) = .empty;
        defer nodes.deinit(allocator);
        try session.presentationNodes(width, height, &nodes);
        var items: std.ArrayList(hud.Item) = .empty;
        defer items.deinit(allocator);
        try hud.collect(allocator, &session.world, width, height, &items);
        for (0..2) |round| {
            var target = try world_renderer.ColorTarget.create(self.device.device, width, height);
            defer target.deinit();
            try self.paintBefore(nodes.items, items.items, target.view);
            if (round == 1) return self.read(&target);
        }
        unreachable;
    }

    fn read(self: *Stage, target: *const world_renderer.ColorTarget) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, target);
    }

    /// One frame of the overlay's window, as `HudOverlay.draw` makes it, with other hands in it.
    fn paintBefore(self: *Stage, nodes: []const layout.Node, items: []const hud.Item, view: wgpu.WGPUTextureView) !void {
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device.device, &wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = .{ .data = "before", .length = 6 },
        }) orelse return error.NoEncoder;
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = .{ .data = "before", .length = 6 },
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        const overlay = self.overlay;
        overlay.renderer.setViewportSize(.{ .width = whole.w, .height = whole.h });
        overlay.renderer.setRenderPass(pass);
        overlay.renderer.setCommandEncoder(encoder, view);
        try overlay.win.begin(overlay.platform.nanoTime());
        const all = dvui.Rect.Physical{ .x = 0, .y = 0, .w = whole.w, .h = whole.h };
        overlay.win.natural_scale = 1;
        overlay.win.rect_pixels = all;
        overlay.win.data().rect = whole;
        dvui.clipSet(all);
        {
            var open = dvui.overlay(@src(), .{ .rect = whole, .padding = .{}, .margin = .{}, .border = .{} });
            defer open.deinit();
            for (items, 0..) |item, index| drawItem(index, item);
            for (nodes, 0..) |*node, index| self.drawNode(index, node);
        }
        _ = try overlay.win.end(.{ .manage_backend = false });
        // Nothing here paints into a picture first, so the pass is still the one from above.
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);
        overlay.renderer.current_pass = null;
        overlay.renderer.command_encoder = null;
        submit.submitEncoder(self.device.queue, encoder, "before");
    }

    // ─── 1.0's `hud_dvui.zig` ────────────────────────────────────────────

    fn drawNode(self: *Stage, index: usize, node: *const layout.Node) void {
        const box = dvui.Rect{ .x = node.rect.x, .y = node.rect.y, .w = node.rect.w, .h = node.rect.h };
        switch (node.kind) {
            .panel => if (node.texture.len > 0) self.drawPanelImage(box, node),
            .image => self.drawImage(index, box, node),
            .button => {
                if (node.color[3] > 0) fillBox(index, box, node.color, node.radius);
                drawLabel(index, box, node, 0.5);
            },
            .text => drawLabel(index, box, node, node.align_x),
            else => {},
        }
    }

    fn drawImage(self: *Stage, index: usize, box: dvui.Rect, node: *const layout.Node) void {
        _ = dvui.image(@src(), .{
            .source = .{ .imageFile = .{ .bytes = self.card, .name = node.texture } },
            .shrink = switch (node.fit) {
                .stretch => .both,
                .contain => .ratio,
                .cover => .none,
            },
        }, .{
            .id_extra = index,
            .rect = box,
            .color_text = .{ .color = paint.colorOf(node.color) },
            .corners = dvui.CornerRect.all(node.radius),
            .padding = .{},
            .margin = .{},
            .border = .{},
        });
    }

    fn drawPanelImage(self: *Stage, box: dvui.Rect, node: *const layout.Node) void {
        const source: dvui.ImageSource = .{ .imageFile = .{ .bytes = self.card, .name = node.texture } };
        const texture = source.getTexture() catch return;
        const image_w: f32 = @floatFromInt(texture.width);
        const image_h: f32 = @floatFromInt(texture.height);
        const scale = dvui.parentGet().data().contentRectScale();
        if (node.image_slice <= 0 or node.image_inset <= 0) {
            const zoom = @max(box.w / image_w, box.h / image_h);
            const seen_w = box.w / zoom;
            const seen_h = box.h / zoom;
            dvui.renderTexture(texture, scale.rectToRectScale(box), .{
                .uv = .{ .x = (image_w - seen_w) / 2 / image_w, .y = (image_h - seen_h) / 2 / image_h, .w = seen_w / image_w, .h = seen_h / image_h },
                .colormod = dvui.Color.white,
                .corners = dvui.CornerRect.all(node.radius),
            }) catch {};
            return;
        }
        const slice = @min(node.image_slice, image_w / 2, image_h / 2);
        const inset = @min(node.image_inset, box.w / 2, box.h / 2);
        const xs = [4]f32{ box.x, box.x + inset, box.x + box.w - inset, box.x + box.w };
        const ys = [4]f32{ box.y, box.y + inset, box.y + box.h - inset, box.y + box.h };
        const us = [4]f32{ 0, slice / image_w, 1 - slice / image_w, 1 };
        const vs = [4]f32{ 0, slice / image_h, 1 - slice / image_h, 1 };
        for (0..3) |row| for (0..3) |column| {
            const cell: dvui.Rect = .{ .x = xs[column], .y = ys[row], .w = xs[column + 1] - xs[column], .h = ys[row + 1] - ys[row] };
            if (cell.w <= 0 or cell.h <= 0) continue;
            dvui.renderTexture(texture, scale.rectToRectScale(cell), .{
                .uv = .{ .x = us[column], .y = vs[row], .w = us[column + 1] - us[column], .h = vs[row + 1] - vs[row] },
                .colormod = dvui.Color.white,
            }) catch {};
        };
    }

    fn fillBox(index: usize, box: dvui.Rect, color: [4]f32, radius: f32) void {
        var widget = dvui.box(@src(), .{}, .{
            .id_extra = index,
            .rect = box,
            .background = true,
            .color_fill = .{ .color = paint.colorOf(color) },
            .corners = dvui.CornerRect.all(radius),
            .padding = .{},
            .margin = .{},
            .border = .{},
        });
        widget.deinit();
    }

    /// Words of one line, which all of these are.
    fn drawLabel(index: usize, box: dvui.Rect, node: *const layout.Node, align_x: f32) void {
        if (node.text.len == 0 or box.w <= 0 or box.h <= 0) return;
        const font = hud_dvui.styledFont(node.font, @intFromFloat(node.text_size), node.bold);
        const clip = dvui.clip(.{ .x = box.x, .y = box.y, .w = box.w, .h = box.h });
        defer dvui.clipSet(clip);
        var group = dvui.overlay(@src(), .{ .id_extra = index, .rect = box, .padding = .{}, .margin = .{}, .border = .{} });
        defer group.deinit();
        const measured = font.textSize(node.text);
        const line_height = font.textHeight();
        paintText(node.text, font, .{ .x = align_x * @max(0, box.w - measured.w), .y = @max(0, (box.h - line_height) / 2), .w = measured.w + 1, .h = line_height + 1 }, node.text_color);
    }

    fn drawItem(index: usize, item: hud.Item) void {
        const font = hud_dvui.styledFont(item.font, item.size_px, item.bold);
        const measured = font.textSize(item.text);
        const box: dvui.Rect = .{
            .x = item.x - item.align_x * measured.w,
            .y = item.y - item.align_y * measured.h,
            .w = measured.w + 1,
            .h = measured.h + 1,
        };
        var group = dvui.overlay(@src(), .{ .id_extra = index, .rect = box, .padding = .{}, .margin = .{}, .border = .{} });
        defer group.deinit();
        paintText(item.text, font, .{ .x = 0, .y = 0, .w = box.w, .h = box.h }, item.color);
    }

    fn paintText(text: []const u8, font: dvui.Font, box: dvui.Rect, color: [4]f32) void {
        dvui.labelNoFmt(@src(), text, .{ .ellipsize = false }, .{ .rect = box, .font = font, .color_text = .{ .color = paint.colorOf(color) }, .padding = .{}, .margin = .{}, .border = .{}, .background = false });
    }
};

/// How many pixels differ between two pictures.
fn apart(first: []const u8, second: []const u8) usize {
    var many: usize = 0;
    var index: usize = 0;
    while (index < first.len) : (index += 4) {
        if (!std.mem.eql(u8, first[index..][0..4], second[index..][0..4])) many += 1;
    }
    return many;
}

test "gpu.old_look: a game made with 1.0 is drawn to the byte as 1.0 drew it, and one made today as it is written" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var picture: [48 * 24 * 4]u8 = undefined;
    for (0..48 * 24) |index| {
        const is_edge = index % 48 < 6 or index / 48 < 6;
        picture[index * 4 ..][0..4].* = if (is_edge) .{ 240, 200, 40, 255 } else .{ 40, 90, @intCast(index % 48 * 5), 255 };
    }
    const card = try png.encodeRgba(allocator, 48, 24, &picture);
    defer allocator.free(card);
    var stage = Stage{ .device = device, .overlay = overlay, .renderer = &renderer, .card = card };

    var old = try Game.open(card, "\"1.0.0\"");
    defer old.deinit();
    var new = try Game.open(card, null);
    defer new.deinit();

    const nothing = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(nothing);
    @memset(nothing, 0);
    var wrong: usize = 0;
    for (shown) |name| {
        errdefer std.debug.print("\non {s}\n", .{name});
        try old.show(name);
        try new.show(name);
        const kept = try stage.today(old.session);
        defer allocator.free(kept);
        const wanted = try stage.before(old.session);
        defer allocator.free(wanted);
        const written = try stage.today(new.session);
        defer allocator.free(written);
        try expect(apart(wanted, nothing) > 200);
        const off = apart(kept, wanted);
        const changed = apart(written, wanted);
        if (off == 0 and changed > 20) continue;
        wrong += 1;
        std.debug.print("\n{s}: {d} pixels are not 1.0's, and {d} are not in a game made today\n", .{ name, off, changed });
    }
    try expectEqual(@as(usize, 0), wrong);
    // 1.0's painter was handed the styles there are, so which there are is asked beside it.
    try expect(old.session.theme.style("s9") != null and old.session.theme.style("s10") == null);
    try expect(new.session.theme.style("s10") != null);
}
