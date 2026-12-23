//! **`package.json`** — what a package says about itself (docs/PROJECT_FORMAT.md
//! → "Packages"):
//!
//! ```json
//! { "name": "coins", "version": "1.0.0", "description": "Coins that collect themselves, and a score." }
//! ```
//!
//! Three keys, all required, and nothing else is read: a key a later engine
//! understands (dependencies, say) is ignored rather than refused, so an older
//! engine keeps opening a newer package. The name is also the package's folder
//! (`packages/<name>/`), which is why its alphabet is so small: it has to be a
//! path segment on every file system, a word in a script path and a JSON key.
//! Pure: no I/O.
const std = @import("std");
const metadata_settings = @import("../project/metadata_settings.zig");
const formats = @import("../project/formats.zig");
const newer_file = @import("../project/newer_file.zig");

/// The file a package's root holds.
pub const file_name = "package.json";
/// Largest `package.json` read.
pub const max_bytes: usize = 64 * 1024;
/// Longest package name. A script path is `packages/<name>/scripts/<file>.lua`
/// and a `Script.path` holds 127 bytes, so a name this long still leaves room.
pub const max_name_len: usize = 48;
/// Longest description.
pub const max_description_len: usize = 200;

/// What a package is, as its `package.json` says.
pub const Info = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
};

/// Why a `package.json` was refused.
pub const Problem = enum {
    not_json,
    not_an_object,
    /// Its number is above the one this zigame writes, or is none.
    unknown_format,
    missing_name,
    invalid_name,
    missing_version,
    invalid_version,
    missing_description,
    invalid_description,

    /// The problem in the words `check` and the doors print.
    pub fn words(self: Problem) []const u8 {
        return switch (self) {
            .not_json => "package.json is not valid JSON",
            .not_an_object => "package.json must be one JSON object: {\"name\", \"version\", \"description\"}",
            .unknown_format => "package.json does not say a number zigame gives such a file",
            .missing_name => "package.json has no \"name\"",
            .invalid_name => "package.json's \"name\" must be 1-48 lower-case letters, digits, '-' or '_', starting with a letter or a digit",
            .missing_version => "package.json has no \"version\"",
            .invalid_version => "package.json's \"version\" must be dotted numbers like 1.2.0 (a -beta.1 or +build suffix is allowed)",
            .missing_description => "package.json has no \"description\"",
            .invalid_description => "package.json's \"description\" must be one line of at most 200 bytes of UTF-8 text",
        };
    }
};

/// Room for what `whyNot` says.
pub const max_words = newer_file.max_words + 32;

/// What is wrong with the `bytes` that `parse` refused for `problem`, in words.
pub fn whyNot(problem: Problem, allocator: std.mem.Allocator, bytes: []const u8, buffer: *[max_words]u8) []const u8 {
    var words: [newer_file.max_words]u8 = undefined;
    const newer = newer_file.inText(allocator, .package, bytes, &words) orelse return problem.words();
    return std.fmt.bufPrint(buffer, "{s}: {s}", .{ file_name, newer }) catch problem.words();
}

/// A parsed `package.json`: `info`'s strings live in `arena`.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    info: Info,

    /// Free `info`'s strings.
    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// What `parse` found: the file read, or why it is refused.
pub const ParseResult = union(enum) {
    ok: Parsed,
    refused: Problem,
};

/// Read `bytes` as a `package.json`. Never fails but for memory: a file that
/// is not one is `.refused` with the reason.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!ParseResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            arena.deinit();
            return .{ .refused = .not_json };
        },
    };
    const document = formats.today(scratch, .package, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NewerFile, error.NoNumber => {
            arena.deinit();
            return .{ .refused = .unknown_format };
        },
    };
    const problem_or_info = infoOf(document);
    switch (problem_or_info) {
        .refused => |problem| {
            arena.deinit();
            return .{ .refused = problem };
        },
        .ok => |info| return .{ .ok = .{ .arena = arena, .info = info } },
    }
}

const InfoResult = union(enum) { ok: Info, refused: Problem };

fn infoOf(value: std.json.Value) InfoResult {
    if (value != .object) return .{ .refused = .not_an_object };
    const object = value.object;
    const name = switch (object.get("name") orelse return .{ .refused = .missing_name }) {
        .string => |text| text,
        else => return .{ .refused = .invalid_name },
    };
    if (!validName(name)) return .{ .refused = .invalid_name };
    const version = switch (object.get("version") orelse return .{ .refused = .missing_version }) {
        .string => |text| text,
        else => return .{ .refused = .invalid_version },
    };
    if (version.len == 0 or !metadata_settings.validVersion(version)) return .{ .refused = .invalid_version };
    const description = switch (object.get("description") orelse return .{ .refused = .missing_description }) {
        .string => |text| text,
        else => return .{ .refused = .invalid_description },
    };
    if (!validDescription(description)) return .{ .refused = .invalid_description };
    return .{ .ok = .{ .name = name, .version = version, .description = description } };
}

/// Whether `name` may name a package (and so its folder): 1–48 bytes of
/// `a-z`, `0-9`, `-` and `_`, starting with a letter or a digit. Lower case
/// only, so two packages can never differ by case alone on a file system that
/// ignores it.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    if (!std.ascii.isLower(name[0]) and !std.ascii.isDigit(name[0])) return false;
    for (name) |byte| {
        const allowed = std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '_';
        if (!allowed) return false;
    }
    return true;
}

/// One line of UTF-8, no control characters, at most `max_description_len`.
pub fn validDescription(text: []const u8) bool {
    if (text.len > max_description_len or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 32 or byte == 127) return false;
    return true;
}

/// A `package.json` for `info`, the way `zigame` writes one (the embedded
/// packages are checked against this shape). Caller frees.
pub fn render(allocator: std.mem.Allocator, info: Info) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(info, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return formats.stamp(allocator, .package, try out.toOwnedSlice());
}

test {
    _ = @import("package_json_tests.zig");
}
