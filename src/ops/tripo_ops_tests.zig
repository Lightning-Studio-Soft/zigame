//! The Tripo steps as ops (`tripo_ops.zig`) against the fake Tripo
//! (`tripo/fake_tripo.zig`): a project in a temporary folder, the key in a
//! temporary file, a clock the test sets. Nothing reaches the network and
//! nothing is spent.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const tripo = @import("../tripo/mod.zig");
const fake = @import("../tripo/fake_tripo.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

/// 2026-11-12T10:04:05Z.
pub const now: i64 = 1_794_477_845;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Box = tripo.check.Box;

/// A transparent picture with solid boxes in it, as PNG bytes.
pub fn picture(width: u32, height: u32, boxes: []const Box) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    for (boxes) |box| {
        var y = box.top;
        while (y < box.bottom) : (y += 1) {
            var x = box.left;
            while (x < box.right) : (x += 1) {
                const at = (@as(usize, y) * width + x) * 4;
                pixels[at] = 180;
                pixels[at + 1] = 120;
                pixels[at + 3] = 255;
            }
        }
    }
    return png.encodeRgba(allocator, width, height, pixels);
}

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    key_file: []u8,
    session: *Session,
    tripo: fake.FakeTripo = .{},

    /// In place: the fake's fetcher points at `self.tripo`.
    pub fn init(self: *Fixture) !void {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const key_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "zigame", tripo.key.file_name });
        errdefer allocator.free(key_file);
        try test_project.createWithGit(root, "empty", "TripoOps");
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        self.* = .{ .tmp = tmp, .root = root, .key_file = key_file, .session = session };
        session.asset_host.fetcher = self.tripo.fetcher();
        session.tripo_host.key_file = key_file;
        session.tripo_host.now = now;
    }

    pub fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.key_file);
        self.tmp.cleanup();
    }

    pub fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    pub fn setKey(self: *Fixture, key: []const u8) !void {
        try tripo.key.save(allocator, blocking_io.io(), self.key_file, key);
    }

    pub fn write(self: *Fixture, rel: []const u8, bytes: []const u8) !void {
        try self.session.project.writeFile(rel, bytes);
    }

    pub fn read(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 1 << 20);
    }

    /// A good prop picture at `art/refs/crate.png`.
    pub fn crate(self: *Fixture) !void {
        const bytes = try picture(1024, 1024, &.{.{ .left = 300, .top = 200, .right = 700, .bottom = 900 }});
        defer allocator.free(bytes);
        try self.write("art/refs/crate.png", bytes);
    }

    /// A four-view sheet at `art/refs/dealer_sheet.png`.
    pub fn sheet(self: *Fixture) !void {
        const bytes = try picture(2048, 600, &.{
            .{ .left = 100, .top = 50, .right = 300, .bottom = 550 },
            .{ .left = 600, .top = 50, .right = 700, .bottom = 550 },
            .{ .left = 1100, .top = 50, .right = 1300, .bottom = 550 },
            .{ .left = 1600, .top = 50, .right = 1700, .bottom = 550 },
        });
        defer allocator.free(bytes);
        try self.write("art/refs/dealer_sheet.png", bytes);
    }

    /// The check's summary for `pictures`, then generate with it.
    pub fn generate(self: *Fixture, pictures: api.TripoPicturesRequest) !api.TripoPlanResult {
        var plan = try self.ops().tripoCheck(allocator, pictures);
        defer plan.deinit();
        try expectEqualStrings("", plan.refused);
        return self.ops().tripoGenerate(allocator, .{ .pictures = pictures, .summary = plan.summary });
    }

    pub fn job(self: *Fixture, arena: std.mem.Allocator, name: []const u8) !tripo.job.Job {
        const rel = try tripo.job.pathOf(allocator, name);
        defer allocator.free(rel);
        const text = try self.read(rel);
        defer allocator.free(text);
        return tripo.job.parse(arena, text);
    }

    /// The `edit:` checkpoints the Tripo ops made, in order.
    pub fn tripoCaptions(self: *Fixture, arena: std.mem.Allocator) ![]const []const u8 {
        const log = try self.ops().history(allocator, .{});
        defer log.deinit();
        var captions: std.ArrayList([]const u8) = .empty;
        for (log.checkpoints) |checkpoint| {
            if (checkpoint.kind != .direct_edit or !contains(checkpoint.caption, "tripo: ")) continue;
            try captions.insert(arena, 0, try arena.dupe(u8, checkpoint.caption));
        }
        return captions.items;
    }
};

