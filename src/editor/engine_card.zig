//! **The card for a project on an older zigame** (docs/EDITOR.md → "A project
//! on an older zigame"). `project.json` → `engine` is the version a project
//! runs on. When that version is on this computer the editor hands the
//! project over and nothing is asked; when it is not, the first screen shows
//! this card before anything of the project is opened:
//!
//! - **Get zigame 1.0.0 (219 MB)** downloads it, says how far it is, and then
//!   opens the project in it;
//! - **Open in zigame 1.1.0 this time** opens it here, once: nothing is
//!   remembered and `project.json` keeps its version;
//! - **Back** (or Esc) goes to the first screen, and stops a download.
//!
//! Nothing is downloaded before the click. What a version is and whether it is
//! the one that was released is `package/engine_store.zig`'s to say. The
//! card's sentences are made once, with the card; only the download's line
//! changes.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const update = @import("../package/update.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_start = @import("../package/engine_store_start.zig");
const engine_job = @import("../package/engine_store_job.zig");
const megabytes = @import("../ops/engine_versions_ops.zig").megabytes;
const theme_dvui = @import("theme_dvui.zig");
const update_notice = @import("update_notice.zig");
const welcome = @import("welcome.zig");
const version = @import("../version.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.engine);

/// The card, by tag (a test finds it).
pub const card_tag = "engine.card";
/// **Get zigame 1.0.0 (219 MB)**.
pub const get_tag = "engine.card.get";
/// **Open in zigame 1.1.0 this time**.
pub const here_tag = "engine.card.here";
/// **Back**, or **Cancel** while it downloads.
pub const back_tag = "engine.card.back";

/// **Which zigame opens a project**, asked by the editor for the folder on its
/// command line and for the one picked on the first screen.
pub const Versions = struct {
    arena: std.heap.ArenaAllocator,
    store: engine_store.Store,
    /// `--this-engine` or `ZIGAME_THIS_ENGINE=1`.
    this_engine: bool = false,
    /// Another zigame started this one.
    started: bool = false,
    released: bool = engine_start.released,
    ours: []const u8 = version.engine,
    /// A test's network; null is the real one.
    fetcher: ?update.Fetcher = null,
    now_seconds: ?i64 = null,
    /// The project the person opens here this time.
    here: ?[]const u8 = null,
    /// The window closes, and this engine opens this project.
    leave: ?Leave = null,

    pub const Leave = struct { engine: engine_store.Engine, project: []const u8 };

    pub const Answer = union(enum) {
        /// This zigame opens it.
        open,
        /// `leave` is set.
        leave,
        /// Its version has to be fetched first, or the person says otherwise.
        ask: Question,
    };

    pub const Question = struct {
        project: []const u8,
        version: []const u8,
        bytes: u64,
        /// The newest fix on its line, when one is known.
        patch: ?[]const u8 = null,
        /// The version the project names, when `version` stands in for it.
        named: ?[]const u8 = null,
        /// A copy is here and is not the one that was released.
        damaged: bool = false,
    };

    pub fn init(allocator: Allocator, store: engine_store.Store) Versions {
        return .{ .arena = .init(allocator), .store = store };
    }

    pub fn deinit(self: *Versions) void {
        self.arena.deinit();
    }

    /// What opening `dir` means. Reads, hashes a kept engine, fetches nothing.
    pub fn ask(self: *Versions, dir: []const u8) Allocator.Error!Answer {
        if (self.here) |path| if (std.mem.eql(u8, path, dir)) return .open;
        const arena = self.arena.allocator();
        const decision = try engine_start.decide(arena, &self.store, .{
            .dir = dir,
            .this_engine = self.this_engine,
            .started = self.started,
            .released = self.released,
            .ours = self.ours,
        });
        const project = try arena.dupe(u8, dir);
        switch (decision) {
            .here => return .open,
            .start => |engine| {
                self.leave = .{ .engine = engine, .project = project };
                return .leave;
            },
            .missing => |missing| return .{ .ask = .{
                .project = project,
                .version = missing.release.version,
                .bytes = missing.bytes(),
                .patch = if (missing.patch) |patch| patch.version else null,
                .named = another(missing.named, missing.release.version),
            } },
            .damaged => |damaged| return .{ .ask = .{
                .project = project,
                .version = damaged.release.version,
                .bytes = if (damaged.release.entry) |entry| entry.size else 0,
                .named = another(damaged.named, damaged.release.version),
                .damaged = true,
            } },
        }
    }

    fn another(named: []const u8, runs_on: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, named, runs_on)) null else named;
    }
};

