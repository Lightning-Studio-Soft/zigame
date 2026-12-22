//! **A video file any PC plays, written by the engine itself**: an AVI of JPEG
//! pictures (Motion JPEG) with the game's sound as plain 16-bit samples
//! (docs/RENDERING.md → "Capture"). It is what a recording becomes on a machine
//! with no ffmpeg: nothing to download, no patented encoder to carry, and
//! Windows' and macOS's own players, VLC and every editor read it. It is a
//! big file: each picture is stored whole. With ffmpeg on `PATH`
//! `ops/capture_ops.zig` turns it into an MP4 and removes it.
//!
//! `Writer` appends pictures and sound as they are made, holding only the index
//! in memory, and writes the header again at the end with the totals. A file
//! is cut at `max_bytes`: its sizes are 32-bit, and some players read them
//! signed.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The most a file grows to, pictures and sound. Under 2^31 with room for the index.
pub const max_bytes: u64 = 1_900_000_000;

pub const Sound = struct { rate: u32 = 48_000, channels: u16 = 2 };

pub const Options = struct {
    width: u32,
    height: u32,
    /// Pictures a second.
    fps: u32,
    /// Null writes no sound track.
    sound: ?Sound = .{},
};

const picture_id = "00dc".*;
const sound_id = "01wb".*;
/// Every index entry: a picture that stands on its own, and so is any sound.
const key_frame: u32 = 0x10;

const Entry = struct { id: [4]u8, offset: u32, size: u32 };

