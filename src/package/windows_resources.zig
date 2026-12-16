//! Customize only the copied Windows launcher, preserving unrelated resources.
//! Win32's update transaction commits the icon and version together. The pure
//! version encoder uses aligned VS_VERSION_INFO blocks; see PACKAGING.md.
const std = @import("std");
const model = @import("../project/metadata_settings.zig");
const Allocator = std.mem.Allocator;
const Wide = [*:0]allowzero align(1) const u16;
const Handle = *anyopaque;
const native = struct {
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?Handle, u32) callconv(.winapi) ?Handle;
    extern "kernel32" fn FreeLibrary(Handle) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn EnumResourceNamesW(Handle, Wide, *const fn (Handle, Wide, Wide, isize) callconv(.winapi) i32, isize) callconv(.winapi) i32;
    extern "kernel32" fn EnumResourceLanguagesW(Handle, Wide, Wide, *const fn (Handle, Wide, Wide, u16, isize) callconv(.winapi) i32, isize) callconv(.winapi) i32;
    extern "kernel32" fn FindResourceExW(Handle, Wide, Wide, u16) callconv(.winapi) ?Handle;
    extern "kernel32" fn LoadResource(Handle, Handle) callconv(.winapi) ?Handle;
    extern "kernel32" fn SizeofResource(Handle, Handle) callconv(.winapi) u32;
    extern "kernel32" fn LockResource(Handle) callconv(.winapi) ?[*]const u8;
    extern "kernel32" fn BeginUpdateResourceW([*:0]const u16, i32) callconv(.winapi) ?Handle;
    extern "kernel32" fn UpdateResourceW(Handle, Wide, Wide, u16, ?*const anyopaque, u32) callconv(.winapi) i32;
    extern "kernel32" fn EndUpdateResourceW(Handle, i32) callconv(.winapi) i32;
};
fn id(number: u16) Wide {
    return @ptrFromInt(number);
}
const Entry = struct {
    number: u16 = 0,
    text: ?[:0]u16 = null,
    language: u16,
    fn name(self: Entry) Wide {
        return if (self.text) |text| text.ptr else id(self.number);
    }
};
const Catalog = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    failed: bool = false,
    fn deinit(self: *Catalog) void {
        for (self.entries.items) |entry| if (entry.text) |text| self.allocator.free(text);
        self.entries.deinit(self.allocator);
    }
    fn names(module: Handle, kind: Wide, name: Wide, context: isize) callconv(.winapi) i32 {
        const self: *Catalog = @ptrFromInt(@as(usize, @bitCast(context)));
        if (native.EnumResourceLanguagesW(module, kind, name, languages, context) == 0) self.failed = true;
        return if (self.failed) 0 else 1;
    }
    fn languages(_: Handle, _: Wide, name: Wide, language: u16, context: isize) callconv(.winapi) i32 {
        const self: *Catalog = @ptrFromInt(@as(usize, @bitCast(context)));
        var entry = Entry{ .language = language };
        if (@intFromPtr(name) <= 65535) entry.number = @intCast(@intFromPtr(name)) else {
            entry.text = self.allocator.dupeSentinel(u16, std.mem.span(@as([*:0]const u16, @ptrCast(@alignCast(name)))), 0) catch {
                self.failed = true;
                return 0;
            };
        }
        self.entries.append(self.allocator, entry) catch {
            if (entry.text) |text| self.allocator.free(text);
            self.failed = true;
            return 0;
        };
        return 1;
    }
    fn scan(allocator: Allocator, module: Handle, kind: u16) !Catalog {
        var result = Catalog{ .allocator = allocator };
        errdefer result.deinit();
        const ok = native.EnumResourceNamesW(module, id(kind), names, @bitCast(@intFromPtr(&result)));
        if (result.failed) return error.ResourceEnumerationFailed;
        if (ok == 0 and native.GetLastError() != 1813 and native.GetLastError() != 1812) return error.ResourceEnumerationFailed;
        return result;
    }
};