fn findingAbout(findings: []const api.TripoFinding, about: []const u8, words: []const u8) bool {
    for (findings) |finding| {
        if (std.mem.eql(u8, finding.about, about) and contains(finding.sentence, words)) return true;
    }
    return false;
}

test "tripo check plans a prop job: what is sent, the options, the credits and the budget left, in the card's words" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();

    var plan = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/crate.png" });
    defer plan.deinit();
    try expectEqualStrings("", plan.refused);
    try expectEqualStrings("crate", plan.job);
    try expectEqualStrings("prop", plan.preset);
    try expectEqualStrings(tripo.presets.image_endpoint, plan.endpoint);
    try expectEqual(@as(usize, 1), plan.sends.len);
    try expectEqualStrings("image", plan.sends[0].view);
    try expectEqualStrings("art/refs/crate.png", plan.sends[0].path);
    try expectEqual(@as(u32, 60), plan.expected_credits);
    try expect(contains(plan.expected_source, "estimate"));
    try expectEqual(tripo.job.default_budget_credits, plan.budget);
    try expectEqual(@as(f64, 500), plan.budget_left);
    try expect(plan.key_set);
    try expectEqual(@as(usize, 0), plan.findings.len);
    // The card's line names the preset, what is sent, the credits, the
    // budget left and the options, most important first.
    try expectEqualStrings("Tripo prop from crate.png: about 60 credits (budget left 500); v3.1-20260211 10000 faces standard texture PBR to scale", plan.summary);
    // A check spends nothing and asks Tripo nothing.
    try expectEqual(@as(u32, 0), fixture.tripo.uploads + fixture.tripo.creates + fixture.tripo.balances);
    try expect(!fixture.session.project.exists("art/tripo/crate"));
}

test "tripo check finds what would stop a send: no key, a spent budget, an unknown preset, a job already there" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.crate();
    try fixture.write(tripo.job.budget_path, "{\"credits\":50}");

    var plan = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/crate.png" });
    defer plan.deinit();
    try expect(!plan.key_set);
    try expect(findingAbout(plan.findings, "key", "zigame tripo key set"));
    try expect(findingAbout(plan.findings, "budget", "zigame tripo"));
    try expect(findingAbout(plan.findings, "budget", "50"));

    var unknown = try fixture.ops().tripoCheck(allocator, .{ .preset = "dragon", .image = "art/refs/crate.png" });
    defer unknown.deinit();
    try expect(contains(unknown.refused, "prop, character, character_part"));

    var missing = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/nothing.png" });
    defer missing.deinit();
    try expect(contains(missing.refused, "art/refs/nothing.png"));

    var outside = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "../secret.png" });
    defer outside.deinit();
    try expect(outside.refused.len > 0);

    try fixture.write("art/tripo/crate/job.json", "{}");
    var taken = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/crate.png" });
    defer taken.deinit();
    try expect(findingAbout(taken.findings, "job", "art/tripo/crate"));
}

