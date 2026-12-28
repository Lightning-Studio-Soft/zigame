//! **`zigame engine`**: the zigame versions kept side by side
//! (docs/PACKAGING.md → "Engines kept side by side"). What is known and kept
//! is `ops/engine_versions_ops.zig`'s answer; a fetch runs here because a
//! person typed it.
const std = @import("std");
const args_mod = @import("args.zig");
const update = @import("../package/update.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_keep = @import("../package/engine_store_keep.zig");
const engine_start = @import("../package/engine_store_start.zig");
const engine_versions_ops = @import("../ops/engine_versions_ops.zig");
const shell_word = @import("../util/shell_word.zig");
const version = @import("../version.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const Store = engine_store.Store;
const exit_ok: u8 = 0;
const exit_failure: u8 = 1;

/// The person's store.
pub fn personStore(init: std.process.Init) Store {
    return .{ .allocator = init.gpa, .io = init.io, .dir = engine_store.personDir(init.arena.allocator()) };
}

/// `zigame engine ls [dir] | fetch <version> | keep <dir>`.
pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const store = personStore(init);
    var http: update.HttpFetcher = .{ .allocator = init.gpa, .io = init.io, .budget_ms = engine_store.budget_ms, .user_agent = engine_store.user_agent };
    return runWith(init.arena.allocator(), &store, http.fetcher(), invocation, out);
}

/// `run` with its store and network handed in: what a test calls.
pub fn runWith(arena: std.mem.Allocator, store: *const Store, fetcher: update.Fetcher, invocation: Invocation, out: *Writer) !u8 {
    switch (invocation.engine_action.?) {
        .ls => {
            if (invocation.refresh) {
                const outcome = try store.refreshList(arena, .{ .fetcher = fetcher, .version = "" });
                if (!outcome.ok()) {
                    try out.print("zigame: {s}\n", .{outcome.describe()});
                    return exit_failure;
                }
            }
            const project: ?engine_versions_ops.Project = if (invocation.dir) |dir| .{
                .root = std.Io.Dir.cwd().realPathFileAlloc(store.io, dir, arena) catch {
                    try out.print("zigame: no such folder: {s}\n", .{dir});
                    return exit_failure;
                },
                .engine = try engine_store.engineNamed(arena, store.io, dir) orelse {
                    try out.print("zigame: {s} names no engine version (no project.json with an \"engine\")\n", .{dir});
                    return exit_failure;
                },
            } else null;
            const found = try engine_versions_ops.report(arena, store, version.engine, project);
            if (invocation.json) {
                try out.print("{s}\n", .{try engine_versions_ops.reportJson(arena, found)});
            } else {
                try engine_versions_ops.writeReport(out, found);
            }
            return exit_ok;
        },
        .fetch => {
            var wanted = invocation.rest()[0];
            if (try store.release(arena, wanted)) |release| if (release.entry) |entry| {
                if (!std.mem.eql(u8, release.version, wanted)) try out.print("zigame {s} does not start on every computer with this system: {s} is the same version, built for all of them, and runs its projects\n", .{ wanted, release.version });
                wanted = release.version;
                try out.print("zigame {s}: {d} MB from {s}\n", .{ wanted, engine_versions_ops.megabytes(entry.size), entry.url });
                try out.flush();
            };
            const done = try store.fetch(arena, .{ .fetcher = fetcher, .version = wanted });
            try out.print("zigame {s}: {s}\n", .{ wanted, done.outcome.describe() });
            if (done.path.len > 0) try out.print("  {s}\n", .{done.path});
            return if (done.outcome.ok()) exit_ok else exit_failure;
        },
        .keep => {
            const dir = invocation.dir.?;
            const done = try engine_keep.keep(store, arena, dir);
            try out.print("{s}: {s}{s}{s}\n", .{ dir, if (done.version.len > 0) "zigame " else "", done.version, if (done.version.len > 0) " " else "" });
            try out.print("  {s}\n", .{done.outcome.describe()});
            if (try engine_start.standInNote(arena, done.named, done.version)) |text| try out.print("  {s}\n", .{text});
            if (done.outcome.ok()) {
                try out.print("  {d} bytes ({d} MB) in {s}/, in no checkpoint and no packaged game\n", .{ done.bytes, engine_versions_ops.megabytes(done.bytes), engine_store.project_dir });
                return exit_ok;
            }
            switch (done.outcome) {
                .not_here, .damaged, .unknown_version => try out.print("  zigame engine fetch {f}\n", .{shell_word.ofProject(done.version, "<version>")}),
                else => {},
            }
            return exit_failure;
        },
    }
}

test {
    _ = @import("engine_commands_tests.zig");
}
