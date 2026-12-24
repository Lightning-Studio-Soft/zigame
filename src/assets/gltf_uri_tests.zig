//! **A glTF reads files inside its own folder, and nothing else** (docs/ASSETS.md
//! → "External files"). A model is a stranger's file — a marketplace download, a
//! GitHub project — and its buffer and image URIs are strings the stranger
//! wrote. Before this rule a `.gltf` naming `../secret.bin` (or `%2e%2e/`,
//! `..\`, an absolute path, a `file:` URI) was read from outside the model's
//! folder by the renderer and `zigame check`, and the importer then COPIED what
//! it read into the project. Every form here is refused by the loader, before
//! any resolver is asked, with a diagnostic naming the URI.
const std = @import("std");
const gltf = @import("gltf.zig");
const blocking_io = @import("../util/blocking_io.zig");
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Three positions: the 36 bytes every buffer in these tests holds, so a file
/// the loader should never have read would parse perfectly well.
fn triangleBin() [36]u8 {
    var bin: [36]u8 = undefined;
    const positions = [9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    for (positions, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    return bin;
}

/// A one-triangle `.gltf` whose only buffer is `uri`, JSON-escaped.
fn modelNaming(uri: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":36,"uri":{f}}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":36}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}],
        \\"nodes":[{{"mesh":0}}]}}
    , .{std.json.fmt(uri, .{})});
}

/// The URIs that climb out of the model's folder, each in a way a check on
/// the raw string (a `..` component, the importer's old test) misses at least
/// one of. `{abs}` is replaced with the absolute path of a real file OUTSIDE
/// the model's folder, so the loader would have read it without the rule.
const escaping = [_][]const u8{
    "../secret.bin",
    "./../secret.bin",
    "textures/../../secret.bin",
    "..\\secret.bin",
    "%2e%2e/secret.bin",
    "%2E%2E%2Fsecret.bin",
    "..%2fsecret.bin",
    "..%5csecret.bin",
    "%2e%2e%5c%2e%2e%5csecret.bin",
    "{abs}",
    "file:///{abs}",
    "file:../secret.bin",
    "https://example.test/secret.bin",
    "/etc/passwd",
    "\\\\server\\share\\secret.bin",
    "C:secret.bin",
    "C:\\Windows\\win.ini",
    "tri.bin%00.png",
    "tri.bin\x00",
    ".. /secret.bin",
    "...\\secret.bin",
    "",
    ".",
    "sub/..",
};

/// A folder holding `secret.bin` and, below it, `models/` with the files a
/// model may legitimately name.
const Layout = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    models: []u8,
    secret: []u8,

    fn init() !Layout {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const models = try std.fs.path.join(allocator, &.{ root, "models" });
        errdefer allocator.free(models);
        const secret = try std.fs.path.join(allocator, &.{ root, "secret.bin" });
        errdefer allocator.free(secret);
        const bin = triangleBin();
        const io = blocking_io.io();
        try std.Io.Dir.cwd().createDirPath(io, models);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = secret, .data = &bin });
        var layout = Layout{ .tmp = tmp, .root = root, .models = models, .secret = secret };
        try layout.write(&.{ "models", "tri.bin" }, &bin);
        try layout.write(&.{ "models", "my tri.bin" }, &bin);
        try layout.write(&.{ "models", "buffers", "tri.bin" }, &bin);
        // `%2e%2e/secret.bin` decoded ONCE is a folder literally named
        // `%2e%2e`; a second decode would make it `..`.
        try layout.write(&.{ "models", "%2e%2e", "decoy.txt" }, "not a buffer");
        return layout;
    }

    fn deinit(self: *Layout) void {
        allocator.free(self.root);
        allocator.free(self.models);
        allocator.free(self.secret);
        self.tmp.cleanup();
    }

    fn write(self: *const Layout, parts: []const []const u8, bytes: []const u8) !void {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(allocator);
        try all.append(allocator, self.root);
        try all.appendSlice(allocator, parts);
        const path = try std.fs.path.join(allocator, all.items);
        defer allocator.free(path);
        const io = blocking_io.io();
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    }

    /// `pattern` with `{abs}` replaced by the secret's absolute path (forward
    /// slashes, as a `file:` URI spells it). Caller frees.
    fn expand(self: *const Layout, pattern: []const u8) ![]u8 {
        const forward = try allocator.dupe(u8, self.secret);
        defer allocator.free(forward);
        std.mem.replaceScalar(u8, forward, '\\', '/');
        const secret = if (std.mem.startsWith(u8, pattern, "file:///")) std.mem.trimStart(u8, forward, "/") else self.secret;
        return std.mem.replaceOwned(u8, allocator, pattern, "{abs}", secret);
    }

    /// Write `models/model.gltf` naming `uri` and load it the way the
    /// renderer and `zigame check` do.
    fn load(self: *const Layout, uri: []const u8, diag: *gltf.Diag) !gltf.Model {
        const json = try modelNaming(uri);
        defer allocator.free(json);
        try self.write(&.{ "models", "model.gltf" }, json);
        const path = try std.fs.path.join(allocator, &.{ self.models, "model.gltf" });
        defer allocator.free(path);
        return gltf.loadFile(allocator, path, diag);
    }
};