test "tripo generate refuses without the person's key, and with a summary that is not the plan's" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.crate();
    const pictures: api.TripoPicturesRequest = .{ .preset = "prop", .image = "art/refs/crate.png" };

    var plan = try fixture.ops().tripoCheck(allocator, pictures);
    defer plan.deinit();
    var keyless = try fixture.ops().tripoGenerate(allocator, .{ .pictures = pictures, .summary = plan.summary });
    defer keyless.deinit();
    try expect(contains(keyless.refused, "zigame tripo key set"));
    try expect(contains(keyless.refused, "never given to a tool"));

    try fixture.setKey("tsk_test_key");
    var changed = try fixture.ops().tripoGenerate(allocator, .{ .pictures = pictures, .summary = "Tripo prop from crate.png: about 1 credit" });
    defer changed.deinit();
    try expect(contains(changed.refused, "summary"));
    try expect(contains(changed.refused, "tripo_check"));

    try expectEqual(@as(u32, 0), fixture.tripo.uploads + fixture.tripo.creates);
    try expect(!fixture.session.project.exists("art/tripo/crate"));
}

test "tripo generate past the project's budget refuses with a sentence and sends nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();
    try fixture.write(tripo.job.budget_path, "{\"credits\":50}");

    var refused = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer refused.deinit();
    try expect(contains(refused.refused, "budget"));
    try expect(contains(refused.refused, "zigame tripo"));
    try expectEqual(@as(u32, 0), fixture.tripo.uploads + fixture.tripo.creates);
}

test "tripo sends nothing while a file that says what was spent, or may be, cannot be read, and says which and why" {
    const job_path = "art/tripo/lamp/job.json";
    const newer_job = "{\"zigame_tripo_job\":2,\"name\":\"lamp\",\"preset\":\"prop\",\"cost\":{\"credits\":470},\"task_id\":\"lamp-1\"}";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ tripo.job.budget_path, "{\"zigame_tripo_budget\":2,\"credits\":10}", "its zigame_tripo_budget is 2, and this one reads up to 1" },
        .{ tripo.job.budget_path, "{\"credits\":10", "not JSON" },
        .{ tripo.job.budget_path, "{\"credits\":\"ten\"}", "no whole number of credits" },
        .{ job_path, newer_job, "its zigame_tripo_job is 2, and this one reads up to 1" },
        .{ job_path, "<<<<<<< HEAD", "not JSON" },
        .{ job_path, "{\"zigame_tripo_job\":1,\"name\":\"lamp\"}", "not a job file zigame wrote" },
    }) |case| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.setKey("tsk_test_key");
        try fixture.crate();
        try fixture.write(case[0], case[1]);

        var plan = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/crate.png" });
        defer plan.deinit();
        try expectEqual(@as(u32, 0), plan.budget);
        try expectEqual(@as(f64, 0), plan.budget_left);
        const told = for (plan.findings) |finding| {
            if (std.mem.eql(u8, finding.about, "budget")) break finding.sentence;
        } else return error.NothingSaidOfTheBudget;
        try expect(contains(told, case[0]));
        try expect(contains(told, case[2]));

        var refused = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
        defer refused.deinit();
        try expect(contains(refused.refused, case[0]));
        try expectEqual(@as(u32, 0), fixture.tripo.uploads + fixture.tripo.creates);

        // The list says it too, beside what it could read.
        var jobs = try fixture.ops().tripoJobs(allocator);
        defer jobs.deinit();
        try expect(contains(jobs.unread, case[0]));
        try expect(contains(jobs.unread, case[2]));
    }
}

