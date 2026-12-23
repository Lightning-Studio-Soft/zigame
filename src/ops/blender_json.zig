//! **The JSON shape of the art pipeline's answers** (`blender_status`,
//! `setup_blender`, `blender_run`, `blender_render`, `blender_export`,
//! `art_check_*`), written once and read by the doors that print it: the MCP
//! tools (`mcp/tools.zig`) and `zigame blender … --json`
//! (`cli/blender_command.zig`) — so both say one thing. Core tier, no I/O.
const std = @import("std");
const api = @import("api.zig");

const Stringify = std.json.Stringify;

pub fn writeStatus(json: *Stringify, status: *const api.BlenderStatus) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("found");
    try json.write(status.found);
    try json.objectField("executable");
    try json.write(status.executable);
    try json.objectField("version");
    try json.write(status.version);
    try json.objectField("source");
    try json.write(@tagName(status.source));
    try json.objectField("addon_installed");
    try json.write(status.addon_installed);
    try json.objectField("addon_dir");
    try json.write(status.addon_dir);
    try json.objectField("connected");
    try json.write(status.connected);
    try json.objectField("pinned_version");
    try json.write(status.pinned_version);
    try json.objectField("installable");
    try json.write(status.installable);
    try json.objectField("install_dir");
    try json.write(status.install_dir);
    try json.objectField("art");
    try json.beginArray();
    for (status.art) |file| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(file.path);
        try json.objectField("exports_to");
        try json.write(file.exports_to);
        try json.objectField("exported");
        try json.write(file.exported);
        try json.objectField("sidecar");
        try json.write(file.sidecar);
        if (file.render_only) {
            try json.objectField("render_only");
            try json.write(true);
        }
        try json.endObject();
    }
    try json.endArray();
    if (status.jobs.len > 0) {
        try json.objectField("jobs");
        try json.beginArray();
        for (status.jobs) |*job| try writeJob(json, job, false);
        try json.endArray();
    }
    try json.objectField("problem");
    try json.write(status.problem);
    try json.endObject();
}

/// One Blender job; `whole` with what its script answered and Blender's words.
pub fn writeJob(json: *Stringify, job: *const api.BlenderJob, whole: bool) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("job");
    try json.write(job.id);
    try json.objectField("what");
    try json.write(job.what);
    try json.objectField("file");
    try json.write(job.file);
    if (job.asset_path.len > 0) {
        try json.objectField("asset_path");
        try json.write(job.asset_path);
    }
    if (job.to.len > 0) {
        try json.objectField("to");
        try json.write(job.to);
    }
    try json.objectField("state");
    try json.write(@tagName(job.state));
    try json.objectField("milliseconds");
    try json.write(job.milliseconds);
    if (whole and job.result_json.len > 0) {
        try json.objectField("result");
        try writeRawOrNull(json, job.result_json);
    }
    if (job.problem.len > 0) {
        try json.objectField("problem");
        try json.write(tailText(job.problem, if (whole) 4 * max_stream_chars else max_stream_chars / 8));
    }
    try json.endObject();
}

pub fn writeSetup(json: *Stringify, result: *const api.BlenderSetupResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("installed");
    try json.write(result.installed);
    try json.objectField("already");
    try json.write(result.already);
    try json.objectField("executable");
    try json.write(result.executable);
    try json.objectField("version");
    try json.write(result.version);
    try json.objectField("proof");
    try json.write(result.proof);
    try json.objectField("refused");
    try json.write(result.refused);
    try json.objectField("addon_installed");
    try json.write(result.addon_installed);
    try json.objectField("addon_dir");
    try json.write(result.addon_dir);
    try json.objectField("milliseconds");
    try json.write(result.milliseconds);
    try json.endObject();
}

/// The script's own JSON is inlined, so the numbers stay numbers.
fn writeRawOrNull(json: *Stringify, raw: []const u8) Stringify.Error!void {
    if (raw.len == 0) return json.write(null);
    try json.print("{s}", .{raw});
}

/// Keep the last `limit` bytes of `text`, advancing past any split UTF-8 byte
/// so Python tracebacks at the end of a verbose Blender stream stay intact
/// without dumping 64 KiB into the agent's context.
fn tailText(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var start = text.len - limit;
    while (start < text.len and (text[start] & 0xC0) == 0x80) start += 1;
    return text[start..];
}

const max_stream_chars: usize = 1024;

/// `blender_run`'s and `blender_stage`'s answer: at the start of a job that
/// goes on beside the next calls what it is and where its model will be; at
/// the end everything.
pub fn writeRun(json: *Stringify, result: *const api.BlenderRunResult) Stringify.Error!void {
    if (result.started) return writeStarted(json, result);
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.ok);
    try json.objectField("refused");
    try json.write(result.refused);
    try json.objectField("exit_code");
    try json.write(result.exit_code);
    try json.objectField("mode");
    try json.write(@tagName(result.mode));
    try json.objectField("file");
    try json.write(result.file);
    try json.objectField("stage");
    try json.write(result.stage);
    if (result.script_path.len > 0) {
        try json.objectField("script_path");
        try json.write(result.script_path);
    }
    if (result.asset_path.len > 0) {
        try json.objectField("asset_path");
        try json.write(result.asset_path);
        try json.objectField("asset_bytes");
        try json.write(result.asset_bytes);
    }
    if (result.asset_problem.len > 0) {
        try json.objectField("asset_problem");
        try json.write(tailText(result.asset_problem, max_stream_chars));
    }
    try json.objectField("result");
    try writeRawOrNull(json, result.result_json);
    try json.objectField("stdout");
    try json.write(tailText(result.stdout, max_stream_chars));
    try json.objectField("stderr");
    try json.write(tailText(result.stderr, max_stream_chars));
    try json.objectField("milliseconds");
    try json.write(result.milliseconds);
    try writeSpawned(json, result);
    try json.endObject();
}