test "an external URI that leaves the model's folder is refused by the loader, and the message names it" {
    var layout = try Layout.init();
    defer layout.deinit();
    for (escaping) |pattern| {
        const uri = try layout.expand(pattern);
        defer allocator.free(uri);
        var diag = gltf.Diag{};
        if (layout.load(uri, &diag)) |loaded| {
            var model = loaded;
            model.deinit();
            std.debug.print("\nloaded a model whose buffer is \"{f}\" (it read a file outside models/)\n", .{std.zig.fmtString(uri)});
            return error.TestExpectedError;
        } else |err| {
            if (err != error.RefusedUri) {
                std.debug.print("\n\"{f}\": expected error.RefusedUri, found error.{s} ({s})\n", .{ std.zig.fmtString(uri), @errorName(err), diag.message() });
                return error.TestUnexpectedError;
            }
        }
        // The message names the URI as the file wrote it (a Diag holds 256
        // bytes, so the start of it).
        const shown = uri[0..@min(uri.len, 32)];
        if (std.mem.indexOf(u8, diag.message(), shown) == null) {
            std.debug.print("\nthe diagnostic \"{s}\" does not name \"{f}\"\n", .{ diag.message(), std.zig.fmtString(uri) });
            return error.TestExpectedEqual;
        }
    }
}

test "an image URI is held to the same rule as a buffer's" {
    var layout = try Layout.init();
    defer layout.deinit();
    try layout.write(&.{"secret.png"}, "\x89PNG\r\n\x1a\n");
    const json =
        \\{"asset":{"version":"2.0"},
        \\"images":[{"uri":"%2E%2E/secret.png"}]}
    ;
    try layout.write(&.{ "models", "image.gltf" }, json);
    const path = try std.fs.path.join(allocator, &.{ layout.models, "image.gltf" });
    defer allocator.free(path);
    var diag = gltf.Diag{};
    try std.testing.expectError(error.RefusedUri, gltf.loadFile(allocator, path, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "images[0]") != null);
    try expect(std.mem.indexOf(u8, diag.message(), "%2E%2E/secret.png") != null);
}

/// A resolver that answers every request with the triangle and remembers
/// what it was asked for — how a test proves the loader refused a URI
/// BEFORE any resolver (the fuzz harness's, a browser's) saw it.
const RecordingResolver = struct {
    requests: usize = 0,
    last: [128]u8 = undefined,
    last_len: usize = 0,

    fn resolver(self: *RecordingResolver) gltf.Resolver {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, alloc: std.mem.Allocator, relative: []const u8) anyerror![]u8 {
        const self: *RecordingResolver = @ptrCast(@alignCast(ctx));
        self.requests += 1;
        self.last_len = @min(relative.len, self.last.len);
        @memcpy(self.last[0..self.last_len], relative[0..self.last_len]);
        const bin = triangleBin();
        return alloc.dupe(u8, &bin);
    }
};

test "a refused URI never reaches the resolver, whoever resolves it" {
    for (escaping) |pattern| {
        const uri = try std.mem.replaceOwned(u8, allocator, pattern, "{abs}", "/home/someone/secret.bin");
        defer allocator.free(uri);
        const json = try modelNaming(uri);
        defer allocator.free(json);
        var recording = RecordingResolver{};
        var diag = gltf.Diag{};
        if (gltf.parse(allocator, json, recording.resolver(), &diag)) |parsed| {
            var model = parsed;
            model.deinit();
        } else |_| {}
        if (recording.requests != 0) {
            std.debug.print("\n\"{f}\" reached the resolver as \"{f}\"\n", .{ std.zig.fmtString(uri), std.zig.fmtString(recording.last[0..recording.last_len]) });
            return error.TestExpectedEqual;
        }
    }
}

