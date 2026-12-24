//! `gpu/texture_stream.zig` on a real device: pictures whose every level is a
//! colour of its own, so what a texture holds can be read back and named.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const submit = @import("submit.zig");
const texture_stream = @import("texture_stream.zig");
const cooked = @import("../assets/cooked.zig");
const decode = @import("../assets/decode.zig");
const loader_mod = @import("../assets/loader.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const Texture = @import("../assets/texture.zig").Texture;
const Why = @import("../harness/memory_report.zig").Part.Why;

const allocator = std.testing.allocator;
const io = std.testing.io;
const Stream = texture_stream.Stream;

/// The colour of one level of one picture.
fn paint(picture: u8, level: usize) [4]u8 {
    return .{ picture *% 37, @intCast(level * 16 + 5), 200 - picture, 255 };
}

/// What one draw needs: a texture, from which level on, and how much of the
/// screen it fills.
const Ask = struct { *Texture, f32, f32 };

/// A project folder with kept pictures, and a stream that holds them.
const Shelf = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    stream: *Stream,
    held: std.ArrayList(*Texture) = .empty,
    /// What textures that are not streamed take.
    fixed: u64 = 0,

    fn init(budget: u64) !Shelf {
        return initWith(allocator, budget);
    }

    /// `streams`: what the stream takes its own memory from.
    fn initWith(streams: std.mem.Allocator, budget: u64) !Shelf {
        const shared = try headless.sharedDevice();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(root);
        const stream = try Stream.create(streams, shared.device, shared.queue);
        errdefer stream.destroy();
        try stream.setRoot(root);
        // Little enough in one frame to see it happen, and no clock.
        stream.allowance = .{ .nanoseconds = null };
        stream.setRules(.{ .budget = budget });
        return .{ .tmp = tmp, .root = root, .stream = stream };
    }

    fn deinit(self: *Shelf) void {
        for (self.held.items) |texture| {
            texture.deinit();
            allocator.destroy(texture);
        }
        self.held.deinit(allocator);
        self.stream.destroy();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn work(self: *const Shelf, buffer: []u8, picture: u8) !texture_cook.Work {
        const absolute = try std.fmt.bufPrint(buffer, "{s}/assets/a.png", .{self.root});
        const store = cooked.Store.of(.{ .io = io, .allocator = allocator }, "assets/a.png", absolute).?;
        return .of(store, &.{picture}, .numbers, .{ .encoding = .linear, .mips = true, .compress = false });
    }

    /// Keep a picture of `width` by `height` and hold its small levels.
    fn add(self: *Shelf, picture: u8, width: u32, height: u32) !*Texture {
        const count = mip_chain.levelCount(width, height);
        const slots = try allocator.alloc(mip_chain.Level, count);
        var chain = mip_chain.Chain{ .wanted = count, .slots = slots, .built = 0 };
        defer chain.deinit(allocator);
        for (slots, 0..) |*slot, level| {
            const wide = @max(width >> @intCast(level), 1);
            const high = @max(height >> @intCast(level), 1);
            const rgba = try allocator.alloc(u8, @as(usize, wide) * high * 4);
            @memset(std.mem.bytesAsSlice([4]u8, rgba), paint(picture, level));
            slot.* = .{ .width = wide, .height = high, .rgba = rgba };
            chain.built += 1;
        }
        var buffer: [512]u8 = undefined;
        const made = try (try self.work(&buffer, picture)).make(allocator, &chain, true, null);
        try std.testing.expect(made.blocks == null and made.rest != null);
        var start = (try self.work(&buffer, picture)).fetch(allocator, 0) orelse return error.NotKept;
        defer start.deinit(allocator);

        const shared = try headless.sharedDevice();
        const texture = try allocator.create(Texture);
        texture.* = Texture.fromChain(shared.device, shared.queue, &start, .linear);
        texture.stream = try self.stream.adopt(.{ .key = "assets/a.png", .chain = &start });
        if (texture.stream) |streamed| streamed.standAt(texture);
        try self.held.append(allocator, texture);
        return texture;
    }

    /// One frame: each of `asks` draws its texture from a level on.
    fn frame(self: *Shelf, asks: []const Ask) void {
        self.stream.begin();
        for (asks) |ask| ask[0].stream.?.ask(ask[1], ask[2]);
        self.stream.pump(self.fixed);
    }

    /// Frames until nothing is on its way.
    fn frames(self: *Shelf, asks: []const Ask) !void {
        var quiet: usize = 0;
        for (0..4000) |_| {
            self.frame(asks);
            quiet = if (self.stream.flying.items.len == 0) quiet + 1 else 0;
            if (quiet > 40) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.NeverQuiet;
    }
};

/// The first texel of every level a texture holds.
fn texelsOf(texture: *const Texture) ![15][4]u8 {
    const shared = try headless.sharedDevice();
    const count = texture.mip_levels - texture.top;
    const apart = 256;
    const buffer = compute.createReadbackBuffer(shared.device, "levels_back", apart * 15);
    defer wgpu.wgpuBufferRelease(buffer);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(shared.device, null);
    for (0..count) |level| {
        const from = wgpu.WGPUTexelCopyTextureInfo{ .texture = texture.texture, .mipLevel = @intCast(level), .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All };
        const to = wgpu.WGPUTexelCopyBufferInfo{ .buffer = buffer, .layout = .{ .offset = level * apart, .bytesPerRow = apart, .rowsPerImage = 1 } };
        wgpu.wgpuCommandEncoderCopyTextureToBuffer(encoder, &from, &to, &.{ .width = 1, .height = 1, .depthOrArrayLayers = 1 });
    }
    submit.submitEncoder(shared.queue, encoder, "levels_back");
    const mapped = compute.mapBufferSync(shared.instance, buffer, apart * 15) orelse return error.NotMapped;
    defer wgpu.wgpuBufferUnmap(buffer);
    var out: [15][4]u8 = @splat(.{ 0, 0, 0, 0 });
    for (0..count) |level| out[texture.top + level] = mapped[level * apart ..][0..4].*;
    return out;
}

fn expectLevels(texture: *const Texture, picture: u8) !void {
    const texels = try texelsOf(texture);
    for (texture.top..texture.mip_levels) |level| try std.testing.expectEqual(paint(picture, level), texels[level]);
}

const roomy = 1 << 30;

test "texture_stream: a texture starts with its small levels and gets the ones asked for, each the one that was kept" {
    // All of it takes 2.7 MB; with room for that it would not matter who asks.
    var shelf = try Shelf.init(5 << 19);
    defer shelf.deinit();
    const wall = try shelf.add(1, 1024, 512);
    try std.testing.expectEqual(@as(u8, 3), wall.top);
    try std.testing.expectEqual([2]u32{ 1024, 512 }, .{ wall.width, wall.height });
    try std.testing.expectEqual(@as(u32, 128), wall.side());
    try expectLevels(wall, 1);

    const stands = wall.texture;
    const view = @intFromPtr(wall.view);
    try shelf.frames(&.{.{ wall, 1.7, 0.2 }});
    try std.testing.expectEqual(@as(u8, 1), wall.top);
    try std.testing.expect(wall.texture != stands);
    try std.testing.expect(shelf.stream.gone.contains(view));
    try expectLevels(wall, 1);
    try std.testing.expectEqual(wall.byteCount(), shelf.stream.numbers().held);
    try std.testing.expectEqual(@as(usize, 0), shelf.stream.numbers().blurred);
    try std.testing.expectEqual(Why.budget, wall.stream.?.lack().?);

    // Nobody looks closer, nothing is loaded that nobody asked for; from
    // further away it stays, for there is room.
    try shelf.frames(&.{.{ wall, 3, 0.1 }});
    try std.testing.expectEqual(@as(u8, 1), wall.top);
}

test "texture_stream: with room for all of them every texture is whole, asked for or not" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    for (0..5) |picture| _ = try shelf.add(@intCast(picture), 512, 512);
    try shelf.frames(&.{});
    for (shelf.held.items, 0..) |texture, picture| {
        try std.testing.expectEqual(@as(u8, 0), texture.top);
        try std.testing.expectEqual(@as(?Why, null), texture.stream.?.lack());
        try expectLevels(texture, @intCast(picture));
    }
    // Then nobody has to say what they need.
    try std.testing.expect(!shelf.stream.asking);
    try std.testing.expectEqual(@as(u64, 0), shelf.stream.numbers().short);
    try std.testing.expectEqual(@as(u64, 5), shelf.stream.numbers().raised);
}

test "texture_stream: it stays within its budget, what the screen shows least of goes first, and comes back" {
    // Whole, one takes 5.6 MB; there is room for two and a half.
    const budget = 14 << 20;
    var shelf = try Shelf.init(budget);
    defer shelf.deinit();
    var walls: [4]*Texture = undefined;
    for (&walls, 0..) |*wall, picture| wall.* = try shelf.add(@intCast(picture), 1024, 1024);
    try shelf.frames(&.{ .{ walls[0], 0, 0.5 }, .{ walls[1], 0, 0.4 }, .{ walls[2], 0, 0.001 }, .{ walls[3], 0, 0.0005 } });
    try std.testing.expectEqual([2]u8{ 0, 0 }, .{ walls[0].top, walls[1].top });
    try std.testing.expect(walls[2].top > 0 and walls[3].top > 0);
    var numbers = shelf.stream.numbers();
    try std.testing.expect(numbers.held <= budget and numbers.short > 0);
    try std.testing.expectEqual(@as(usize, 2), numbers.blurred);
    for (walls, [_]?Why{ null, null, .blurred, .blurred }) |wall, why| try std.testing.expectEqual(why, wall.stream.?.lack());

    // The camera turned: the other two are close now.
    try shelf.frames(&.{ .{ walls[2], 0, 0.5 }, .{ walls[3], 0, 0.4 } });
    try std.testing.expectEqual([2]u8{ 0, 0 }, .{ walls[2].top, walls[3].top });
    numbers = shelf.stream.numbers();
    try std.testing.expect(numbers.held <= budget and numbers.lowered > 0);
    try std.testing.expectEqual(@as(usize, 0), numbers.blurred);
    // Nothing shows the first two now, and there is no room for all of them.
    for (walls, [_]?Why{ .budget, .budget, null, null }) |wall, why| try std.testing.expectEqual(why, wall.stream.?.lack());
    for (walls, 0..) |wall, picture| try expectLevels(wall, @intCast(picture));

    // Less room from one frame to the next: down at once.
    shelf.stream.setRules(.{ .budget = 4 << 20 });
    try shelf.frames(&.{.{ walls[2], 0, 0.5 }});
    try std.testing.expect(shelf.stream.numbers().held <= 4 << 20);
    // And without streaming, everything, whatever it takes.
    shelf.stream.setRules(.{ .budget = 4 << 20, .on = false });
    try shelf.frames(&.{});
    for (walls) |wall| try std.testing.expectEqual(@as(u8, 0), wall.top);
}

test "texture_stream: what other textures take is taken off the budget" {
    // Whole, the two take 11.2 MB of 14; other textures have 7 of those.
    const budget = 14 << 20;
    var shelf = try Shelf.init(budget);
    defer shelf.deinit();
    const near = try shelf.add(1, 1024, 1024);
    const far = try shelf.add(2, 1024, 1024);
    const asks = [_]Ask{ .{ near, 0, 0.5 }, .{ far, 0, 0.001 } };
    try shelf.frames(&asks);
    try std.testing.expectEqual([2]u8{ 0, 0 }, .{ near.top, far.top });
    shelf.fixed = 7 << 20;
    try shelf.frames(&asks);
    const numbers = shelf.stream.numbers();
    try std.testing.expect(numbers.held + shelf.fixed <= budget);
    try std.testing.expectEqual(shelf.fixed, numbers.fixed);
    // What the screen shows most of keeps all of it.
    try std.testing.expectEqual(@as(u8, 0), near.top);
    try std.testing.expect(far.top > 0);
}

test "texture_stream: walking up to a wall, its next level is there when the screen asks for it" {
    // Whole, one takes 5.3 MB: there is no room for both.
    var shelf = try Shelf.init(8 << 20);
    defer shelf.deinit();
    const wall = try shelf.add(1, 1024, 1024);
    const behind = try shelf.add(2, 1024, 1024);
    var level: f32 = 3.4;
    while (level > -0.3) : (level -= 0.2) {
        const asks = [_]Ask{ .{ wall, level, 0.5 }, .{ behind, 3.5, 0 } };
        shelf.frame(&asks);
        try std.testing.expectEqual(@as(usize, 0), shelf.stream.numbers().blurred);
        try shelf.frames(&asks);
        // Two views drawn in turn: the one from further away takes nothing back.
        const lowered = shelf.stream.lowered;
        for (0..64) |frame| shelf.frame(if (frame % 2 == 0) &.{.{ wall, level + 1.5, 0.1 }} else &asks);
        try std.testing.expectEqual(lowered, shelf.stream.lowered);
    }
    try std.testing.expectEqual(@as(u8, 0), wall.top);
    try expectLevels(wall, 1);
    // Nobody sees the other: there is no hurry with that.
    try std.testing.expectEqual(@as(u8, 3), behind.top);
}

test "texture_stream: when room runs out, nothing is let go before the draws said what they need" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    const near = try shelf.add(1, 1024, 1024);
    const far = try shelf.add(2, 1024, 1024);
    // Loaded, and then drawn for a while with nobody asking.
    try shelf.frames(&.{});
    try std.testing.expect(!shelf.stream.asking);
    shelf.stream.setRules(.{ .budget = 8 << 20 });
    for (0..30) |_| {
        shelf.stream.begin();
        if (shelf.stream.asking) {
            near.stream.?.ask(0, 0.5);
            far.stream.?.ask(3, 0.01);
        }
        shelf.stream.pump(0);
        try std.testing.expectEqual(@as(u8, 0), near.top);
    }
    try std.testing.expect(far.top > 0);
}