test "tripo generate, poll, download and import a prop: job.json records the task, the options, the credits and the times" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();
    fixture.tripo.model_bytes = fox_bytes;

    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    try expectEqualStrings("", sent.refused);
    try expectEqualStrings("task_1", sent.task_id);
    try expectEqualStrings("art/tripo/crate/job.json", sent.job_file);
    try expectEqual(@as(?f64, 1000), sent.balance);
    try expectEqual(@as(u32, 1), fixture.tripo.uploads);
    try expectEqual(@as(u32, 1), fixture.tripo.creates);
    try expectEqualStrings(tripo.presets.image_endpoint, fixture.tripo.createdPath());

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const submitted = try fixture.job(arena, "crate");
    try expectEqualStrings("task_1", submitted.task_id);
    try expectEqualStrings("queued", submitted.status);
    try expectEqualStrings("v3.1-20260211", submitted.options.model);
    try expectEqualStrings("file_1", submitted.inputs[0].file_token);
    try expectEqualStrings("art/refs/crate.png", submitted.inputs[0].path);
    try expectEqual(@as(u32, 60), submitted.expected_credits);
    try expectEqualStrings("2026-11-12T10:04:05Z", submitted.submitted_at);
    try expectEqual(@as(?f64, 1000), submitted.balance_before);
    try expectEqualStrings(tripo.job.terms_note, submitted.terms);

    // Poll: one call each, nothing written, a wait that grows.
    var first = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer first.deinit();
    try expectEqualStrings("queued", first.status);
    try expect(!first.finished);
    try expectEqual(@as(u32, 3), first.next_poll_seconds);
    fixture.session.tripo_host.now = now + 120;
    var second = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer second.deinit();
    try expectEqualStrings("running", second.status);
    try expectEqual(@as(u32, 12), second.next_poll_seconds);
    var done = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer done.deinit();
    try expectEqualStrings("success", done.status);
    try expect(done.finished);
    try expectEqual(@as(?f64, 30), done.credits_used);
    try expect(contains(done.next, "tripo_download"));
    try expectEqualStrings("queued", (try fixture.job(arena, "crate")).status);

    var download = try fixture.ops().tripoDownload(allocator, .{ .job = "crate" });
    defer download.deinit();
    try expectEqualStrings("", download.refused);
    try expectEqualStrings("downloaded", download.status);
    try expectEqualStrings("art/tripo/crate/crate.glb", download.files[0]);
    try expectEqualStrings("art/tripo/crate/preview.webp", download.files[1]);
    try expect(contains(download.next, "tripo_import"));
    const model = try fixture.read("art/tripo/crate/crate.glb");
    defer allocator.free(model);
    try expectEqualStrings(fox_bytes, model);
    const downloaded = try fixture.job(arena, "crate");
    try expectEqualStrings("downloaded", downloaded.status);
    try expectEqual(@as(?f64, 30), downloaded.credits_used);
    try expectEqualStrings("art/tripo/crate/crate.glb", downloaded.model);
    try expectEqualStrings("art/tripo/crate/preview.webp", downloaded.preview);
    try expectEqualStrings("2026-11-12T10:06:05Z", downloaded.finished_at);

    var imported = try fixture.ops().tripoImport(allocator, .{ .job = "crate" });
    defer imported.deinit();
    try expectEqualStrings("", imported.refused);
    try expectEqualStrings("imported", imported.status);
    try expectEqualStrings("assets/models/tripo/crate.glb", imported.files[0]);
    try expectEqualStrings("assets/models/tripo/crate.glb", (try fixture.job(arena, "crate")).imported);
    try expect(fixture.session.project.exists("assets/models/tripo/crate.glb"));

    var jobs = try fixture.ops().tripoJobs(allocator);
    defer jobs.deinit();
    try expect(jobs.key_set);
    try expectEqual(@as(usize, 1), jobs.jobs.len);
    try expectEqualStrings("crate", jobs.jobs[0].job);
    try expectEqualStrings("imported", jobs.jobs[0].status);
    try expectEqual(@as(f64, 30), jobs.charged);
    try expectEqual(@as(usize, 3), jobs.presets.len);

    // One checkpoint per step that wrote files; poll and check wrote none.
    const captions = try fixture.tripoCaptions(arena);
    try expectEqual(@as(usize, 3), captions.len);
    try expect(contains(captions[0], "tripo: generate crate (task task_1)"));
    try expect(contains(captions[1], "tripo: download crate"));
    try expect(contains(captions[2], "tripo: import crate as assets/models/tripo/crate.glb"));

    // The key is in no file of the project.
    const record = try fixture.read("art/tripo/crate/job.json");
    defer allocator.free(record);
    try expect(!contains(record, "tsk_test_key"));
    // The next prop job expects what this one cost.
    var next = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/crate.png", .job = "crate-2" });
    defer next.deinit();
    try expectEqual(@as(u32, 30), next.expected_credits);
    try expectEqual(@as(f64, 470), next.budget_left);
}

