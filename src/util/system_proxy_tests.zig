//! `system_proxy`: what each system's settings say, read into the variable the
//! agents and their installers understand.
const std = @import("std");
const system_proxy = @import("system_proxy.zig");
const program_path = @import("program_path.zig");

const allocator = std.testing.allocator;

fn expectProxy(expected: ?[]const u8, found: ?program_path.Proxy) !void {
    defer if (found) |proxy| system_proxy.release(allocator, proxy);
    if (expected) |wanted| return std.testing.expectEqualStrings(wanted, (found orelse return error.NoProxyRead).address);
    try std.testing.expect(found == null);
}

fn expectPast(expected: []const u8, found: ?program_path.Proxy) !void {
    const proxy = found orelse return error.NoProxyRead;
    defer system_proxy.release(allocator, proxy);
    try std.testing.expectEqualStrings(expected, proxy.past);
}

/// What a child is given for `name` when the settings name `proxy` and the person's own
/// environment holds `own` ("NAME", "value").
fn expectGiven(expected: ?[]const u8, name: []const u8, proxy: program_path.Proxy, own: []const [2][]const u8) !void {
    program_path.forget();
    defer program_path.forget();
    try program_path.learn(.{ .proxy = proxy });
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    for (own) |pair| try environ.put(pair[0], pair[1]);
    try program_path.addLearned(&environ);
    if (expected) |wanted| return std.testing.expectEqualStrings(wanted, environ.get(name) orelse return error.NotGiven);
    try std.testing.expect(environ.get(name) == null);
}

test "system_proxy: macOS names it for https, and only when it is switched on" {
    const on = "<dictionary> {\n  HTTPEnable : 0\n  HTTPSEnable : 1\n  HTTPSPort : 3128\n  HTTPSProxy : proxy.example\n  ExceptionsList : <array> {\n    0 : *.local\n  }\n}\n";
    try expectProxy("http://proxy.example:3128", try system_proxy.fromScutil(allocator, on));
    const off = "<dictionary> {\n  HTTPSEnable : 0\n  HTTPSPort : 3128\n  HTTPSProxy : proxy.example\n}\n";
    try expectProxy(null, try system_proxy.fromScutil(allocator, off));
    try expectProxy(null, try system_proxy.fromScutil(allocator, ""));
}

test "system_proxy: a GNOME desktop names it in quotes, and only in manual mode" {
    const manual = "org.gnome.system.proxy mode 'manual'\norg.gnome.system.proxy.http host 'other.example'\norg.gnome.system.proxy.https host 'proxy.example'\norg.gnome.system.proxy.https port 8080\n";
    try expectProxy("http://proxy.example:8080", try system_proxy.fromGsettings(allocator, manual));
    const none = "org.gnome.system.proxy mode 'none'\norg.gnome.system.proxy.https host 'proxy.example'\norg.gnome.system.proxy.https port 8080\n";
    try expectProxy(null, try system_proxy.fromGsettings(allocator, none));
    try expectProxy(null, try system_proxy.fromGsettings(allocator, "org.gnome.system.proxy mode 'manual'\norg.gnome.system.proxy.https host ''\norg.gnome.system.proxy.https port 0\n"));
}

test "system_proxy: what the settings let past the proxy is read from each system, in the words of NO_PROXY" {
    try expectPast(".local,169.254.0.0/16,gateway.example,::1,<local>", try system_proxy.fromScutil(allocator, "<dictionary> {\n  ExceptionsList : <array> {\n    0 : *.local\n    1 : 169.254/16\n    2 : gateway.example\n    3 : ::1\n  }\n  ExcludeSimpleHostnames : 1\n  HTTPSEnable : 1\n  HTTPSPort : 3128\n  HTTPSProxy : proxy.example\n}\n"));
    const gnome = "org.gnome.system.proxy ignore-hosts ['localhost', '127.0.0.0/8', '*.corp.example', '[::1]:80']\norg.gnome.system.proxy mode 'manual'\norg.gnome.system.proxy.https host 'proxy.example'\n";
    try expectPast("localhost,127.0.0.0/8,.corp.example,::1", try system_proxy.fromGsettings(allocator, gnome));
    try expectPast("", try system_proxy.fromGsettings(allocator, "org.gnome.system.proxy ignore-hosts @as []\norg.gnome.system.proxy mode 'manual'\norg.gnome.system.proxy.https host 'proxy.example'\n"));
    // Windows' stars, with the ways of writing a network, a port and a protocol.
    try expectPast(".corp.example,corp.example,10.0.0.0/8,192.168.0.0/16,10.1.2.3,gateway.example,<local>", try system_proxy.fromProxyServer(allocator, "proxy.example:8080", "*.corp.example;*corp.example; 10.*;192.168.*.*;10.1.2.3;https://gateway.example:8443;<LOCAL>"));
    // What it has no word for is left out, and nothing gets in that is no address.
    try expectPast("last.example", try system_proxy.fromProxyServer(allocator, "proxy.example:8080", "web*;*mid*;http://plain.example;10.*.3;<-loopback>;a,b;last.example"));
}