test "texture_stream: a level that takes several frames to upload is not shown before all of it is there" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    const wall = try shelf.add(3, 1024, 1024);
    // One slice a frame: the largest level is one, the next is another.
    shelf.stream.allowance = .{ .bytes = 1, .nanoseconds = null };
    var waited: usize = 0;
    for (0..4000) |_| {
        shelf.frame(&.{.{ wall, 0, 1 }});
        const part = for (shelf.stream.flying.items) |raise| {
            if (raise.target != null) break true;
        } else false;
        // What it goes into is there beside it, for whoever counts the memory.
        try std.testing.expectEqual(part, wall.stream.?.arriving() != null);
        if (part) {
            waited += 1;
            try std.testing.expectEqual(@as(u8, 3), wall.top);
            try expectLevels(wall, 3);
            try std.testing.expectEqual(@as(u32, 1024), wgpu.wgpuTextureGetWidth(wall.stream.?.arriving()));
        }
        try std.testing.expectEqual(if (wall.top == 0) @as(?Why, null) else .coming, wall.stream.?.lack());
        if (wall.top == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.NeverSharp;
    try std.testing.expect(waited >= 2);
    try expectLevels(wall, 3);
}

/// The tests' own memory, and how many large blocks of it one thread gave back.
const Ledger = struct {
    thread: std.Thread.Id,
    given_back: usize = 0,

    fn from(self: *Ledger) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        return allocator.rawAlloc(len, alignment, return_address);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        return allocator.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        return allocator.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *Ledger = @ptrCast(@alignCast(context));
        if (std.Thread.getCurrentId() == self.thread and memory.len >= 1 << 20) self.given_back += 1;
        allocator.rawFree(memory, alignment, return_address);
    }
};

