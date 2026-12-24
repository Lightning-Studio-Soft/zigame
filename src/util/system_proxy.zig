//! **The proxy this computer's settings name**: at a company or a school nothing
//! reaches the network but through it. A browser reads it from the system's
//! settings; `curl`, the agents' installers and the agents read a variable
//! (`HTTPS_PROXY`) that nobody set. `find` reads the settings, with the addresses they
//! let past the proxy (`NO_PROXY`: a gateway inside the company may not be reached
//! through it), and `program_path.learn` hands the answer to every child from then on.
//!
//! A proxy that only a script names (a PAC file) is not read here, only that there is
//! one: a download that fails then says so (`setup_trouble.zig`).
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("child_run.zig");
const program_path = @import("program_path.zig");

const Allocator = std.mem.Allocator;

/// What the settings say of a proxy for https.
pub const Found = struct {
    /// Null without one. Both its strings are the caller's (`release`).
    proxy: ?program_path.Proxy = null,
    /// The settings leave it to a script, and nobody named one in `HTTPS_PROXY`.
    by_script: bool = false,
};

/// A copy of `proxy` for `release`.
pub fn copy(allocator: Allocator, proxy: program_path.Proxy) Allocator.Error!program_path.Proxy {
    const named = try allocator.dupe(u8, proxy.address);
    errdefer allocator.free(named);
    return .{ .address = named, .past = try allocator.dupe(u8, proxy.past) };
}

/// Free what `find` or one of the readers below named.
pub fn release(allocator: Allocator, proxy: program_path.Proxy) void {
    allocator.free(proxy.address);
    allocator.free(proxy.past);
}

/// The system's proxy for https. Blocks for as long as one small program of the
/// system's takes (macOS, a GNOME desktop), so call it off the frame. Never in a test:
/// the settings are the machine's own.
pub fn find(allocator: Allocator, io: std.Io) Allocator.Error!Found {
    if (builtin.is_test) return .{};
    var found: Found = switch (builtin.os.tag) {
        .windows => .{ .proxy = try fromWindows(allocator), .by_script = scriptInWindows() },
        .macos => blk: {
            const said = try answerOf(allocator, io, &.{ "/usr/sbin/scutil", "--proxy" }) orelse break :blk .{};
            defer allocator.free(said);
            break :blk .{ .proxy = try fromScutil(allocator, said), .by_script = scriptInScutil(said) };
        },
        .linux => blk: {
            const program = try program_path.find(allocator, io, "gsettings") orelse break :blk .{};
            defer allocator.free(program);
            const said = try answerOf(allocator, io, &.{ program, "list-recursively", "org.gnome.system.proxy" }) orelse break :blk .{};
            defer allocator.free(said);
            break :blk .{ .proxy = try fromGsettings(allocator, said), .by_script = scriptInGsettings(said) };
        },
        else => .{},
    };
    if (found.by_script and (found.proxy != null or try isInEnviron(allocator))) found.by_script = false;
    return found;
}

fn isInEnviron(allocator: Allocator) Allocator.Error!bool {
    var environ = program_path.readEnviron(allocator) catch return error.OutOfMemory;
    defer environ.deinit();
    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy" }) |name| if (environ.get(name) != null) return true;
    return false;
}

fn answerOf(allocator: Allocator, io: std.Io, argv: []const []const u8) Allocator.Error!?[]u8 {
    const result = child_run.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null, // no such setting here: there is no proxy to name
    };
    allocator.free(result.stderr);
    if (result.term.success()) return result.stdout;
    allocator.free(result.stdout);
    return null;
}

/// macOS: what `scutil --proxy` prints ("  HTTPSEnable : 1", "  HTTPSProxy : host", and
/// a line for each entry of its "ExceptionsList").
pub fn fromScutil(allocator: Allocator, said: []const u8) Allocator.Error!?program_path.Proxy {
    var past: Past = .{ .allocator = allocator };
    defer past.out.deinit(allocator);
    var in_exceptions = false;
    var enabled = false;
    var host: []const u8 = "";
    var port: []const u8 = "";
    var lines = std.mem.tokenizeScalar(u8, said, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "}")) in_exceptions = false;
        const colon = std.mem.find(u8, line, " : ") orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 3 ..], " \t\r");
        if (std.mem.eql(u8, name, "HTTPSEnable")) enabled = std.mem.eql(u8, value, "1");
        if (std.mem.eql(u8, name, "HTTPSProxy")) host = value;
        if (std.mem.eql(u8, name, "HTTPSPort")) port = value;
        if (in_exceptions) try past.add(value);
        if (std.mem.eql(u8, name, "ExceptionsList")) in_exceptions = true;
        if (std.mem.eql(u8, name, "ExcludeSimpleHostnames") and std.mem.eql(u8, value, "1")) try past.add(program_path.short_names);
    }
    return if (enabled) past.beside(try address(allocator, host, port)) else null;
}

