//! **The JSON spelling of the publish answers**: `plan_publish`,
//! `publish`, `upload_release` and `connect_itch`, written once and read by the doors that
//! print them — the MCP tools and `zigame publish --json` — so the agent and a
//! script parse the same bytes (the pattern of `history_json.zig`).
const std = @import("std");
const api = @import("api.zig");

const Stringify = std.json.Stringify;

/// `plan_publish`'s answer as one object.
pub fn writePlan(out: *Stringify, plan: *const api.PublishPlan) Stringify.Error!void {
    try out.beginObject();
    try field(out, "name", plan.name);
    try field(out, "current_version", plan.current_version);
    try field(out, "last_release", plan.last_release);
    try field(out, "version", plan.version);
    try out.objectField("next");
    try out.beginObject();
    try field(out, "patch", plan.next_patch);
    try field(out, "minor", plan.next_minor);
    try field(out, "major", plan.next_major);
    try out.endObject();
    try field(out, "suggested_bump", @tagName(plan.suggested_bump));
    try out.objectField("changelog");
    try out.write(plan.changelog);
    try out.objectField("targets");
    try writeTargets(out, plan.targets);
    try out.objectField("other_targets");
    try writeTargets(out, plan.others);
    try field(out, "icon", plan.icon);
    try field(out, "icon_problem", plan.icon_problem);
    try field(out, "update_url", plan.update_url);
    try out.objectField("has_update_key");
    try out.write(plan.has_update_key);
    try field(out, "itch", plan.itch);
    try out.objectField("butler");
    try out.beginObject();
    try field(out, "state", @tagName(plan.butler));
    try field(out, "path", plan.butler_path);
    try field(out, "message", plan.butler_message);
    try out.endObject();
    try out.objectField("problems");
    try out.write(plan.problems);
    try field(out, "folder", plan.folder);
    try out.objectField("released");
    try out.write(plan.released);
    try out.endObject();
}

/// `publish`'s answer as one object: every artefact with its path, size and
/// sha256, the skipped targets and the warnings.
pub fn writeReport(out: *Stringify, report: *const api.PublishReport) Stringify.Error!void {
    try out.beginObject();
    try field(out, "name", report.name);
    try field(out, "version", report.version);
    try field(out, "previous_version", report.previous_version);
    try field(out, "tag", report.tag);
    try field(out, "checkpoint", report.checkpoint);
    try field(out, "folder", report.folder);
    try out.objectField("changelog");
    try out.write(report.changelog);
    try field(out, "launcher", report.launcher);
    try field(out, "launcher_mode", report.launcher_mode);
    try out.objectField("artefacts");
    try out.beginArray();
    for (report.artefacts) |artefact| {
        try out.beginObject();
        try field(out, "kind", @tagName(artefact.kind));
        try out.objectField("target");
        if (artefact.target) |target| try out.write(target.text()) else try out.write(null);
        try field(out, "path", artefact.path);
        try out.objectField("size");
        try out.write(artefact.size);
        try field(out, "sha256", artefact.sha256);
        try out.objectField("uploads");
        try out.write(artefact.uploads);
        try out.objectField("signing");
        if (artefact.signing) |signed| try out.write(@tagName(signed)) else try out.write(null);
        try field(out, "signing_note", artefact.signing_note);
        try out.endObject();
    }
    try out.endArray();
    try out.objectField("skipped");
    try out.beginArray();
    for (report.skipped) |skip| {
        try out.beginObject();
        try field(out, "target", skip.target.text());
        try field(out, "reason", skip.reason);
        try out.endObject();
    }
    try out.endArray();
    try out.objectField("warnings");
    try out.write(report.warnings);
    try out.endObject();
}