test "texture_stream: what a level was read into is not given back on the thread that draws" {
    var ledger = Ledger{ .thread = std.Thread.getCurrentId() };
    var shelf = try Shelf.initWith(ledger.from(), roomy);
    defer shelf.deinit();
    // The largest level takes 4 MB, the next one 1 MB.
    const wall = try shelf.add(1, 1024, 1024);
    try shelf.frames(&.{});
    try std.testing.expectEqual(@as(u8, 0), wall.top);
    try expectLevels(wall, 1);
    try std.testing.expectEqual(@as(usize, 0), ledger.given_back);
    // One that goes with its levels half uploaded, and one whose memory is on its way back.
    shelf.stream.allowance = .{ .bytes = 1 << 20, .nanoseconds = null };
    _ = try shelf.add(2, 1024, 2048);
    for (0..200) |_| {
        shelf.frame(&.{});
        if (shelf.stream.uploads.items.len > 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}

test "texture_stream: a picture that is read back has its levels at once, and is told when to look again" {
    var shelf = try Shelf.init(6 << 20);
    defer shelf.deinit();
    const near = try shelf.add(1, 1024, 1024);
    const far = try shelf.add(2, 1024, 1024);
    // The first time, the draws were not asked.
    try std.testing.expect(shelf.stream.settle(0, false));
    shelf.stream.begin();
    near.stream.?.ask(1, 0.5);
    far.stream.?.ask(9, 0.5);
    try std.testing.expect(shelf.stream.settle(0, false));
    try std.testing.expectEqual([2]u8{ 1, 3 }, .{ near.top, far.top });
    try expectLevels(near, 1);
    // Collected again with what is there now: nothing more to wait for.
    shelf.stream.begin();
    near.stream.?.ask(1, 0.5);
    far.stream.?.ask(9, 0.5);
    try std.testing.expect(!shelf.stream.settle(0, false));
    // All there is room for, whoever asks.
    shelf.stream.setRules(.{ .budget = roomy });
    try std.testing.expect(shelf.stream.settle(0, true));
    try std.testing.expectEqual([2]u8{ 0, 0 }, .{ near.top, far.top });
    try expectLevels(far, 2);
}

test "texture_stream: what is in no file is loaded again once for a picture, however long it waits for the others" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    const filed = try shelf.add(1, 512, 512);
    const loose = try shelf.add(2, 512, 512);
    loose.stream.?.loose = true;
    shelf.stream.begin();
    for ([_]*Texture{ filed, loose }) |texture| texture.stream.?.ask(0, 0.5);
    _ = shelf.stream.settle(0, false);
    try std.testing.expectEqual(@as(u8, 0), filed.top);
    try std.testing.expectEqual(@as(usize, 1), shelf.stream.again.items.len);
}

test "texture_stream: a need that eases does not forget what was asked for meanwhile" {
    // Too little room for all of it, so every frame says what it needs.
    var shelf = try Shelf.init(1024 * 1024);
    defer shelf.deinit();
    const texture = try shelf.add(1, 512, 512);
    const item = &shelf.stream.items.items[0];
    for (0..3) |_| shelf.frame(&.{.{ texture, 0, 0.5 }});
    try std.testing.expectEqual(@as(u8, 0), item.need);
    for (0..texture_stream.patience) |index| shelf.frame(&.{.{ texture, if (index == 5) 1 else 2, 0.5 }});
    try std.testing.expectEqual(@as(u8, 1), item.need);
    for (0..texture_stream.patience) |_| shelf.frame(&.{.{ texture, 2.5, 0.5 }});
    try std.testing.expectEqual(@as(u8, 2), item.need);
}

test "texture_stream: an eye that sways over the step to a level makes none come and go, and once it stays past it one goes" {
    // Whole, one takes 1.4 MB: there is room for that and the small levels of the other.
    var shelf = try Shelf.init(2 << 20);
    defer shelf.deinit();
    const near = try shelf.add(1, 512, 512);
    const other = try shelf.add(2, 512, 512);
    try shelf.frames(&.{ .{ near, 0.8, 0.5 }, .{ other, 0.5, 0.1 } });
    try std.testing.expectEqual([2]u8{ 0, 1 }, .{ near.top, other.top });
    const before = shelf.stream.raised + shelf.stream.lowered;
    // Five breaths of two seconds at 60 frames a second.
    for (0..600) |index| {
        const along = std.math.tau * @as(f32, @floatFromInt(index)) / 120;
        shelf.frame(&.{ .{ near, 1 + 0.2 * @sin(along), 0.5 }, .{ other, 0.5, 0.1 } });
    }
    try std.testing.expectEqual(before, shelf.stream.raised + shelf.stream.lowered);
    const past = [_]Ask{ .{ near, 1.2, 0.5 }, .{ other, 0.5, 0.1 } };
    for (0..texture_stream.lasting) |_| shelf.frame(&past);
    try shelf.frames(&past);
    try std.testing.expectEqual([2]u8{ 1, 0 }, .{ near.top, other.top });
}

test "texture_stream: a need is given up by frames, however often the pictures of one wait for their levels" {
    // Too little room for all of it, so every draw says what it needs.
    var shelf = try Shelf.init(1024 * 1024);
    defer shelf.deinit();
    const texture = try shelf.add(1, 512, 512);
    const item = &shelf.stream.items.items[0];
    for (0..3) |_| shelf.frame(&.{.{ texture, 0, 0.5 }});
    // The sides of a few probes that do not see it.
    for (0..2 * texture_stream.patience) |_| {
        shelf.stream.begin();
        _ = shelf.stream.settle(0, false);
    }
    try std.testing.expectEqual(@as(u8, 0), item.need);
    try std.testing.expectEqual(@as(f32, 0.5), item.cover);
    // Frames that do not.
    for (0..texture_stream.patience) |_| shelf.frame(&.{});
    try std.testing.expectEqual(item.last, item.need);
    try std.testing.expect(item.cover < 0.1);
}

test "texture_stream: a spoiled file is said once, and the texture stays as it was" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    const wall = try shelf.add(4, 512, 512);
    const path = try std.fmt.allocPrint(allocator, cooked.folder ++ "/{s}", .{&wall.stream.?.rest.key});
    defer allocator.free(path);
    // A bit of the largest level, which is last.
    const file = try shelf.tmp.dir.openFile(io, path, .{ .mode = .read_write });
    const end = (try file.stat(io)).size;
    try file.writePositionalAll(io, "x", end - 9);
    file.close(io);
    try shelf.frames(&.{.{ wall, 0, 1 }});
    try std.testing.expectEqual(@as(u8, 2), wall.top);
    try expectLevels(wall, 4);
    try std.testing.expectEqual(@as(usize, 1), shelf.stream.again.items.len);
    try std.testing.expectEqualStrings("assets/a.png", shelf.stream.again.items[0].key);
    try std.testing.expectEqual(wall.stream.?.rest.key, shelf.stream.again.items[0].spoiled.?);
    try std.testing.expect(cooked.remove(allocator, io, shelf.root, shelf.stream.again.items[0].spoiled.?));
    try std.testing.expectError(error.FileNotFound, shelf.tmp.dir.access(io, path, .{}));
}

