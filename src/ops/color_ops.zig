//! **Which colours of a picture look alike to somebody** (docs/CONTROLS.md →
//! "Colours"): the `check_colorblind` op. It looks at a picture that is there, a
//! screenshot or any other in the project, and can write it as somebody sees
//! it who lacks one kind of cone. What is alike is `runtime/color_pairs.zig`'s.
//!
//! It changes nothing of the project and reads no world, so a turn that may
//! only look can ask it.
const std = @import("std");
const api = @import("api.zig");
const color_pairs = @import("../runtime/color_pairs.zig");
const color_vision = @import("../runtime/color_vision.zig");
const ops_mod = @import("ops.zig");
const picture = @import("../image/picture.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Refused = error{ Refused, OutOfMemory };

/// The largest file that is looked at.
const max_bytes = 256 * 1024 * 1024;
/// The most pairs told for one kind of eyes: the plainest say what to change.
const max_pairs = 4;

pub fn opCheckColorblind(ctx: *anyopaque, allocator: Allocator, request: api.ColorblindRequest) api.Error!api.ColorblindReport {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const arena_state = try api.newArena(allocator);
    errdefer api.freeArena(arena_state);
    var look: Look = .{ .self = self, .arena = arena_state.allocator(), .request = &request, .answer = .{ .arena = arena_state } };
    look.run() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => {},
    };
    return look.answer;
}

const Look = struct {
    self: *Session,
    arena: Allocator,
    request: *const api.ColorblindRequest,
    answer: api.ColorblindReport,

    fn refuse(self: *Look, comptime what: []const u8, detail: anytype) Refused {
        self.answer.refused = try std.fmt.allocPrint(self.arena, what, detail);
        return error.Refused;
    }

    fn run(self: *Look) Refused!void {
        const name = self.request.picture;
        if (name.len == 0) return self.refuse("name a picture in the project (screenshot makes one)", .{});
        const project = &self.self.project;
        // Its own memory: a large picture is not kept for the answer's life.
        const allocator = self.self.allocator;
        const bytes = project.readFile(allocator, name, max_bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => self.refuse("{s} is not in the project (screenshot makes a picture)", .{name}),
            error.PathEscapesProject => self.refuse("{s} is outside the project", .{name}),
            else => self.refuse("{s} is not read ({s})", .{ name, @errorName(err) }),
        };
        defer allocator.free(bytes);
        var image = picture.decode(allocator, bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => |other| self.refuse("{s} is {s}", .{ name, picture.explain(bytes, other) }),
        };
        defer image.deinit(allocator);
        const areas = try color_pairs.areasOf(allocator, image.rgba, image.width, image.height);
        var pairs: std.ArrayList(api.ColorPair) = .empty;
        for (std.enums.values(color_vision.Kind)) |kind| {
            var room: [max_pairs]api.ColorPair = undefined;
            try pairs.appendSlice(self.arena, color_pairs.pairsOf(areas.slice(), kind, &room));
        }
        self.answer.width = image.width;
        self.answer.height = image.height;
        self.answer.colors = areas.count;
        self.answer.alike = pairs.items;
        if (self.request.seen_by) |kind| try self.write(kind, &image);
    }

    /// The picture as they see it.
    fn write(self: *Look, kind: color_vision.Kind, image: *picture.Image) Refused!void {
        const out = if (self.request.out.len != 0) self.request.out else try std.fmt.allocPrint(self.arena, ".zigame/screenshots/{s}.{t}{s}.png", .{
            std.fs.path.stem(self.request.picture), kind, if (self.request.helped) ".helped" else "",
        });
        if (!std.ascii.endsWithIgnoreCase(out, ".png")) return self.refuse("the picture it writes ends in .png, not {s}", .{std.fs.path.basename(out)});
        const project = &self.self.project;
        const path = project.resolveForWrite(self.arena, out) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.refuse("{s} is no place in the project to write to", .{out}),
        };
        const looked_at = project.resolve(self.arena, self.request.picture) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.refuse("{s} is outside the project", .{self.request.picture}),
        };
        if (std.mem.eql(u8, path, looked_at)) return self.refuse("{s} is the picture it looks at: what it writes needs a name of its own", .{out});
        if (self.request.helped) {
            const helping = color_vision.correction(switch (kind) {
                inline else => |known| @field(color_vision.Mode, @tagName(known)),
            }, 1);
            color_vision.throughPicture(&helping, image.rgba);
        }
        const seen = color_vision.seenBy(kind);
        color_vision.throughPicture(&seen, image.rgba);
        const encoded = png.encodeRgba(self.self.allocator, image.width, image.height, image.rgba) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.refuse("the picture was not made ({s})", .{@errorName(err)}),
        };
        defer self.self.allocator.free(encoded);
        project.writeFile(path, encoded) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.refuse("{s} was not written ({s})", .{ out, @errorName(err) }),
        };
        self.answer.written = path;
    }
};

test {
    _ = @import("color_ops_tests.zig");
}
