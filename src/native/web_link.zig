//! **A project's Zig linked into the browser module** (the rule (9),
//! docs/WEB.md -> "Native code"). A page cannot load a library, so `zigame
//! build --web` compiles `src/root.zig` with the SDK and the generated root —
//! the same three modules as a desktop build (`compiler.build`) — for
//! wasm32-wasi, and links it with the engine archive `libzigame-web.a` (the
//! objects `zigame.wasm` is linked from; `zig build web` installs both) into
//! the build's own module. The engine names `zigame_native_module` WEAK
//! (`native.linkedEntry`): the project's strong definition is what the web
//! session installs, and a module with nothing linked in plays as before.
//!
//! The link is the `web` step's (`build.zig`): a WASI reactor with its
//! function table exported and every symbol the page calls forced in from the
//! archive (`Options.exports`; nothing in the project's object refers to the
//! engine, so without them the linker would take nothing from it). Cached
//! like a desktop build, in `.zigame/native/web/<hash>/zigame.wasm`, where the
//! hash covers the sources, the SDK, the root, the compiler, the target and the
//! archive's bytes — a new engine relinks.
const std = @import("std");
const api = @import("../ops/api.zig");
const compiler = @import("compiler.zig");
const diagnostics = @import("diagnostics.zig");
const child_run = @import("../util/child_run.zig");
const program_path = @import("../util/program_path.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The engine archive's file name, beside the module `zig build web` makes.
pub const archive_file = "libzigame-web.a";
/// Where the linked modules go, project-relative (a name `compiler.prune`
/// never takes for a build folder).
pub const work_dir = compiler.work_dir ++ "/web";
/// The linked module's name in its folder.
pub const module_file = "zigame.wasm";
/// The target the engine's module is built for (`build.zig` `webTarget`): the
/// exception-handling proposal is what Lua's setjmp needs, and every object in
/// one link carries the same features.
pub const target: compiler.Target = .{ .triple = "wasm32-wasi", .os = .wasi };
pub const cpu = "generic+exception_handling";
/// Read whole into the hash; an archive past this is not the engine's.
pub const max_archive_bytes: usize = 512 * 1024 * 1024;

/// What `link` needs.
pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    /// Absolute.
    project_root: []const u8,
    /// The compiler to run (`compiler.find`).
    compiler: []const u8,
    /// The engine archive, absolute.
    archive: []const u8,
    /// The symbols the page calls: each forced in from the archive and exported.
    exports: []const []const u8,
};

/// What `link` produced.
pub const Outcome = struct {
    ok: bool,
    /// The compiler's errors (and notes) as diagnostics.
    diagnostics: []api.Diagnostic,
    /// The linked module, absolute, when `ok`.
    module_path: ?[]u8 = null,
    /// The compiler ran (false: this source and archive were linked before).
    compiled: bool = false,

    pub fn deinit(self: Outcome, allocator: Allocator) void {
        diagnostics.free(allocator, self.diagnostics);
        if (self.module_path) |path| allocator.free(path);
    }
};

/// The hash naming one link: the desktop build's (`compiler.sourceHash` for
/// the web target), the CPU features and the archive's bytes.
pub fn linkHash(allocator: Allocator, io: std.Io, project_root: []const u8, archive: []const u8) !u64 {
    var hasher: std.hash.Wyhash = .init(try compiler.sourceHash(allocator, io, project_root, target));
    hasher.update(cpu);
    const bytes = try Dir.cwd().readFileAlloc(io, archive, allocator, .limited(max_archive_bytes));
    defer allocator.free(bytes);
    hasher.update(std.mem.asBytes(&bytes.len));
    hasher.update(bytes);
    return hasher.final();
}

/// Where the link with `hash` is (or would be), absolute.
pub fn modulePath(allocator: Allocator, project_root: []const u8, hash: u64) Allocator.Error![]u8 {
    var name: [16]u8 = undefined;
    return std.fs.path.join(allocator, &.{ project_root, work_dir, compiler.hashName(&name, hash), module_file });
}