test "texture_stream: another picture's file in the place of its own is not taken for it" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    const wall = try shelf.add(4, 512, 512);
    // As many texels, in levels of other sizes.
    const strip = try shelf.add(5, 1024, 256);
    var folder = try shelf.tmp.dir.openDir(io, cooked.folder, .{});
    defer folder.close(io);
    try folder.copyFile(&strip.stream.?.rest.key, folder, &wall.stream.?.rest.key, io, .{});
    try shelf.frames(&.{ .{ wall, 0, 1 }, .{ strip, 0, 1 } });
    try std.testing.expectEqual(@as(u8, 2), wall.top);
    try expectLevels(wall, 4);
    try std.testing.expectEqual(@as(u8, 0), strip.top);
    try expectLevels(strip, 5);
    try std.testing.expectEqual(@as(usize, 1), shelf.stream.again.items.len);
    try std.testing.expectEqual(wall.stream.?.rest.key, shelf.stream.again.items[0].spoiled.?);
}

test "texture_stream: levels of other sizes than the texture has room for are not put into it" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    const wall = try shelf.add(4, 512, 256);
    for (0..100) |_| {
        shelf.frame(&.{.{ wall, 0, 1 }});
        if (shelf.stream.flying.items.len > 0) break;
    }
    const raise = shelf.stream.flying.items[0];
    // The sums in the file's table let no such levels through: once they were
    // read, the largest is made to lie on its side.
    const loader = shelf.stream.loader.?;
    loader.claim(&raise.node, io);
    const level = &raise.chain.?.slots[0];
    std.mem.swap(u32, &level.width, &level.height);
    raise.node.run = struct {
        fn run(_: *loader_mod.Job, _: std.Io) void {}
    }.run;
    loader.submit(&raise.node);
    try shelf.frames(&.{.{ wall, 0, 1 }});
    try std.testing.expectEqual(@as(u8, 2), wall.top);
    try expectLevels(wall, 4);
    try std.testing.expectEqual(@as(usize, 1), shelf.stream.again.items.len);
}

