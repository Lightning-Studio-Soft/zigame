//! **A command's session, trusted only once the person says so.** `commands.zig`
//! opens every CLI session UNtrusted (`Session.OpenOptions.trusted = false`: no
//! native code built or loaded, no project tools) and hands it here: the folder
//! is scanned (`trust.scan`, the editor's own list of what a project could run),
//! looked up in this user's `trusted.json` (`trusted_projects`, the editor's
//! own list), and `trust_prompt.decide` says whether to trust it at once, ask,
//! or leave it untrusted; a yes (or `--trust`) is `Session.trustProject` — the
//! editor card's Trust — and is remembered.
const std = @import("std");
const trust = @import("../project/trust.zig");
const trusted_projects = @import("../editor/trusted_projects.zig");
const trust_prompt = @import("trust_prompt.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// `--trust` / `ZIGAME_TRUST=1`: the person's answer given ahead.
    flag: bool = false,
    /// Someone can answer at `reader` (standard input is a terminal).
    interactive: bool = false,
    /// The trusted list (`trusted_projects.filePath`); null keeps no record.
    store_file: ?[]const u8,
    /// Where the answer is read from, and where the question and notices go
    /// (standard error, so a `--json` answer on stdout stays clean).
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
};

pub const Outcome = struct {
    trusted: bool,
    asked: bool = false,
    remembered: bool = false,
};

/// Settle an untrusted `session`'s trust (see the file comment).
pub fn settle(allocator: Allocator, io: std.Io, session: *Session, options: Options) !Outcome {
    const root = session.project.root;
    var report = try trust.scan(allocator, io, root);
    defer report.deinit();
    const digest = report.digestHex();
    const standing: trust_prompt.Standing = switch (trusted_projects.standingIn(allocator, io, options.store_file, root, &digest)) {
        .unknown => .unknown,
        .trusted => .trusted,
        .changed => .changed,
    };
    switch (trust_prompt.decide(.{ .items = report.items.len, .standing = standing, .flag = options.flag, .interactive = options.interactive })) {
        .trusted => {
            session.trustProject();
            return .{ .trusted = true };
        },
        .trust_and_remember => {
            session.trustProject();
            const kept = trusted_projects.remember(allocator, io, options.store_file, root, &digest);
            try options.writer.print("zigame: trusted {s} (--trust){s}\n", .{ root, if (kept) "" else " for this run only" });
            try options.writer.flush();
            return .{ .trusted = true, .remembered = kept };
        },
        .ask => {
            const yes = try trust_prompt.ask(options.reader, options.writer, root, standing, report.items);
            if (!yes) {
                try options.writer.writeAll("Not trusted: its native code is not built and its project tools are off. It asks again next time.\n");
                try options.writer.flush();
                return .{ .trusted = false, .asked = true };
            }
            session.trustProject();
            const kept = trusted_projects.remember(allocator, io, options.store_file, root, &digest);
            try options.writer.print("Trusted {s}{s}\n", .{ root, if (kept) " on this computer (`zigame trust rm <dir>` takes it back)." else " for this run only." });
            try options.writer.flush();
            return .{ .trusted = true, .asked = true, .remembered = kept };
        },
        .untrusted => {
            try trust_prompt.untrustedLine(options.writer, root);
            try options.writer.flush();
            return .{ .trusted = false };
        },
    }
}

/// `zigame trust rm <dir>`: forget the folder `given` names in the list at
/// `store_file`. A folder already deleted is forgotten by the path as typed.
/// Writes the root it looked up into `root_out` (for the message) and answers
/// whether it was listed.
pub fn forget(allocator: Allocator, io: std.Io, store_file: []const u8, given: []const u8, root_out: *std.Io.Writer) !bool {
    // Only the resolved path is freed, as the sentinel slice it came as: a
    // `catch dupe(given)` fallback made the expression `[]u8`, and the real
    // path was then freed one byte short (a crash, found by hand, 2026-09-28).
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, given, allocator) catch null;
    defer if (resolved) |path| allocator.free(path);
    const root: []const u8 = resolved orelse given;
    try root_out.writeAll(root);
    return trusted_projects.forget(allocator, io, store_file, root);
}

test {
    _ = @import("trust_open_tests.zig");
}
