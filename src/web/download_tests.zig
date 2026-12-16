//! **What a player downloads holds no editor.** The browser module is the whole
//! engine, the ops layer included, so a file an op would write into a project
//! (a template's models, the art pipeline's Python, the docs) lands in every
//! page's download unless its declaration leaves it out of a wasm build.
//! Run in both builds: the browser's list is empty, the native one is not.
const std = @import("std");
const builtin = @import("builtin");
const agent_files = @import("../project/agent_files.zig");
const compiler = @import("../native/compiler.zig");
const editor_icon = @import("../package/editor_icon.zig");
const engine_docs = @import("../project/engine_docs.zig");
const notices = @import("../package/notices.zig");
const scripts = @import("../blender/scripts.zig");
const templates = @import("../project/templates.zig");
const tripo = @import("../tripo/mod.zig");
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

test "a browser build carries none of the files only the editor uses" {
    const bytes = authoringBytes();
    if (builtin.cpu.arch.isWasm()) {
        try std.testing.expectEqual(@as(usize, 0), bytes);
    } else {
        try std.testing.expect(bytes > 3_000_000);
    }
}