test "system_proxy: a gateway that goes past the proxy is told to every child, under both names" {
    const proxy: program_path.Proxy = .{ .address = "http://proxy.example:8080", .past = ".corp.example,10.0.0.0/8" };
    const past = "localhost,127.0.0.1,::1,.corp.example,10.0.0.0/8";
    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy" }) |name| try expectGiven("http://proxy.example:8080", name, proxy, &.{});
    for ([_][]const u8{ "NO_PROXY", "no_proxy" }) |name| try expectGiven(past, name, proxy, &.{});
}

test "system_proxy: a name without a dot is let past where the person's variables lead to one" {
    const proxy: program_path.Proxy = .{ .address = "http://proxy.example:8080", .past = "a.example,<local>" };
    try expectGiven("localhost,127.0.0.1,::1,a.example", "NO_PROXY", proxy, &.{.{ "SOME_PAGE", "https://b.example/x" }});
    try expectGiven("localhost,127.0.0.1,::1,a.example,gateway", "NO_PROXY", proxy, &.{.{ "ANTHROPIC_BASE_URL", "https://gateway:8443/v1" }});
}

test "system_proxy: what the person's own environment sets stands, whatever the settings say" {
    const proxy: program_path.Proxy = .{ .address = "http://proxy.example:8080", .past = "a.example" };
    // Their own proxy, by any of its names: nothing is added to it.
    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try expectGiven("http://own.example:1", name, proxy, &.{.{ name, "http://own.example:1" }});
        try expectGiven(null, "NO_PROXY", proxy, &.{.{ name, "http://own.example:1" }});
        if (std.ascii.startsWithIgnoreCase(name, "ALL")) try expectGiven(null, "HTTPS_PROXY", proxy, &.{.{ name, "socks5://own.example:1" }});
    }
    // Their own list, under either name, counts for the other name too.
    for ([_][]const u8{ "NO_PROXY", "no_proxy" }) |name| {
        for ([_][]const u8{ "NO_PROXY", "no_proxy" }) |asked| try expectGiven("own.example", asked, proxy, &.{.{ name, "own.example" }});
    }
}

test "system_proxy: another list for the same proxy is learned too" {
    program_path.forget();
    defer program_path.forget();
    try program_path.learnProxy(.{ .address = "http://proxy.example:8080", .past = "a.example" });
    try program_path.learnProxy(.{ .address = "http://proxy.example:8080", .past = "b.example" });
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    try program_path.addLearned(&environ);
    try std.testing.expectEqualStrings("localhost,127.0.0.1,::1,b.example", environ.get("NO_PROXY") orelse return error.NotGiven);
}

test "system_proxy: settings that leave it to a script are told from those that name one" {
    const expect = std.testing.expect;
    try expect(system_proxy.scriptInScutil("<dictionary> {\n  HTTPSEnable : 0\n  ProxyAutoConfigEnable : 1\n  ProxyAutoConfigURLString : http://wpad.example/proxy.pac\n}\n"));
    try expect(system_proxy.scriptInScutil("<dictionary> {\n  ProxyAutoDiscoveryEnable : 1\n}\n"));
    try expect(!system_proxy.scriptInScutil("<dictionary> {\n  HTTPSEnable : 1\n  ProxyAutoConfigEnable : 0\n}\n"));
    try expect(system_proxy.scriptInGsettings("org.gnome.system.proxy autoconfig-url 'http://wpad.example/proxy.pac'\norg.gnome.system.proxy mode 'auto'\n"));
    try expect(!system_proxy.scriptInGsettings("org.gnome.system.proxy autoconfig-url 'http://wpad.example/proxy.pac'\norg.gnome.system.proxy mode 'none'\n"));
}

test "system_proxy: Windows names one for everything or one a protocol" {
    try expectProxy("http://proxy.example:8080", try system_proxy.fromProxyServer(allocator, "proxy.example:8080", ""));
    try expectProxy("http://second.example:81", try system_proxy.fromProxyServer(allocator, "http=first.example:80;https=second.example:81", ""));
    try expectProxy("http://proxy.example:8080", try system_proxy.fromProxyServer(allocator, "http://proxy.example:8080", ""));
    try expectProxy(null, try system_proxy.fromProxyServer(allocator, "socks=proxy.example:1080", ""));
    try expectProxy(null, try system_proxy.fromProxyServer(allocator, "bad host$(id):80", ""));
}

test "system_proxy: what was learned reaches every child, and the engine on this computer stays outside it" {
    try program_path.learn(.{ .proxy = .{ .address = "http://proxy.example:8080" } });
    defer program_path.forget();
    var environ = (try program_path.childEnviron(allocator)) orelse return error.NoEnvironment;
    defer environ.deinit();
    // The machine that runs this may name one of its own: that one stays.
    const named = environ.get("HTTPS_PROXY") orelse environ.get("https_proxy") orelse return error.NoProxyGiven;
    if (!std.mem.eql(u8, named, "http://proxy.example:8080")) return error.SkipZigTest;
    const outside = environ.get("NO_PROXY") orelse environ.get("no_proxy") orelse return error.EngineBehindProxy;
    try std.testing.expect(outside.len > 0);
}