pub const Writer = struct {
    allocator: Allocator,
    io: std.Io,
    file: std.Io.File,
    options: Options,
    /// Where the next byte goes.
    at: u64 = 0,
    /// Where `movi` stands, which the index counts from.
    movi: u64 = 0,
    index: std.ArrayList(Entry) = .empty,
    pictures: u32 = 0,
    sound_bytes: u64 = 0,
    largest_picture: u32 = 0,
    largest_sound: u32 = 0,

    pub const Error = error{OutOfMemory} || std.Io.File.WritePositionalError;

    /// Start a file. `file` stays the caller's, to close after `finish`.
    pub fn init(allocator: Allocator, io: std.Io, file: std.Io.File, options: Options) Error!Writer {
        var self: Writer = .{ .allocator = allocator, .io = io, .file = file, .options = options };
        try self.writeHeader(0);
        return self;
    }

    pub fn deinit(self: *Writer) void {
        self.index.deinit(self.allocator);
        self.* = undefined;
    }

    /// Whether the file has reached `max_bytes`: nothing more goes in.
    pub fn isFull(self: *const Writer) bool {
        return self.at >= max_bytes;
    }

    /// One picture, a whole JPEG file. Dropped when the file is full.
    pub fn picture(self: *Writer, jpeg: []const u8) Error!void {
        if (self.isFull()) return;
        try self.chunk(picture_id, jpeg);
        self.pictures += 1;
        self.largest_picture = @max(self.largest_picture, @as(u32, @intCast(jpeg.len)));
    }

    /// The sound since the last picture: interleaved 16-bit samples.
    pub fn samples(self: *Writer, values: []const i16) Error!void {
        if (self.options.sound == null or values.len == 0 or self.isFull()) return;
        const bytes = std.mem.sliceAsBytes(values);
        if (comptime @import("builtin").cpu.arch.endian() == .big) @compileError("samples are written as they lie in memory");
        try self.chunk(sound_id, bytes);
        self.sound_bytes += bytes.len;
        self.largest_sound = @max(self.largest_sound, @as(u32, @intCast(bytes.len)));
    }

    fn chunk(self: *Writer, id: [4]u8, bytes: []const u8) Error!void {
        try self.index.append(self.allocator, .{ .id = id, .offset = @intCast(self.at - self.movi), .size = @intCast(bytes.len) });
        var head: [8]u8 = undefined;
        head[0..4].* = id;
        std.mem.writeInt(u32, head[4..8], @intCast(bytes.len), .little);
        try self.append(&head);
        try self.append(bytes);
        // Chunks start on even bytes.
        if (bytes.len % 2 == 1) try self.append(&.{0});
    }

    fn append(self: *Writer, bytes: []const u8) Error!void {
        try self.file.writePositionalAll(self.io, bytes, self.at);
        self.at += bytes.len;
    }

    /// The index, then the header with the totals. The file is whole after this.
    pub fn finish(self: *Writer) Error!void {
        const movi_end = self.at;
        const bytes = try self.allocator.alloc(u8, 8 + self.index.items.len * 16);
        defer self.allocator.free(bytes);
        bytes[0..4].* = "idx1".*;
        std.mem.writeInt(u32, bytes[4..8], @intCast(self.index.items.len * 16), .little);
        for (self.index.items, 0..) |entry, position| {
            const row = bytes[8 + position * 16 ..][0..16];
            row[0..4].* = entry.id;
            std.mem.writeInt(u32, row[4..8], key_frame, .little);
            std.mem.writeInt(u32, row[8..12], entry.offset, .little);
            std.mem.writeInt(u32, row[12..16], entry.size, .little);
        }
        try self.append(bytes);
        const total = self.at;
        self.at = 0;
        try self.writeHeader(@intCast(movi_end - self.movi));
        self.at = total;
        // The first four sizes of the file count everything after them.
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, @intCast(total - 8), .little);
        try self.file.writePositionalAll(self.io, &size, 4);
    }

    /// Everything before the first picture, the same length each time.
    fn writeHeader(self: *Writer, movi_size: u32) Error!void {
        var buffer: [512]u8 = undefined;
        var into: std.Io.Writer = .fixed(&buffer);
        self.header(&into, movi_size) catch unreachable; // Sized for it: under 400 bytes.
        const start = self.at;
        try self.append(into.buffered());
        // `movi` is the last four bytes: what its size and the index count from.
        self.movi = start + into.buffered().len - 4;
    }

    fn header(self: *const Writer, out: *std.Io.Writer, movi_size: u32) std.Io.Writer.Error!void {
        const options = self.options;
        const streams: u32 = if (options.sound == null) 1 else 2;
        const video_list: u32 = 4 + (8 + 56) + (8 + 40);
        const sound_list: u32 = 4 + (8 + 56) + (8 + 16);
        const header_list: u32 = 4 + (8 + 56) + (8 + video_list) + if (options.sound == null) 0 else 8 + sound_list;
        const second_bytes: u32 = @truncate(@as(u64, self.largest_picture) * options.fps + self.largest_sound * options.fps);

        try out.writeAll("RIFF");
        try word(out, 0); // Written last, by `finish`.
        try out.writeAll("AVI ");
        try out.writeAll("LIST");
        try word(out, header_list);
        try out.writeAll("hdrl");

        try out.writeAll("avih");
        try word(out, 56);
        try word(out, 1_000_000 / options.fps);
        try word(out, second_bytes);
        try word(out, 0);
        try word(out, 0x10 | 0x100); // It has an index; pictures and sound alternate.
        try word(out, self.pictures);
        try word(out, 0);
        try word(out, streams);
        try word(out, self.largest_picture);
        try word(out, options.width);
        try word(out, options.height);
        for (0..4) |_| try word(out, 0);

        try out.writeAll("LIST");
        try word(out, video_list);
        try out.writeAll("strl");
        try streamHeader(out, .{
            .kind = "vids",
            .codec = "MJPG".*,
            .scale = 1,
            .rate = options.fps,
            .length = self.pictures,
            .largest = self.largest_picture,
            .sample_size = 0,
            .width = options.width,
            .height = options.height,
        });
        try out.writeAll("strf");
        try word(out, 40);
        try word(out, 40);
        try word(out, options.width);
        try word(out, options.height);
        try half(out, 1);
        try half(out, 24);
        try out.writeAll("MJPG");
        try word(out, options.width *% options.height *% 3);
        for (0..4) |_| try word(out, 0);

        if (options.sound) |sound| {
            const frame_bytes: u32 = @as(u32, sound.channels) * 2;
            try out.writeAll("LIST");
            try word(out, sound_list);
            try out.writeAll("strl");
            try streamHeader(out, .{
                .kind = "auds",
                .codec = @splat(0),
                .scale = frame_bytes,
                .rate = sound.rate * frame_bytes,
                .length = @intCast(self.sound_bytes / frame_bytes),
                .largest = self.largest_sound,
                .sample_size = frame_bytes,
                .width = 0,
                .height = 0,
            });
            try out.writeAll("strf");
            try word(out, 16);
            try half(out, 1); // Plain samples.
            try half(out, sound.channels);
            try word(out, sound.rate);
            try word(out, sound.rate * frame_bytes);
            try half(out, @intCast(frame_bytes));
            try half(out, 16);
        }

        try out.writeAll("LIST");
        try word(out, movi_size);
        try out.writeAll("movi");
    }
};

const Stream = struct {
    kind: *const [4]u8,
    codec: [4]u8,
    scale: u32,
    rate: u32,
    length: u32,
    largest: u32,
    sample_size: u32,
    width: u32,
    height: u32,
};

fn streamHeader(out: *std.Io.Writer, stream: Stream) std.Io.Writer.Error!void {
    try out.writeAll("strh");
    try word(out, 56);
    try out.writeAll(stream.kind);
    try out.writeAll(&stream.codec);
    try word(out, 0);
    try word(out, 0); // Priority and language.
    try word(out, 0);
    try word(out, stream.scale);
    try word(out, stream.rate);
    try word(out, 0);
    try word(out, stream.length);
    try word(out, stream.largest);
    try word(out, std.math.maxInt(u32)); // Quality: the codec's own.
    try word(out, stream.sample_size);
    try half(out, 0);
    try half(out, 0);
    try half(out, @truncate(stream.width));
    try half(out, @truncate(stream.height));
}

fn word(out: *std.Io.Writer, value: u32) std.Io.Writer.Error!void {
    try out.writeInt(u32, value, .little);
}

fn half(out: *std.Io.Writer, value: u16) std.Io.Writer.Error!void {
    try out.writeInt(u16, value, .little);
}

test {
    _ = @import("avi_tests.zig");
}