/// Compile the project for wasm32-wasi and link it with the archive, unless
/// this link is already on disk. A compile error is `Outcome.ok == false`
/// with its `src/root.zig:<line>` diagnostics; the errors are the file
/// system's and the allocator's.
pub fn link(options: Options) !Outcome {
    const allocator = options.allocator;
    const io = options.io;
    const hash = try linkHash(allocator, io, options.project_root, options.archive);
    const final_path = try modulePath(allocator, options.project_root, hash);
    errdefer allocator.free(final_path);
    if (Dir.cwd().access(io, final_path, .{})) |_| {
        return .{ .ok = true, .diagnostics = &.{}, .module_path = final_path };
    } else |_| {}

    var project = try Dir.cwd().openDir(io, options.project_root, .{});
    defer project.close(io);
    try compiler.writeSources(allocator, io, project);

    // Into a private folder first, then renamed (as `compiler.build`).
    var name: [16]u8 = undefined;
    const hash_name = compiler.hashName(&name, hash);
    var nonce_bytes: [4]u8 = undefined;
    io.random(&nonce_bytes);
    const scratch = try std.fmt.allocPrint(allocator, "{s}/{s}.tmp-{x}", .{ work_dir, hash_name, std.mem.readInt(u32, &nonce_bytes, .little) });
    defer allocator.free(scratch);
    try project.createDirPath(io, scratch);
    defer project.deleteTree(io, scratch) catch {};
    const emit = try std.fmt.allocPrint(allocator, "-femit-bin={s}/{s}", .{ scratch, module_file });
    defer allocator.free(emit);

    const compiler_path: []const u8 = if (std.fs.path.isAbsolute(options.compiler))
        try allocator.dupe(u8, options.compiler)
    else
        (try program_path.find(allocator, io, options.compiler)) orelse {
            const outcome = try failure(allocator, "the Zig compiler ({s}) is not on PATH", .{options.compiler});
            allocator.free(final_path);
            return outcome;
        };
    defer allocator.free(compiler_path);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ compiler_path, "build-exe", "-fno-entry", "-mexec-model=reactor", "-rdynamic", "--export-table" });
    for (options.exports) |symbol| {
        // The memory and the table are not symbols: the linker exports them itself.
        if (std.mem.eql(u8, symbol, "memory") or std.mem.eql(u8, symbol, "__indirect_function_table")) continue;
        try argv.append(arena, try std.fmt.allocPrint(arena, "--export={s}", .{symbol}));
    }
    // The project's code as a desktop build compiles it: safety checks on.
    // Stripped like the engine's module (no debug sections for a page to fetch).
    try argv.appendSlice(arena, &.{ "-target", target.triple.?, "-mcpu", cpu, "-O", "ReleaseSafe", "-fstrip" });
    try argv.appendSlice(arena, &.{ "--dep", "zigame", "--dep", "project", "-Mroot=" ++ compiler.entry_file });
    try argv.appendSlice(arena, &.{ "--dep", "zigame", "-Mproject=" ++ compiler.root_file });
    try argv.appendSlice(arena, &.{"-Mzigame=" ++ compiler.sdk_file});
    // Jolt is C++, and every object wants WASI's libc.
    try argv.appendSlice(arena, &.{ options.archive, "-lc", "-lc++" });
    try argv.appendSlice(arena, &.{ "--name", "zigame", emit, "--cache-dir", compiler.cache_dir });
    compiler.noteCompile();
    const result = child_run.runUnheld(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = options.project_root },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(4 << 20),
    }) catch |err| {
        const outcome = try failure(allocator, "the Zig compiler ({s}) did not run: {s}", .{ options.compiler, @errorName(err) });
        allocator.free(final_path);
        return outcome;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        const found = try diagnostics.parseFailure(allocator, result.stderr, options.project_root, "the Zig compiler failed linking the browser module and printed nothing");
        allocator.free(final_path);
        return .{ .ok = false, .diagnostics = found, .compiled = true };
    }

    const final_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ work_dir, hash_name });
    defer allocator.free(final_dir);
    project.rename(scratch, project, final_dir, io) catch |err| {
        // Another process finished the same link first: theirs is identical.
        Dir.cwd().access(io, final_path, .{}) catch return err;
    };
    return .{ .ok = true, .diagnostics = try diagnostics.parse(allocator, result.stderr, options.project_root), .module_path = final_path, .compiled = true };
}

fn failure(allocator: Allocator, comptime format: []const u8, args: anytype) !Outcome {
    const message = try std.fmt.allocPrint(allocator, format, args);
    errdefer allocator.free(message);
    const list = try allocator.alloc(api.Diagnostic, 1);
    list[0] = .{ .severity = .err, .message = message };
    return .{ .ok = false, .diagnostics = list };
}