/// The entities a stage's `spawn` made, in the order of its rows, or why none.
fn writeSpawned(json: *Stringify, result: *const api.BlenderRunResult) Stringify.Error!void {
    if (result.spawned.len > 0) {
        try json.objectField("spawned");
        try json.write(result.spawned);
    }
    if (result.spawn_note.len > 0) {
        try json.objectField("spawn_note");
        try json.write(result.spawn_note);
    }
}

fn writeStarted(json: *Stringify, result: *const api.BlenderRunResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("started");
    try json.write(true);
    try json.objectField("job");
    try json.write(result.job);
    try json.objectField("what");
    try json.write(if (result.stage.len > 0) result.stage else "script");
    try json.objectField("file");
    try json.write(result.file);
    if (result.script_path.len > 0) {
        try json.objectField("script_path");
        try json.write(result.script_path);
    }
    if (result.asset_path.len > 0) {
        try json.objectField("asset_path");
        try json.write(result.asset_path);
    }
    if (result.to.len > 0) {
        try json.objectField("to");
        try json.write(result.to);
    }
    try writeSpawned(json, result);
    try json.endObject();
}

pub fn writeRender(json: *Stringify, result: *const api.BlenderRenderResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.ok);
    try json.objectField("refused");
    try json.write(result.refused);
    try json.objectField("exit_code");
    try json.write(result.exit_code);
    try json.objectField("out_dir");
    try json.write(result.out_dir);
    try json.objectField("paths");
    try json.write(result.paths);
    try json.objectField("stderr");
    try json.write(tailText(result.stderr, max_stream_chars));
    try json.objectField("milliseconds");
    try json.write(result.milliseconds);
    try json.endObject();
}

pub fn writeExport(json: *Stringify, result: *const api.BlenderExportResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.ok);
    try json.objectField("refused");
    try json.write(result.refused);
    try json.objectField("exit_code");
    try json.write(result.exit_code);
    try json.objectField("asset_path");
    try json.write(result.asset_path);
    try json.objectField("bytes");
    try json.write(result.bytes);
    try json.objectField("primitives");
    try json.write(result.primitives);
    try json.objectField("skins");
    try json.write(result.skins);
    try json.objectField("animations");
    try json.write(result.animations);
    try json.objectField("morph_targets");
    try json.write(result.morph_targets);
    try json.objectField("warnings");
    try json.write(result.warnings);
    try json.objectField("stderr");
    try json.write(tailText(result.stderr, max_stream_chars));
    try json.objectField("milliseconds");
    try json.write(result.milliseconds);
    try json.endObject();
}

pub fn writeCheck(json: *Stringify, result: *const api.ArtCheckResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("kind");
    try json.write(@tagName(result.kind));
    try json.objectField("ok");
    try json.write(result.ok);
    try json.objectField("refused");
    try json.write(result.refused);
    try json.objectField("exit_code");
    try json.write(result.exit_code);
    try json.objectField("report");
    try writeRawOrNull(json, result.report_json);
    try json.objectField("findings");
    try json.beginArray();
    for (result.findings) |finding| {
        try json.beginObject();
        try json.objectField("severity");
        try json.write(@tagName(finding.severity));
        try json.objectField("message");
        try json.write(finding.message);
        try json.objectField("path");
        try json.write(finding.path);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("renders");
    try json.write(result.renders);
    try json.objectField("stderr");
    try json.write(tailText(result.stderr, max_stream_chars));
    try json.objectField("milliseconds");
    try json.write(result.milliseconds);
    try json.endObject();
}

/// One key of an object: its default, then what it does.
fn writeKey(json: *Stringify, key: api.BlenderStageParam) Stringify.Error!void {
    if (key.default.len == 0) return json.write(key.about);
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    try Stringify.encodeJsonStringChars(key.default, json.options, json.writer);
    try json.writer.writeAll("; ");
    try Stringify.encodeJsonStringChars(key.about, json.options, json.writer);
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

/// `blender_stages`' answer: `{"stages": [{"name", "summary"}]}`, and for one
/// stage its `params` (`name`, `type`, `default`, `about`), an object's
/// `keys` (`"ear_length": "fox 0.19, kit 0.2; the ears"`: the default, then
/// what it does) and the stages it `runs`. Lean: what is empty is left out.
pub fn writeStages(json: *Stringify, result: *const api.BlenderStagesResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("stages");
    try json.beginArray();
    for (result.stages) |stage| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(stage.name);
        try json.objectField("summary");
        try json.write(stage.summary);
        if (stage.runs.len > 0) {
            try json.objectField("runs");
            try json.write(stage.runs);
        }
        if (stage.params.len > 0) {
            try json.objectField("params");
            try json.beginArray();
            for (stage.params) |param| {
                try json.beginObject();
                try json.objectField("name");
                try json.write(param.name);
                try json.objectField("type");
                try json.write(param.kind);
                if (param.default.len > 0) {
                    try json.objectField("default");
                    try json.write(param.default);
                }
                try json.objectField("about");
                try json.write(param.about);
                if (param.keys.len > 0) {
                    try json.objectField("keys");
                    try json.beginObject();
                    for (param.keys) |key| {
                        try json.objectField(key.name);
                        try writeKey(json, key);
                    }
                    try json.endObject();
                }
                try json.endObject();
            }
            try json.endArray();
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}
