//! **`/publish` — one sheet from the project to a thing a friend can play**
//! (docs/PACKAGING.md →
//! "Publishing from the editor").
//!
//! A transient glass sheet like `/scenes` and `/settings`. Top to bottom:
//!
//!   * **Version** — what project.json says now, what this release will be,
//!     and Keep / Patch / Minor / Major (each button says the version it
//!     gives);
//!   * **Targets** — Windows (the single `.exe`), Installer, Linux, macOS; a
//!     toggle writes `publish.targets` (one direct edit), and a target this
//!     machine cannot build says why;
//!   * **Icon** — the project's icon (from `/settings` → Game → Project
//!     details) as the `.exe` and the window will carry it;
//!   * **itch.io** — the page, `user/game`, saved with its own button;
//!   * **Changes** — the changelog this release will carry: the checkpoint
//!     captions since the last release;
//!   * **GitHub** — "Publish from GitHub" (`write_publish_workflow`);
//!   * **Signing** — who signs this machine's builds ("signed with" the
//!     certificate, "signed as" the Developer ID), or, where nobody does, what
//!     players meet — `signing.reality` word for word (SmartScreen for a
//!     Windows target, Gatekeeper for macOS) and what signing costs. Read from
//!     `signing.readStatus`, what the `get_signing` tool answers, whenever the
//!     sheet re-plans — never per frame (it reads a file and searches PATH);
//!   * **Build** (its progress, then every artefact with Reveal and Copy path)
//!     and the itch.io row: **Connect itch.io** while butler is missing or not
//!     logged in (D25 as amended 2026-09-27), then **Upload to itch.io** (what
//!     is missing, its progress, then each channel's build number).
//!
//! Everything it knows is `plan_publish`; everything it does is one of the
//! publish ops — `set_publish_settings`, `publish`, `upload_release`,
//! `connect_itch` — the ones `zigame publish` calls. Nothing here decides a
//! version, a changelog or whether a target can be built.
//!
//! **Connect itch.io** is two steps of `connect_itch`, taken from the frame:
//! when no butler is found, the install (`publish_ops.installButler`: broth,
//! Authenticode or the pinned checksum, the per-user tools folder, never
//! PATH) runs at the top of the frame after the click, like Build; then
//! `butler login` starts in the background (`publish_ops.startLogin`) — it
//! opens the browser itself — and the sheet shows its link (shortened, with
//! Copy link) and polls each frame for the key it writes. The upload is a
//! `publish_ops.UploadJob` stepped once a frame: each push's progress and,
//! when it ends, its build number. Both keep going if the sheet is closed
//! and are picked up when it opens again; the editor's exit stops them.
//!
//! **Build blocks the frame it runs in**: the button's frame draws the
//! progress line; the op runs at the top of the next frame, which waits for it
//! (seconds); the frame after shows the answer. So does the install (a 10 MB
//! download).
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const publish_settings = @import("../project/publish_settings.zig");
const icon_mod = @import("../project/icon.zig");
const icon_formats = @import("../package/icon_formats.zig");
const blocking_io = @import("../util/blocking_io.zig");
const program_path = @import("../util/program_path.zig");
const signing = @import("../package/signing.zig");
const publish_ops = @import("../ops/publish_ops.zig");
const thumbnail = @import("thumbnail.zig");
const log = @import("../util/log.zig").scoped(.publish);

const Allocator = std.mem.Allocator;
const Target = publish_settings.Target;

/// The tag the sheet's panel carries.
pub const sheet_tag = "publish-sheet";
pub const close_tag = "publish.close";
pub const version_tag = "publish.version";
pub const changelog_tag = "publish.changelog";
/// The lines under Targets: why a ticked target cannot be built here, or
/// what building it does first.
pub const target_notes_tag = "publish.target-notes";
/// The Built list: a row per artefact, then the release's warnings.
pub const built_tag = "publish.built";
pub const icon_tag = "publish.icon";
pub const itch_field_tag = "publish.itch";
pub const itch_save_tag = "publish.itch-save";
pub const build_tag = "publish.build";
pub const progress_tag = "publish.progress";
pub const problem_tag = "publish.problem";
pub const upload_tag = "publish.upload";
pub const upload_problem_tag = "publish.upload-problem";
pub const upload_result_tag = "publish.upload-result";
/// **Connect itch.io** (and, while butler logs in, Cancel login).
pub const connect_tag = "publish.connect";
/// Why the last Connect stopped short.
pub const connect_problem_tag = "publish.connect-problem";
/// "Log in on itch.io in your browser…" with the link, while butler waits.
pub const login_link_tag = "publish.login-link";
/// Copy the whole login link.
pub const copy_link_tag = "publish.copy-link";
/// "Connected: butler is logged in…", once a Connect finished.
pub const connected_tag = "publish.connected";
/// "Publish from GitHub": `write_publish_workflow`.
pub const github_tag = "publish.github";
/// What the GitHub button did, or why it could not.
pub const github_result_tag = "publish.github-result";
/// The Signing row's words: who signs, or the SmartScreen /
/// Gatekeeper reality.
pub const signing_tag = "publish.signing";

/// The op the "Publish from GitHub" button calls (the cross-platform
/// stream's).
pub const github_op = "write_publish_workflow";
/// Sheet size, logical pixels.
pub const sheet_width: f32 = 640;
pub const sheet_height: f32 = 640;

/// Rows the artefact list holds (a release is a handful of files).
pub const max_artefacts: usize = 16;
/// Changelog lines the sheet shows; the rest are counted.
pub const max_changelog_lines: usize = 12;

/// One tag per target toggle.
pub fn targetTag(target: Target) []const u8 {
    return switch (target) {
        inline else => |known| "publish.target." ++ @tagName(known),
    };
}

/// One tag per bump button.
pub fn bumpTag(bump: api.PublishBump) []const u8 {
    return switch (bump) {
        inline else => |known| "publish.bump." ++ @tagName(known),
    };
}

fn rowTag(comptime prefix: []const u8, index: usize) []const u8 {
    const tags = comptime blk: {
        @setEvalBranchQuota(20_000);
        var list: [max_artefacts][]const u8 = undefined;
        for (0..max_artefacts) |row| list[row] = prefix ++ std.fmt.comptimePrint("{d}", .{row});
        break :blk list;
    };
    return tags[index];
}

/// The Reveal button of artefact row `index`.
pub fn revealTag(index: usize) []const u8 {
    return rowTag("publish.reveal.", index);
}

/// The Copy path button of artefact row `index`.
pub fn copyTag(index: usize) []const u8 {
    return rowTag("publish.copy.", index);
}

/// **Where Reveal and Copy path go in a test**: the file manager and the
/// clipboard belong to the person whose desktop the test runs on, so a test
/// points the sheet at one of these and reads the paths back.
pub const Recorder = struct {
    copied_buffer: [1024]u8 = undefined,
    copied_len: usize = 0,
    revealed_buffer: [1024]u8 = undefined,
    revealed_len: usize = 0,

    pub fn copied(self: *const Recorder) []const u8 {
        return self.copied_buffer[0..self.copied_len];
    }

    pub fn revealed(self: *const Recorder) []const u8 {
        return self.revealed_buffer[0..self.revealed_len];
    }

    fn keep(buffer: []u8, length: *usize, text: []const u8) void {
        length.* = @min(text.len, buffer.len);
        @memcpy(buffer[0..length.*], text[0..length.*]);
    }
};

/// What the sheet asked the preview to do.
pub const Outcome = union(enum) {
    none,
    close,
    /// A publish setting changed (a target, the itch.io page): one direct
    /// edit, captioned `Publish settings: …` so no changelog lists it.
    edited: []const u8,
    /// A build is about to run: commit what is owed first, so the release's
    /// checkpoint holds the release and nothing else.
    building,
    /// A release was built (the op made its own checkpoint): a note.
    released: []const u8,
    /// An upload finished: a note.
    uploaded: []const u8,
    /// The GitHub workflow was written (its op made its own checkpoint): a
    /// note.
    workflow: []const u8,
    /// Connect itch.io finished: butler is installed and logged in. A note.
    connected: []const u8,
};

