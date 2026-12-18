//! The Tripo tools over MCP (`tripo_tools.zig`) against the fake Tripo: the
//! agent checks, passes the check's summary to generate, polls and reads the
//! jobs back; generate asks the person, and no tool carries the key.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const tripo = @import("../tripo/mod.zig");
const fake = @import("../tripo/fake_tripo.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const gate23 = @import("../ops/gate23/fixture.zig");
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

const Reply = struct {
    text: []const u8,
    failed: bool,
};

fn reply(ctx: tools.Context, tool: []const u8, arguments_json: []const u8) !Reply {
    const arguments = try std.json.parseFromSlice(std.json.Value, ctx.arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, tool, arguments.value.object, &out, &problem);
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.arena, document.written(), .{});
    const text = parsed.value.object.get("content").?.array.items[0].object.get("text").?.string;
    return .{ .text = text, .failed = parsed.value.object.get("isError") != null };
}

fn contains(text: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, text, needle) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ needle, text });
    return false;
}

fn row(name: []const u8) ?api.Tool {
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

test "tripo tools: the agent checks, generates with the check's summary, polls and lists the jobs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    const key_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", tripo.key.file_name });
    defer allocator.free(key_file);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Tripo Tools", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    var server: fake.FakeTripo = .{};
    session.asset_host.fetcher = server.fetcher();
    session.tripo_host.key_file = key_file;
    session.tripo_host.now = 1_794_477_845;

    const pixels = try allocator.alloc(u8, 512 * 512 * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    for (100..400) |y| for (150..350) |x| {
        pixels[(y * 512 + x) * 4] = 200;
        pixels[(y * 512 + x) * 4 + 3] = 255;
    };
    const picture = try png.encodeRgba(allocator, 512, 512, pixels);
    defer allocator.free(picture);
    try session.project.writeFile("art/refs/lamp.png", picture);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    // No key yet: the check says so in words, and generate refuses.
    const unlinked = try reply(ctx, "tripo_check", "{\"preset\":\"prop\",\"image\":\"art/refs/lamp.png\"}");
    try expect(!unlinked.failed);
    try expect(contains(unlinked.text, "\"key_set\":false"));
    try expect(contains(unlinked.text, "zigame tripo key set"));
    try expect(contains(unlinked.text, "1024 px"));

    try tripo.key.save(allocator, blocking_io.io(), key_file, "tsk_test_key");
    const checked = try reply(ctx, "tripo_check", "{\"preset\":\"prop\",\"image\":\"art/refs/lamp.png\"}");
    try expect(contains(checked.text, "\"key_set\":true"));
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, checked.text, .{});
    const summary = parsed.value.object.get("summary").?.string;
    try expect(contains(summary, "Tripo prop from lamp.png: about 60 credits"));

    const wrong = try reply(ctx, "tripo_generate", "{\"preset\":\"prop\",\"image\":\"art/refs/lamp.png\",\"summary\":\"cheap\"}");
    try expect(wrong.failed);
    try expect(contains(wrong.text, "Nothing was sent to Tripo: summary"));

    const generate_json = try std.fmt.allocPrint(arena, "{{\"preset\":\"prop\",\"image\":\"art/refs/lamp.png\",\"summary\":{f}}}", .{std.json.fmt(summary, .{})});
    const sent = try reply(ctx, "tripo_generate", generate_json);
    try expect(!sent.failed);
    try expect(contains(sent.text, "\"task_id\":\"task_1\""));
    try expect(contains(sent.text, "\"job_file\":\"art/tripo/lamp/job.json\""));

    const polled = try reply(ctx, "tripo_poll", "{\"job\":\"lamp\"}");
    try expect(contains(polled.text, "\"status\":\"queued\""));
    try expect(contains(polled.text, "\"next_poll_seconds\":3"));

    const listed = try reply(ctx, "tripo_jobs", "{}");
    try expect(contains(listed.text, "\"job\":\"lamp\""));
    try expect(contains(listed.text, "\"budget\":500"));
    try expect(contains(listed.text, "\"name\":\"character_part\""));
    // The key reaches no answer.
    for ([_][]const u8{ unlinked.text, checked.text, sent.text, polled.text, listed.text }) |text| {
        try expect(std.mem.indexOf(u8, text, "tsk_test_key") == null);
    }

    const nothing = try reply(ctx, "tripo_download", "{\"job\":\"elsewhere\"}");
    try expect(nothing.failed);
    try expect(contains(nothing.text, "Nothing was downloaded: there is no job elsewhere"));
    // The clean-up's door: a job with nothing downloaded is refused in words,
    // and a height that is no height never reaches the op.
    const early = try reply(ctx, "tripo_clean", "{\"job\":\"lamp\"}");
    try expect(early.failed);
    try expect(contains(early.text, "Nothing was cleaned: job lamp has no model here yet"));
    try std.testing.expectError(error.InvalidParams, reply(ctx, "tripo_clean", "{\"job\":\"lamp\",\"height\":-1}"));
}