/// A graphics card that takes nothing that is uploaded to it: with `lost` it is
/// gone, else an error comes with every read.
pub const Refusal = struct {
    lost: bool,
    reads: std.atomic.Value(u32) = .init(0),

    /// Far more than one try at each texture takes. Then it is well again, so
    /// who waits for it for ever fails, and does not hang.
    const patience = 60;

    pub fn begin(self: *Refusal) decode.Reader {
        gpu_errors.resetForTest();
        gpu_errors.test_expects_errors = true;
        if (self.lost) gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_Unknown, "made up by a test");
        return .{ .ctx = self, .rangeFn = range };
    }

    fn range(ctx: ?*anyopaque, with: std.Io, path: []const u8, buffer: []u8, offset: u64) anyerror!usize {
        const self: *Refusal = @ptrCast(@alignCast(ctx.?));
        const before = self.reads.fetchAdd(1, .monotonic);
        if (before == patience) {
            gpu_errors.resetForTest();
        } else if (before < patience and !self.lost) gpu_errors.report("validation", "made up by a test");
        return decode.Reader.disk.rangeFn.?(null, with, path, buffer, offset);
    }
};

test "texture_stream: a picture does not wait for a graphics card that takes nothing, or is gone" {
    for ([_]bool{ true, false }) |lost| {
        var shelf = try Shelf.init(roomy);
        defer shelf.deinit();
        const wall = try shelf.add(1, 512, 512);
        try std.testing.expect(shelf.stream.settle(0, false));
        var refusal = Refusal{ .lost = lost };
        shelf.stream.reader = refusal.begin();
        defer gpu_errors.resetForTest();
        shelf.stream.begin();
        wall.stream.?.ask(0, 1);
        try std.testing.expect(!shelf.stream.settle(0, false));
        try std.testing.expect(shelf.stream.dropped);
        try std.testing.expect(refusal.reads.load(.monotonic) < 10);
        try std.testing.expectEqual(@as(u8, 2), wall.top);
        gpu_errors.resetForTest();
        shelf.stream.reader = .disk;

        // It is well again: the next picture has all of them.
        shelf.stream.begin();
        wall.stream.?.ask(0, 1);
        try std.testing.expect(shelf.stream.settle(0, false));
        try std.testing.expect(!shelf.stream.dropped);
        try std.testing.expectEqual(@as(u8, 0), wall.top);
        try expectLevels(wall, 1);
    }
}