/// macOS: whether a script names it ("  ProxyAutoConfigEnable : 1"), or one that the
/// network hands out is looked for.
pub fn scriptInScutil(said: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, said, "\r\n");
    while (lines.next()) |line| {
        const setting = std.mem.trim(u8, line, " \t");
        if (std.mem.eql(u8, setting, "ProxyAutoConfigEnable : 1") or std.mem.eql(u8, setting, "ProxyAutoDiscoveryEnable : 1")) return true;
    }
    return false;
}

/// GNOME: whether it is in automatic mode.
pub fn scriptInGsettings(said: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, said, "\r\n");
    while (lines.next()) |line| if (std.mem.eql(u8, line, "org.gnome.system.proxy mode 'auto'")) return true;
    return false;
}

/// GNOME: what `gsettings list-recursively org.gnome.system.proxy` prints
/// ("org.gnome.system.proxy.https host 'proxy.example'", "org.gnome.system.proxy
/// ignore-hosts ['localhost', '*.example']").
pub fn fromGsettings(allocator: Allocator, said: []const u8) Allocator.Error!?program_path.Proxy {
    var past: Past = .{ .allocator = allocator };
    defer past.out.deinit(allocator);
    var manual = false;
    var host: []const u8 = "";
    var port: []const u8 = "";
    var lines = std.mem.tokenizeScalar(u8, said, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const schema = words.next() orelse continue;
        const key = words.next() orelse continue;
        const value = std.mem.trim(u8, words.rest(), " '\r");
        if (std.mem.eql(u8, schema, "org.gnome.system.proxy")) {
            if (std.mem.eql(u8, key, "mode")) manual = std.mem.eql(u8, value, "manual");
            if (std.mem.eql(u8, key, "ignore-hosts")) {
                var quoted = std.mem.splitScalar(u8, words.rest(), '\'');
                _ = quoted.next();
                while (quoted.next()) |entry| {
                    try past.add(entry);
                    _ = quoted.next(); // the comma between two of them
                }
            }
        } else if (std.mem.eql(u8, schema, "org.gnome.system.proxy.https")) {
            if (std.mem.eql(u8, key, "host")) host = value;
            if (std.mem.eql(u8, key, "port")) port = value;
        }
    }
    return if (manual) past.beside(try address(allocator, host, port)) else null;
}

/// Windows: the value `ProxyServer`: "host:port" for everything, or a list
/// ("http=host:port;https=host:port"). `overrides` is the value `ProxyOverride`:
/// "*.corp.example;10.*;<local>".
pub fn fromProxyServer(allocator: Allocator, value: []const u8, overrides: []const u8) Allocator.Error!?program_path.Proxy {
    var past: Past = .{ .allocator = allocator };
    defer past.out.deinit(allocator);
    var entries = std.mem.tokenizeAny(u8, overrides, "; \t\r\n");
    while (entries.next()) |entry| try past.add(entry);
    var parts = std.mem.tokenizeScalar(u8, value, ';');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " ");
        const text = if (std.mem.findScalar(u8, part, '=')) |equals| blk: {
            if (!std.ascii.eqlIgnoreCase(part[0..equals], "https")) continue;
            break :blk part[equals + 1 ..];
        } else part;
        const bare = if (std.mem.find(u8, text, "://")) |scheme| text[scheme + 3 ..] else text;
        const colon = std.mem.findScalarLast(u8, bare, ':') orelse return past.beside(try address(allocator, bare, ""));
        return past.beside(try address(allocator, bare[0..colon], bare[colon + 1 ..]));
    }
    return null;
}

/// What goes past the proxy, gathered in the words of `NO_PROXY`.
const Past = struct {
    allocator: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn add(self: *Past, entry: []const u8) Allocator.Error!void {
        var buffer: [32]u8 = undefined;
        const word = wordOf(&buffer, std.mem.trim(u8, entry, " \t\r")) orelse return;
        if (self.out.items.len > 0) try self.out.append(self.allocator, ',');
        try self.out.appendSlice(self.allocator, word);
    }

    /// `named`, taken over, with what was gathered; null without one.
    fn beside(self: *Past, named: ?[]u8) Allocator.Error!?program_path.Proxy {
        const proxy = named orelse return null;
        errdefer self.allocator.free(proxy);
        return .{ .address = proxy, .past = try self.out.toOwnedSlice(self.allocator) };
    }
};

/// One entry as `NO_PROXY` says it, which has no stars: "*.corp.example" is ".corp.example"
/// there, and "10.*" the network "10.0.0.0/8". Null for one it has no word for ("web*").
fn wordOf(buffer: *[32]u8, entry: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(entry, program_path.short_names)) return program_path.short_names;
    var text = entry;
    if (std.mem.find(u8, text, "://")) |scheme| {
        if (!std.ascii.eqlIgnoreCase(text[0..scheme], "https")) return null;
        text = std.mem.trimEnd(u8, text[scheme + 3 ..], "/");
    }
    // Without the port, which hardly a program knows there.
    if (std.mem.startsWith(u8, text, "[")) {
        text = text[1 .. std.mem.findScalar(u8, text, ']') orelse return null];
    } else if (std.mem.countScalar(u8, text, ':') == 1) {
        text = text[0..std.mem.findScalar(u8, text, ':').?];
    }
    if (std.mem.eql(u8, text, "*")) return "*";
    if (networkOf(buffer, text)) |network| return network;
    if (std.mem.startsWith(u8, text, "*")) text = text[1..];
    if (text.len == 0 or text.len > 253) return null;
    for (text) |letter| if (!std.ascii.isAlphanumeric(letter) and std.mem.findScalar(u8, ".-_:/", letter) == null) return null;
    return text;
}