test "tripo tools: generate asks the person, poll and check write nothing, and neither the key nor the budget is a tool" {
    try expect(row("tripo_generate").?.requires_user_interaction);
    try expect(row("tripo_generate").?.mutates);
    try expect(!row("tripo_check").?.mutates);
    try expect(!row("tripo_poll").?.mutates);
    try expect(!row("tripo_jobs").?.mutates);
    try expect(row("tripo_download").?.mutates);
    try expect(row("tripo_import").?.mutates);
    // The clean-up is free and local (D44 → 3): it writes files, and asks
    // only as any edit does.
    try expect(row("tripo_clean").?.mutates);
    try expect(!row("tripo_clean").?.requires_user_interaction);
    for (api.tools) |tool| {
        if (!std.mem.startsWith(u8, tool.name, "tripo")) continue;
        try expect(std.mem.indexOf(u8, tool.name, "key") == null);
        try expect(std.mem.indexOf(u8, tool.name, "budget") == null);
        // Every schema parses as JSON.
        const schema = try std.json.parseFromSlice(std.json.Value, allocator, tool.input_schema, .{});
        schema.deinit();
    }
}

/// A tool's whole reply: its text, and the bytes of its first image block
/// ("" when it has none).
const Answer = struct { text: []const u8, image: []const u8, failed: bool };

fn answer(ctx: tools.Context, tool: []const u8, arguments_json: []const u8) !Answer {
    const arguments = try std.json.parseFromSlice(std.json.Value, ctx.arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, tool, arguments.value.object, &out, &problem);
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.arena, document.written(), .{});
    const blocks = parsed.value.object.get("content").?.array.items;
    var image: []const u8 = "";
    for (blocks) |block| {
        if (!std.mem.eql(u8, block.object.get("type").?.string, "image")) continue;
        try std.testing.expectEqualStrings("image/png", block.object.get("mimeType").?.string);
        const encoded = block.object.get("data").?.string;
        const decoded = try ctx.arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
        try std.base64.standard.Decoder.decode(decoded, encoded);
        image = decoded;
        break;
    }
    return .{ .text = blocks[0].object.get("text").?.string, .image = image, .failed = parsed.value.object.get("isError") != null };
}

/// Draws every picture one colour (`tripo_clean`'s views without a GPU).
const FlatRenderer = struct {
    fn renderer(self: *FlatRenderer) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }
    const vtable = ops_mod.Renderer.VTable{ .render = render };
    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, world: *const @import("../ecs/world.zig").World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = .{ ctx, world, camera, time };
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 160);
        return pixels;
    }
};

test "tripo tools: clean answers the cleaned model's views, the sheet as its path and as a picture the chat shows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    const bin = try std.fs.path.join(allocator, &.{ base, "bin" });
    defer allocator.free(bin);
    const home = try std.fs.path.join(allocator, &.{ base, "home" });
    defer allocator.free(home);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, home);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Tripo Views", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    allocator.free(try gate23.writeFakeBlender(allocator, bin, .{}));
    session.blender_host = .{
        .env = .{ .path = bin, .home = home, .app_data = home, .local_app_data = home, .xdg_config_home = home, .xdg_data_home = home, .tools_dir = home },
        .synchronous_exports = true,
    };
    var flat: FlatRenderer = .{};
    session.setRenderer(flat.renderer());
    try session.project.writeFile("art/tripo/lamp/lamp.glb", "a stand-in the fake Blender never reads");
    const text = try tripo.job.render(allocator, .{
        .name = "lamp",
        .preset = "prop",
        .endpoint = tripo.presets.image_endpoint,
        .options = tripo.presets.find("prop").?.options,
        .task_id = "task_1",
        .status = "downloaded",
        .model = "art/tripo/lamp/lamp.glb",
    });
    defer allocator.free(text);
    try session.project.writeFile("art/tripo/lamp/job.json", text);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = std.testing.io, .ops = session.ops(), .project_dir = root };
    const cleaned = try answer(ctx, "tripo_clean", "{\"job\":\"lamp\"}");
    try expect(!cleaned.failed);
    // The sheet is the answer's `path` (the chat links a result's path) and
    // its picture block (Claude sees it; the chat shows it as a card).
    try expect(contains(cleaned.text, "\"path\":\".zigame/captures/views/tripo-lamp/sheet.png\""));
    try expect(contains(cleaned.text, "\"views\":{"));
    try expect(contains(cleaned.text, ".zigame/captures/views/tripo-lamp/three_quarter.png"));
    const sheet = try session.project.readFile(allocator, ".zigame/captures/views/tripo-lamp/sheet.png", 16 << 20);
    defer allocator.free(sheet);
    try std.testing.expectEqualStrings(sheet, cleaned.image);
    // A step with no pictures carries none.
    const polled = try answer(ctx, "tripo_jobs", "{}");
    try expectEqualStrings("", polled.image);
}

/// One figure on transparency, `width` x `height`, `figures` side by side.
fn figures(width: u32, height: u32, count: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    const slot = width / count;
    for (0..count) |figure| {
        const left = @as(u32, @intCast(figure)) * slot + slot / 4;
        for (height / 10..height - height / 10) |y| for (left..left + slot / 2) |x| {
            pixels[(y * width + x) * 4 ..][0..4].* = .{ 200, 120, 60, 255 };
        };
    }
    return png.encodeRgba(allocator, width, height, pixels);
}

