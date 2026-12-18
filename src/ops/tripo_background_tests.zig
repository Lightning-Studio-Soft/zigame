//! Tripo's steps in the background (`tripo_background.zig`) against the fake
//! Tripo: a host that steps the jobs (`Jobs.host_steps`, the editor's chat
//! pane) gets its answer at once while the job runs on its own thread; each
//! step is folded in on the Session's thread, at Tripo's pace by the
//! session's clock (the test moves it). Nothing reaches the network.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const tripo = @import("../tripo/mod.zig");
const background = @import("tripo_background.zig");
const fixtures = @import("tripo_ops_tests.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Fixture = fixtures.Fixture;
const Phase = background.Phase;
const now = fixtures.now;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

fn contains(haystack: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ needle, haystack });
    return false;
}

/// Step the jobs (starting what is due) until `name` has no step under way:
/// the worker's step finished and was folded in on this thread. No deadline:
/// the worker is a thread, and a busy machine runs it late.
fn settle(session: *Session, name: []const u8) void {
    session.tripo_jobs.step(session);
    var patience: Patience = .start(std.testing.io, "the Tripo job's step to finish");
    while (session.tripo_jobs.find(name)) |job| {
        if (job.leg == null) return;
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        session.tripo_jobs.step(session);
    }
}

/// A fixture whose host steps the jobs, with a key and a prop picture.
fn backgroundFixture(fixture: *Fixture) !void {
    try fixture.init();
    errdefer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();
    fixture.session.tripo_jobs.host_steps = true;
}

test "tripo generate in the background answers at once, and stepping it records the task and follows Tripo at its pace" {
    var fixture: Fixture = undefined;
    try backgroundFixture(&fixture);
    defer fixture.deinit();
    const session = fixture.session;
    fixture.tripo.model_bytes = fox_bytes;
    fixture.tripo.statuses = &.{ "queued", "running", "success" };
    fixture.tripo.progresses = &.{ 0, 40, 100 };

    // Held at its first call: generate has answered, and nothing reached
    // Tripo's task endpoint yet.
    fixture.tripo.hold.store(true, .release);
    // Let go on any failure, or closing the session waits on it forever.
    defer fixture.tripo.hold.store(false, .release);
    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    try expectEqualStrings("", sent.refused);
    try expectEqualStrings("crate", sent.job);
    try expectEqualStrings("", sent.task_id);
    try expect(contains(sent.next, "in the background"));
    const job = session.tripo_jobs.find("crate").?;
    try expectEqual(Phase.sending, job.phase);
    try expectEqual(@as(u32, 0), fixture.tripo.creates);
    try expect(!session.project.exists("art/tripo/crate/job.json"));
    // While it is sent, a second job of that name is a problem, and its
    // credits count against what the budget has left.
    var again = try fixture.ops().tripoCheck(allocator, .{ .preset = "prop", .image = "art/refs/crate.png" });
    defer again.deinit();
    var being_sent = false;
    for (again.findings) |finding| {
        if (std.mem.indexOf(u8, finding.sentence, "being sent to Tripo") != null) being_sent = true;
    }
    try expect(being_sent);
    try expectEqual(@as(f64, 440), again.budget_left);

    fixture.tripo.hold.store(false, .release);
    settle(session, "crate");
    try expectEqual(@as(u32, 1), fixture.tripo.uploads);
    try expectEqual(@as(u32, 1), fixture.tripo.creates);
    try expectEqual(Phase.generating, job.phase);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const submitted = try fixture.job(arena, "crate");
    try expectEqualStrings("task_1", submitted.task_id);
    try expectEqualStrings("queued", submitted.status);

    // Tripo's pace, by the session's clock: the first look 3 s after the
    // task was created, and nothing before it is due.
    session.tripo_jobs.step(session);
    try expectEqual(@as(u32, 0), fixture.tripo.polls);
    session.tripo_host.now = now + 3;
    settle(session, "crate");
    try expectEqual(@as(u32, 1), fixture.tripo.polls);
    try expectEqualStrings("queued", job.last.?.status);
    try expectEqual(@as(u8, 0), job.last.?.progress);
    // tripo_poll answers from the job and asks Tripo nothing.
    var polled = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer polled.deinit();
    try expectEqualStrings("", polled.refused);
    try expect(polled.running);
    try expect(!polled.finished);
    try expectEqualStrings("queued", polled.status);
    try expect(contains(polled.next, "no need to poll"));
    try expectEqual(@as(u32, 1), fixture.tripo.polls);
    session.tripo_jobs.step(session);
    try expectEqual(@as(u32, 1), fixture.tripo.polls);

    session.tripo_host.now = now + 6;
    settle(session, "crate");
    try expectEqualStrings("running", job.last.?.status);
    try expectEqual(@as(u8, 40), job.last.?.progress);
    session.tripo_host.now = now + 9;
    settle(session, "crate");
    try expectEqual(Phase.ready, job.phase);
    try expectEqual(@as(u8, 100), job.last.?.progress);
    try expectEqual(@as(?f64, 30), job.last.?.credits_used);
    // Polling stopped with the task.
    session.tripo_host.now = now + 60;
    session.tripo_jobs.step(session);
    try expectEqual(@as(u32, 3), fixture.tripo.polls);

    // The download answers at once too; stepping brings the model in.
    var asked = try fixture.ops().tripoDownload(allocator, .{ .job = "crate" });
    defer asked.deinit();
    try expectEqualStrings("", asked.refused);
    try expect(asked.running);
    try expectEqual(Phase.downloading, job.phase);
    settle(session, "crate");
    try expectEqual(Phase.downloaded, job.phase);
    try expectEqualStrings("art/tripo/crate/crate.glb", job.last.?.files[0]);
    const model = try fixture.read("art/tripo/crate/crate.glb");
    defer allocator.free(model);
    try expectEqualStrings(fox_bytes, model);
    try expectEqualStrings("downloaded", (try fixture.job(arena, "crate")).status);
    // Asked again, poll and download answer from the file.
    var done = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer done.deinit();
    try expect(done.finished);
    try expect(!done.running);
    try expectEqualStrings("downloaded", done.status);

    // The same checkpoints the steps make in line.
    const captions = try fixture.tripoCaptions(arena);
    try expectEqual(@as(usize, 2), captions.len);
    try expect(contains(captions[0], "tripo: generate crate (task task_1)"));
    try expect(contains(captions[1], "tripo: download crate"));
}