test "tripo character from a four-view sheet sends the cut views in Tripo's order and keeps the cuts in the job's folder" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.sheet();
    const pictures: api.TripoPicturesRequest = .{ .preset = "character", .sheet = "art/refs/dealer_sheet.png", .job = "Dealer" };

    var plan = try fixture.ops().tripoCheck(allocator, pictures);
    defer plan.deinit();
    try expectEqualStrings("", plan.refused);
    try expectEqualStrings("dealer", plan.job);
    try expectEqual(@as(usize, 4), plan.sends.len);
    try expectEqualStrings("front", plan.sends[0].view);
    try expectEqualStrings("art/tripo/dealer/front.png", plan.sends[0].path);
    try expectEqualStrings("art/tripo/dealer/right.png", plan.sends[3].path);
    try expect(contains(plan.summary, "dealer_sheet.png (4 views)"));

    var sent = try fixture.generate(pictures);
    defer sent.deinit();
    try expectEqualStrings("", sent.refused);
    try expectEqual(@as(u32, 4), fixture.tripo.uploads);
    try expectEqualStrings(tripo.presets.views_endpoint, fixture.tripo.createdPath());
    try expect(contains(fixture.tripo.createdBody(), "\"quad\":true"));
    for ([_][]const u8{ "front", "left", "back", "right" }) |view| {
        var buffer: [64]u8 = undefined;
        try expect(fixture.session.project.exists(try std.fmt.bufPrint(&buffer, "art/tripo/dealer/{s}.png", .{view})));
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const record = try fixture.job(arena_state.allocator(), "dealer");
    try expectEqualStrings("art/refs/dealer_sheet.png", record.sheet);
    try expectEqual(@as(usize, 4), record.inputs.len);
    try expectEqualStrings("file_4", record.inputs[3].file_token);
}

test "tripo refused key, failed, banned and expired tasks and an unreachable server each end with a sentence" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.crate();

    try fixture.setKey("tsk_wrong_key");
    var wrong = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer wrong.deinit();
    try expect(contains(wrong.refused, "does not accept the key"));
    try expect(contains(wrong.refused, "zigame tripo key set"));
    try expect(!contains(wrong.refused, "tsk_wrong_key"));
    try expectEqual(@as(u32, 0), fixture.tripo.creates);

    try fixture.setKey("tsk_test_key");
    const cases = [_]struct { status: []const u8, job: []const u8, words: []const u8 }{
        .{ .status = "failed", .job = "failed", .words = "could not make this model" },
        .{ .status = "banned", .job = "banned", .words = "does not allow" },
        .{ .status = "expired", .job = "expired", .words = "expired" },
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        fixture.tripo.statuses = &.{case.status};
        var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png", .job = case.job });
        defer sent.deinit();
        try expectEqualStrings("", sent.refused);
        var polled = try fixture.ops().tripoPoll(allocator, .{ .job = case.job });
        defer polled.deinit();
        try expect(polled.finished);
        try expect(contains(polled.failure, case.words));
        try expect(contains(polled.next, "tripo_download"));
        // Download records how it ended: nothing to fetch, nothing charged.
        var recorded = try fixture.ops().tripoDownload(allocator, .{ .job = case.job });
        defer recorded.deinit();
        try expectEqualStrings("", recorded.refused);
        try expectEqualStrings(case.status, recorded.status);
        try expect(contains(recorded.failure, case.words));
        const record = try fixture.job(arena_state.allocator(), case.job);
        try expectEqualStrings(case.status, record.status);
        try expect(contains(record.failure, case.words));
        try expectEqual(@as(f64, 0), record.charged());
    }
    try expectEqual(@as(u32, 0), fixture.tripo.downloads);

    fixture.tripo.unreachable_server = true;
    var offline = try fixture.ops().tripoPoll(allocator, .{ .job = "failed" });
    defer offline.deinit();
    // An ended job is answered from its file: no call at all.
    try expectEqualStrings("failed", offline.status);
    var unreachable_server = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png", .job = "offline" });
    defer unreachable_server.deinit();
    try expect(contains(unreachable_server.refused, "could not reach Tripo"));
}