/// `upload_release`'s answer: each push with its command line and outcome.
pub fn writeUpload(out: *Stringify, report: *const api.UploadReport) Stringify.Error!void {
    try out.beginObject();
    try field(out, "version", report.version);
    try field(out, "itch", report.itch);
    try out.objectField("ok");
    try out.write(report.ok());
    try out.objectField("pushes");
    try out.beginArray();
    for (report.pushes) |push| {
        try out.beginObject();
        try field(out, "target", push.target.text());
        try field(out, "channel", push.channel);
        try field(out, "file", push.file);
        try out.objectField("argv");
        try out.write(push.argv);
        try out.objectField("ok");
        try out.write(push.ok);
        try out.objectField("exit_code");
        try out.write(push.exit_code);
        try out.objectField("build_id");
        try out.write(push.build_id);
        try field(out, "output", push.output);
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
}

/// `connect_itch`'s answer: where butler is, whether this call installed it
/// (and how it was checked), whether it is logged in, and what stopped it.
pub fn writeConnect(out: *Stringify, report: *const api.ConnectReport) Stringify.Error!void {
    try out.beginObject();
    try out.objectField("ok");
    try out.write(report.ok());
    try field(out, "butler", report.butler_path);
    try out.objectField("installed");
    try out.write(report.installed);
    try field(out, "version", report.version);
    try field(out, "proof", report.proof);
    try out.objectField("logged_in");
    try out.write(report.logged_in);
    try field(out, "login_link", report.login_link);
    try field(out, "problem", report.problem);
    try out.endObject();
}

fn writeTargets(out: *Stringify, targets: []const api.PublishTargetPlan) Stringify.Error!void {
    try out.beginArray();
    for (targets) |target| {
        try out.beginObject();
        try field(out, "target", target.target.text());
        try field(out, "launcher", target.launcher);
        try field(out, "reason", target.reason);
        try field(out, "note", target.note);
        try field(out, "channel", target.channel);
        try out.endObject();
    }
    try out.endArray();
}

fn field(out: *Stringify, name: []const u8, value: []const u8) Stringify.Error!void {
    try out.objectField(name);
    try out.write(value);
}

/// One sentence per refusal, for a tool result and the CLI: what is wrong and
/// what to do about it.
pub fn describeError(err: api.PublishError) []const u8 {
    return switch (err) {
        error.PlayInProgress => "PlayInProgress: the game is playing; stop it, then publish",
        error.ProjectInvalid => "ProjectInvalid: check finds errors in the project (run check); nothing was built",
        error.VersionNotNewer => "VersionNotNewer: that version is not newer than the last release, so installed copies would never update to it; bump the version",
        error.AlreadyReleased => "AlreadyReleased: that version is already released (its v<version> tag exists); bump the version",
        error.NoSigningKey => "NoSigningKey: publish.update_url is set but the project has no update key; run `zigame build <dir> --new-update-key` once, or, where the history holds the old one, bring that back (plan_publish says which)",
        error.NothingToBuild => "NothingToBuild: none of publish.targets can be built on this machine (another OS's target needs its runtime)",
        error.NoRelease => "NoRelease: no release of that version is built; publish first",
        error.ButlerMissing => "ButlerMissing: butler is not installed; Connect itch.io in /publish (or `zigame publish <dir> connect`) installs it from itch.io, or put your own on PATH (or set ZIGAME_BUTLER)",
        error.NotLoggedIn => "NotLoggedIn: butler is not logged in; Connect itch.io in /publish (or `zigame publish <dir> connect`) runs `butler login` (or set BUTLER_API_KEY)",
        error.NoItchTarget => "NoItchTarget: no itch.io page is set; set publish.itch to user/game",
        error.SigningFailed => "SigningFailed: your signing setup could not sign this release, so the build stopped and nothing was published; the signing tool's own words are in the log (`zigame signing ls` shows the setup)",
        error.NotFound => "NotFound: not found",
        error.InvalidComponent => "InvalidComponent",
        error.InvalidField => "InvalidField: a version or a setting is not valid (see logs)",
        error.InvalidJson => "InvalidJson: malformed JSON in the request",
        error.NewerFile => "NewerFile: a newer zigame wrote that file, so it is left as it is (see logs)",
        error.IoFailed => "IoFailed: file system failure (see logs)",
        error.NotSupported => "NotSupported: this engine cannot publish",
        error.RenderFailed => "RenderFailed",
        error.CardRefused => "CardRefused",
        error.GitFailed => "GitFailed: git is missing or the command failed (see logs)",
        error.OutOfMemory => "OutOfMemory",
    };
}
