//! **A project's MCP server, on the port its `.mcp.json` names** (docs/
//! PROJECT_FORMAT.md -> "The MCP port").
//!
//! `.mcp.json` is the committed file that names the port (the guide files
//! point at it and name none, since 2026-12-05), so the port it names is the
//! PROJECT's: the editor and
//! `zigame mcp` bind it first, and the files are only rewritten when there is
//! something to change. Finding F17 of the first-hour walk (2026-12-05): a
//! second editor found 4141 taken, listened on 4155 and rewrote all three
//! files, and `zigame mcp` listened on a random port and rewrote them on
//! every start, so the next turn's checkpoint carried the editor's own
//! rewrite. The the rule: the editor stops rewriting tracked files on
//! launch.
const std = @import("std");
const server_mod = @import("server.zig");
const api = @import("../ops/api.zig");
const Project = @import("../project/project.zig").Project;
const log = @import("../util/log.zig").scoped(.mcp);

const Server = server_mod.Server;

/// Who reaches the server through the project's files.
pub const Client = enum {
    /// The editor: its own agent is handed the live URL on its command line,
    /// so the files keep naming the project's port even when this server had
    /// to listen elsewhere.
    editor,
    /// `zigame mcp`: a `claude` started in a terminal in the folder is its
    /// only client and finds it through `.mcp.json`, so a server that had to
    /// listen elsewhere writes where it went.
    terminal,
};

pub const Launched = struct {
    server: *Server,
    /// The port the project's files name after the launch.
    files_port: u16,
    /// The agent files were written (a read-only project, a packaged game,
    /// has none; the reason is in the log).
    files_written: bool,
    /// The server listens on another port than the files name (the editor's,
    /// when another program held the project's port).
    elsewhere: bool,
};

/// Start the project's server and refresh its agent files.
///
/// It binds `options.port` when the caller was told one (`--port`), else the
/// port `.mcp.json` names (`Project.agentFilesPort`, 4141 when it names
/// none); a port another program holds falls back to a free one. Then the
/// agent files are written for `client`'s port, which on a launch with
/// nothing to change rewrites them byte for byte: `git status` stays clean.
/// A failed write of the files is a log line, never a failed launch.
pub fn launch(allocator: std.mem.Allocator, project: *const Project, options: server_mod.Options, ops: api.Ops, client: Client) server_mod.StartError!Launched {
    const project_port = project.agentFilesPort();
    const wanted: u16 = if (options.port != 0) options.port else project_port;
    var first = options;
    first.port = wanted;
    const server = Server.start(allocator, first, ops) catch |err| retry: {
        log.warn("MCP port {d} not available ({s}); picking a free one", .{ wanted, @errorName(err) });
        var free = options;
        free.port = 0;
        break :retry try Server.start(allocator, free, ops);
    };
    errdefer server.stop();

    const files_port = switch (client) {
        .editor => project_port,
        .terminal => server.port(),
    };
    var files_written = true;
    project.writeAgentFiles(files_port) catch |err| {
        log.warn("agent files not written: {s}", .{@errorName(err)});
        files_written = false;
    };
    return .{ .server = server, .files_port = files_port, .files_written = files_written, .elsewhere = server.port() != files_port };
}

test {
    _ = @import("project_port_tests.zig");
}