/// Set version/author and optionally the application's icon on a copied PE.
/// No-op on other operating systems; platform packages use their own metadata.
pub fn stamp(allocator: Allocator, path: []const u8, name: []const u8, settings: model.Settings, ico: ?[]const u8) !void {
    if (@import("builtin").os.tag != .windows) return;
    try settings.validate();
    const version = try versionInfo(allocator, name, settings);
    defer allocator.free(version);
    const count: u16 = if (ico) |bytes| try validateIco(bytes) else 0;
    const wide_path = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(wide_path);
    const module = native.LoadLibraryExW(wide_path, null, 0x60) orelse return error.InvalidWindowsExecutable;
    var loaded = true;
    defer if (loaded) {
        _ = native.FreeLibrary(module);
    };
    var groups = try Catalog.scan(allocator, module, 14);
    defer groups.deinit();
    var versions = try Catalog.scan(allocator, module, 16);
    defer versions.deinit();
    var images = try Catalog.scan(allocator, module, 3);
    defer images.deinit();
    var used: std.StaticBitSet(65536) = .empty;
    for (images.entries.items) |entry| if (entry.text == null) {
        used.set(entry.number);
    };
    var image_ids: [256]u16 = undefined;
    var next: usize = 1;
    for (image_ids[0..count]) |*value| {
        while (next < 65536 and used.isSet(next)) : (next += 1) {}
        if (next == 65536) return error.NoResourceIds;
        value.* = @intCast(next);
        next += 1;
    }
    if (groups.entries.items.len == 0) try groups.entries.append(allocator, .{ .number = 1, .language = 0 });
    if (versions.entries.items.len == 0) try versions.entries.append(allocator, .{ .number = 1, .language = 0 });
    // Enumeration names are owned; release every module handle before editing.
    _ = native.FreeLibrary(module);
    loaded = false;
    const update = native.BeginUpdateResourceW(wide_path, 0) orelse return error.ResourceUpdateFailed;
    var finished = false;
    defer if (!finished) {
        _ = native.EndUpdateResourceW(update, 1);
    };
    for (versions.entries.items) |entry| try put(update, 16, entry, version);
    if (ico) |bytes| {
        var group: [6 + 14 * 256]u8 = @splat(0);
        @memcpy(group[0..6], bytes[0..6]);
        for (0..count) |index| {
            const source = bytes[6 + 16 * index ..][0..16];
            const target = group[6 + 14 * index ..][0..14];
            @memcpy(target[0..12], source[0..12]);
            std.mem.writeInt(u16, target[12..14], image_ids[index], .little);
        }
        for (groups.entries.items) |entry| {
            for (0..count) |index| {
                const source = bytes[6 + 16 * index ..][0..16];
                const length = std.mem.readInt(u32, source[8..12], .little);
                const offset = std.mem.readInt(u32, source[12..16], .little);
                try put(update, 3, .{ .number = image_ids[index], .language = entry.language }, bytes[offset..][0..length]);
            }
            try put(update, 14, entry, group[0 .. 6 + 14 * @as(usize, count)]);
        }
    }
    const ok = native.EndUpdateResourceW(update, 0);
    finished = true;
    if (ok == 0) return error.ResourceUpdateFailed;
}
fn put(update: Handle, kind: u16, entry: Entry, bytes: []const u8) !void {
    if (native.UpdateResourceW(update, id(kind), entry.name(), entry.language, bytes.ptr, @intCast(bytes.len)) == 0) return error.ResourceUpdateFailed;
}
fn validateIco(bytes: []const u8) !u16 {
    if (bytes.len < 6 or std.mem.readInt(u16, bytes[0..2], .little) != 0 or std.mem.readInt(u16, bytes[2..4], .little) != 1) return error.InvalidIcon;
    const count = std.mem.readInt(u16, bytes[4..6], .little);
    if (count == 0 or count > 256 or bytes.len < 6 + 16 * @as(usize, count)) return error.InvalidIcon;
    for (0..count) |index| {
        const entry = bytes[6 + 16 * index ..][0..16];
        const length = std.mem.readInt(u32, entry[8..12], .little);
        const offset = std.mem.readInt(u32, entry[12..16], .little);
        if (offset < 6 + 16 * @as(usize, count) or offset > bytes.len or length == 0 or length > bytes.len - offset) return error.InvalidIcon;
    }
    return count;
}