test "tripo poll says a job timed out and may still finish, and download refuses an unfinished job" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();
    fixture.tripo.statuses = &.{"running"};
    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();

    var early = try fixture.ops().tripoDownload(allocator, .{ .job = "crate" });
    defer early.deinit();
    try expect(contains(early.refused, "not finished"));
    try expectEqual(@as(u32, 0), fixture.tripo.downloads);

    fixture.session.tripo_host.now = now + tripo.job.timeout_seconds + 1;
    var late = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer late.deinit();
    try expect(late.timed_out);
    try expect(!late.finished);
    try expect(contains(late.next, "15 minutes"));
    try expect(contains(late.next, "may still finish"));
}

test "tripo poll refuses a job file whose task id is not one, and a job that is not there" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.write("art/tripo/hostile/job.json", "{\"zigame_tripo_job\":1,\"name\":\"hostile\",\"preset\":\"prop\",\"endpoint\":\"/x\",\"options\":{\"model\":\"m\"},\"task_id\":\"../account/balance\"}");
    var hostile = try fixture.ops().tripoPoll(allocator, .{ .job = "hostile" });
    defer hostile.deinit();
    try expect(contains(hostile.refused, "art/tripo/hostile/job.json"));
    var nothing = try fixture.ops().tripoPoll(allocator, .{ .job = "nothing" });
    defer nothing.deinit();
    try expect(contains(nothing.refused, "no job"));
    var escape = try fixture.ops().tripoPoll(allocator, .{ .job = "../../etc" });
    defer escape.deinit();
    try expect(escape.refused.len > 0);
    try expectEqual(@as(u32, 0), fixture.tripo.polls);
}

test "tripo budget is set by the person alone, and a key file is never inside the project" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try @import("tripo_ops.zig").setBudget(fixture.session, 900);
    var jobs = try fixture.ops().tripoJobs(allocator);
    defer jobs.deinit();
    try expectEqual(@as(u32, 900), jobs.budget);
    try expect(!jobs.key_set);
    // No tool sets the budget or touches the key.
    for (api.tools) |row| {
        try expect(!contains(row.name, "budget"));
        try expect(!contains(row.name, "key"));
    }
}

const Hop = struct {
    jobs: ?api.TripoJobsResult = null,
    plan: ?api.TripoPlanResult = null,
    poll: ?api.TripoJobResult = null,
    failed: ?anyerror = null,

    fn run(self: *Hop, ops: api.Ops) void {
        self.jobs = ops.tripoJobs(allocator) catch |err| {
            self.failed = err;
            return;
        };
        self.plan = ops.tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/crate.png" }) catch |err| {
            self.failed = err;
            return;
        };
        self.poll = ops.tripoPoll(allocator, .{ .job = "nothing" }) catch |err| {
            self.failed = err;
            return;
        };
    }
};

test "tripo ops from the MCP thread run on the owner thread through the mailbox, and their answers come back" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.crate();
    var mailbox = @import("mailbox.zig").Mailbox.init(std.testing.io, fixture.ops());
    var hop: Hop = .{};
    const thread = try std.Thread.spawn(.{}, Hop.run, .{ &hop, mailbox.ops() });
    while (mailbox.executed < 3 and hop.failed == null) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();
    if (hop.failed) |err| return err;
    defer if (hop.jobs) |*answer| answer.deinit();
    defer if (hop.plan) |*answer| answer.deinit();
    defer if (hop.poll) |*answer| answer.deinit();
    try expectEqual(@as(usize, 3), hop.jobs.?.presets.len);
    try expectEqualStrings("crate", hop.plan.?.job);
    try expect(contains(hop.poll.?.refused, "no job"));
}