/// What the sheet is doing between frames.
pub const Phase = enum {
    idle,
    /// Build was clicked: this frame drew the progress, the next one builds.
    build_requested,
    /// Upload was clicked: likewise, and the next one starts the pushes.
    upload_requested,
    /// The pushes run (`PublishSheet.upload_job`), stepped once a frame.
    uploading,
    /// Connect was clicked with no butler: the next frame installs it.
    install_requested,
};

pub const PublishSheet = struct {
    open: bool = false,
    /// What `plan_publish` answered for the selected bump.
    plan: ?api.PublishPlan = null,
    /// The play state `plan` was read under: Play or Stop since then reads
    /// it again, so "The game is playing: stop it first." comes and goes
    /// with the game (F18).
    plan_play_state: api.PlayState = .stopped,
    /// The last build's report, until the sheet closes or builds again.
    report: ?api.PublishReport = null,
    /// The last upload's report.
    upload: ?api.UploadReport = null,
    /// The bump the version buttons have selected.
    bump: api.PublishBump = .none,
    phase: Phase = .idle,
    /// The status line under Build: a refusal, or a signing tool's own words
    /// (several lines of them), cut to fit.
    problem_buffer: [1024]u8 = undefined,
    problem_len: usize = 0,
    caption_buffer: [160]u8 = undefined,
    caption_len: usize = 0,
    /// The itch.io field's text.
    itch_buffer: [publish_settings.max_itch_bytes + 1]u8 = @splat(0),
    /// The icon this plan shows, as a small PNG; null when there is none.
    /// Borrowed from `icons`.
    icon_png: ?[]const u8 = null,
    /// Every icon the sheet has drawn this session, each at ONE address for
    /// good: dvui keys its texture cache on the bytes' pointer, so freed and
    /// reallocated bytes could draw one picture for another
    /// (`asset_thumbs.zig`, rule 3). A replaced icon FILE under the same path
    /// keeps its old picture until the editor restarts.
    icons: IconCache = .{},
    /// What "Publish from GitHub" answered last ("" before it is pressed).
    github_buffer: [320]u8 = undefined,
    github_len: usize = 0,
    github_ok: bool = false,
    /// Tests point this at a recorder; null reveals and copies for real.
    recorder: ?*Recorder = null,
    /// The Signing row, as `refresh` last read it.
    signing: SigningSlot = .{},
    /// `butler login` under way (Connect itch.io); kept across a close.
    login: ?*publish_ops.LoginWatch = null,
    /// That butler ended without a key (the sheet still watches for one).
    login_ended: bool = false,
    /// The pushes under way (Upload); kept across a close.
    upload_job: ?*publish_ops.UploadJob = null,
    /// What the last Connect said: a problem, or "Connected…".
    connect_buffer: [640]u8 = undefined,
    connect_len: usize = 0,
    connect_ok: bool = false,

    /// Open the sheet, preselecting the bump the plan suggests. A login or
    /// an upload started before a close is picked up where it is.
    pub fn show(self: *PublishSheet, session: *Session, allocator: Allocator) void {
        self.open = true;
        self.phase = if (self.upload_job != null) .uploading else .idle;
        self.problem_len = 0;
        if (self.login == null) self.connect_len = 0;
        self.dropUpload();
        self.bump = .none;
        self.refresh(session, allocator);
        const suggested = if (self.plan) |plan| plan.suggested_bump else .none;
        if (suggested != self.bump) {
            self.bump = suggested;
            // ⚠ This frees the plan read above: nothing may keep a slice of it
            // across the call (the itch.io field once copied its page out of
            // the freed arena — garbage in a text entry, and dvui's UTF-8
            // decoder panicked on it the next frame).
            self.refresh(session, allocator);
        }
        self.itch_buffer = @splat(0);
        if (self.plan) |plan| {
            const itch = plan.itch[0..@min(plan.itch.len, self.itch_buffer.len - 1)];
            @memcpy(self.itch_buffer[0..itch.len], itch);
        }
        self.loadIcon(session, allocator);
    }

    /// Close and forget everything read (the icon pictures stay: see `icons`).
    pub fn close(self: *PublishSheet) void {
        self.open = false;
        self.phase = .idle;
        self.forget();
    }

    fn forget(self: *PublishSheet) void {
        if (self.plan) |*plan| plan.deinit();
        self.plan = null;
        if (self.report) |*report| report.deinit();
        self.report = null;
        self.dropUpload();
        self.icon_png = null;
    }

    /// Free everything, the icon pictures too (the preview's `deinit`). A
    /// login still waiting and a push still running are stopped.
    pub fn deinit(self: *PublishSheet) void {
        self.forget();
        self.icons.deinit();
        self.stopLogin();
        if (self.upload_job) |job| job.cancel();
        self.upload_job = null;
    }

    fn stopLogin(self: *PublishSheet) void {
        if (self.login) |watch| watch.destroy();
        self.login = null;
        self.login_ended = false;
    }

    fn dropUpload(self: *PublishSheet) void {
        if (self.upload) |*uploaded| uploaded.deinit();
        self.upload = null;
    }

    /// Re-read the plan for the selected bump — after every change — and
    /// with it who signs this machine's builds (the targets decide which
    /// platforms the Signing row speaks of).
    pub fn refresh(self: *PublishSheet, session: *Session, allocator: Allocator) void {
        if (self.plan) |*old| old.deinit();
        self.plan_play_state = session.play_state;
        self.plan = session.ops().planPublish(allocator, .{ .bump = self.bump }) catch |err| blk: {
            log.warn("/publish: {s}", .{@errorName(err)});
            self.setProblem("The publish plan could not be read ({s}).", .{@errorName(err)});
            break :blk null;
        };
        self.readSigning(session, allocator);
    }

    /// The Signing row from the person's setup: `signing.readStatus` over
    /// `Session.signingSetup()`, the same answer `get_signing` gives.
    fn readSigning(self: *PublishSheet, session: *Session, allocator: Allocator) void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const status = signing.readStatus(arena_state.allocator(), session.io, session.signingSetup()) catch |err| {
            log.warn("/publish: the signing setup: {s}", .{@errorName(err)});
            self.signing = .{};
            self.signing.add(.problem, "Whether signing is set up on this machine could not be read ({s}).", .{@errorName(err)});
            return;
        };
        self.signing = composeSigning(&status, .{
            .windows = self.targetOn(.windows) or self.targetOn(.installer),
            .macos = self.targetOn(.macos),
        });
    }

    /// The Signing row's words as drawn, one paragraph per line.
    pub fn signingText(self: *const PublishSheet) []const u8 {
        return self.signing.text();
    }

    /// The icon preview: the project's icon at 64 px, from the same loader
    /// the build uses.
    fn loadIcon(self: *PublishSheet, session: *Session, allocator: Allocator) void {
        _ = allocator;
        self.icon_png = null;
        const plan = self.plan orelse return;
        if (plan.icon.len == 0 or plan.icon_problem.len > 0) return;
        self.icon_png = self.icons.get(session, plan.icon);
    }

    /// Whether the icon preview is drawn.
    pub fn iconShown(self: *const PublishSheet) bool {
        return self.icon_png != null;
    }

    /// Whether a publish builds `target`.
    pub fn targetOn(self: *const PublishSheet, target: Target) bool {
        const plan = self.plan orelse return false;
        for (plan.targets) |row| {
            if (row.target == target) return true;
        }
        return false;
    }

    /// The row of the artefact list that shows `kind`, or null.
    pub fn artefactIndex(self: *const PublishSheet, kind: api.PublishArtefactKind) ?usize {
        const report = self.report orelse return null;
        for (report.artefacts[0..@min(report.artefacts.len, max_artefacts)], 0..) |artefact, index| {
            if (artefact.kind == kind) return index;
        }
        return null;
    }

    /// The problem line's text ("" when there is none).
    pub fn problemText(self: *const PublishSheet) []const u8 {
        return self.problem_buffer[0..self.problem_len];
    }

    /// Why Upload cannot run now ("" when it can).
    pub fn uploadProblemText(self: *const PublishSheet) []const u8 {
        const plan = self.plan orelse return "The publish plan could not be read.";
        if (!plan.released) return "Build first: nothing is built for this version yet.";
        return plan.butler_message;
    }

    /// Set the status line; words that do not fit are cut with an ellipsis
    /// (a signing tool can say a lot, and its first lines are what matter).
    fn setProblem(self: *PublishSheet, comptime format: []const u8, args: anytype) void {
        const ellipsis = "…";
        var writer: std.Io.Writer = .fixed(self.problem_buffer[0 .. self.problem_buffer.len - ellipsis.len]);
        const cut = if (writer.print(format, args)) |_| false else |_| true;
        var length = writer.buffered().len;
        if (cut) {
            // Never end inside a UTF-8 sequence: dvui's decoder refuses one.
            length = @import("../ops/publish_ops.zig").wholeCharacters(&self.problem_buffer, length);
            @memcpy(self.problem_buffer[length..][0..ellipsis.len], ellipsis);
            length += ellipsis.len;
        }
        self.problem_len = length;
    }

    fn caption(self: *PublishSheet, comptime format: []const u8, args: anytype) []const u8 {
        const text = std.fmt.bufPrint(&self.caption_buffer, format, args) catch "Publish settings changed";
        self.caption_len = text.len;
        return self.caption_buffer[0..self.caption_len];
    }

    // ─── The actions ────────────────────────────────────────────────────

    fn selectBump(self: *PublishSheet, session: *Session, allocator: Allocator, bump: api.PublishBump) void {
        self.bump = bump;
        self.problem_len = 0;
        self.refresh(session, allocator);
    }

    /// Turn one target on or off: `set_publish_settings` with the whole list.
    fn toggleTarget(self: *PublishSheet, session: *Session, allocator: Allocator, target: Target) Outcome {
        var list: [publish_settings.max_targets]Target = undefined;
        var count: usize = 0;
        const turning_on = !self.targetOn(target);
        for (publish_settings.all_targets) |candidate| {
            const on = if (candidate == target) turning_on else self.targetOn(candidate);
            if (!on) continue;
            list[count] = candidate;
            count += 1;
        }
        if (count == 0) {
            self.setProblem("Keep at least one target: a release has to build something.", .{});
            return .none;
        }
        var json_buffer: [160]u8 = undefined;
        var words_buffer: [96]u8 = undefined;
        var json: std.Io.Writer = .fixed(&json_buffer);
        var words: std.Io.Writer = .fixed(&words_buffer);
        json.writeAll("{\"targets\":[") catch return .none;
        for (list[0..count], 0..) |listed, index| {
            if (index > 0) {
                json.writeAll(",") catch return .none;
                words.writeAll(", ") catch return .none;
            }
            json.print("\"{s}\"", .{listed.text()}) catch return .none;
            words.writeAll(listed.text()) catch return .none;
        }
        json.writeAll("]}") catch return .none;
        session.ops().setPublishSettings(json.buffered()) catch {
            self.setProblem("The targets could not be saved (see the log).", .{});
            return .none;
        };
        self.problem_len = 0;
        self.refresh(session, allocator);
        return .{ .edited = self.caption("Publish settings: targets {s}", .{words.buffered()}) };
    }

    fn saveItch(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        const typed = std.mem.trim(u8, std.mem.sliceTo(&self.itch_buffer, 0), " \t");
        if (!publish_settings.validItchPage(typed)) {
            self.setProblem("An itch.io page is user/game: letters, digits, - and _ on each side of one /.", .{});
            return .none;
        }
        var json_buffer: [publish_settings.max_itch_bytes + 32]u8 = undefined;
        const json = if (typed.len == 0)
            std.fmt.bufPrint(&json_buffer, "{{\"itch\":null}}", .{}) catch return .none
        else
            std.fmt.bufPrint(&json_buffer, "{{\"itch\":\"{s}\"}}", .{typed}) catch return .none;
        session.ops().setPublishSettings(json) catch {
            self.setProblem("The itch.io page could not be saved (see the log).", .{});
            return .none;
        };
        self.problem_len = 0;
        self.refresh(session, allocator);
        return .{ .edited = if (typed.len == 0) self.caption("Publish settings: no itch.io page", .{}) else self.caption("Publish settings: itch.io {s}", .{typed}) };
    }

    /// The build, run at the top of the frame after the click.
    fn runBuild(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        self.phase = .idle;
        if (self.report) |*old| old.deinit();
        self.report = null;
        self.dropUpload();
        const built = session.ops().publish(allocator, .{ .bump = self.bump }) catch |err| {
            const words = session.publish_failure.text();
            if (err == error.SigningFailed and words.len > 0) {
                // D27: the signing tool's own words, not a code.
                self.setProblem("Signing failed, so nothing was published: {s}", .{words});
            } else {
                self.setProblem("{s}", .{@import("../ops/publish_json.zig").describeError(err)});
            }
            self.refresh(session, allocator);
            return .none;
        };
        self.report = built;
        self.problem_len = 0;
        // The version moved; what is published now is what the plan starts
        // from, and a second click would bump again.
        self.bump = .none;
        self.refresh(session, allocator);
        if (self.plan) |plan| {
            if (plan.suggested_bump != self.bump) {
                self.bump = plan.suggested_bump;
                self.refresh(session, allocator);
            }
        }
        return .{ .released = self.caption("Released {s} {s} into {s}", .{ built.name, built.version, built.folder }) };
    }

    /// The frame after Upload's click: `upload_release`'s checks and its
    /// first push (`publish_ops.UploadJob`); the rest are `stepUpload`'s.
    fn startUpload(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        if (self.upload_job) |old| {
            old.cancel();
            self.upload_job = null;
        }
        self.phase = .idle;
        self.dropUpload();
        const job = publish_ops.UploadJob.start(session, allocator, .{}) catch |err| {
            self.setProblem("{s}", .{@import("../ops/publish_json.zig").describeError(err)});
            return .none;
        };
        self.upload_job = job;
        self.phase = .uploading;
        return self.stepUpload();
    }

    /// Once a frame while the pushes run: the next push, or the report.
    fn stepUpload(self: *PublishSheet) Outcome {
        const job = self.upload_job orelse return .none;
        const done = job.step() catch {
            job.cancel();
            self.upload_job = null;
            self.phase = .idle;
            self.setProblem("The upload ran out of memory; nothing more was pushed.", .{});
            return .none;
        };
        if (!done) return .none;
        self.upload_job = null;
        self.phase = .idle;
        self.dropUpload();
        const uploaded = job.finish();
        self.upload = uploaded;
        if (!uploaded.ok() and uploaded.pushes.len > 0) {
            const first = for (uploaded.pushes) |push| {
                if (!push.ok) break push;
            } else uploaded.pushes[0];
            self.setProblem("butler could not push to {s}:{s}: {s}", .{ uploaded.itch, first.channel, first.output });
            return .none;
        }
        self.problem_len = 0;
        return .{ .uploaded = self.caption("Uploaded {s} to {s}", .{ uploaded.version, uploaded.itch }) };
    }

    /// The result line: each channel's build number.
    pub fn uploadText(self: *const PublishSheet, buffer: []u8) []const u8 {
        const uploaded = self.upload orelse return "";
        if (!uploaded.ok()) return "The upload failed: see the line above.";
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print("Uploaded {s} to {s}:", .{ uploaded.version, uploaded.itch }) catch return writer.buffered();
        for (uploaded.pushes, 0..) |push, index| {
            writer.print("{s} {s}", .{ if (index > 0) "," else "", push.channel }) catch return writer.buffered();
            if (push.build_id) |build| {
                writer.print(" build {d}", .{build}) catch return writer.buffered();
            } else {
                writer.writeAll(" (butler named no build)") catch return writer.buffered();
            }
        }
        writer.writeAll(". itch.io processes a build before players can download it.") catch {};
        return writer.buffered();
    }

    // ─── Connect itch.io ────────────────────────────────────────────────

    /// What the last Connect said ("" before one).
    pub fn connectText(self: *const PublishSheet) []const u8 {
        return self.connect_buffer[0..self.connect_len];
    }

    fn setConnect(self: *PublishSheet, ok: bool, comptime format: []const u8, args: anytype) void {
        const ellipsis = "…";
        var writer: std.Io.Writer = .fixed(self.connect_buffer[0 .. self.connect_buffer.len - ellipsis.len]);
        const cut = if (writer.print(format, args)) |_| false else |_| true;
        var length = writer.buffered().len;
        if (cut) {
            length = publish_ops.wholeCharacters(&self.connect_buffer, length);
            @memcpy(self.connect_buffer[length..][0..ellipsis.len], ellipsis);
            length += ellipsis.len;
        }
        self.connect_len = length;
        self.connect_ok = ok;
    }

    /// Whether the itch.io row offers Connect: butler missing or not logged
    /// in, or a Connect under way.
    pub fn offersConnect(self: *const PublishSheet) bool {
        if (self.login != null or self.phase == .install_requested) return true;
        const plan = self.plan orelse return false;
        return plan.butler == .not_installed or plan.butler == .not_logged_in;
    }

    /// Whether a `butler login` is watched: waiting for the browser, or ended
    /// without a key while the sheet still watches for one.
    pub fn loggingIn(self: *const PublishSheet) bool {
        return self.login != null;
    }

    /// Connect's click: install first when there is no butler (the next
    /// frame), else start the login now.
    fn clickConnect(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        self.connect_len = 0;
        if (self.login != null) {
            const ended = self.login_ended;
            self.stopLogin();
            if (!ended) {
                // Cancel login.
                self.setConnect(false, "Login cancelled: butler was stopped.", .{});
                return .none;
            }
            // butler had ended without a key: this click tries again.
        }
        const plan = self.plan orelse return .none;
        if (plan.butler == .not_installed) {
            self.phase = .install_requested;
            return .none;
        }
        return self.beginLogin(session, allocator);
    }

    /// The frame after Connect's click, with no butler: the install.
    fn runInstall(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        self.phase = .idle;
        const outcome = publish_ops.installButler(session, allocator) catch {
            self.setConnect(false, "The install ran out of memory; nothing was kept.", .{});
            return .none;
        };
        switch (outcome) {
            .refused => |words| {
                self.setConnect(false, "butler was not installed: {s}", .{words.text()});
                self.refresh(session, allocator);
                return .none;
            },
            .installed => |installed| {
                defer allocator.free(installed.path);
                self.setConnect(true, "Installed butler {s} into {s}: {s}. It is not on PATH; zigame finds it there.", .{ installed.version(), std.fs.path.dirname(installed.path) orelse installed.path, installed.proof.text() });
                self.refresh(session, allocator);
                return self.beginLogin(session, allocator);
            },
        }
    }

    /// Start `butler login` unless it is logged in already.
    fn beginLogin(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        const started = publish_ops.startLogin(session, allocator) catch {
            self.setConnect(false, "The login could not be started (out of memory).", .{});
            return .none;
        };
        switch (started) {
            .logged_in => return self.finishConnect(session, allocator),
            .refused => |words| {
                self.setConnect(false, "butler login could not be started: {s}", .{words.text()});
                return .none;
            },
            .started => |watch| {
                self.login = watch;
                return .none;
            },
        }
    }

    /// Once a frame while butler logs in: the key, or butler's end.
    fn pollLogin(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        const watch = self.login orelse return .none;
        switch (watch.poll()) {
            .waiting => return .none,
            .logged_in => {
                self.stopLogin();
                return self.finishConnect(session, allocator);
            },
            .ended => {
                // butler is gone without a key: say so once, and keep
                // watching for one (a login run in a terminal counts too).
                if (!self.login_ended) {
                    self.login_ended = true;
                    var words_buffer: [320]u8 = undefined;
                    const words = watch.words(&words_buffer);
                    const terminal_hint = if (builtin.os.tag == .windows) "" else " butler wants a terminal for its login here: run `butler login` in one; this sheet notices the key once it is there.";
                    const said = std.mem.trimEnd(u8, if (words.len > 0) words else "no key was written", ". \r\n");
                    self.setConnect(false, "butler login ended without logging in: {s}.{s}", .{ said, terminal_hint });
                }
                return .none;
            },
        }
    }

    fn finishConnect(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        self.refresh(session, allocator);
        const itch = if (self.plan) |plan| plan.itch else "";
        if (itch.len > 0) {
            self.setConnect(true, "Connected: butler is logged in to your itch.io account, and uploads go to {s}.", .{itch});
        } else {
            self.setConnect(true, "Connected: butler is logged in to your itch.io account. Set the page above (user/game) to upload.", .{});
        }
        return .{ .connected = self.caption("Connected itch.io", .{}) };
    }

    /// The whole login link butler printed, into `buffer` ("" before it
    /// has); its line shows only the start (`short_link_len`).
    pub fn loginLink(self: *const PublishSheet, buffer: []u8) []const u8 {
        const watch = self.login orelse return "";
        return watch.link(buffer);
    }

    fn reveal(self: *PublishSheet, path: []const u8) void {
        if (self.recorder) |recorder| {
            Recorder.keep(&recorder.revealed_buffer, &recorder.revealed_len, path);
            return;
        }
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .windows => &.{ "explorer.exe", "/select,", path },
            .macos => &.{ "open", "-R", path },
            else => &.{ "xdg-open", std.fs.path.dirname(path) orelse "." },
        };
        // The file manager from PATH, never from the working directory (which
        // may be the project: util/program_path.zig).
        const program = (program_path.find(std.heap.page_allocator, blocking_io.io(), argv[0]) catch null) orelse {
            log.warn("reveal {s}: {s} is not on PATH", .{ path, argv[0] });
            return;
        };
        defer std.heap.page_allocator.free(program);
        var resolved_buffer: [3][]const u8 = undefined;
        const resolved = resolved_buffer[0..argv.len];
        @memcpy(resolved, argv);
        resolved[0] = program;
        const finished = std.process.run(std.heap.page_allocator, blocking_io.io(), .{ .argv = resolved }) catch |err| {
            log.warn("reveal {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        std.heap.page_allocator.free(finished.stdout);
        std.heap.page_allocator.free(finished.stderr);
    }

    fn copyPath(self: *PublishSheet, path: []const u8) void {
        if (self.recorder) |recorder| {
            Recorder.keep(&recorder.copied_buffer, &recorder.copied_len, path);
            return;
        }
        dvui.clipboardTextSet(path);
    }

    // ─── Drawing ────────────────────────────────────────────────────────

    pub fn draw(self: *PublishSheet, session: *Session, allocator: Allocator, scene: ds.GlassSceneHandle, sheet_rect: dvui.Rect) Outcome {
        // The op a click asked for runs before anything draws: the frame of
        // the click showed the progress line, this one waits for the op.
        var outcome: Outcome = switch (self.phase) {
            .idle => .none,
            .build_requested => self.runBuild(session, allocator),
            .upload_requested => self.startUpload(session, allocator),
            .uploading => self.stepUpload(),
            .install_requested => self.runInstall(session, allocator),
        };
        if (self.login != null) {
            const heard = self.pollLogin(session, allocator);
            if (heard != .none) outcome = heard;
        }
        // Play or Stop while the sheet is open: read the plan again before
        // anything below borrows from it.
        if (self.phase == .idle and self.plan != null and self.plan_play_state != session.play_state) self.refresh(session, allocator);

        const theme = ds.tokens.current;
        var sheet = ds.glass(@src())
            .rect(sheet_rect)
            .scene(scene)
            .tag(sheet_tag)
            .gap(layout.snap(theme.space_sm))
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        theme_dvui.focusGlassOnPress(sheet);

        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down or key.code != .escape) continue;
            event.handled = true;
            return .close;
        }

        {
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Publish", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            if (self.plan) |plan| {
                dvui.labelNoFmt(@src(), plan.name, .{}, .{
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                    .gravity_y = 0.5,
                });
            }
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_publish", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).draw()) return .close;
        }

        {
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .both,
                .max_size_content = .{ .w = dvui.max_float_safe, .h = 25 },
            });
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var body = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .padding = .{ .w = layout.snap(theme.space_md) },
            });
            defer body.deinit();
            if (self.plan) |*plan| {
                const asked = self.drawForm(session, allocator, plan);
                if (asked != .none) outcome = asked;
            }
            if (self.report != null) self.drawArtefacts();
            {
                const asked = self.drawSlots(session, allocator);
                if (asked != .none) outcome = asked;
            }
        }

        var bottom = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer bottom.deinit();
        {
            const asked = self.drawBuildRow(session, allocator);
            if (asked != .none) outcome = asked;
        }
        {
            const asked = self.drawItchRow(session, allocator);
            if (asked != .none) outcome = asked;
        }
        return outcome;
    }

    /// The version, the targets, the icon, the page and the changes.
    fn drawForm(self: *PublishSheet, session: *Session, allocator: Allocator, plan: *const api.PublishPlan) Outcome {
        const theme = ds.tokens.current;
        var form = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer form.deinit();

        // Version: now → this release, then, on a row of their own under it,
        // the four ways to get there. One row held both while the text was
        // 10 px; at the body's 13 the four buttons ("Major 1.0.0") wanted 14 px
        // more than the 640 px sheet had and lost their last letters
        // (`publish_sheet_tests.zig`).
        {
            var row = formRow(@src(), 0);
            defer row.deinit();
            rowLabel(@src(), "Version", 0);
            var version_buffer: [160]u8 = undefined;
            const version_text = std.fmt.bufPrint(&version_buffer, "{s} → {s}", .{ plan.current_version, plan.version }) catch plan.version;
            dvui.labelNoFmt(@src(), version_text, .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
                .tag = version_tag,
                .min_size_content = .{ .w = layout.snap(version_column), .h = 0 },
            });
        }
        {
            var row = formRow(@src(), 6);
            defer row.deinit();
            rowLabel(@src(), "", 6);
            const choices = [_]struct { bump: api.PublishBump, word: []const u8, version: []const u8 }{
                .{ .bump = .none, .word = "Keep", .version = plan.current_version },
                .{ .bump = .patch, .word = "Patch", .version = plan.next_patch },
                .{ .bump = .minor, .word = "Minor", .version = plan.next_minor },
                .{ .bump = .major, .word = "Major", .version = plan.next_major },
            };
            for (choices, 0..) |choice, index| {
                var label_buffer: [80]u8 = undefined;
                const label = std.fmt.bufPrint(&label_buffer, "{s} {s}", .{ choice.word, choice.version }) catch choice.word;
                const selected = self.bump == choice.bump;
                if (layout.button(@src(), label, if (selected) .filled else .ghost).idExtra(index).tag(bumpTag(choice.bump)).gravityY(0.5).draw()) {
                    self.selectBump(session, allocator, choice.bump);
                    // ⚠ `refresh` freed the plan every `choices` label was read
                    // from (and may have left none): the next button would print
                    // freed bytes. The next frame draws the form from the new plan.
                    return .none;
                }
            }
        }

        // Targets: one toggle each, and what stops a toggle's target.
        {
            var row = formRow(@src(), 1);
            defer row.deinit();
            rowLabel(@src(), "Targets", 1);
            for (publish_settings.all_targets, 0..) |target, index| {
                var on = self.targetOn(target);
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .id_extra = index,
                    .gravity_y = 0.5,
                    .tag = targetTag(target),
                });
                const toggled = ds.checkbox(@src(), &on).size(.sm).idExtra(index).label(target.label()).draw();
                cell.deinit();
                if (toggled) {
                    // `toggleTarget` calls `refresh`, which frees the old plan
                    // (and may leave `self.plan == null`): stop reading `plan`
                    // for this frame, as `selectBump` does above.
                    return self.toggleTarget(session, allocator, target);
                }
            }
        }
        // Why a target cannot be built here, or what building it does
        // first (another platform's runtime is downloaded), one line each.
        const any_note = for (plan.targets) |row| {
            if (row.reason.len > 0 or row.note.len > 0) break true;
        } else false;
        if (any_note) {
            var notes = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = target_notes_tag });
            defer notes.deinit();
            for (plan.targets, 0..) |row, index| {
                if (row.reason.len > 0) {
                    noteLine(@src(), index, row.reason, theme.destructive);
                } else if (row.note.len > 0) {
                    var note_buffer: [200]u8 = undefined;
                    noteLine(@src(), 20 + index, std.fmt.bufPrint(&note_buffer, "{s}: {s}", .{ row.target.label(), row.note }) catch row.note, theme_dvui.onGlass(.muted));
                }
            }
        }

        // The icon, as the build will carry it.
        {
            var row = formRow(@src(), 2);
            defer row.deinit();
            rowLabel(@src(), "Icon", 2);
            {
                var plate = dvui.box(@src(), .{}, .{
                    .min_size_content = .{ .w = icon_size, .h = icon_size },
                    .max_size_content = .{ .w = icon_size, .h = icon_size },
                    .background = true,
                    .color_fill = .{ .color = theme.surface_2 },
                    .corners = dvui.CornerRect.round(theme.radius_sm),
                    .gravity_y = 0.5,
                    .tag = icon_tag,
                });
                defer plate.deinit();
                if (self.icon_png) |bytes| {
                    _ = thumbnail.draw(@src(), bytes, .{ .w = icon_size, .h = icon_size }, .{
                        .gravity_x = 0.5,
                        .gravity_y = 0.5,
                    });
                }
            }
            const icon_text = if (plan.icon_problem.len > 0)
                plan.icon_problem
            else if (plan.icon.len > 0)
                plan.icon
            else
                "The engine's own. Set yours in /settings → Game → Project details.";
            wrapped(@src(), 0, icon_text, if (plan.icon_problem.len > 0) theme.destructive else theme_dvui.onGlass(.muted), null);
        }

        // The itch.io page.
        {
            var row = formRow(@src(), 3);
            defer row.deinit();
            rowLabel(@src(), "itch.io", 3);
            var saved = false;
            {
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = itch_field_tag });
                defer cell.deinit();
                const field = drawer.textFieldEx(@src(), 0xf40, &self.itch_buffer, .{
                    .fill_cell = true,
                    .placeholder = "user/game",
                });
                if (field.enter_pressed) saved = true;
            }
            if (layout.button(@src(), "Save", .ghost).tag(itch_save_tag).gravityY(0.5).draw()) saved = true;
            if (saved) {
                // `saveItch` calls `refresh`, which frees the old plan (and may
                // leave `self.plan == null`): stop reading `plan` for this frame.
                return self.saveItch(session, allocator);
            }
        }

        // Updates: where they will be served from.
        {
            var row = formRow(@src(), 4);
            defer row.deinit();
            rowLabel(@src(), "Updates", 4);
            var update_buffer: [600]u8 = undefined;
            const update_text = if (plan.update_url.len == 0)
                "None: installed copies never check (set publish.update_url to ship updates)."
            else if (!plan.has_update_key)
                "No update key: run `zigame build . --new-update-key` once."
            else
                std.fmt.bufPrint(&update_buffer, "Signed latest.json for {s}", .{plan.update_url}) catch plan.update_url;
            wrapped(@src(), 0, update_text, theme_dvui.onGlass(.muted), null);
        }

        // The changes this release will carry.
        {
            var heading_buffer: [96]u8 = undefined;
            const heading = if (plan.last_release.len > 0)
                std.fmt.bufPrint(&heading_buffer, "Changes since {s}", .{plan.last_release}) catch "Changes"
            else
                "Changes";
            dvui.labelNoFmt(@src(), heading, .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            });
            var list = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = changelog_tag });
            defer list.deinit();
            if (plan.changelog.len == 0) noteLine(@src(), 0, "No recorded changes since the last release.", theme_dvui.onGlass(.muted));
            const shown = @min(plan.changelog.len, max_changelog_lines);
            for (plan.changelog[0..shown], 0..) |line, index| {
                var line_buffer: [240]u8 = undefined;
                const text = std.fmt.bufPrint(&line_buffer, "• {s}", .{line}) catch line;
                noteLine(@src(), index, text, theme_dvui.onGlass(.weak));
            }
            if (plan.changelog.len > shown) {
                var more_buffer: [48]u8 = undefined;
                noteLine(@src(), max_changelog_lines, std.fmt.bufPrint(&more_buffer, "…and {d} more", .{plan.changelog.len - shown}) catch "…", theme_dvui.onGlass(.muted));
            }
        }
        return .none;
    }

    /// What the last build made: one row per artefact, Reveal and Copy path.
    fn drawArtefacts(self: *PublishSheet) void {
        const theme = ds.tokens.current;
        const report = if (self.report) |*built| built else return;
        dvui.labelNoFmt(@src(), "Built", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        });
        var list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal, .tag = built_tag });
        defer list.deinit();
        for (report.artefacts[0..@min(report.artefacts.len, max_artefacts)], 0..) |artefact, index| {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer row.deinit();
            dvui.labelNoFmt(@src(), kindWord(artefact.kind), .{}, .{
                .id_extra = index,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .gravity_y = 0.5,
                .min_size_content = .{ .w = layout.snap(label_column), .h = 0 },
                .max_size_content = .{ .w = layout.snap(label_column), .h = dvui.max_float_safe },
            });
            dvui.labelNoFmt(@src(), std.fs.path.basename(artefact.path), .{}, .{
                .id_extra = index,
                .expand = .horizontal,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            var size_buffer: [32]u8 = undefined;
            dvui.labelNoFmt(@src(), @import("../package/bundle.zig").humanSize(&size_buffer, artefact.size), .{}, .{
                .id_extra = index,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                .gravity_y = 0.5,
                .min_size_content = .{ .w = layout.snap(size_column), .h = 0 },
                .max_size_content = .{ .w = layout.snap(size_column), .h = dvui.max_float_safe },
            });
            if (action("publish_reveal", ds.icons.folder_open, index, 0, revealTag(index), "Reveal in the file manager")) self.reveal(artefact.path);
            if (action("publish_copy", ds.icons.copy, index, 1, copyTag(index), "Copy the path")) self.copyPath(artefact.path);
        }
        for (report.warnings, 0..) |warning, index| noteLine(@src(), 100 + index, warning, theme_dvui.onGlass(.muted));
    }

    /// Publish from GitHub, and who signs.
    fn drawSlots(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        {
            var row = formRow(@src(), 5);
            defer row.deinit();
            rowLabel(@src(), "GitHub", 5);
            if (layout.button(@src(), "Publish from GitHub", .ghost).tag(github_tag).disabled(self.phase != .idle).gravityY(0.5).draw()) {
                outcome = self.writeWorkflow(session, allocator);
            }
            if (self.github_len > 0) {
                wrapped(@src(), 0, self.githubText(), if (self.github_ok) theme_dvui.onGlass(.weak) else theme.destructive, github_result_tag);
            } else {
                wrapped(@src(), 0, "Writes .github/workflows/zigame-publish.yml: GitHub builds every pinned platform, with its own tools, each time a release tag is pushed.", theme_dvui.onGlass(.muted), null);
            }
        }
        self.drawSigning();
        return outcome;
    }

    /// **Signing**: a heading like Changes', then its paragraphs across the
    /// whole sheet — they are paragraphs, and a row's value column would make
    /// them twice as tall.
    fn drawSigning(self: *const PublishSheet) void {
        const theme = ds.tokens.current;
        dvui.labelNoFmt(@src(), "Signing", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        });
        var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal, .tag = signing_tag });
        defer column.deinit();
        for (0..self.signing.count) |index| {
            const paragraph = self.signing.paragraph(index);
            switch (paragraph.tone) {
                .heading => wrappedFont(@src(), index, paragraph.text, theme_dvui.onGlass(.weak), ds.fontMedium(theme.font_size_md), 0, null),
                .body => noteLine(@src(), index, paragraph.text, theme_dvui.onGlass(.muted)),
                .signed => noteLine(@src(), index, paragraph.text, theme_dvui.onGlass(.weak)),
                .problem => noteLine(@src(), index, paragraph.text, theme.destructive),
            }
        }
    }

    /// What "Publish from GitHub" answered ("" before it is pressed).
    pub fn githubText(self: *const PublishSheet) []const u8 {
        return self.github_buffer[0..self.github_len];
    }

    fn setGithub(self: *PublishSheet, ok: bool, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.github_buffer, format, args) catch "The workflow was written.";
        self.github_len = text.len;
        self.github_ok = ok;
    }

    /// "Publish from GitHub": `write_publish_workflow`, which writes the
    /// workflow and makes its own `edit:` checkpoint. A person's own workflow
    /// at that path is kept (the button never forces).
    fn writeWorkflow(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        const written = session.ops().writePublishWorkflow(allocator, .{}) catch |err| {
            switch (err) {
                error.NotSupported => self.setGithub(false, "No platform's zigame runtime is published for this engine yet, so a workflow would have nothing to build (D26).", .{}),
                error.InvalidField => self.setGithub(false, "A workflow of your own is at .github/workflows/zigame-publish.yml; zigame keeps it (`zigame publish-workflow . --force` replaces it).", .{}),
                error.PlayInProgress => self.setGithub(false, "Stop the game first: the workflow is committed as a checkpoint.", .{}),
                else => self.setGithub(false, "The workflow could not be written ({s}; see the log).", .{@errorName(err)}),
            }
            return .none;
        };
        defer Session.freePublishWorkflow(allocator, written);
        var platforms_buffer: [96]u8 = undefined;
        var platforms: std.Io.Writer = .fixed(&platforms_buffer);
        for (written.targets, 0..) |key, index| {
            if (index > 0) platforms.writeAll(", ") catch {};
            platforms.writeAll(key) catch {};
        }
        self.setGithub(true, "Wrote {s} ({s}); push a release's tag (v1.0.1) and GitHub builds them.", .{ written.path, platforms.buffered() });
        return .{ .workflow = self.caption("Wrote the GitHub workflow for {s}", .{platforms.buffered()}) };
    }

    /// Build <version>, and what it is doing or why it did not.
    fn drawBuildRow(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        _ = session;
        _ = allocator;
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        var row = actionRow(@src(), 0);
        defer row.deinit();
        const version = if (self.plan) |plan| plan.version else "";
        var label_buffer: [80]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buffer, "Build {s}", .{version}) catch "Build";
        const busy = self.phase != .idle;
        {
            var cell = actionCell(@src(), 0);
            defer cell.deinit();
            if (layout.button(@src(), label, .filled).tag(build_tag).disabled(busy or self.plan == null).expand(.horizontal).gravityY(0.5).draw()) {
                self.phase = .build_requested;
                self.problem_len = 0;
                outcome = .building;
            }
        }
        if (self.phase == .build_requested) {
            var progress_buffer: [160]u8 = undefined;
            const text = std.fmt.bufPrint(&progress_buffer, "Building {s}: the version, the changelog, a checkpoint, every target…", .{version}) catch "Building…";
            wrapped(@src(), 0, text, theme.accent, progress_tag);
        } else if (self.problem_len > 0) {
            wrapped(@src(), 0, self.problemText(), theme.destructive, problem_tag);
        } else if (self.report) |report| {
            var done_buffer: [160]u8 = undefined;
            const text = std.fmt.bufPrint(&done_buffer, "Released {s}: {d} files in dist/releases/{s}", .{ report.version, report.artefacts.len, report.version }) catch "Released";
            wrapped(@src(), 0, text, theme_dvui.onGlass(.weak), null);
        } else if (self.plan) |plan| {
            const text = if (plan.problems.len > 0) plan.problems[0] else "Builds into dist/releases, one checkpoint and a release tag.";
            wrapped(@src(), 0, text, if (plan.problems.len > 0) theme.destructive else theme_dvui.onGlass(.weak), null);
        }
        return outcome;
    }

    /// The itch.io row: **Connect itch.io** while butler is missing or not
    /// logged in (and the login's link while it waits), otherwise **Upload
    /// to itch.io** — what is missing, the pushes' progress, the builds.
    fn drawItchRow(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        if (self.offersConnect()) return self.drawConnectRow(session, allocator);
        const theme = ds.tokens.current;
        var row = actionRow(@src(), 1);
        defer row.deinit();
        const missing = self.uploadProblemText();
        const ready = missing.len == 0 and self.phase == .idle;
        {
            var cell = actionCell(@src(), 1);
            defer cell.deinit();
            if (layout.button(@src(), "Upload to itch.io", .outlined).tag(upload_tag).disabled(!ready).expand(.horizontal).gravityY(0.5).draw() and ready) {
                self.phase = .upload_requested;
                self.problem_len = 0;
                self.connect_len = 0;
            }
        }
        if (self.phase == .upload_requested or self.phase == .uploading) {
            var progress_buffer: [240]u8 = undefined;
            wrapped(@src(), 0, self.uploadProgressText(&progress_buffer), theme.accent, progress_tag);
        } else if (self.upload != null) {
            var result_buffer: [480]u8 = undefined;
            const ok = self.upload.?.ok();
            wrapped(@src(), 0, self.uploadText(&result_buffer), if (ok) theme_dvui.onGlass(.weak) else theme.destructive, upload_result_tag);
        } else if (self.connect_len > 0 and self.connect_ok) {
            wrapped(@src(), 0, self.connectText(), theme_dvui.onGlass(.weak), connected_tag);
        } else if (missing.len > 0) {
            wrapped(@src(), 0, missing, theme_dvui.onGlass(.muted), upload_problem_tag);
        }
        return .none;
    }

    /// "Uploading to user/game: windows, 1 of 2 — 42 %", into `buffer`.
    pub fn uploadProgressText(self: *const PublishSheet, buffer: []u8) []const u8 {
        const itch = if (self.plan) |plan| plan.itch else "";
        const job = self.upload_job orelse return std.fmt.bufPrint(buffer, "Uploading to {s} with butler…", .{itch}) catch "Uploading…";
        const at = job.progress();
        if (at.index >= at.count) return std.fmt.bufPrint(buffer, "Uploading to {s}: finishing…", .{itch}) catch "Uploading…";
        if (at.fraction) |fraction| {
            return std.fmt.bufPrint(buffer, "Uploading to {s}: {s}, {d} of {d} — {d:.0} %", .{ itch, at.channel, at.index + 1, at.count, fraction * 100 }) catch "Uploading…";
        }
        return std.fmt.bufPrint(buffer, "Uploading to {s}: {s}, {d} of {d}…", .{ itch, at.channel, at.index + 1, at.count }) catch "Uploading…";
    }

    /// Connect itch.io, and what it is doing or said.
    fn drawConnectRow(self: *PublishSheet, session: *Session, allocator: Allocator) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        var row = actionRow(@src(), 2);
        defer row.deinit();
        const waiting = self.login != null and !self.login_ended;
        {
            var cell = actionCell(@src(), 2);
            defer cell.deinit();
            const busy = self.phase == .install_requested or self.phase == .build_requested or self.phase == .upload_requested or self.phase == .uploading;
            const label = if (waiting) "Cancel login" else "Connect itch.io";
            if (layout.button(@src(), label, if (waiting) .ghost else .outlined).tag(connect_tag).disabled(busy).expand(.horizontal).gravityY(0.5).draw() and !busy) {
                outcome = self.clickConnect(session, allocator);
            }
        }
        if (self.phase == .install_requested) {
            wrapped(@src(), 0, "Installing butler from itch.io (broth.itch.zone), then checking whose it is…", theme.accent, progress_tag);
        } else if (waiting) {
            var link_buffer: [@import("../package/publish_butler.zig").max_link_bytes]u8 = undefined;
            const link = self.loginLink(&link_buffer);
            if (link.len > 0) {
                // The link has no spaces to wrap at: a line shows its start,
                // Copy link hands over the whole of it.
                const bare = if (std.mem.startsWith(u8, link, "https://")) link["https://".len..] else link;
                const shown = bare[0..@min(bare.len, short_link_len)];
                var line_buffer: [240]u8 = undefined;
                const line = std.fmt.bufPrint(&line_buffer, "Log in on itch.io in your browser (butler opened it). Not there? Copy the link: {s}{s}", .{ shown, if (bare.len > shown.len) "…" else "" }) catch "Log in on itch.io in your browser (butler opened it).";
                // Before the words: a text layout takes the rest of the row.
                if (action("publish_copy_link", ds.icons.copy, 0, 2, copy_link_tag, "Copy the login link")) self.copyPath(link);
                wrapped(@src(), 0, line, theme.accent, login_link_tag);
            } else {
                wrapped(@src(), 0, "Starting butler login…", theme.accent, login_link_tag);
            }
        } else if (self.connect_len > 0) {
            wrapped(@src(), 0, self.connectText(), if (self.connect_ok) theme_dvui.onGlass(.weak) else theme.destructive, if (self.connect_ok) connected_tag else connect_problem_tag);
        } else if (self.plan) |plan| {
            wrapped(@src(), 0, plan.butler_message, theme_dvui.onGlass(.muted), upload_problem_tag);
        }
        return outcome;
    }
};