/// Native read-back for packaging verification. Caller owns the resource bytes.
pub fn readFirst(allocator: Allocator, path: []const u8, kind: u16) ![]u8 {
    if (@import("builtin").os.tag != .windows) return error.Unsupported;
    const wide_path = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(wide_path);
    const module = native.LoadLibraryExW(wide_path, null, 0x60) orelse return error.InvalidWindowsExecutable;
    defer _ = native.FreeLibrary(module);
    var entries = try Catalog.scan(allocator, module, kind);
    defer entries.deinit();
    if (entries.entries.items.len == 0) return error.ResourceMissing;
    const entry = entries.entries.items[0];
    const resource = native.FindResourceExW(module, id(kind), entry.name(), entry.language) orelse return error.ResourceMissing;
    const loaded = native.LoadResource(module, resource) orelse return error.ResourceMissing;
    const data = native.LockResource(loaded) orelse return error.ResourceMissing;
    return allocator.dupe(u8, data[0..native.SizeofResource(module, resource)]);
}

/// Encode native numeric fields and verbatim Unicode strings without struct
/// packing assumptions. Values and children start at 32-bit boundaries.
pub fn versionInfo(allocator: Allocator, name: []const u8, settings: model.Settings) ![]u8 {
    var out = Encoder{ .allocator = allocator };
    defer out.bytes.deinit(allocator);
    const root = try out.begin("VS_VERSION_INFO", 52, 0);
    const v = @import("metadata.zig").versionParts(settings.version);
    const high = (@as(u32, v[0]) << 16) | v[1];
    const low = (@as(u32, v[2]) << 16) | v[3];
    for ([_]u32{ 0xFEEF04BD, 0x00010000, high, low, high, low, 0x3f, 0, 0x00040004, 1, 0, 0, 0 }) |value| try out.integer(u32, value);
    const strings = try out.begin("StringFileInfo", 0, 1);
    const table = try out.begin("040904B0", 0, 1);
    inline for (.{ "CompanyName", "FileDescription", "FileVersion", "ProductName", "ProductVersion" }, .{ settings.author, name, settings.version, name, settings.version }) |key, value| {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, value);
        defer allocator.free(wide);
        const item = try out.begin(key, @intCast(wide.len + 1), 1);
        try out.bytes.appendSlice(allocator, std.mem.sliceAsBytes(wide[0 .. wide.len + 1]));
        try out.end(item);
    }
    try out.end(table);
    try out.end(strings);
    const vars = try out.begin("VarFileInfo", 0, 1);
    const translation = try out.begin("Translation", 4, 0);
    try out.integer(u16, 0x0409);
    try out.integer(u16, 1200);
    try out.end(translation);
    try out.end(vars);
    try out.end(root);
    return out.bytes.toOwnedSlice(allocator);
}
const Encoder = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    fn integer(self: *Encoder, comptime T: type, value: T) !void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .little);
        try self.bytes.appendSlice(self.allocator, &buffer);
    }
    fn align4(self: *Encoder) !void {
        while (self.bytes.items.len % 4 != 0) try self.bytes.append(self.allocator, 0);
    }
    fn begin(self: *Encoder, key: []const u8, value_len: u16, kind: u16) !usize {
        try self.align4();
        const start = self.bytes.items.len;
        try self.integer(u16, 0);
        try self.integer(u16, value_len);
        try self.integer(u16, kind);
        for (key) |byte| try self.integer(u16, byte);
        try self.integer(u16, 0);
        try self.align4();
        return start;
    }
    fn end(self: *Encoder, start: usize) !void {
        const length = std.math.cast(u16, self.bytes.items.len - start) orelse return error.VersionResourceTooLarge;
        std.mem.writeInt(u16, self.bytes.items[start..][0..2], length, .little);
    }
};
