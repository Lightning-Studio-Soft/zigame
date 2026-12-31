//! One exclusive PNG in a folder chosen by the host. Never interpret a
//! project title as a path or follow a link placed in the output folder.
const std = @import("std");
const Dir = std.Io.Dir;
const package_name = @import("../package/name.zig");
const png = @import("../image/png.zig");

test {
    _ = @import("photo_file_tests.zig");
}

/// Scratch runs start at the project root. A window starts at the OS's
/// Pictures folder, which must already exist (it may be on another disk).
pub const Location = struct {
    base: []const u8,
    game: ?[]const u8 = null,

    /// Open each child relative to the directory we just checked.
    pub fn open(self: Location, io: std.Io) !Dir {
        var parent = try Dir.openDirAbsolute(io, self.base, .{});
        defer parent.close(io);
        if (self.game) |name| return child(parent, io, name);
        var cache = try child(parent, io, ".zigame");
        defer cache.close(io);
        var out = try child(cache, io, "test-out");
        defer out.close(io);
        return child(out, io, "photos");
    }
};

fn child(parent: Dir, io: std.Io, name: []const u8) !Dir {
    parent.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    if (!allowsOpen((try parent.statFile(io, name, .{ .follow_symlinks = false })).kind))
        return error.UnsafePhotoFolder;
    return parent.openDir(io, name, .{ .follow_symlinks = false });
}

/// Whether to try opening a directory without following links.
pub fn allowsOpen(kind: std.Io.File.Kind) bool {
    // A synced Windows folder can carry a reparse tag that is not a
    // link. openDir still has to confirm it is a directory.
    return kind == .directory or kind == .unknown;
}

/// Preserve display names, including accents and spaces. For names that
/// can't be one folder on all three platforms use the packaging rule.
pub fn gameFolder(buffer: *[package_name.max_len]u8, title: []const u8) []const u8 {
    const name = std.mem.trim(u8, title, " .");
    if (name.len > 0 and name.len <= 200 and !package_name.isReserved(std.mem.sliceTo(name, '.'))) {
        for (name) |byte| {
            if (byte < 32 or std.mem.indexOfScalar(u8, "<>:\"/\\|?*", byte) != null) break;
        } else return name;
    }
    const safe = package_name.sanitize(buffer, name);
    if (safe.len == 0 or package_name.isReserved(safe)) return "Game";
    return safe;
}

/// The only file name the script ever sees is a leaf.
pub const Name = [40]u8;

/// Encode, reserve a new name and close it before reporting success.
pub fn write(io: std.Io, location: Location, width: u32, height: u32, pixels: []const u8, seconds: u64, buffer: *Name) ![]const u8 {
    var folder = try location.open(io);
    defer folder.close(io);
    const allocator = std.heap.page_allocator;
    const encoded = try png.encodeRgba(allocator, width, height, pixels);
    defer allocator.free(encoded);
    const date = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year = date.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = date.getDaySeconds();
    for (1..10000) |number| {
        const name = try std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}{d:0>2}{d:0>2}-{d:0>3}.png", .{
            year.year,             month.month.numeric(),    month.day_index + 1,
            day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
            number,
        });
        const file = folder.createFile(io, name, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        errdefer folder.deleteFile(io, name) catch {};
        defer file.close(io);
        try file.writeStreamingAll(io, encoded);
        try file.sync(io);
        return name;
    }
    return error.NoFreePhotoName;
}

/// A short reason without the path to the player's home.
pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.CardRefused => "The graphics card refused the photo, its memory may be full",
        error.NoSpaceLeft, error.DiskQuota => "The disk is full",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "Cannot write to the photo folder",
        error.FileNotFound, error.NotDir => "The Pictures folder is missing",
        error.UnsafePhotoFolder, error.SymLinkLoop => "The photo folder is a link or a file",
        // One sentence for all: which of them a script meets goes by the program that plays
        // the game, and two processes of one test run have to say the same.
        error.NoRenderer, error.NoGpuAdapter, error.FailedToCreateInstance, error.FailedToGetDevice => "There is nothing here to take the photo with: no graphics card, or a program that draws nothing",
        else => @errorName(err),
    };
}
