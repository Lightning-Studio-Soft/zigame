//! `zigame update apply | rollback | channel | finish-msi | new-key | sign |
//! sign-engines`: zigame updating itself, and the maintainer's half, the
//! release's signed lists (docs/PACKAGING.md → "zigame updates itself").
//! `update check` is in `commands.zig`.
const std = @import("std");
const args_mod = @import("args.zig");
const commands = @import("commands.zig");
const package = @import("../package/package.zig");
const permissions_command = @import("permissions_command.zig");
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
const list_publish = package.engine_list_publish;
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
                    error.NotTheReleaseKey => try out.print("zigame: zigame-update.json was not written: " ++ publish.not_the_release_key ++ "\n", .{rest[2]}),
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
        .@"sign-engines" => {
            const arena = init.arena.allocator();
            // Each was checked as it was parsed.
            const replaced = if (invocation.replaced) |text| (try list_publish.namedIn(arena, text)).? else &.{};
            const result = list_publish.signPins(arena, .{ .io = init.io, .pins = rest[0], .folder = rest[1], .key_path = rest[2], .replaced = replaced }) catch |err| {
                try out.print("zigame: {s} was not written: {s}\n", .{ list_publish.file_name, @errorName(err) });
                return exit_failure;
            };
            return writeSignedList(result, out);
        },
    }
}

/// What `update sign-engines` did: the releases the list names and for which
/// platforms, and what it left out.
pub fn writeSignedList(result: list_publish.Result, out: *Writer) !u8 {
    const signed = switch (result) {
        .signed => |signed| signed,
        .refused => |why| {
            try out.print("zigame: nothing was signed: {s}\n", .{why});
            return exit_failure;
        },
    };
    try out.print("wrote {s}, signed, ", .{signed.path});
    if (signed.past_usual) {
        var buffer: [32]u8 = undefined;
        try out.print("good until {s}", .{when(&buffer, signed.expires)});
    } else try out.print("good for {d} days", .{publish.default_valid_days});
    try out.print(", with {d} release{s}:\n", .{ signed.releases.len, if (signed.releases.len == 1) "" else "s" });
    for (signed.releases) |release| {
        try out.print("  {s}:", .{release.version});
        for (std.enums.values(package.runtimes.Target)) |target| {
            if (release.targets.get(target) != null) try out.print(" {s}", .{target.key()});
        }
        try out.writeByte('\n');
    }
    for (signed.replaced) |one| try out.print("zigame {s} for {s} was replaced: it was {d} bytes, SHA-256 {s}, and is now {d} bytes, SHA-256 {s}\n", .{ one.version, one.target.key(), one.was.size, one.was.sha256, one.is.size, one.is.sha256 });
    for (signed.empty) |version| try out.print("zigame {s} is not in it: its pin names no program (tools/release/engine_list.sh reads the published one)\n", .{version});
    if (signed.past_usual) try out.print("That is past the usual {d} days: the list published before was signed by a clock that was ahead, and a zigame that has it takes only one that ends later.\n", .{publish.default_valid_days});
    return exit_ok;
}

/// `seconds` as `2026-09-27 14:05 UTC`; a clock's nonsense as the last such day.
fn when(buffer: *[32]u8, seconds: i64) []const u8 {
    return permissions_command.when(buffer, @min(seconds, 253_402_300_799));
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
    if (!(try keepChannel(&store, chosen, out) orelse return exit_failure)) return exit_ok;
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

/// Puts `chosen` into the person's file and says so: whether it was another one before. Null when it is not in the file,
/// which `out` has then.
pub fn keepChannel(store: *editor_settings.Store, chosen: engine_release.Channel, out: *Writer) !?bool {
    const changed = engine_release.setChannel(&store.current.update_check, chosen);
    if (!store.saveAndWait()) {
        // Nor when this command ends.
        store.current = store.saved;
        try out.print("zigame: the channel is still {s}: the settings could not be written. Try again in a moment.\n", .{store.saved.update_check.channel.word()});
        return null;
    }
    try writeChannel(out, chosen);
    return changed;
}

fn writeChannel(out: *Writer, channel: engine_release.Channel) !void {
    try out.print("zigame update channel: {s} ({s})\n", .{ channel.word(), switch (channel) {
        .stable => "full releases only",
        .pre_release => "betas and release candidates too",
    } });
}

test {
    _ = @import("update_commands_tests.zig");
}
