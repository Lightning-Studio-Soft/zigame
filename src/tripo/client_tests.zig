//! The Tripo v3 client (`client.zig`) against the fake Tripo: what each call
//! sends, what it reads back, and a sentence for every way it can fail.
const std = @import("std");
const client_mod = @import("client.zig");
const presets = @import("presets.zig");
const fake = @import("fake_tripo.zig");

const Client = client_mod.Client;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    tripo: fake.FakeTripo = .{},

    fn init() Fixture {
        return .{ .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
    }

    fn client(self: *Fixture, key: []const u8) Client {
        return .{ .arena = self.arena_state.allocator(), .fetcher = self.tripo.fetcher(), .key = key };
    }
};

test "tripo client uploads a picture as multipart and reads back its token" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const tripo = fixture.client("tsk_test_key");
    const answer = try tripo.upload("refs/crate.png", "image/png", "\x89PNG-bytes");
    try expectEqualStrings("file_1", answer.ok);
    try expectEqual(@as(u32, 1), fixture.tripo.uploads);
    try expectEqualStrings("crate.png", fixture.tripo.uploadedName());
}

test "tripo client creates an image task with the preset's options, and a views task in Tripo's order" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const tripo = fixture.client("tsk_test_key");
    const prop = presets.find("prop").?;
    const one = try tripo.createTask(.image, &.{.{ .view = .front, .token = "file_1" }}, prop.options);
    try expectEqualStrings("task_1", one.ok);
    try expectEqualStrings("/generation/image-to-model", fixture.tripo.createdPath());
    const body = fixture.tripo.createdBody();
    try expect(contains(body, "\"input\":\"file_1\""));
    try expect(contains(body, "\"model\":\"v3.1-20260211\""));
    try expect(contains(body, "\"face_limit\":10000"));
    try expect(contains(body, "\"auto_size\":true"));
    try expect(!contains(body, "\"quad\""));

    const character = presets.find("character").?;
    const views = [_]client_mod.ViewToken{
        .{ .view = .front, .token = "file_1" },
        .{ .view = .left, .token = "file_2" },
        .{ .view = .back, .token = "file_3" },
        .{ .view = .right, .token = "file_4" },
    };
    _ = try tripo.createTask(.views, &views, character.options);
    try expectEqualStrings("/generation/multiview-to-model", fixture.tripo.createdPath());
    try expect(contains(fixture.tripo.createdBody(), "\"inputs\":[{\"front\":\"file_1\"},{\"left\":\"file_2\"},{\"back\":\"file_3\"},{\"right\":\"file_4\"}]"));
    try expect(contains(fixture.tripo.createdBody(), "\"model\":\"P2-20260801\""));
    try expect(contains(fixture.tripo.createdBody(), "\"quad\":true"));
}

test "tripo client reads a task through its states to the model, its picture and its cost" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const tripo = fixture.client("tsk_test_key");
    const first = (try tripo.task("task_1")).ok;
    try expectEqual(client_mod.Status.queued, first.status);
    try expect(!first.status.finished());
    _ = try tripo.task("task_1");
    const done = (try tripo.task("task_1")).ok;
    try expectEqual(client_mod.Status.success, done.status);
    try expectEqual(@as(u8, 100), done.progress);
    try expectEqualStrings(fake.model_url, done.model_url);
    try expectEqualStrings(fake.preview_url, done.preview_url);
    try expectEqual(@as(?f64, 30), done.credits_consumed);

    fixture.tripo.balance = 812.5;
    const balance = (try tripo.balance()).ok;
    try expectEqual(@as(f64, 812.5), balance.balance);
}

test "tripo client says Tripo refused the key, and never repeats the key" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const tripo = fixture.client("tsk_wrong_secret");
    const answer = try tripo.balance();
    try expectEqual(client_mod.Failure.Kind.bad_key, answer.failed.kind);
    try expect(contains(answer.failed.sentence, "does not accept the key"));
    try expect(contains(answer.failed.sentence, "zigame tripo key set"));
    try expect(!contains(answer.failed.sentence, "tsk_wrong_secret"));
}