/// **The Signing row's words**, composed once per `refresh` from the
/// person's setup and the platforms the ticked targets need: a paragraph
/// each, in one fixed buffer, with the tone it is drawn in.
pub const SigningSlot = struct {
    pub const max_paragraphs = 10;

    /// How a paragraph is drawn.
    pub const Tone = enum {
        /// A platform's reality title ("Windows: SmartScreen").
        heading,
        /// A reality paragraph, or how to set signing up.
        body,
        /// Who signs ("Windows: signed with …").
        signed,
        /// Set up, but it would not sign here (or cannot be read).
        problem,
    };

    pub const Paragraph = struct { text: []const u8, tone: Tone };

    buffer: [4096]u8 = undefined,
    len: usize = 0,
    starts: [max_paragraphs]usize = undefined,
    ends: [max_paragraphs]usize = undefined,
    tones: [max_paragraphs]Tone = undefined,
    count: usize = 0,

    /// Every paragraph, one per line.
    pub fn text(self: *const SigningSlot) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn paragraph(self: *const SigningSlot, index: usize) Paragraph {
        return .{ .text = self.buffer[self.starts[index]..self.ends[index]], .tone = self.tones[index] };
    }

    /// Add a paragraph; one that does not fit is left out (the texts are the
    /// engine's own, so the buffer is sized for all of them at once).
    fn add(self: *SigningSlot, tone: Tone, comptime format: []const u8, args: anytype) void {
        if (self.count == max_paragraphs) return;
        const separator: usize = if (self.count > 0) 1 else 0;
        if (self.len + separator > self.buffer.len) return;
        const start = self.len + separator;
        const written = std.fmt.bufPrint(self.buffer[start..], format, args) catch return;
        if (separator > 0) self.buffer[self.len] = '\n';
        self.starts[self.count] = start;
        self.ends[self.count] = start + written.len;
        self.tones[self.count] = tone;
        self.count += 1;
        self.len = start + written.len;
    }
};