test "tripo cancel stops the polls, and a cancel before the task is created spends nothing" {
    var fixture: Fixture = undefined;
    try backgroundFixture(&fixture);
    defer fixture.deinit();
    const session = fixture.session;
    fixture.tripo.statuses = &.{"running"};

    // Cancelled while the picture goes up: the task is never created.
    fixture.tripo.hold.store(true, .release);
    // Let go on any failure, or closing the session waits on it forever.
    defer fixture.tripo.hold.store(false, .release);
    var early = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png", .job = "early" });
    defer early.deinit();
    session.tripo_jobs.cancel("early");
    fixture.tripo.hold.store(false, .release);
    settle(session, "early");
    const stopped = session.tripo_jobs.find("early").?;
    try expectEqual(Phase.cancelled, stopped.phase);
    try expectEqual(@as(u32, 0), fixture.tripo.creates);
    try expect(!session.project.exists("art/tripo/early/job.json"));
    try expect(!stopped.has_task);

    // Cancelled while Tripo works on it: no more polls, and the record stays
    // (Tripo holds its credits; zigame cannot give them back).
    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    settle(session, "crate");
    session.tripo_host.now = now + 3;
    settle(session, "crate");
    try expectEqual(@as(u32, 1), fixture.tripo.polls);
    session.tripo_jobs.cancel("crate");
    const job = session.tripo_jobs.find("crate").?;
    try expectEqual(Phase.cancelled, job.phase);
    try expect(job.has_task);
    for (1..4) |minute| {
        session.tripo_host.now = now + @as(i64, @intCast(minute)) * 60;
        session.tripo_jobs.step(session);
    }
    try expectEqual(@as(u32, 1), fixture.tripo.polls);
    try expect(session.project.exists("art/tripo/crate/job.json"));
    // tripo_poll does not undo the person's cancel.
    var polled = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer polled.deinit();
    try expect(contains(polled.next, "cancelled"));
    try expectEqual(@as(u32, 1), fixture.tripo.polls);

    // The agent's next turn hears it once, with what it cost.
    var news: std.Io.Writer.Allocating = .init(allocator);
    defer news.deinit();
    try expect(try session.tripo_jobs.writeNews(&news.writer, ""));
    try expect(contains(news.written(), "early: the person cancelled it before Tripo had it: nothing was spent"));
    try expect(contains(news.written(), "crate: the person cancelled it"));
    try expect(contains(news.written(), "not refunded"));
    news.clearRetainingCapacity();
    try expect(!try session.tripo_jobs.writeNews(&news.writer, ""));

    // Ask again picks the polls up where they stopped; Close lets the job go.
    session.tripo_jobs.askAgain(session, "crate");
    settle(session, "crate");
    try expectEqual(@as(u32, 2), fixture.tripo.polls);
    try expectEqual(Phase.generating, job.phase);
    session.tripo_jobs.dismiss("early");
    try expect(session.tripo_jobs.find("early") == null);
}