test "tripo client gives every refusal its own sentence" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const tripo = fixture.client("tsk_test_key");
    const prop = presets.find("prop").?;
    const one = [_]client_mod.ViewToken{.{ .view = .front, .token = "file_1" }};

    fixture.tripo.refuse_create = .{ .status = 403, .code = 2010, .message = "Insufficient credits" };
    const poor = (try tripo.createTask(.image, &one, prop.options)).failed;
    try expectEqual(client_mod.Failure.Kind.no_credits, poor.kind);
    try expect(contains(poor.sentence, "too few credits"));
    try expect(contains(poor.sentence, "Insufficient credits"));

    fixture.tripo.refuse_create = .{ .status = 429, .code = 1007, .message = "Rate limit exceeded" };
    try expectEqual(client_mod.Failure.Kind.rate_limited, (try tripo.createTask(.image, &one, prop.options)).failed.kind);

    fixture.tripo.refuse_create = .{ .status = 400, .code = 2008, .message = "Content policy violation" };
    try expectEqual(client_mod.Failure.Kind.banned, (try tripo.createTask(.image, &one, prop.options)).failed.kind);

    fixture.tripo.refuse_create = .{ .status = 502, .code = 1000, .message = "Bad gateway" };
    const server = (try tripo.createTask(.image, &one, prop.options)).failed;
    try expectEqual(client_mod.Failure.Kind.server, server.kind);
    try expect(contains(server.sentence, "HTTP 502"));

    fixture.tripo.refuse_create = .{ .status = 400, .code = 1004, .message = "Invalid parameter", .suggestion = "Check face_limit" };
    const refused = (try tripo.createTask(.image, &one, prop.options)).failed;
    try expectEqual(client_mod.Failure.Kind.refused, refused.kind);
    try expect(contains(refused.sentence, "Check face_limit"));
    try expect(contains(refused.sentence, "code 1004"));

    fixture.tripo.unreachable_server = true;
    const gone = (try tripo.balance()).failed;
    try expectEqual(client_mod.Failure.Kind.unreachable_server, gone.kind);
    try expect(contains(gone.sentence, "could not reach Tripo"));
}

test "tripo client says why a task ended without a model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const banned = try client_mod.taskFailure(arena, .{ .status = .failed, .status_text = "failed", .error_code = 2008 });
    try expectEqual(client_mod.Failure.Kind.banned, banned.kind);
    const legacy = try client_mod.taskFailure(arena, .{ .status = .banned, .status_text = "banned" });
    try expectEqual(client_mod.Failure.Kind.banned, legacy.kind);
    const expired = try client_mod.taskFailure(arena, .{ .status = .expired, .status_text = "expired" });
    try expect(contains(expired.sentence, "expired"));
    const failed = try client_mod.taskFailure(arena, .{ .status = .failed, .status_text = "failed", .error_code = 3001, .error_message = "Generation failed" });
    try expectEqual(client_mod.Failure.Kind.task_failed, failed.kind);
    try expect(contains(failed.sentence, "Generation failed"));
    try expect(contains(failed.sentence, "releases the credits"));
}

test "tripo client takes ids that are ids only: a job file is a stranger's" {
    try expect(client_mod.validId("task_1-ab"));
    try expect(!client_mod.validId("../account/balance"));
    try expect(!client_mod.validId("task?x=1"));
    try expect(!client_mod.validId(""));
    var fixture = Fixture.init();
    defer fixture.deinit();
    const tripo = fixture.client("tsk_test_key");
    const answer = try tripo.task("../account/balance");
    try expectEqual(client_mod.Failure.Kind.refused, answer.failed.kind);
    try expectEqual(@as(u32, 0), fixture.tripo.balances);
}

test "tripo presets resolve overrides and refuse what Tripo would not take" {
    var why: []const u8 = "";
    const character = presets.find("character").?;
    const lowered = presets.resolve(character, .{ .face_limit = 12_000, .texture = false, .pbr = false }, &why).?;
    try expectEqual(@as(?u32, 12_000), lowered.face_limit);
    try expect(!lowered.texture);
    // PBR turns the texture on, as Tripo does.
    const pbr = presets.resolve(character, .{ .texture = false }, &why).?;
    try expect(pbr.texture);
    try expect(presets.resolve(character, .{ .model = "v9" }, &why) == null);
    try expect(contains(why, "P2-20260801"));
    try expect(presets.resolve(character, .{ .model = "P1-20260311" }, &why) == null);
    try expect(contains(why, "quad"));
    try expect(presets.resolve(character, .{ .face_limit = 3 }, &why) == null);
    try expectEqualStrings("prop, character, character_part", presets.names_list);
    var buffer: [128]u8 = undefined;
    try expectEqualStrings("P2-20260801 quad 20000 faces detailed texture PBR", presets.describe(&buffer, character.options));
}
