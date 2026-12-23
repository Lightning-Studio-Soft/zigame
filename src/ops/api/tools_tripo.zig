//! The MCP tool table's rows for Tripo on the person's own account (docs/ASSETS.md → "Tripo"): one run of `api.tools`, which `tool_table.zig`
//! joins after the asset rows. The key and the budget are never tools: the
//! person sets them with `zigame tripo key set` and `zigame tripo <dir> budget`.
const api = @import("../api.zig");

const Tool = api.Tool;

/// The pictures and options `tripo_check` and `tripo_generate` share, on one
/// line: the server lists a schema as it is written here.
const picture_properties =
    "\"preset\":{\"type\":\"string\",\"enum\":[\"prop\",\"character\",\"character_part\"],\"description\":\"prop: one picture of an object. character: a whole figure from four views. character_part: one part (a head, a hand) from a shared sheet.\"}," ++
    "\"image\":{\"type\":\"string\",\"description\":\"prop: the one picture, project-relative (art/refs/crate.png): PNG, JPEG or WebP, ideally 1024 px on transparency.\"}," ++
    "\"sheet\":{\"type\":\"string\",\"description\":\"character or character_part: one PNG with four views side by side on transparency (front, left, back, right); zigame cuts it.\"}," ++
    "\"front\":{\"type\":\"string\",\"description\":\"Instead of a sheet: each view as its own picture. front is required, two views at least.\"}," ++
    "\"left\":{\"type\":\"string\"},\"back\":{\"type\":\"string\"},\"right\":{\"type\":\"string\"}," ++
    "\"job\":{\"type\":\"string\",\"description\":\"The job's folder under art/tripo/; omit to name it after the picture.\"}," ++
    "\"model\":{\"type\":\"string\",\"description\":\"Over the preset: a Tripo model version (v3.1-20260211, v3.0-20250812, v2.5-20250123, P1-20260311, P2-20260801).\"}," ++
    "\"quad\":{\"type\":\"boolean\",\"description\":\"Quads instead of triangles (Tripo sends a quad model as FBX).\"}," ++
    "\"face_limit\":{\"type\":\"integer\"},\"texture\":{\"type\":\"boolean\"},\"pbr\":{\"type\":\"boolean\"}," ++
    "\"texture_quality\":{\"type\":\"string\",\"enum\":[\"fast\",\"standard\",\"detailed\",\"extreme\"]}";

const job_schema =
    \\{"type":"object","required":["job"],"properties":{"job":{"type":"string","description":"The job's folder name under art/tripo/ (tripo_jobs lists them)."}}}
;

/// This run of the tool table.
pub const rows = [_]Tool{
    .{ .name = "tripo_check", .description = "Free, local and read-only: check the pictures for a Tripo job and plan it — what would be sent, the preset's options, the credits it is expected to cost, the project's Tripo budget left, whether the person has linked their Tripo account — and the summary to pass to tripo_generate. The answer carries the picture it would send (the sheet, the image or the front view), so the person sees it. Offer Tripo only when the person asks for it or agrees to it (D44); the presets: prop, character, character_part.", .input_schema = "{\"type\":\"object\",\"required\":[\"preset\"],\"properties\":{" ++ picture_properties ++ "}}", .mutates = false },
    .{ .name = "tripo_generate", .description = "Send checked pictures to Tripo on the person's own account. It spends their credits, so the person is asked and the card shows summary. Pass the same pictures and tripo_check's summary unchanged: a different summary, a problem the check found, no key or a spent budget is refused. Writes art/tripo/<job>/job.json; then tripo_poll.", .input_schema = "{\"type\":\"object\",\"required\":[\"preset\",\"summary\"],\"properties\":{\"summary\":{\"type\":\"string\",\"description\":\"tripo_check's summary for these pictures, unchanged.\"}," ++ picture_properties ++ "}}", .mutates = true, .requires_user_interaction = true },
    .{ .name = "tripo_poll", .description = "One look at a Tripo job's task; writes nothing. Its state and progress, the credits it used once done, when to look again, and a timeout after 15 minutes (the task may still finish). When it has finished, tripo_download. In the editor the job is followed on its own (running: no need to poll; the next turn is told when it finishes).", .input_schema = job_schema, .mutates = false },
    .{ .name = "tripo_download", .description = "Bring a finished Tripo job into art/tripo/<job>/: the model (<job>.glb, or <job>.fbx for a quad model; tripo_import takes both) and Tripo's picture of it, with job.json brought up to date (credits used, times). For a task that failed, was refused or expired it records why instead, so the job stops counting against the budget. Costs nothing.", .input_schema = job_schema, .mutates = true },
    .{ .name = "tripo_clean", .description = "Free and local: clean up a downloaded Tripo job's model, a GLB or a quad model's FBX, in Blender on this machine (headless, nothing sent). Worth it where Blender is here; tripo_import takes the download as it came too. Bakes the file's units into metres, turns it turn_degrees about the up axis, scales it to height metres when given, puts its feet at the origin and welds vertices split at UV seams; writes art/tripo/<job>/clean/<job>.glb and art/tripo/<job>/<job>.blend (quads kept, for art_check_mesh), read back by the engine, then drawn by zigame's own renderer from three_quarter, front, left and back into .zigame/captures/views/tripo-<job>/ (the sheet comes back as a picture): look at it with the person before art_check_mesh and tripo_import.", .input_schema = "{\"type\":\"object\",\"required\":[\"job\"],\"properties\":{\"job\":{\"type\":\"string\",\"description\":\"The job's folder name under art/tripo/ (tripo_jobs lists them).\"},\"height\":{\"type\":\"number\",\"description\":\"Scale it to this many metres tall; omit to keep the file's own size.\"},\"turn_degrees\":{\"type\":\"number\",\"description\":\"Turn it about the up axis; Tripo's models face the front already, so 0 unless the person sees otherwise.\"}}}", .mutates = true },
    .{ .name = "tripo_import", .description = "Import a Tripo job's model — the GLB tripo_clean made, else the download, an FBX made into a GLB on the way — into assets/ (models/tripo/ unless into says) through import_assets, credited as generated with Tripo under the terms job.json records. Look at it in zigame's own views (spawn it, screenshot) before using it.", .input_schema = "{\"type\":\"object\",\"required\":[\"job\"],\"properties\":{\"job\":{\"type\":\"string\"},\"into\":{\"type\":\"string\",\"description\":\"The folder under assets/; omit for models/tripo.\"},\"fit_height\":{\"type\":\"number\",\"description\":\"Stand it this many metres tall.\"}}}", .mutates = true },
    .{ .name = "tripo_jobs", .description = "Every Tripo job in the project with its state and credits, the project's Tripo budget and what the jobs have spent, the presets with their options and expected credits, and whether the person has linked their Tripo account (never the key).", .input_schema = "{\"type\":\"object\",\"properties\":{}}", .mutates = false },
};