test "texture_stream: a window does not read every frame what the graphics card has no memory for, and has it once there is some" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    const wall = try shelf.add(1, 512, 512);
    var refusal = Refusal{ .lost = false };
    shelf.stream.reader = refusal.begin();
    defer gpu_errors.resetForTest();
    try shelf.frames(&.{.{ wall, 0, 1 }});
    try std.testing.expectEqual(@as(u8, 2), wall.top);
    try std.testing.expect(refusal.reads.load(.monotonic) < 20);

    gpu_errors.resetForTest();
    shelf.stream.reader = .disk;
    // It rests longer each time: some 60 frames by now.
    for (0..200) |_| shelf.frame(&.{.{ wall, 0, 1 }});
    try shelf.frames(&.{.{ wall, 0, 1 }});
    try std.testing.expectEqual(@as(u8, 0), wall.top);
    try expectLevels(wall, 1);
}

/// A disk that waits until it is let go.
const Gate = struct {
    open: std.atomic.Value(bool) = .init(false),
    reads: std.atomic.Value(u32) = .init(0),

    fn reader(self: *Gate) decode.Reader {
        return .{ .ctx = self, .rangeFn = range };
    }

    fn range(ctx: ?*anyopaque, with: std.Io, path: []const u8, buffer: []u8, offset: u64) anyerror!usize {
        const self: *Gate = @ptrCast(@alignCast(ctx.?));
        _ = self.reads.fetchAdd(1, .monotonic);
        while (!self.open.load(.acquire)) std.Io.sleep(with, .fromMilliseconds(1), .awake) catch {};
        return decode.Reader.disk.rangeFn.?(null, with, path, buffer, offset);
    }
};

