//! `zig build mcp-stub -- [--port N] [--host H]`: serves the MCP endpoint over
//! the in-memory stub ops so a client (Claude Code, curl) can be exercised
//! without a project or a GPU. Prints the URL and serves until Ctrl+C.
const std = @import("std");
const zigame = @import("zigame");

const default_port: u16 = 8765;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var port: u16 = default_port;
    var host: []const u8 = "127.0.0.1";

    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--port")) {
            const value = args.next() orelse return usage("--port needs a number");
            port = std.fmt.parseInt(u16, value, 10) catch return usage("--port needs a number 0..65535");
        } else if (std.mem.eql(u8, arg, "--host")) {
            const value = args.next() orelse return usage("--host needs an IP literal");
            host = try arena.dupe(u8, value);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return usage(null);
        } else {
            return usage("unknown argument");
        }
    }

    const stub = try zigame.mcp.StubOps.create(init.gpa, init.io);
    defer stub.destroy();
    const server = try zigame.mcp.Server.start(init.gpa, .{ .host = host, .port = port, .io = init.io }, stub.ops());

    const url = try server.url(arena);
    var stdout_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    try stdout.interface.print("zigame MCP stub server: {s}\n" ++
        "  tools: {d} (from src/ops/api.zig), resources: {d}; Ctrl+C to stop\n", .{
        url, zigame.mcp.api.tools.len, zigame.mcp.api.resources.len,
    });
    try stdout.interface.flush();

    server.wait();
}

fn usage(problem: ?[]const u8) error{InvalidArguments}!void {
    if (problem) |text| std.debug.print("mcp-stub: {s}\n", .{text});
    std.debug.print("usage: zig build mcp-stub -- [--port N] [--host IP]   (default 127.0.0.1:{d})\n", .{default_port});
    if (problem != null) return error.InvalidArguments;
}