/// "10.0.0.0/8" for the ways a network is written here: "10.*" (Windows), "10/8" (macOS).
/// Null for anything else, a whole address too.
fn networkOf(buffer: *[32]u8, text: []const u8) ?[]const u8 {
    const slash = std.mem.findScalar(u8, text, '/');
    var octets: [4]u8 = @splat(0);
    var numbers: usize = 0;
    var parts: usize = 0;
    var pieces = std.mem.splitScalar(u8, text[0 .. slash orelse text.len], '.');
    while (pieces.next()) |piece| : (parts += 1) {
        if (parts == octets.len) return null;
        if (std.mem.eql(u8, piece, "*")) continue;
        if (numbers != parts) return null; // a number behind a star
        octets[parts] = std.fmt.parseInt(u8, piece, 10) catch return null;
        numbers += 1;
    }
    if (numbers == 0) return null;
    const bits = if (slash) |at| std.fmt.parseInt(u8, text[at + 1 ..], 10) catch return null else if (numbers < parts) numbers * 8 else return null;
    if (bits > 32) return null;
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}.{d}/{d}", .{ octets[0], octets[1], octets[2], octets[3], bits }) catch null; // 18 letters at most
}

/// "http://host:port"; null for a host that is none. The proxy itself is spoken to in
/// plain http, whatever goes through it.
fn address(allocator: Allocator, host: []const u8, port: []const u8) Allocator.Error!?[]u8 {
    if (host.len == 0 or host.len > 253) return null;
    for (host) |letter| if (!std.ascii.isAlphanumeric(letter) and std.mem.findScalar(u8, ".-_:[]", letter) == null) return null;
    const number = std.fmt.parseInt(u16, port, 10) catch 0;
    if (number == 0) return try std.fmt.allocPrint(allocator, "http://{s}", .{host});
    return try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ host, number });
}

fn fromWindows(allocator: Allocator) Allocator.Error!?program_path.Proxy {
    if (comptime builtin.os.tag != .windows) return null;
    var enabled: u32 = 0;
    var size: u32 = @sizeOf(u32);
    const number_only = 0x10; // RRF_RT_REG_DWORD
    if (registry.RegGetValueW(registry.current_user, registry.folder, std.unicode.utf8ToUtf16LeStringLiteral("ProxyEnable"), number_only, null, &enabled, &size) != 0 or enabled == 0) return null;
    const server = try registry.text(allocator, std.unicode.utf8ToUtf16LeStringLiteral("ProxyServer")) orelse return null;
    defer allocator.free(server);
    const overrides = try registry.text(allocator, std.unicode.utf8ToUtf16LeStringLiteral("ProxyOverride"));
    defer if (overrides) |list| allocator.free(list);
    return fromProxyServer(allocator, server, overrides orelse "");
}

/// Windows: whether the value `AutoConfigURL` names a script.
fn scriptInWindows() bool {
    if (comptime builtin.os.tag != .windows) return false;
    // Only whether there is one: "more data than room" says so too.
    var wide: [2]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(wide));
    const more_data = 234; // ERROR_MORE_DATA
    return switch (registry.RegGetValueW(registry.current_user, registry.folder, std.unicode.utf8ToUtf16LeStringLiteral("AutoConfigURL"), registry.text_only, null, &wide, &size)) {
        0 => size > @sizeOf(u16) and wide[0] != 0,
        more_data => true,
        else => false,
    };
}

const registry = struct {
    const current_user = 0x80000001; // HKEY_CURRENT_USER
    const folder = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings");
    const text_only = 0x2; // RRF_RT_REG_SZ
    extern "advapi32" fn RegGetValueW(root: usize, folder: [*:0]const u16, name: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, size: *u32) callconv(.winapi) c_long;

    /// The text `name` holds, however long; null without one. The caller's.
    fn text(allocator: Allocator, name: [*:0]const u16) Allocator.Error!?[]u8 {
        var size: u32 = 0;
        if (RegGetValueW(current_user, folder, name, text_only, null, null, &size) != 0) return null;
        const wide = try allocator.alloc(u16, size / @sizeOf(u16) + 1);
        defer allocator.free(wide);
        size = @intCast(wide.len * @sizeOf(u16));
        if (RegGetValueW(current_user, folder, name, text_only, null, wide.ptr, &size) != 0) return null;
        return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.trimEnd(u16, wide[0 .. size / @sizeOf(u16)], &.{0})) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null, // not text: nothing can be read out of it
        };
    }
};

test {
    _ = @import("system_proxy_tests.zig");
}
