//! `tools/zig build docs-site [-- --out <dir>] [--ref <git ref>]`
//!
//! Renders the docs site (`site.zig`) from the Markdown `build.zig` embeds
//! (`docs_bundle`: README.md, AGENTS.md, CHANGELOG.md, every docs/*.md), writes
//! it to `--out`, then READS THE OUTPUT BACK and checks every link in it:
//! a page or an anchor that is not there, or a link to a repository file that
//! does not exist, fails the run (exit 1) with one line per broken link.
//! It publishes nothing.
const std = @import("std");
const site = @import("site.zig");
const bundle = @import("docs_bundle");

const usage =
    \\usage: docs-site --out <dir> [--repo <dir>] [--ref <git ref>]
    \\  --out   where the site is written (created; its old pages are replaced)
    \\  --repo  the repository root, for links to its files (default: .)
    \\  --ref   the git ref those links point at (default: master)
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const raw = try init.minimal.args.toSlice(arena);
    var out_dir: ?[]const u8 = null;
    var repo: []const u8 = ".";
    var ref: []const u8 = "master";
    var index: usize = 1;
    while (index < raw.len) : (index += 1) {
        const arg = raw[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try out.writeAll(usage);
            return 0;
        }
        if (index + 1 >= raw.len) {
            try out.print("docs-site: {s} needs a value\n{s}", .{ arg, usage });
            return 2;
        }
        index += 1;
        if (std.mem.eql(u8, arg, "--out")) {
            out_dir = raw[index];
        } else if (std.mem.eql(u8, arg, "--repo")) {
            repo = raw[index];
        } else if (std.mem.eql(u8, arg, "--ref")) {
            ref = raw[index];
        } else {
            try out.print("docs-site: unknown option {s}\n{s}", .{ arg, usage });
            return 2;
        }
    }
    const destination = out_dir orelse {
        try out.writeAll(usage);
        return 2;
    };

    var sources: std.ArrayList(site.Source) = .empty;
    for (bundle.files) |file| try sources.append(arena, .{ .path = file.path, .bytes = file.bytes });
    var disk: Disk = .{ .io = io, .root = repo };
    const built = try site.build(arena, .{
        .sources = sources.items,
        .repository = disk.repository(),
        .ref = ref,
        .engine = bundle.engine,
    });

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, destination);
    for (built.outputs) |output| {
        const path = try std.fs.path.join(arena, &.{ destination, output.name });
        try cwd.writeFile(io, .{ .sub_path = path, .data = output.bytes });
    }

    // The checker reads what is on disk, not what was meant to be written.
    var written: std.ArrayList(site.Output) = .empty;
    for (built.outputs) |output| {
        const path = try std.fs.path.join(arena, &.{ destination, output.name });
        const bytes = try cwd.readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024));
        try written.append(arena, .{ .name = output.name, .bytes = bytes });
    }
    const checked = try site.check(arena, written.items);

    var broken: usize = 0;
    for (built.broken) |link| {
        try out.print("{s}: broken link {s}: {s}\n", .{ link.page, link.href, link.reason });
        broken += 1;
    }
    for (checked.broken) |link| {
        try out.print("{s}/{s}: broken link {s}: {s}\n", .{ destination, link.page, link.href, link.reason });
        broken += 1;
    }
    try out.print("{s}: {d} pages from {d} Markdown files; {d} links inside the site, {d} to repository files, {d} external (not fetched); {d} broken\n", .{
        destination,
        built.pages.len,
        sources.items.len,
        checked.internal,
        built.repository_links,
        checked.external,
        broken,
    });
    return if (broken == 0) 0 else 1;
}

/// The repository on disk, for "does this linked file exist".
const Disk = struct {
    io: std.Io,
    root: []const u8,

    fn repository(self: *Disk) site.Repository {
        return .{ .context = self, .kind = kind };
    }

    fn kind(context: *anyopaque, path: []const u8) ?site.Repository.EntryKind {
        const self: *Disk = @ptrCast(@alignCast(context));
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ self.root, path }) catch return null;
        const stat = std.Io.Dir.cwd().statFile(self.io, full, .{}) catch return null;
        return if (stat.kind == .directory) .directory else .file;
    }
};