/// Which platforms a publish would ship executables for.
pub const SigningPlatforms = struct { windows: bool, macos: bool };

/// **What the Signing row says** for this setup and these platforms: for each
/// platform the targets need, "signed with / as …" when this machine would
/// sign it, the problem when it is set up and would not, and otherwise
/// `signing.reality` for that platform word for word — then, if anything is
/// unsigned, what signing costs and where to set it up.
pub fn composeSigning(status: *const signing.Status, platforms: SigningPlatforms) SigningSlot {
    var slot = SigningSlot{};
    if (std.mem.eql(u8, status.file, "invalid")) {
        slot.add(.problem, "Your signing setup ({s}) cannot be used: {s}. A publish refuses until it is fixed.", .{ status.config_path, status.problem });
    }
    var unsigned = false;
    if (platforms.windows) {
        const windows = status.windows;
        if (windows.configured and windows.ready) {
            slot.add(.signed, "Windows: signed with {s} ({s}){s}.", .{ windows.certificate, windows.method, if (windows.timestamp_url.len > 0) ", timestamped" else ", NOT timestamped: the signature ends when the certificate does" });
        } else if (windows.configured) {
            slot.add(.problem, "Windows: signing is set up ({s}), but a build on this machine would not sign: {s}.", .{ windows.certificate, windows.problem });
        } else {
            unsigned = true;
            slot.add(.heading, "{s}", .{signing.reality.windows.title});
            slot.add(.body, "{s}", .{signing.reality.windows.body});
        }
    }
    if (platforms.macos) {
        const macos = status.macos;
        if (macos.configured and macos.ready) {
            if (macos.notarize) {
                slot.add(.signed, "macOS: signed as {s}, notarised and stapled.", .{macos.certificate});
            } else {
                slot.add(.signed, "macOS: signed as {s}; not notarised, so Gatekeeper still blocks a download (set macos.notary_profile).", .{macos.certificate});
            }
        } else if (macos.configured) {
            slot.add(.problem, "macOS: signing is set up ({s}), but a build on this machine would not sign: {s}.", .{ macos.certificate, macos.problem });
        } else {
            unsigned = true;
            slot.add(.heading, "{s}", .{signing.reality.macos.title});
            slot.add(.body, "{s}", .{signing.reality.macos.body});
        }
    }
    if (unsigned) {
        slot.add(.heading, "{s}", .{signing.reality.costs.title});
        slot.add(.body, "{s}", .{signing.reality.costs.body});
        slot.add(.body, "Set it up on this machine with `zigame signing set` (docs/PACKAGING.md, \"Signing and what players see\").", .{});
    }
    if (!platforms.windows and !platforms.macos) {
        slot.add(.body, "Nothing to sign: a Linux build is not code-signed (no Linux desktop checks one; the updater's manifest is signed either way).", .{});
    }
    return slot;
}