test "tripo background: a task that fails ends the job with Tripo's reason, and its download records it" {
    var fixture: Fixture = undefined;
    try backgroundFixture(&fixture);
    defer fixture.deinit();
    const session = fixture.session;
    fixture.tripo.statuses = &.{ "queued", "failed" };

    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    settle(session, "crate");
    session.tripo_host.now = now + 3;
    settle(session, "crate");
    session.tripo_host.now = now + 6;
    settle(session, "crate");
    const job = session.tripo_jobs.find("crate").?;
    try expectEqual(Phase.ended, job.phase);
    try expect(contains(job.last.?.failure, "could not make this model"));

    var news: std.Io.Writer.Allocating = .init(allocator);
    defer news.deinit();
    try expect(try session.tripo_jobs.writeNews(&news.writer, "Context: "));
    try expect(contains(news.written(), "could not make this model"));
    try expect(contains(news.written(), "tripo_download job=crate"));

    var recorded = try fixture.ops().tripoDownload(allocator, .{ .job = "crate" });
    defer recorded.deinit();
    settle(session, "crate");
    try expectEqual(Phase.recorded, job.phase);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const record = try fixture.job(arena_state.allocator(), "crate");
    try expectEqualStrings("failed", record.status);
    try expectEqual(@as(f64, 0), record.charged());
    try expectEqual(@as(u32, 0), fixture.tripo.downloads);
}

test "tripo background: not finished after 15 minutes stops asking, and tripo_poll asks once more" {
    var fixture: Fixture = undefined;
    try backgroundFixture(&fixture);
    defer fixture.deinit();
    const session = fixture.session;
    fixture.tripo.statuses = &.{"running"};

    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    settle(session, "crate");
    session.tripo_host.now = now + tripo.job.timeout_seconds + 1;
    settle(session, "crate");
    const job = session.tripo_jobs.find("crate").?;
    try expectEqual(Phase.timed_out, job.phase);
    try expect(contains(job.last.?.next, "may still finish"));
    const polls = fixture.tripo.polls;
    session.tripo_host.now = now + tripo.job.timeout_seconds + 601;
    session.tripo_jobs.step(session);
    try expectEqual(polls, fixture.tripo.polls);

    var polled = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer polled.deinit();
    try expect(polled.running);
    settle(session, "crate");
    try expectEqual(polls + 1, fixture.tripo.polls);
    try expectEqual(Phase.timed_out, job.phase);
}

test "tripo background: a job sent before the editor opened is followed from its file" {
    var fixture: Fixture = undefined;
    try backgroundFixture(&fixture);
    defer fixture.deinit();
    const session = fixture.session;
    // Sent in line (the CLI), then followed by a host that steps the jobs.
    session.tripo_jobs.host_steps = false;
    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    try expectEqualStrings("task_1", sent.task_id);
    try expect(session.tripo_jobs.find("crate") == null);
    session.tripo_jobs.host_steps = true;

    var polled = try fixture.ops().tripoPoll(allocator, .{ .job = "crate" });
    defer polled.deinit();
    try expect(polled.running);
    try expectEqualStrings("queued", polled.status);
    settle(session, "crate");
    try expectEqual(@as(u32, 1), fixture.tripo.polls);
    try expectEqualStrings("queued", session.tripo_jobs.find("crate").?.last.?.status);
}