test "tripo tools: check shows the person the picture it would send, and only a PNG inside the project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    const key_file = try std.fs.path.join(allocator, &.{ base, "config", tripo.key.file_name });
    defer allocator.free(key_file);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Tripo Check", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    var server: fake.FakeTripo = .{};
    session.asset_host.fetcher = server.fetcher();
    session.tripo_host.key_file = key_file;

    const lamp = try figures(512, 512, 1);
    defer allocator.free(lamp);
    try session.project.writeFile("art/refs/lamp.png", lamp);
    const side = try figures(512, 640, 1);
    defer allocator.free(side);
    try session.project.writeFile("art/refs/side.png", side);
    const sheet = try figures(2048, 600, 4);
    defer allocator.free(sheet);
    try session.project.writeFile("art/refs/hero_sheet.png", sheet);
    try session.project.writeFile("art/refs/lamp.jpg", "\xff\xd8\xff\xe0 a JPEG, not a PNG");
    // A picture beside the project, not in it.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.png", .data = lamp });

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    // A prop: its one picture comes back with the plan, so the chat shows the
    // person what the credits would be spent on.
    const prop = try answer(ctx, "tripo_check", "{\"preset\":\"prop\",\"image\":\"art/refs/lamp.png\"}");
    try expect(!prop.failed);
    try expect(contains(prop.text, "\"summary\":"));
    try expectEqualStrings(lamp, prop.image);
    // A character from a sheet: the sheet, all four views at once.
    const from_sheet = try answer(ctx, "tripo_check", "{\"preset\":\"character\",\"sheet\":\"art/refs/hero_sheet.png\",\"job\":\"hero\"}");
    try expect(!from_sheet.failed);
    try expectEqualStrings(sheet, from_sheet.image);
    // From separate views: the front one.
    const from_views = try answer(ctx, "tripo_check", "{\"preset\":\"character\",\"front\":\"art/refs/lamp.png\",\"left\":\"art/refs/side.png\",\"back\":\"art/refs/side.png\",\"right\":\"art/refs/side.png\",\"job\":\"pair\"}");
    try expect(!from_views.failed);
    try expectEqualStrings(lamp, from_views.image);
    // Never a file outside the project, and nothing but a PNG.
    const outside = try answer(ctx, "tripo_check", "{\"preset\":\"prop\",\"image\":\"../outside.png\"}");
    try expect(outside.failed);
    try expectEqualStrings("", outside.image);
    const absolute = try std.fmt.allocPrint(ctx.arena, "{{\"preset\":\"prop\",\"image\":{f}}}", .{std.json.fmt(try std.fs.path.join(ctx.arena, &.{ base, "outside.png" }), .{})});
    try expectEqualStrings("", (try answer(ctx, "tripo_check", absolute)).image);
    const jpeg = try answer(ctx, "tripo_check", "{\"preset\":\"prop\",\"image\":\"art/refs/lamp.jpg\"}");
    try expectEqualStrings("", jpeg.image);
}

test "tripo tools in the editor: generate answers at once, poll says the job runs, and neither carries the key" {
    const fixtures = @import("../ops/tripo_ops_tests.zig");
    var fixture: fixtures.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();
    // The chat pane's Tripo card makes the session a host that steps the jobs.
    fixture.session.tripo_jobs.host_steps = true;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = fixture.session.ops(), .project_dir = fixture.root };

    const checked = try reply(ctx, "tripo_check", "{\"preset\":\"prop\",\"image\":\"art/refs/crate.png\"}");
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, checked.text, .{});
    const summary = parsed.value.object.get("summary").?.string;
    fixture.tripo.hold.store(true, .release);
    // Let go on any failure, or closing the session waits on it forever.
    defer fixture.tripo.hold.store(false, .release);
    const generate_json = try std.fmt.allocPrint(arena, "{{\"preset\":\"prop\",\"image\":\"art/refs/crate.png\",\"summary\":{f}}}", .{std.json.fmt(summary, .{})});
    const sent = try reply(ctx, "tripo_generate", generate_json);
    try expect(!sent.failed);
    try expect(std.mem.indexOf(u8, sent.text, "task_id") == null);
    try expect(contains(sent.text, "\"next\":\"sent in the background"));

    fixture.tripo.hold.store(false, .release);
    // The pane steps the jobs once a frame: the send is folded in, job.json
    // written, and the first look is not due yet.
    const session = fixture.session;
    var patience: Patience = .start(std.testing.io, "the Tripo send to finish");
    while (session.tripo_jobs.find("crate").?.leg != null) {
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        session.tripo_jobs.step(session);
    }
    const polled = try reply(ctx, "tripo_poll", "{\"job\":\"crate\"}");
    try expect(!polled.failed);
    try expect(contains(polled.text, "\"running\":true"));
    try expect(contains(polled.text, "no need to poll"));
    for ([_][]const u8{ sent.text, polled.text }) |text| {
        try expect(std.mem.indexOf(u8, text, "tsk_test_key") == null);
    }
}