/// The icon pictures the sheet has drawn: one entry per icon path, loaded
/// once and never freed before `deinit` (see `PublishSheet.icons`).
pub const IconCache = struct {
    const capacity = 8;
    const Entry = struct {
        path_buffer: [@import("../project/metadata_settings.zig").max_icon_bytes]u8 = undefined,
        path_len: usize = 0,
        bytes: []u8 = &.{},
    };
    entries: [capacity]Entry = @splat(.{}),
    count: usize = 0,

    /// The 64 px PNG for `path`, loading it the first time; null when it
    /// cannot be read, or when the cache is full.
    fn get(self: *IconCache, session: *Session, path: []const u8) ?[]const u8 {
        for (self.entries[0..self.count]) |*entry| {
            if (std.mem.eql(u8, entry.path_buffer[0..entry.path_len], path)) return entry.bytes;
        }
        if (self.count == capacity or path.len > self.entries[0].path_buffer.len) return null;
        var image = icon_mod.load(std.heap.page_allocator, &session.project, path) catch return null;
        defer image.deinit(std.heap.page_allocator);
        const bytes = icon_formats.pngAt(std.heap.page_allocator, image, 64) catch return null;
        const entry = &self.entries[self.count];
        entry.path_len = path.len;
        @memcpy(entry.path_buffer[0..path.len], path);
        entry.bytes = bytes;
        self.count += 1;
        return bytes;
    }

    fn deinit(self: *IconCache) void {
        for (self.entries[0..self.count]) |*entry| std.heap.page_allocator.free(entry.bytes);
        self.count = 0;
    }
};