pub const Card = struct {
    versions: *Versions,
    question: Versions.Question,
    title: []const u8,
    body: []const u8,
    here_note: []const u8,
    /// Why it runs on another version than the one it names.
    stand_in_note: ?[]const u8,
    patch_note: ?[]const u8,
    get_caption: []const u8,
    here_caption: []const u8,
    /// Why the last download kept nothing.
    failure: ?[]const u8 = null,
    job: ?*engine_job.Job = null,

    /// What the person, or the download's end, decided.
    pub const Next = enum {
        /// Go on showing the card.
        stay,
        /// Open `question.project` in this zigame.
        open_here,
        /// `versions.leave` is set.
        leave,
        back,
    };

    pub fn init(versions: *Versions, question: Versions.Question) Allocator.Error!Card {
        const arena = versions.arena.allocator();
        const ours = versions.ours;
        const named = question.version;
        return .{
            .versions = versions,
            .question = question,
            .title = try std.fmt.allocPrint(arena, "This project runs on zigame {s}", .{named}),
            .body = if (question.damaged)
                try std.fmt.allocPrint(arena, "The copy of zigame {s} on this computer is not the one that was released, so it was not started. Get it again to open the project in it.", .{named})
            else
                try std.fmt.allocPrint(arena, "This is zigame {s}, and {s} is not on this computer yet. It is kept beside this one and checked each time before it starts, so the project goes on working as it was made.", .{ ours, named }),
            .here_note = try std.fmt.allocPrint(arena, "You can also open it in zigame {s} this time. The project still names {s} afterwards, and the next open asks again.", .{ ours, question.named orelse named }),
            .stand_in_note = if (question.named) |before| try engine_start.standInNote(arena, before, named) else null,
            .patch_note = if (question.patch) |patch| try std.fmt.allocPrint(arena, "zigame {s} fixes {s}. To use it, set \"engine\" to \"{s}\" in project.json.", .{ patch, named, patch }) else null,
            .get_caption = try std.fmt.allocPrint(arena, "Get zigame {s} ({d} MB)", .{ named, megabytes(question.bytes) }),
            .here_caption = try std.fmt.allocPrint(arena, "Open in zigame {s} this time", .{ours}),
        };
    }

    /// Stops a download that still runs.
    pub fn deinit(self: *Card) void {
        self.stop();
    }

    fn stop(self: *Card) void {
        if (self.job) |job| job.destroy();
        self.job = null;
    }

    /// **Get it**: the click that downloads. Nothing else does.
    pub fn get(self: *Card) void {
        self.stop();
        self.failure = null;
        self.job = engine_job.Job.start(self.versions.arena.child_allocator, self.versions.store, .{
            .version = self.question.version,
            .bytes = self.question.bytes,
            .fetcher = self.versions.fetcher,
            .now_seconds = self.versions.now_seconds,
        }) catch {
            self.failure = "The download could not start.";
            return;
        };
    }

    /// Take the end of a download: the project opens in its version, or the
    /// card says why not.
    pub fn poll(self: *Card) Next {
        const outcome = (self.job orelse return .stay).outcome() orelse return .stay;
        self.stop();
        if (!outcome.ok()) {
            self.failure = self.sentence(outcome.describe());
            return .stay;
        }
        // Looked up again, as every start is: what is on disk decides.
        const answer = self.versions.ask(self.question.project) catch return .stay;
        switch (answer) {
            .leave => return .leave,
            .open => return .open_here,
            .ask => |question| {
                log.warn("zigame {s} was fetched and cannot be started", .{question.version});
                self.failure = "It arrived, and is not the version that was released.";
                return .stay;
            },
        }
    }

    /// `describe`'s words, made for a command's `fetch: …` line, as a
    /// sentence of their own: a capital and a full stop.
    fn sentence(self: *Card, words: []const u8) []const u8 {
        const text = std.fmt.allocPrint(self.versions.arena.allocator(), "{s}.", .{words}) catch return words;
        text[0] = std.ascii.toUpper(text[0]);
        return text;
    }

    /// Esc, Back and Cancel: a download stops first, then the card goes.
    pub fn back(self: *Card) Next {
        if (self.job == null) return .back;
        self.stop();
        return .stay;
    }

    /// The card. `.open_here` remembers the project for this one time.
    pub fn draw(self: *Card) Next {
        var next = self.poll();
        const theme = ds.tokens.current;
        const body_font = ds.font(theme.font_size_md);

        var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = card_tag });
        defer frame.deinit();
        var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        ds.label(@src(), self.title).style(.title).padding(0).draw();
        paragraph(@src(), self.question.project, theme.text_muted, ds.fontMono(theme.font_size_sm));
        paragraph(@src(), self.body, theme.text_secondary, body_font);
        if (self.stand_in_note) |note| paragraph(@src(), note, theme.text_secondary, body_font);
        if (self.patch_note) |note| paragraph(@src(), note, theme.text_secondary, body_font);
        paragraph(@src(), self.here_note, theme.text_muted, body_font);
        if (self.failure) |why| _ = welcome.drawBanner(why, true, null);

        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer row.deinit();
        if (self.job) |job| {
            const progress = job.watch.progress();
            var buffer: [96]u8 = undefined;
            // One line beside its bar and its button, cut in a narrow window.
            theme_dvui.oneLine(@src(), update_notice.downloadWords(&buffer, self.question.version, progress), .{}, .{
                .font = body_font,
                .color_text = .{ .color = theme.text_secondary },
                .padding = dvui.Rect.all(0),
                .gravity_y = 0.5,
            });
            update_notice.drawProgress(progress);
            if (ds.button(@src(), "Cancel").variant(.outlined).size(.sm).tag(back_tag).draw()) next = self.back();
        } else {
            if (ds.button(@src(), self.get_caption).variant(.filled).size(.sm).tag(get_tag).draw()) self.get();
            if (ds.button(@src(), self.here_caption).variant(.outlined).size(.sm).tag(here_tag).draw()) {
                self.versions.here = self.question.project;
                next = .open_here;
            }
            if (ds.button(@src(), "Back").variant(.ghost).size(.sm).tag(back_tag).draw()) next = self.back();
        }
        return next;
    }
};

fn paragraph(src: std.builtin.SourceLocation, text: []const u8, color: dvui.Color, font: dvui.Font) void {
    theme_dvui.words(src, text, .{
        .font = font,
        .color_text = .{ .color = color },
        .padding = dvui.Rect.all(0),
    });
}

test {
    _ = @import("engine_card_tests.zig");
}