test "texture_stream: a texture that goes while its levels are on their way, or half uploaded, is no trouble" {
    var gate = Gate{};
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    for (0..6) |picture| _ = try shelf.add(@intCast(picture), 1024, 1024);
    shelf.stream.reader = gate.reader();
    shelf.stream.allowance = .{ .bytes = 1, .nanoseconds = null };
    while (gate.reads.load(.monotonic) < 2) {
        shelf.frame(&.{});
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    // Two are being read, the others wait: one of each goes.
    for ([_]usize{ 5, 0 }) |index| {
        const texture = shelf.held.orderedRemove(index);
        texture.deinit();
        allocator.destroy(texture);
    }
    gate.open.store(true, .release);
    // And one with half of it on the graphics card.
    const half = found: for (0..4000) |_| {
        shelf.frame(&.{});
        for (shelf.held.items, 0..) |texture, index| if (texture.stream.?.raise) |raise| {
            if (raise.target != null and raise.level > 0) break :found index;
        };
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.NeverHalf;
    const texture = shelf.held.orderedRemove(half);
    texture.deinit();
    allocator.destroy(texture);
    shelf.stream.allowance = .{ .nanoseconds = null };
    try shelf.frames(&.{});
    try std.testing.expectEqual(@as(usize, 3), shelf.stream.numbers().textures);
    for (shelf.held.items) |left| try std.testing.expectEqual(@as(u8, 0), left.top);
    // The shelf is taken down with reads under way.
    gate.open.store(false, .release);
    _ = try shelf.add(9, 1024, 1024);
    const before = gate.reads.load(.monotonic);
    while (gate.reads.load(.monotonic) == before) {
        shelf.frame(&.{});
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    gate.open.store(true, .release);
}

test "texture_stream: a picture larger than the graphics card takes starts at the first level that fits" {
    var shelf = try Shelf.init(roomy);
    defer shelf.deinit();
    shelf.stream.most_side = 512;
    const wall = try shelf.add(6, 1024, 256);
    try shelf.frames(&.{.{ wall, -3, 1 }});
    try std.testing.expectEqual(@as(u8, 1), wall.top);
    try expectLevels(wall, 6);
    try std.testing.expect(!shelf.stream.asking);
    try std.testing.expectEqual(Why.card, wall.stream.?.lack().?);
    // And a picture that is no larger than what every texture starts with is no business of the stream's.
    const small = try shelf.add(7, 128, 64);
    try std.testing.expect(small.stream == null and small.top == 0);
}