/// A form row: the label column, then its values.
fn formRow(src: std.builtin.SourceLocation, id_extra: usize) *dvui.BoxWidget {
    const theme = ds.tokens.current;
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
    });
}

/// The label column every form row starts with, one width for all of them.
fn rowLabel(src: std.builtin.SourceLocation, text: []const u8, id_extra: usize) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{
        .id_extra = id_extra,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .gravity_y = 0.5,
        .min_size_content = .{ .w = layout.snap(label_column), .h = 0 },
        .max_size_content = .{ .w = layout.snap(label_column), .h = dvui.max_float_safe },
    });
}

/// **One line of a LIST** — a reason, a warning, a change, a paragraph — in
/// a vertical box, packed under the one before it. ⚠ Never `wrapped` there:
/// dvui does not pack a child whose gravity in its box's own direction is
/// strictly between 0 and 1, it overlays it (`BoxWidget.rectFor`), so every
/// line of a list with `wrapped`'s centring landed on one spot — and the lint
/// reads a fully overlapping pair as a deliberate stack
/// (`publish_sheet_tests.zig` → "… stack one under another").
fn noteLine(src: std.builtin.SourceLocation, id_extra: usize, text: []const u8, color: dvui.Color) void {
    wrappedFont(src, id_extra, text, color, ds.font(ds.tokens.current.font_size_md), 0, null);
}