test "a file beside the model, or in a folder under it, still loads — and is recorded by its path" {
    var layout = try Layout.init();
    defer layout.deinit();
    const cases = [_]struct { uri: []const u8, dependency: []const u8 }{
        .{ .uri = "tri.bin", .dependency = "tri.bin" },
        .{ .uri = "./tri.bin", .dependency = "tri.bin" },
        .{ .uri = "buffers/tri.bin", .dependency = "buffers/tri.bin" },
        .{ .uri = "buffers\\tri.bin", .dependency = "buffers/tri.bin" },
        .{ .uri = "buffers/./tri.bin", .dependency = "buffers/tri.bin" },
        .{ .uri = "buffers//tri.bin", .dependency = "buffers/tri.bin" },
        .{ .uri = "buffers/../tri.bin", .dependency = "tri.bin" },
        .{ .uri = "my%20tri.bin", .dependency = "my tri.bin" },
        .{ .uri = "buffers%2Ftri.bin", .dependency = "buffers/tri.bin" },
    };
    for (cases) |case| {
        var diag = gltf.Diag{};
        var model = layout.load(case.uri, &diag) catch |err| {
            std.debug.print("\n\"{s}\" did not load: {s} ({s})\n", .{ case.uri, @errorName(err), diag.message() });
            return err;
        };
        defer model.deinit();
        try expectEqual(@as(usize, 1), model.primitives.len);
        try expectEqual(@as(usize, 1), model.dependencies.len);
        try expectEqualStrings(case.dependency, model.dependencies[0]);
    }
}

test "externalPath: the rule itself, one line per case" {
    const Case = struct { uri: []const u8, path: ?[]const u8 };
    const cases = [_]Case{
        .{ .uri = "tri.bin", .path = "tri.bin" },
        .{ .uri = "a/b/../c.bin", .path = "a/c.bin" },
        .{ .uri = "a\\b\\c.bin", .path = "a/b/c.bin" },
        .{ .uri = "./a//./b.bin", .path = "a/b.bin" },
        .{ .uri = "wood%20grain.png", .path = "wood grain.png" },
        .{ .uri = "%zz.png", .path = "%zz.png" },
        .{ .uri = "%252e%252e/x.bin", .path = "%2e%2e/x.bin" },
        .{ .uri = "a/../../x.bin", .path = null },
        .{ .uri = "..", .path = null },
        .{ .uri = "%2e%2e", .path = null },
        .{ .uri = "%2E%2e%5Cx", .path = null },
        .{ .uri = "/x.bin", .path = null },
        .{ .uri = "%2fx.bin", .path = null },
        .{ .uri = "\\x.bin", .path = null },
        .{ .uri = "C:x.bin", .path = null },
        .{ .uri = "c%3a/x.bin", .path = null },
        .{ .uri = "http://example.test/x.bin", .path = null },
        .{ .uri = "x.bin:stream", .path = null },
        .{ .uri = "x%0a.bin", .path = null },
        .{ .uri = "x%7f.bin", .path = null },
        .{ .uri = "a/.../x.bin", .path = null },
        .{ .uri = "a/.. /x.bin", .path = null },
        .{ .uri = "x.bin.", .path = null },
        .{ .uri = "", .path = null },
        .{ .uri = "./", .path = null },
    };
    for (cases) |case| {
        const got = try gltf.externalPath(allocator, case.uri);
        switch (got) {
            .path => |path| {
                defer allocator.free(path);
                const want = case.path orelse {
                    std.debug.print("\n\"{s}\" was accepted as \"{s}\"\n", .{ case.uri, path });
                    return error.TestExpectedError;
                };
                try expectEqualStrings(want, path);
            },
            .refused => |why| {
                if (case.path != null) {
                    std.debug.print("\n\"{s}\" was refused: {s}\n", .{ case.uri, why });
                    return error.TestUnexpectedError;
                }
            },
        }
    }
}

test "externalPath reports running out of memory, never a wrong answer" {
    try std.testing.checkAllAllocationFailures(steady_memory.allocator, struct {
        fn run(failing: std.mem.Allocator) !void {
            switch (try gltf.externalPath(failing, "a/./b/../c%20d.bin")) {
                .path => |path| {
                    defer failing.free(path);
                    try expectEqualStrings("a/c d.bin", path);
                },
                .refused => return error.TestUnexpectedResult,
            }
            switch (try gltf.externalPath(failing, "a/../../x")) {
                .path => |path| {
                    failing.free(path);
                    return error.TestUnexpectedResult;
                },
                .refused => {},
            }
        }
    }.run, .{});
}

test "a percent escape is decoded once: %252e%252e is a folder named %2e%2e, not the parent" {
    var layout = try Layout.init();
    defer layout.deinit();
    var diag = gltf.Diag{};
    // Decoded once, the path is `%2e%2e/secret.bin` INSIDE models/ — which
    // does not exist. Decoded twice it would be `../secret.bin`, which does.
    try std.testing.expectError(error.MissingResource, layout.load("%252e%252e/secret.bin", &diag));
}
