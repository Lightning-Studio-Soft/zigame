//! **What a player downloads holds no editor.** The browser module is the whole
//! engine, the ops layer included, so a file an op would write into a project
//! (a template's models, the art pipeline's Python, the docs) lands in every
//! page's download unless its declaration leaves it out of a wasm build. So does
//! what zigame answers about itself: nobody asks a game in a page.
//! Run in both builds: the browser's list is empty, the native one is not.
const std = @import("std");
const builtin = @import("builtin");
const agent_files = @import("../project/agent_files.zig");
const compiler = @import("../native/compiler.zig");
const editor_icon = @import("../package/editor_icon.zig");
const engine_docs = @import("../project/engine_docs.zig");
const facts = @import("../project/facts.zig");
const features = @import("../project/features.zig");
const notices = @import("../package/notices.zig");
const scripts = @import("../blender/scripts.zig");
const templates = @import("../project/templates.zig");
const tripo = @import("../tripo/mod.zig");
const sheets = @import("../effects/sheets.zig");
const web = @import("../package/web.zig");

/// The bytes of everything only an editor, a build or an agent reads.
fn authoringBytes() usize {
    var total: usize = scripts.lib.len + scripts.bootstrap.len + scripts.addon_init.len + scripts.startup.len;
    for (templates.all) |template| total += filesBytes(template.files);
    for (templates.examples) |template| total += filesBytes(template.files);
    for (scripts.jobs) |script| total += script.source.len;
    for (scripts.checks) |script| total += script.source.len;
    for (scripts.stages) |script| total += script.source.len;
    for (engine_docs.all) |doc| total += doc.bytes.len;
    for (web.page_files) |file| total += file.bytes.len;
    total += agent_files.scripting_reference.len + agent_files.testing_reference.len;
    total += editor_icon.grid_1024_png.len + editor_icon.grid_256_png.len + editor_icon.square_256_png.len;
    return total + notices.third_party.len + compiler.sdk_source.len + tripo.clean_script.len;
}

fn filesBytes(files: []const templates.File) usize {
    var total: usize = 0;
    for (files) |file| total += file.contents.len;
    return total;
}

test "effects: a browser build carries none of their moving pictures: a game brings those it needs" {
    var bytes: usize = 0;
    for (&sheets.all) |*sheet| bytes += sheet.file.len;
    if (builtin.cpu.arch.isWasm()) {
        try std.testing.expectEqual(@as(usize, 0), bytes);
    } else {
        try std.testing.expect(bytes > 1_000_000);
    }
}

/// The bytes of every answer about zigame itself, with the words it is found by.
fn answerBytes() usize {
    var total: usize = 0;
    for ([_][]const features.Feature{ features.all, features.documented }) |list| {
        for (list) |*row| total += row.name.len + row.what.len + row.how.len + row.ask.len + row.also.len;
    }
    for ([_][]const facts.Fact{ facts.all, facts.documented }) |list| {
        for (list) |*row| total += row.name.len + row.answer.len + row.also.len;
    }
    return total;
}

test "a browser build carries no answer about zigame itself" {
    const bytes = answerBytes();
    if (builtin.cpu.arch.isWasm()) {
        try std.testing.expectEqual(@as(usize, 0), bytes);
    } else {
        try std.testing.expect(bytes > 50_000);
    }
}

test "a browser build carries none of the files only the editor uses" {
    const bytes = authoringBytes();
    if (builtin.cpu.arch.isWasm()) {
        try std.testing.expectEqual(@as(usize, 0), bytes);
    } else {
        try std.testing.expect(bytes > 3_000_000);
    }
}