/// **Words that wrap to the room they get, centred in a ROW.** A dvui label
/// cuts a line that does not fit (`ui_lint.elided`); a reason, a path or a
/// butler message is longer than a row is wide at 175 %. In a vertical list,
/// `noteLine`.
fn wrapped(src: std.builtin.SourceLocation, id_extra: usize, text: []const u8, color: dvui.Color, tag: ?[]const u8) void {
    wrappedFont(src, id_extra, text, color, ds.font(ds.tokens.current.font_size_md), 0.5, tag);
}

/// `wrapped` / `noteLine` in any face, with its vertical gravity: 0.5 centres
/// it in a row, 0 packs it in a list.
fn wrappedFont(src: std.builtin.SourceLocation, id_extra: usize, text: []const u8, color: dvui.Color, font: dvui.Font, gravity_y: f32, tag: ?[]const u8) void {
    // dvui's own text-layout padding, which is a label's: the words start on
    // the same text column as every label and heading of the sheet.
    var words = dvui.textLayout(src, .{ .break_lines = true }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = false,
        .margin = dvui.Rect.all(0),
        .font = font,
        .color_text = .{ .color = color },
        .gravity_y = gravity_y,
        .tag = tag,
    });
    defer words.deinit();
    words.addText(text, .{});
}

/// A row of the bottom box: a button in `actionCell`, then what it says.
fn actionRow(src: std.builtin.SourceLocation, id_extra: usize) *dvui.BoxWidget {
    const theme = ds.tokens.current;
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
    });
}

