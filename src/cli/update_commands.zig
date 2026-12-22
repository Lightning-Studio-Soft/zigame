//! `zigame update apply | rollback | channel | finish-msi | new-key | sign`: zigame
//! updating itself, and the maintainer's half, the release's signed list
//! (docs/PACKAGING.md → "zigame updates itself"). `update check` is in
//! `commands.zig`.
const std = @import("std");
const args_mod = @import("args.zig");
const commands = @import("commands.zig");
const package = @import("../package/package.zig");
const updater_window = @import("../updater/window.zig");
const editor_settings = @import("../editor/settings.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const engine = package.update_engine;
const run_mod = package.update_engine_run;
const msi = package.update_engine_msi;
const publish = package.update_engine_publish;
const engine_release = package.engine_release;
const swap = package.update_engine_swap;

pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const rest = invocation.rest();
    switch (invocation.update_action.?) {
        .check => unreachable, // commands.runUpdate
        .apply, .rollback => {
            var found = engine.detectSelf(init.gpa, init.io, .ofProcess(init.environ_map)) catch Found{ .none = .other_layout };
            defer found.deinit(init.gpa);
            var http: package.update.HttpFetcher = undefined;
            const options: run_mod.CommandOptions = .{
                .allocator = init.gpa,
                .io = init.io,
                .found = &found,
                .fetcher = run_mod.httpFetcher(&http, init.gpa, init.io),
                // The list of the channel the person chose (`update channel`).
                .manifest_url = engine.manifestUrl(editor_settings.readCurrent(init.gpa).update_check.channel),
            };
            const done = if (invocation.update_action.? == .apply)
                try run_mod.applyCommand(options, out)
            else
                try run_mod.rollbackCommand(options, out);
            return if (done) exit_ok else exit_failure;
        },
        .channel => return runChannel(init, rest, out),
        .@"finish-msi" => {
            // Windows Installer's progress, and the started zigame's first frame,
            // in the updater window.
            var updater = updater_window.UpdaterWindow.init(init.gpa, init.io);
            defer updater.deinit();
            updater_window.install(&updater);
            defer package.update_engine_window.current = null;
            const start_after = rest.len > 1 and std.mem.eql(u8, rest[1], msi.start_word);
            const outcome = run_mod.finishMsi(.{
                .allocator = init.gpa,
                .io = init.io,
                .folder = rest[0],
                .start_after = start_after,
                .project_dir = if (start_after and rest.len > 2) rest[2] else null,
                .environ = init.environ_map,
            });
            try out.print("zigame update: {s}\n", .{@tagName(outcome)});
            return if (outcome == .installed or outcome == .nothing) exit_ok else exit_failure;
        },
        .@"new-key" => {
            const public = publish.newKey(init.gpa, init.io, rest[0]) catch |err| {
                switch (err) {
                    error.PathAlreadyExists => try out.print("zigame: {s} already exists; a release key is never written over\n", .{rest[0]}),
                    else => try out.print("zigame: the key could not be written to {s}: {s}\n", .{ rest[0], @errorName(err) }),
                }
                return exit_failure;
            };
            try out.print("The secret half is in {s} (readable by you alone): keep it out of every repository.\n", .{rest[0]});
            try out.print("The public half, for src/package/update_release_key.zig:\n{s}\n", .{&public});
            return exit_ok;
        },
        .sign => {
            const signed = publish.signDownloads(.{
                .allocator = init.gpa,
                .io = init.io,
                .folder = rest[0],
                .version = rest[1],
                .key_path = rest[2],
            }) catch |err| {
                switch (err) {
                    error.NotTheReleaseKey => try out.print("zigame: zigame-update.json was not written: the public half of {s} is not the one built into this zigame (src/package/update_release_key.zig), so no installed copy would take the list\n", .{rest[2]}),
                    else => try out.print("zigame: zigame-update.json was not written: {s}\n", .{@errorName(err)}),
                }
                return exit_failure;
            };
            defer init.gpa.free(signed.path);
            try out.print("wrote {s}, signed, for:", .{signed.path});
            for (engine.Kind.all) |kind| {
                if (signed.kinds.contains(kind)) try out.print(" {s}", .{kind.assetName()});
            }
            try out.writeAll("\nA kind whose download is missing from the folder keeps the Download link.\n");
            try out.writeAll(if (signed.checked)
                "The signature was checked with the public key built into this zigame.\n"
            else
                "This zigame has no public key built in, so the signature was not checked.\n");
            return if (signed.kinds.count() > 0) exit_ok else exit_failure;
        },
    }
}

const Found = engine.Found;

/// `zigame update channel [stable|pre-release]`: print the channel, or set it
/// in the person's `editor.json` through `engine_release.setChannel`, the
/// function behind the Settings row and `set_update_channel`. Back on
/// `stable`, a pre-release this install staged for its next start is dropped
/// here: that start puts it in place before any editor could.
fn runChannel(init: std.process.Init, rest: []const []const u8, out: *Writer) !u8 {
    var store = editor_settings.Store.load(init.gpa);
    defer store.deinit();
    const state = &store.current.update_check;
    if (rest.len == 0) {
        try writeChannel(out, state.channel);
        return exit_ok;
    }
    const chosen = engine_release.Channel.parse(rest[0]) orelse {
        try out.print("zigame: {s} names no channel: stable (full releases only) or pre-release (betas and release candidates too)\n", .{rest[0]});
        return exit_failure;
    };
    const changed = engine_release.setChannel(state, chosen);
    store.save();
    try writeChannel(out, chosen);
    if (!changed) return exit_ok;
    if (chosen == .stable) {
        try out.writeAll("Only a full release newer than this zigame is offered now.\n");
        var found = engine.detectSelf(init.gpa, init.io, .ofProcess(init.environ_map)) catch Found{ .none = .other_layout };
        defer found.deinit(init.gpa);
        switch (found) {
            .install => |*install| if (swap.dropPreRelease(init.gpa, init.io, install)) {
                try out.writeAll("The pre-release downloaded for the next start was dropped.\n");
            },
            .none => {},
        }
    } else {
        try out.writeAll("The next check reads betas and release candidates too. Nothing downloads before Update and restart, zigame update apply, or Install updates automatically.\n");
    }
    return exit_ok;
}

fn writeChannel(out: *Writer, channel: engine_release.Channel) !void {
    try out.print("zigame update channel: {s} ({s})\n", .{ channel.word(), switch (channel) {
        .stable => "full releases only",
        .pre_release => "betas and release candidates too",
    } });
}
