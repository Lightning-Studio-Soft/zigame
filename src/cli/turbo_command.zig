//! **`zigame turbo ls | check <policy> | log [run-id] | new <policy>`**: the terminal's door
//! to Turbo mode's own files: the
//! policies in this user's config folder and the run logs in their state
//! folder, and a new policy copied from safe for the person to edit (`new`,
//! never over a file). Turning Turbo mode on is the editor's (Settings >
//! Permissions, `--turbo`, `/turbo`); no agent tool reaches any of it.
const std = @import("std");
const args_mod = @import("args.zig");
const turbo = @import("../agent/turbo.zig");
const turbo_report = @import("../agent/turbo_report.zig");

const Writer = std.Io.Writer;

pub const exit_ok: u8 = 0;
/// The policy does not load, there is no such run, or no policy was made (the
/// reason is printed).
pub const exit_failure: u8 = 1;

pub fn run(init: std.process.Init, invocation: args_mod.Invocation, out: *Writer) !u8 {
    const gpa = init.gpa;
    switch (invocation.turbo_action.?) {
        .ls => {
            const dir = turbo.policiesDir(gpa);
            defer if (dir) |path| gpa.free(path);
            try turbo_report.writeList(out, gpa, init.io, dir);
        },
        .check => {
            const dir = turbo.policiesDir(gpa);
            defer if (dir) |path| gpa.free(path);
            if (!try turbo_report.writeCheck(out, gpa, init.io, dir, invocation.rest()[0])) return exit_failure;
        },
        .new => {
            const dir = turbo.policiesDir(gpa);
            defer if (dir) |path| gpa.free(path);
            if (!try turbo_report.writeNew(out, gpa, init.io, dir, invocation.rest()[0])) return exit_failure;
        },
        .log => {
            const dir = turbo.logsDir(gpa);
            defer if (dir) |path| gpa.free(path);
            const id: ?[]const u8 = if (invocation.rest().len > 0) invocation.rest()[0] else null;
            if (!try turbo_report.writeLogs(out, gpa, init.io, dir, id)) return exit_failure;
        },
    }
    return exit_ok;
}