test "tripo background: a session closed while a job is sent still records the task Tripo created" {
    var fixture: Fixture = undefined;
    try backgroundFixture(&fixture);
    defer fixture.deinit();
    const session = fixture.session;
    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    // Never stepped: closing waits for the send and writes its record.
    session.tripo_jobs.deinit(session);
    try expect(session.tripo_jobs.find("crate") == null);
    try expectEqual(@as(u32, 1), fixture.tripo.creates);
    try expect(session.project.exists("art/tripo/crate/job.json"));
}

test "tripo in line (no host steps the jobs) says each step on the progress writer" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();
    var said: std.Io.Writer.Allocating = .init(allocator);
    defer said.deinit();
    fixture.session.tripo_host.progress = &said.writer;
    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    try expectEqualStrings("task_1", sent.task_id);
    try expect(contains(said.written(), "uploading art/refs/crate.png (1 of 1)"));
    try expect(contains(said.written(), "creating the task"));
    try expect(fixture.session.tripo_jobs.find("crate") == null);
}

test "adversarial: closing a session while a background poll leg runs detaches cleanly without touching freed Session memory" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const BlockingFetcher = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        completed: std.atomic.Value(bool) = .init(false),
        fn fetcher(self: *@This()) @import("../package/update.zig").Fetcher {
            return .{ .context = self, .vtable = &.{ .fetch = fetchImpl, .send = sendImpl } };
        }
        fn fetchImpl(_: *anyopaque, _: []const u8, _: *std.Io.Writer) @import("../package/update.zig").FetchError!void {
            return error.FetchFailed;
        }
        fn sendImpl(context: *anyopaque, _: @import("../package/update.zig").SendRequest, sink: *std.Io.Writer) @import("../package/update.zig").FetchError!u16 {
            const self: *@This() = @ptrCast(@alignCast(context));
            var private_io: std.Io.Threaded = .init_single_threaded;
            private_io.allocator = std.heap.page_allocator;
            defer private_io.deinit();
            self.entered.store(true, .release);
            // Held until the test lets it go (a defer does, on every path).
            while (!self.release.load(.acquire)) {
                std.Io.sleep(private_io.io(), .fromMilliseconds(5), .awake) catch break;
            }
            sink.writeAll("{\"code\":0,\"data\":{\"task_id\":\"task_1\",\"status\":\"running\",\"progress\":50}}") catch {};
            self.completed.store(true, .release);
            return 200;
        }
    };
    var blocking: BlockingFetcher = .{};
    defer blocking.release.store(true, .release);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const root = try std.fs.path.join(allocator, &.{ path_buf[0..path_len], "proj" });
    defer allocator.free(root);
    var created = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    created.deinit();

    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    const key_file = try std.fs.path.join(allocator, &.{ path_buf[0..path_len], "tripo.json" });
    defer allocator.free(key_file);
    try tripo.key.save(allocator, std.testing.io, key_file, "tsk_test_key");
    session.tripo_host.key_file = key_file;
    session.asset_host.fetcher = blocking.fetcher();
    session.tripo_jobs.host_steps = true;

    const record: tripo.job.Job = .{
        .name = "crate",
        .preset = "prop",
        .endpoint = tripo.presets.image_endpoint,
        .options = tripo.presets.find("prop").?.options,
        .task_id = "task_1",
        .status = "running",
    };
    const record_text = try tripo.job.render(allocator, record);
    defer allocator.free(record_text);
    try session.project.writeFile("art/tripo/crate/job.json", record_text);

    var polled = try session.ops().tripoPoll(allocator, .{ .job = "crate" });
    polled.deinit();
    var entering: Patience = .start(std.testing.io, "the poll leg to reach the fetcher");
    while (!blocking.entered.load(.acquire)) {
        _ = entering.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
    }
    session.tripo_jobs.find("crate").?.leg.?.allow_abandon_in_test = true;
    // Free the entire Session while the poll thread is still inside sendImpl!
    session.deinit();
    blocking.release.store(true, .release);
    var completing: Patience = .start(std.testing.io, "the let-go poll leg to finish its fetch");
    while (!blocking.completed.load(.acquire)) {
        _ = completing.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
    }
    std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};
}