/// **One width for both action buttons**, so Build's and Upload's words
/// start on one column (`ui_lint.column`).
fn actionCell(src: std.builtin.SourceLocation, id_extra: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .gravity_y = 0.5,
        .min_size_content = .{ .w = layout.snap(action_width), .h = 0 },
        .max_size_content = .{ .w = layout.snap(action_width), .h = dvui.max_float_safe },
    });
}

/// A small ghost icon button with its words in a tooltip (`scenes_sheet`'s).
fn action(comptime name: [:0]const u8, icon: []const u8, index: usize, slot: usize, tag: []const u8, tip: []const u8) bool {
    var wrap = dvui.box(@src(), .{}, .{ .id_extra = index * 8 + slot, .gravity_y = 0.5 });
    defer wrap.deinit();
    const rect = wrap.data().rectScale().r;
    const clicked = ds.iconButton(@src(), name, icon).idExtra(index).tag(tag).variant(.ghost).size(.sm).draw();
    ds.tooltip(@src(), rect).text(tip).draw();
    return clicked;
}

/// What an artefact is, in a word.
pub fn kindWord(kind: api.PublishArtefactKind) []const u8 {
    return switch (kind) {
        .single_file => "One file",
        .folder => "Folder",
        .share_zip => "Zip",
        .update_manifest => "Updater",
        .update_artefact => "Update",
        .installer_script => "Script",
        .installer => "Installer",
        .tarball => "Linux",
        .appimage => "AppImage",
        .app => "macOS",
        .dmg => "Disk image",
        .changelog => "Changes",
        .web_zip => "Web",
    };
}

/// The label column, logical pixels: the widest row label in the small face.
const label_column: f32 = 72;
/// The version text's column ("0.0.0 → 1.0.0-beta.1").
const version_column: f32 = 120;
/// An artefact's size column ("70.9 MB").
const size_column: f32 = 64;
/// The icon preview's square.
const icon_size: f32 = 48;
/// Build's and Upload's column: "Build 10.10.10" and "Upload to itch.io".
const action_width: f32 = 132;
/// How much of the login link its line shows (the link is ASCII).
const short_link_len: usize = 36;

test {
    _ = @import("publish_sheet_tests.zig");
}
