//! Tests for the updater (`update.zig`, `manifest_sign.zig`): what the manifest
//! means, what a signature proves, which version wins, what a check does to the
//! disk, and the swap on the next start.
//!
//! Nothing here opens a socket. Everything the updater fetches comes through the
//! `Fetcher` vtable, so a fake hands over bytes and the tests stay in the fast,
//! core-only `zig build test`. `HttpFetcher` — the forty lines that do talk to
//! `std.http.Client` — is served from a loopback socket in
//! `http_fetcher_tests.zig` (the request head it writes, byte for byte).
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");
const sign = @import("manifest_sign.zig");
const launch = @import("launch.zig");
const notices = @import("notices.zig");
const targz = @import("targz.zig");
const bundle = @import("bundle.zig");
const single_file = @import("single_file.zig");
const project_mod = @import("../project/project.zig");
const manifest_mod = @import("../project/manifest.zig");
const png = @import("../image/png.zig");
const Patience = @import("../harness/patience.zig").Patience;
const patient_lock = @import("../util/patient_lock.zig");

const testing = std.testing;
const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

// ─── The canonical form ──────────────────────────────────────────────────────

test "the canonical form sorts keys, drops the signature and keeps no whitespace" {
    const text =
        \\{ "zigame_update": 1, "signature": "AAAA", "version": "1.2.0",
        \\  "targets": { "windows-x86_64": { "size": 12, "url": "u", "sha256": "d" } } }
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const canonical = try update.canonicalize(allocator, parsed.value);
    defer allocator.free(canonical);
    try expectEqualStrings(
        \\{"targets":{"windows-x86_64":{"sha256":"d","size":12,"url":"u"}},"version":"1.2.0","zigame_update":1}
    , canonical);
}

test "two spellings of the same manifest canonicalise to the same bytes" {
    const one =
        \\{"zigame_update":1,"version":"2.0.0","notes":"a \"quoted\" note","targets":{}}
    ;
    const two =
        \\{
        \\  "targets": {},
        \\  "notes": "a \"quoted\" note",
        \\  "version": "2.0.0",
        \\  "zigame_update": 1,
        \\  "signature": "this is not part of it"
        \\}
    ;
    const first = try canonicalOf(one);
    defer allocator.free(first);
    const second = try canonicalOf(two);
    defer allocator.free(second);
    try expectEqualStrings(first, second);
}

test "a manifest needs the format marker, and unknown members are still signed" {
    try expectError(error.NotAManifest, update.parseManifest(allocator, "not json"));
    try expectError(error.NotAManifest, update.parseManifest(allocator, "{}"));
    try expectError(error.NotAManifest, update.parseManifest(allocator, "{\"zigame_update\":2}"));

    // A member this engine does not know about is part of the canonical form,
    // so it cannot be added or removed without breaking the signature.
    var manifest = try update.parseManifest(allocator,
        \\{"zigame_update":1,"version":"1.0.0","channel":"beta"}
    );
    defer manifest.deinit();
    try expect(std.mem.indexOf(u8, manifest.canonical, "\"channel\":\"beta\"") != null);
}

// ─── Signing ─────────────────────────────────────────────────────────────────

test "a signed manifest verifies, and one changed byte does not" {
    const pair = sign.generate(io);
    const public = sign.publicText(pair);
    const body = try update.renderManifest(allocator, .{
        .version = "1.2.0",
        .notes = "Fixes the coin counter.",
        .target_key = "windows-x86_64",
        .url = "https://example.test/g-1.2.0-windows-x86_64.exe",
        .size = 4242,
        .sha256 = &hexDigestOf("the published build"),
        .key = pair,
    });
    defer allocator.free(body);

    var manifest = try update.parseManifest(allocator, body);
    defer manifest.deinit();
    try expectEqual(update.Signature.verified, update.checkSignature(&manifest, &public));

    // The same manifest with one field edited: same signature, different bytes.
    const tampered = try std.mem.replaceOwned(u8, allocator, body, "4242", "4243");
    defer allocator.free(tampered);
    var forged = try update.parseManifest(allocator, tampered);
    defer forged.deinit();
    try expectEqual(update.Signature.bad, update.checkSignature(&forged, &public));

    // And against somebody else's key.
    const other = sign.publicText(sign.generate(io));
    try expectEqual(update.Signature.bad, update.checkSignature(&manifest, &other));
}

test "an unsigned manifest is missing, not verified, and no key checks nothing" {
    const body = try update.renderManifest(allocator, .{
        .version = "1.2.0",
        .target_key = "windows-x86_64",
        .url = "https://example.test/g.exe",
        .size = 1,
        .sha256 = &hexDigestOf("something else"),
    });
    defer allocator.free(body);
    var manifest = try update.parseManifest(allocator, body);
    defer manifest.deinit();
    try expect(manifest.signature == null);

    const public = sign.publicText(sign.generate(io));
    try expectEqual(update.Signature.missing, update.checkSignature(&manifest, &public));
    try expectEqual(update.Signature.unchecked, update.checkSignature(&manifest, null));
    try expectEqual(update.Signature.unchecked, update.checkSignature(&manifest, ""));
}

test "the secret file round-trips and is never overwritten" {
    const pair = sign.generate(io);
    const contents = try sign.renderSecret(allocator, pair);
    defer allocator.free(contents);
    const restored = try sign.parseSecret(allocator, contents);
    try expectEqualStrings(&sign.publicText(pair), &sign.publicText(restored));
    try expectError(error.NotAKeyFile, sign.parseSecret(allocator, "{}"));

    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sign.writeSecret(allocator, io, sandbox.path(), pair);
    const loaded = (try sign.loadSecret(allocator, io, sandbox.path())).?;
    try expectEqualStrings(&sign.publicText(pair), &sign.publicText(loaded));
    // A second key would silently orphan every installed copy of the game.
    try expectError(error.PathAlreadyExists, sign.writeSecret(allocator, io, sandbox.path(), sign.generate(io)));

    // The seed IS the whole secret: the file must not be readable by every
    // account on the machine. (Windows has no mode bits to check here; its
    // permissions are ACLs this API cannot express.)
    if (comptime @hasDecl(std.Io.File.Permissions, "toMode")) {
        const secret_path = try std.fs.path.join(allocator, &.{ sandbox.path(), sign.secret_path });
        defer allocator.free(secret_path);
        const stat = try std.Io.Dir.cwd().statFile(io, secret_path, .{});
        try expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
}

test "a project without a key simply has none" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try expect((try sign.loadSecret(allocator, io, sandbox.path())) == null);
}

// ─── Versions ────────────────────────────────────────────────────────────────

test "version comparison is semver-ish and never promotes rubbish" {
    const table = [_]struct { candidate: []const u8, current: []const u8, newer: bool }{
        .{ .candidate = "0.2.0", .current = "0.1.9", .newer = true },
        .{ .candidate = "1.0", .current = "0.9.9", .newer = true },
        .{ .candidate = "1.0.1", .current = "1.0", .newer = true },
        .{ .candidate = "1.10.0", .current = "1.9.0", .newer = true },
        .{ .candidate = "0.1.0", .current = "0.1.0", .newer = false },
        .{ .candidate = "1.0", .current = "1.0.0", .newer = false },
        .{ .candidate = "0.0.9", .current = "0.1.0", .newer = false },
        // A release beats its own pre-releases; a pre-release loses to it.
        .{ .candidate = "1.0.0", .current = "1.0.0-rc.1", .newer = true },
        .{ .candidate = "1.0.0-rc.1", .current = "1.0.0", .newer = false },
        .{ .candidate = "1.0.0-rc.2", .current = "1.0.0-rc.1", .newer = true },
        .{ .candidate = "1.0.0-beta", .current = "1.0.0-rc", .newer = false },
        // Build metadata is not part of the comparison.
        .{ .candidate = "1.2.0+build9", .current = "1.2.0", .newer = false },
        // Rubbish reads as zero, so it can never look newer.
        .{ .candidate = "garbage", .current = "0.1.0", .newer = false },
        .{ .candidate = "", .current = "0.0.0", .newer = false },
        .{ .candidate = "0.0.1", .current = "", .newer = true },
    };
    for (table) |row| {
        const actual = update.isNewer(row.candidate, row.current);
        if (actual != row.newer) {
            std.debug.print("isNewer(\"{s}\", \"{s}\") = {}, expected {}\n", .{ row.candidate, row.current, actual, row.newer });
            return error.TestUnexpectedResult;
        }
    }
}

test "pre-releases order by SemVer: a numbered identifier by its number, rc.10 after rc.9" {
    const table = [_]struct { candidate: []const u8, current: []const u8, newer: bool }{
        .{ .candidate = "1.1.0-rc.10", .current = "1.1.0-rc.9", .newer = true },
        .{ .candidate = "1.1.0-rc.9", .current = "1.1.0-rc.10", .newer = false },
        .{ .candidate = "1.1.0-beta.11", .current = "1.1.0-beta.2", .newer = true },
        .{ .candidate = "1.1.0-rc.1", .current = "1.1.0-beta.11", .newer = true },
        // More identifiers, the rest equal: newer.
        .{ .candidate = "1.1.0-rc.1", .current = "1.1.0-rc", .newer = true },
        .{ .candidate = "1.1.0-rc", .current = "1.1.0-rc.1", .newer = false },
        // A number sorts before letters.
        .{ .candidate = "1.1.0-alpha", .current = "1.1.0-1", .newer = true },
        .{ .candidate = "1.1.0-1", .current = "1.1.0-alpha", .newer = false },
        .{ .candidate = "1.1.0-rc.2", .current = "1.1.0-rc.2", .newer = false },
        // A release still beats every one of its pre-releases.
        .{ .candidate = "1.1.0", .current = "1.1.0-rc.10", .newer = true },
        .{ .candidate = "1.1.0-rc.10", .current = "1.1.0", .newer = false },
    };
    for (table) |row| {
        const actual = update.isNewer(row.candidate, row.current);
        if (actual != row.newer) {
            std.debug.print("isNewer(\"{s}\", \"{s}\") = {}, expected {}\n", .{ row.candidate, row.current, actual, row.newer });
            return error.TestUnexpectedResult;
        }
    }
}

test "an artefact's kind comes from its URL" {
    try expectEqual(update.Kind.bundle, update.kindFromUrl("https://x.dev/My_Game-1.0.0-linux-x86_64.tar.gz"));
    try expectEqual(update.Kind.bundle, update.kindFromUrl("https://x.dev/g.tar?token=1"));
    try expectEqual(update.Kind.single_file, update.kindFromUrl("https://x.dev/My_Game-1.0.0-windows-x86_64.exe"));
}

// ─── The Guarded writer ───────────────────────────────────────────────────────

test "a guarded writer supports the direct-slice write path std.http.Client uses" {
    // `std.http.Client.fetch` streams a response body by asking the
    // destination writer for a real slice (`writableSliceGreedy`) and filling
    // it directly — never `writeAll` — which is exactly what the fake
    // fetcher's `sink.writeAll(body)` in every other test here does NOT
    // exercise. `Guarded` shipped with an empty buffer once, which made this
    // exact call `unreachable` in `std.Io.Writer.defaultRebase` the moment a
    // real response arrived (found against a real local server, not by any
    // test — docs/PACKAGING.md → "Updates"). A small buffer here forces
    // several `drain` cycles, the same as a real streamed download would.
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    var guard_buffer: [16]u8 = undefined;
    var guard = update.Guarded.init(&sink.writer, 100, &guard_buffer);

    const message = "the quick brown fox jumps over the lazy dog";
    var offset: usize = 0;
    while (offset < message.len) {
        const want = @min(7, message.len - offset);
        const dest = try guard.writer.writableSliceGreedy(want);
        @memcpy(dest[0..want], message[offset..][0..want]);
        guard.writer.advance(want);
        offset += want;
    }
    try guard.writer.flush();
    try expectEqualStrings(message, sink.written());
    try expectEqual(@as(u64, message.len), guard.written);
}

test "a guarded writer refuses once more bytes have passed through than the limit" {
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    var guard_buffer: [4]u8 = undefined;
    var guard = update.Guarded.init(&sink.writer, 10, &guard_buffer);
    try expectError(error.WriteFailed, guard.writer.writeAll("this is far more than ten bytes"));
}

// ─── The check, with a fake fetcher ──────────────────────────────────────────

test "a newer version is downloaded, verified and left staged with a marker" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();

    const outcome = world.run();
    try expectEqual(update.Outcome.available, outcome);
    // The manifest and the artefact: one request each, and no retries.
    try expectEqual(@as(usize, 2), world.fetcher.calls);

    const staged = try world.stagedPath();
    defer allocator.free(staged);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, staged, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    try expectEqualStrings(new_executable, bytes);

    var pending = (try update.readPending(allocator, io, world.home())).?;
    defer pending.deinit();
    try expectEqualStrings("1.2.0", pending.value.version);
    try expectEqualStrings("single-file", pending.value.kind);
    try expect(std.mem.startsWith(u8, pending.value.path, update.dir_name ++ "/1.2.0/"));
}

test "the same version, and an older one, are left alone" {
    var same = try World.init("1.2.0", "1.2.0");
    defer same.deinit();
    try expectEqual(update.Outcome.up_to_date, same.run());
    try expectEqual(@as(usize, 1), same.fetcher.calls);
    try expect(!same.has(&.{update.dir_name}));

    var older = try World.init("2.0.0", "1.2.0");
    defer older.deinit();
    try expectEqual(update.Outcome.up_to_date, older.run());
    try expect(!older.has(&.{update.dir_name}));
}

test "an artefact that does not hash to the manifest is refused and leaves nothing" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    // The manifest is published against `artefact` (unchanged); the network
    // hands back something else, so the digest the manifest promised is not
    // what arrives.
    world.served = "a different build entirely";

    try expectEqual(update.Outcome.not_staged, world.run());
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    try expect(!world.has(&.{ update.dir_name, "1.2.0" }));
}

test "an artefact of the wrong size is refused before it is hashed" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    world.declared_size = new_executable.len + 1;

    try expectEqual(update.Outcome.not_staged, world.run());
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
}

test "an unsigned manifest is ignored when a public key is configured" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    world.signed = false;

    try expectEqual(update.Outcome.unsigned, world.run());
    // The artefact was never even asked for.
    try expectEqual(@as(usize, 1), world.fetcher.calls);
    try expect(!world.has(&.{update.dir_name}));
}

test "a manifest signed by somebody else is refused" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    world.publisher = sign.generate(io); // sign with a key the launch file does not name

    try expectEqual(update.Outcome.bad_signature, world.run());
    try expect(!world.has(&.{update.dir_name}));
}

test "a manifest with nothing for this platform is not an update" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    world.target_key = "haiku-m68k";

    try expectEqual(update.Outcome.no_target, world.run());
    try expect(!world.has(&.{update.dir_name}));
}

test "a manifest that cannot be fetched, or is not one, changes nothing" {
    var missing = try World.init("1.0.0", "1.2.0");
    defer missing.deinit();
    missing.fetcher.offline = true;
    try expectEqual(update.Outcome.unreachable_manifest, missing.run());
    try expect(!missing.has(&.{update.dir_name}));

    var rubbish = try World.init("1.0.0", "1.2.0");
    defer rubbish.deinit();
    rubbish.manifest_override = "<html>404</html>";
    try expectEqual(update.Outcome.malformed, rubbish.run());
    try expect(!rubbish.has(&.{update.dir_name}));
}

test "a launch file with no update block never touches the fetcher" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();

    var config = world.config();
    config.update = null;
    const outcome = update.runForLaunch(allocator, io, world.fetcher.fetcher(), world.home(), &config);
    try expectEqual(update.Outcome.disabled, outcome);
    try expectEqual(@as(usize, 0), world.fetcher.calls);
    try expect(!world.has(&.{update.dir_name}));
}

test "an update block with an empty url is the same as none" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();

    var config = world.config();
    config.update = .{ .url = "", .public_key = "" };
    try expectEqual(update.Outcome.disabled, update.runForLaunch(allocator, io, world.fetcher.fetcher(), world.home(), &config));
    try expectEqual(@as(usize, 0), world.fetcher.calls);
}

test "an update block with no public key is no updater, not an unchecked one" {
    // With no key `checkSignature` answers `.unchecked` and ANY manifest that
    // reaches the game is believed — the exact downgrade the signature exists
    // to stop. So a launch file with an empty key must not check at all.
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();

    var config = world.config();
    config.update = .{ .url = World.manifest_url, .public_key = "" };
    try expectEqual(update.Outcome.no_public_key, update.runForLaunch(allocator, io, world.fetcher.fetcher(), world.home(), &config));
    try expectEqual(@as(usize, 0), world.fetcher.calls);
    try expect(!world.has(&.{update.dir_name}));
}

test "no public key means no check on EVERY path: run and check fetch nothing, even an unsigned manifest" {
    // The launched game's worker (`commands.zig`) called `run` directly with
    // an empty key turned into null — and `run` then checked nothing: an
    // unsigned manifest was believed and its download staged. The rule now
    // lives in `check`, under every door.
    for ([_]?[]const u8{ null, "" }) |key| {
        var world = try World.init("1.0.0", "1.2.0");
        defer world.deinit();
        world.signed = false;
        try expectEqual(update.Outcome.no_public_key, world.runDirect(key));
        try expectEqual(@as(usize, 0), world.fetcher.calls);
        try expect(!world.has(&.{update.dir_name}));

        var result = update.check(.{ .allocator = allocator, .fetcher = world.fetcher.fetcher(), .url = World.manifest_url, .public_key = key });
        defer result.deinit();
        try expectEqual(update.Outcome.no_public_key, result.outcome);
        try expectEqual(@as(usize, 0), world.fetcher.calls);
    }
}

test "run with a key still verifies: a signed manifest stages, a tampered one is refused" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.runDirect(&world.public));

    var tampered = try World.init("1.0.0", "1.2.0");
    defer tampered.deinit();
    tampered.tamper = true;
    try expectEqual(update.Outcome.bad_signature, tampered.runDirect(&tampered.public));
    try expectEqual(@as(usize, 1), tampered.fetcher.calls);
    try expect(!tampered.has(&.{update.dir_name}));
}

test "a launched game's background check with no public key starts nothing and fetches nothing" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    var config = world.config();
    config.update = .{ .url = World.manifest_url, .public_key = "" };
    try expect((try update.LaunchCheck.init(allocator, world.home(), &config)) == null);
    config.update = null;
    try expect((try update.LaunchCheck.init(allocator, world.home(), &config)) == null);
    config.update = .{ .url = "", .public_key = &world.public };
    try expect((try update.LaunchCheck.init(allocator, world.home(), &config)) == null);
    try expectEqual(@as(usize, 0), world.fetcher.calls);
}

test "a launched game's background check verifies: signed stages, tampered and unsigned are refused" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, try world.runBackground());
    const staged = try world.stagedPath();
    defer allocator.free(staged);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, staged, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    try expectEqualStrings(new_executable, bytes);

    var tampered = try World.init("1.0.0", "1.2.0");
    defer tampered.deinit();
    tampered.tamper = true;
    try expectEqual(update.Outcome.bad_signature, try tampered.runBackground());
    try expect(!tampered.has(&.{update.dir_name}));

    var unsigned = try World.init("1.0.0", "1.2.0");
    defer unsigned.deinit();
    unsigned.signed = false;
    try expectEqual(update.Outcome.unsigned, try unsigned.runBackground());
    try expect(!unsigned.has(&.{update.dir_name}));

    // The copies outlive the launch file they were made from.
    var config = world.config();
    var check = (try update.LaunchCheck.init(allocator, world.home(), &config)).?;
    defer check.deinit(allocator);
    config.update = null;
    try expectEqualStrings(World.manifest_url, check.url);
}

test "a plain-http manifest or artefact URL is refused before anything is fetched" {
    var insecure_manifest = try World.init("1.0.0", "1.2.0");
    defer insecure_manifest.deinit();
    var config = insecure_manifest.config();
    config.update = .{ .url = "http://example.test/mygame/latest.json", .public_key = &insecure_manifest.public };
    try expectEqual(update.Outcome.insecure_url, update.runForLaunch(allocator, io, insecure_manifest.fetcher.fetcher(), insecure_manifest.home(), &config));
    try expectEqual(@as(usize, 0), insecure_manifest.fetcher.calls);

    // The manifest can arrive over TLS and still NAME an http artefact.
    var insecure_artefact = try World.init("1.0.0", "1.2.0");
    defer insecure_artefact.deinit();
    allocator.free(insecure_artefact.artefact_url);
    insecure_artefact.artefact_url = try allocator.dupe(u8, "http://example.test/mygame/game-1.2.0.exe");
    try expectEqual(update.Outcome.insecure_url, insecure_artefact.run());
    // Only the manifest was fetched; the artefact never was.
    try expectEqual(@as(usize, 1), insecure_artefact.fetcher.calls);
    try expect(!insecure_artefact.has(&.{update.dir_name}));

    try expect(update.isSecureUrl("https://x.dev/a"));
    try expect(update.isSecureUrl("HTTPS://x.dev/a"));
    try expect(!update.isSecureUrl("http://x.dev/a"));
    try expect(!update.isSecureUrl("file:///x"));
    try expect(!update.isSecureUrl("x.dev/a"));
}

test "a second copy staging at the same time is refused, not raced" {
    // `stage` deletes `.update/<version>/` before it downloads; two copies of
    // the game started together would delete each other's half-download.
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    var beside: Beside = .{ .world = &world };
    world.fetcher.during = .{ .context = &beside, .call = Beside.look };
    try expectEqual(update.Outcome.available, world.run());
    try expectEqual(@as(?update.Outcome, .busy), beside.second_copy);
    try expect(world.has(&.{ update.dir_name, update.pending_name }));
    // And the lock is gone after a run.
    try expect(!world.has(&.{ update.dir_name, update.stage_lock_name }));
}

test "a game that was closed while it downloaded an update fetches it at its next start" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    const lock_path = try world.join(&.{ update.dir_name, update.stage_lock_name });
    defer allocator.free(lock_path);
    // What it leaves behind, from a moment ago: its file, which nobody holds,
    // and a part of the download.
    try writeUnder(world.dir, &.{ update.dir_name, update.stage_lock_name }, "held\n");
    try writeUnder(world.dir, &.{ update.dir_name, "1.2.0", "artefact" ++ update.single_file_extension }, "half of it");
    {
        // As long as that copy still runs, it is left alone.
        var held = try std.Io.Dir.cwd().openFile(io, lock_path, .{ .mode = .read_write, .lock = .exclusive });
        defer held.close(io);
        try expectEqual(update.Outcome.busy, world.run());
        try expect(world.has(&.{ update.dir_name, "1.2.0", "artefact" ++ update.single_file_extension }));
    }
    try expectEqual(update.Outcome.available, world.run());
    try expect(!world.has(&.{ update.dir_name, update.stage_lock_name }));
}

test "a copy made with an older zigame and this one leave each other's download alone" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    const lock_path = try world.join(&.{ update.dir_name, update.stage_lock_name });
    defer allocator.free(lock_path);
    // An older one makes an empty file, and only its age says that nobody
    // downloads any more.
    try writeUnder(world.dir, &.{ update.dir_name, update.stage_lock_name }, "");
    try expectEqual(update.Outcome.busy, world.run());
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    const now_ns = std.Io.Timestamp.now(io, .real).toNanoseconds();
    const stale: std.Io.Timestamp = .fromNanoseconds(now_ns - @as(i96, update.stage_lock_stale_ms + 60_000) * std.time.ns_per_ms);
    var file = try std.Io.Dir.cwd().openFile(io, lock_path, .{ .mode = .read_write });
    try file.setTimestamps(io, .{ .access_timestamp = .{ .new = stale }, .modify_timestamp = .{ .new = stale } });
    file.close(io);

    // It goes by the age of this one's file too, hours into the download.
    var beside: Beside = .{ .world = &world, .older_copy_after_ms = 5 * 60 * 60 * 1000 };
    world.fetcher.during = .{ .context = &beside, .call = Beside.look };
    try expectEqual(update.Outcome.available, world.run());
    try expectEqual(@as(?bool, false), beside.older_copy_takes);
}

test "a deeply nested manifest is refused instead of exhausting the stack" {
    // `canonicalize` runs BEFORE the signature can be checked (it is what the
    // signature covers), so its recursion is reachable by anyone who can serve
    // bytes at the manifest URL.
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(allocator);
    try nested.appendSlice(allocator, "{\"zigame_update\":1,\"version\":\"9.9.9\",\"deep\":");
    const depth = update.max_canonical_depth + 200;
    for (0..depth) |_| try nested.appendSlice(allocator, "[");
    try nested.appendSlice(allocator, "1");
    for (0..depth) |_| try nested.appendSlice(allocator, "]");
    try nested.appendSlice(allocator, "}");
    try expectError(error.NotAManifest, update.parseManifest(allocator, nested.items));

    // A real manifest is nowhere near the limit.
    var fine = try update.parseManifest(allocator,
        \\{"zigame_update":1,"version":"1.0.0","targets":{"windows-x86_64":{"url":"https://x.dev/g.exe","size":1,"sha256":"ab"}}}
    );
    defer fine.deinit();
    try fine.readTargets();
    try expect(fine.target("windows-x86_64") != null);
}

// ─── The swap ────────────────────────────────────────────────────────────────

test "the next start renames the running executable aside and moves the new one in" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());

    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    try expectEqualStrings("1.2.0", swap.version());

    try expectEqualStrings(new_executable, try world.read(&.{exe_name}));
    // The old image is still running, so it is renamed, not deleted.
    try expectEqualStrings(old_executable, try world.read(&.{exe_name ++ update.old_suffix}));
    // The marker is spent, and so is the staging folder.
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    try expect(!world.has(&.{ update.dir_name, "1.2.0" }));

    // Nothing to do on the start after that, except sweep the old image away.
    const again = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(!again.swapped);
    update.sweepIn(allocator, io, world.exeDir(), exe_name);
    try expect(!world.has(&.{exe_name ++ update.old_suffix}));
}

test "the swap moves an executable that is really running" {
    // The test above renames a text file. This one renames what the swap is
    // for: an image Windows is executing right now. std's own rename asked for
    // write access, which a running image refuses, so every staged update was
    // `FileBusy` at the next start (the Phase 14 live gate, 2026-09-27).
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const program = "C:\\Windows\\System32\\sort.exe";
    std.Io.Dir.cwd().access(io, program, .{}) catch return error.SkipZigTest;

    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());
    const live = try std.fs.path.join(allocator, &.{ world.exeDir(), exe_name });
    defer allocator.free(live);
    try std.Io.Dir.cwd().copyFile(program, std.Io.Dir.cwd(), live, io, .{});
    const program_size = (try std.Io.Dir.cwd().statFile(io, live, .{})).size;

    // sort.exe waits for the end of its input, so it runs until stdin closes.
    var child = try std.process.spawn(io, .{ .argv = &.{live}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .create_no_window = true });
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    if (child.stdin) |stdin| {
        stdin.close(io);
        child.stdin = null;
    }
    _ = try child.wait(io);

    try expect(swap.swapped);
    try expectEqualStrings(new_executable, try world.read(&.{exe_name}));
    const aside = try std.fmt.allocPrint(allocator, "{s}{s}", .{ live, update.old_suffix });
    defer allocator.free(aside);
    try expectEqual(program_size, (try std.Io.Dir.cwd().statFile(io, aside, .{})).size);
    // It has exited now, so the next start sweeps it away.
    update.sweepIn(allocator, io, world.exeDir(), exe_name);
    try expect(!world.has(&.{exe_name ++ update.old_suffix}));
}

test "a new version whose program does not start goes back where it waited, and the next start tries it again" {
    const Copy = enum { one_file, folder, one_file_becomes_folder };
    for (std.enums.values(Copy)) |copy| {
        errdefer std.debug.print("a copy that is {s}\n", .{@tagName(copy)});
        var world = switch (copy) {
            .one_file => blk: {
                var world = try World.init("1.0.0", "1.2.0");
                errdefer world.deinit();
                try world.packOneFile(exe_name, "old");
                world.one_file = exe_name;
                try expectEqual(update.Outcome.available, world.run());
                break :blk world;
            },
            .folder => try stagedFolder(),
            .one_file_becomes_folder => try stagedFolderForOneFile(),
        };
        defer world.deinit();
        const installed = try world.read(&.{exe_name});
        // At the second start the scanner still has the new program, or it is for another machine.
        for (0..2) |_| {
            const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
            try expect(swap.swapped);
            // Of a start that only waited for this one, and may be the first to find that it does not start.
            update.takeBack(allocator, io, world.exeDir(), exe_name, .{ .swapped = true, .settled = true });
            try expectEqualStrings(new_executable, try world.read(&.{exe_name}));
            update.takeBack(allocator, io, world.exeDir(), exe_name, swap);
            try expectEqualStrings(installed, try world.read(&.{exe_name}));
            try expect(!world.has(&.{exe_name ++ update.old_suffix}));
            // It waits there whole: the check asks for the manifest, and downloads nothing.
            try expectEqual(update.Outcome.available, world.run());
            try expectEqual(@as(usize, 1), world.fetcher.calls);
        }
        try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        if (copy == .one_file) try expectEqualStrings(new_executable, try world.read(&.{exe_name})) else try expectWhole(&world, .new);
        try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    }
}

test "a new version's program that a virus scanner took away is fetched again, and the old one plays meanwhile" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    const live = try world.join(&.{exe_name});
    defer allocator.free(live);
    try std.Io.Dir.cwd().deleteFile(io, live);

    update.takeBack(allocator, io, world.exeDir(), exe_name, swap);
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    try expect(!world.has(&.{ update.dir_name, "1.2.0" }));
    try expectEqual(update.Outcome.available, world.run());
    try expectEqual(@as(usize, 2), world.fetcher.calls);
}

test "a staged build edited after staging is refused at the swap, not run" {
    // `.update/` sits on disk between the stage and the next start. Anything
    // that can write there could otherwise put its own executable in the way of
    // the rename, and the swap would run it.
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());

    const staged = try world.stagedPath();
    defer allocator.free(staged);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = "MZ someone else's build" });

    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(!swap.swapped);
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
    // The marker and the tampered staging folder are both dropped.
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    try expect(!world.has(&.{ update.dir_name, "1.2.0" }));
}

test "a marker with no size is not verifiable, so it is refused" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());

    // A marker from a build before `size` existed: the swap cannot check what
    // it is about to run, so it does not run it.
    var pending = (try update.readPending(allocator, io, world.home())).?;
    const rewritten = try std.fmt.allocPrint(allocator,
        \\{{"zigame_update_pending":{d},"version":"{s}","kind":"{s}","path":"{s}","sha256":"{s}"}}
    , .{ update.format_version, pending.value.version, pending.value.kind, pending.value.path, pending.value.sha256 });
    defer allocator.free(rewritten);
    pending.deinit();
    try writeUnder(world.dir, &.{ update.dir_name, update.pending_name }, rewritten);

    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(!swap.swapped);
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
}

test "a marker whose staged folder is gone is dropped instead of believed" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());

    const staged_dir = try world.join(&.{ update.dir_name, "1.2.0" });
    defer allocator.free(staged_dir);
    try std.Io.Dir.cwd().deleteTree(io, staged_dir);

    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(!swap.swapped);
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
}

test "a marker that is not the updater's is no update, and not another start's work either" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try world.write(&.{ update.dir_name, update.pending_name }, "{}");
    // A start that took it for one would start the game again, and again.
    try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
}

test "no marker at all is not an error" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(!swap.swapped);
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
}

test "a folder bundle is unpacked, staged and swapped in whole" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    // The installed bundle: an executable, a launch file and the game.
    try world.write(&.{launch.file_name}, "{\"zigame_launch\":1,\"project\":\"game\"}");
    try world.write(&.{ "game", "project.json" }, "{\"name\":\"old\"}");
    try world.makeBundleArtefact();

    try expectEqual(update.Outcome.available, world.run());
    var pending = (try update.readPending(allocator, io, world.home())).?;
    defer pending.deinit();
    try expectEqualStrings("bundle", pending.value.kind);

    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    try expect(swap.settled);
    try expectEqual(update.Kind.bundle, swap.kind);
    try expectEqualStrings(new_executable, try world.read(&.{exe_name}));
    try expectEqualStrings(old_executable, try world.read(&.{exe_name ++ update.old_suffix}));
    try expectEqualStrings("{\"name\":\"new\"}", try world.read(&.{ "game", "project.json" }));
    try expect(std.mem.indexOf(u8, try world.read(&.{launch.file_name}), "\"version\": \"1.2.0\"") != null);
    // Nothing of the old game is left beside the new one.
    try expect(!world.has(&.{"game.old"}));
}

/// The installed folder of 1.0.0, with 1.2.0 staged for its next start.
fn stagedFolder() !World {
    var world = try World.init("1.0.0", "1.2.0");
    errdefer world.deinit();
    try world.write(&.{launch.file_name}, "{\"zigame_launch\":1,\"project\":\"game\",\"version\": \"1.0.0\"}");
    try world.write(&.{ "game", "project.json" }, "{\"name\":\"old\"}");
    try world.makeBundleArtefact();
    try expectEqual(update.Outcome.available, world.run());
    return world;
}

const staged_parts = [_][]const u8{ update.dir_name, "1.2.0", "bundle", "My Game" };

/// The steps of a folder's swap, for a start that was stopped in it.
const Step = enum {
    game_aside,
    game_in,
    launcher,
    launch_file,

    fn do(self: Step, world: *const World) !void {
        switch (self) {
            .game_aside => try world.move(&.{"game"}, &.{ update.dir_name, "1.2.0", "bundle", ".old-game" }),
            .game_in => try world.move(&(staged_parts ++ .{"game"}), &.{"game"}),
            .launcher => {
                try world.move(&.{exe_name}, &.{exe_name ++ update.old_suffix});
                try world.move(&(staged_parts ++ .{exe_name}), &.{exe_name});
            },
            .launch_file => try world.move(&(staged_parts ++ .{launch.file_name}), &.{launch.file_name}),
        }
    }
};

const Installed = enum { old, new };

/// The launcher, the game and the version are all of one of the two.
fn expectWhole(world: *World, installed: Installed) !void {
    const executable, const project, const version = switch (installed) {
        .old => .{ old_executable, "{\"name\":\"old\"}", "\"1.0.0\"" },
        .new => .{ new_executable, "{\"name\":\"new\"}", "\"1.2.0\"" },
    };
    try expectEqualStrings(executable, try world.read(&.{exe_name}));
    try expectEqualStrings(project, try world.read(&.{ "game", "project.json" }));
    try expect(std.mem.indexOf(u8, try world.read(&.{launch.file_name}), version) != null);
}

test "a start that is stopped in a folder's swap is ended by the next one" {
    const stops = [_][]const Step{
        &.{},
        &.{.game_aside},
        &.{ .game_aside, .game_in },
        &.{ .game_aside, .game_in, .launcher },
        &.{ .game_aside, .game_in, .launcher, .launch_file },
        // The order up to zigame 1.0.1: `game/` was last, and is refused while a file in it is open.
        &.{.launcher},
        &.{ .launcher, .launch_file },
    };
    for (stops, 0..) |steps, stop| {
        errdefer std.debug.print("of stop {d}\n", .{stop});
        var world = try stagedFolder();
        defer world.deinit();
        for (steps) |step| try step.do(&world);
        try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        try expectWhole(&world, .new);
        // Nothing of the old game is left, and nothing to do again.
        try expect(!world.has(&.{ update.dir_name, "1.2.0", "bundle" }));
        try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    }
}

/// One of several starts of a game, on a thread and with an `Io` of its own.
const Start = struct {
    dir: []const u8,
    swap: update.Swap = .{},
    done: std.atomic.Value(bool) = .init(false),

    fn play(self: *Start) void {
        defer self.done.store(true, .release);
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        self.swap = update.applyPendingIn(std.heap.page_allocator, threaded.io(), self.dir, exe_name);
    }
};

test "nothing of a version is left in .update/ once it is in place" {
    var world = try stagedFolder();
    defer world.deinit();
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    // Its archive has the bundle in a folder of its own: that one went, and the version's stayed, empty.
    try expect(!world.has(&.{ update.dir_name, "1.2.0" }));
}

test "of the versions that wait only the newest keeps its folder, and a download that was cut goes with them" {
    const other_name = "Other Game" ++ update.single_file_extension;
    const artefact = update.Kind.single_file.stagedName();
    // A version that is never put in place: somebody always plays the game.
    var world = try stagedFolder();
    defer world.deinit();
    try world.write(&.{ update.dir_name, "1.1.0", artefact }, "half of it");
    // What the swap of an older zigame leaves of its version's folder.
    const empty = try world.join(&.{ update.dir_name, "1.0.0" });
    defer allocator.free(empty);
    try std.Io.Dir.cwd().createDirPath(io, empty);
    // A game of one file lies in the same folder, and its next version waits too.
    try world.write(&.{other_name}, "MZ another game");
    try world.write(&.{ update.dir_name, other_name, "1.1.0", artefact }, "MZ its next version");

    world.published_version = "1.3.0";
    try expectEqual(update.Outcome.available, world.run());
    try expect(world.has(&.{ update.dir_name, "1.3.0" }));
    for ([_][]const u8{ "1.0.0", "1.1.0", "1.2.0" }) |older| {
        errdefer std.debug.print("with {s}\n", .{older});
        try expect(!world.has(&.{ update.dir_name, older }));
    }
    try expect(world.has(&.{ update.dir_name, other_name, "1.1.0", artefact }));
    // The newest is the one that is put in place.
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    try expectEqualStrings("1.3.0", swap.version());
}

/// The check of a game that plays, on its own thread.
const Check = struct {
    world: *World,
    outcome: update.Outcome = .disabled,

    fn run(self: *Check) void {
        self.outcome = self.world.run();
    }
};

const marker_parts = [_][]const u8{ update.dir_name, update.pending_name };

/// 1.3.0 is downloaded, and 1.2.0 still lies there with its marker.
fn expectStillTheOlder(world: *World) !void {
    var patience: Patience = .start(io, "the download of 1.3.0");
    while (!world.has(&.{ update.dir_name, "1.3.0", update.Kind.single_file.stagedName() })) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    try expect(std.mem.indexOf(u8, try world.read(&marker_parts), "1.2.0") != null);
    try expect(world.has(&.{ update.dir_name, "1.2.0", update.Kind.single_file.stagedName() }));
}

test "a version that comes while a start puts the one before it in place leaves that start its folder" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());
    const path = try world.join(&.{ update.dir_name, update.swap_lock_name });
    defer allocator.free(path);
    // The start has read the marker of 1.2.0, and deletes the marker at its end.
    const lock = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive });
    world.published_version = "1.3.0";
    var check: Check = .{ .world = &world };
    const thread = std.Thread.spawn(.{}, Check.run, .{&check}) catch |err| {
        lock.close(io);
        return err;
    };
    const meanwhile = expectStillTheOlder(&world);
    lock.close(io);
    thread.join();
    try meanwhile;
    try expectEqual(update.Outcome.available, check.outcome);
    try expect(std.mem.indexOf(u8, try world.read(&marker_parts), "1.3.0") != null);
    try expect(!world.has(&.{ update.dir_name, "1.2.0" }));
}

test "a version that comes while a start hangs in its swap is left for later, and the one before it stays whole" {
    const usual = patient_lock.quiet_ms;
    patient_lock.quiet_ms = 300;
    defer patient_lock.quiet_ms = usual;
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());
    const path = try world.join(&.{ update.dir_name, update.swap_lock_name });
    defer allocator.free(path);
    world.published_version = "1.3.0";
    {
        const lock = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive });
        defer lock.close(io);
        try expectEqual(update.Outcome.busy, world.run());
    }
    // The start that hangs may go on, and has all it was at.
    try expect(std.mem.indexOf(u8, try world.read(&marker_parts), "1.2.0") != null);
    try expect(world.has(&.{ update.dir_name, "1.2.0", update.Kind.single_file.stagedName() }));
    try expect(!world.has(&.{ update.dir_name, "1.3.0" }));
    try expectEqual(update.Outcome.available, world.run());
    try expect(std.mem.indexOf(u8, try world.read(&marker_parts), "1.3.0") != null);
}

test "a marker cannot name another folder of the game as its version's" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try world.write(&.{ "saves", "one.json" }, "the player's");
    for ([_][]const u8{ ".", "..", "../saves", "" }) |version| {
        errdefer std.debug.print("for {s}\n", .{version});
        const marker = try std.fmt.allocPrint(allocator,
            \\{{"zigame_update_pending":1,"version":"{s}","kind":"single-file","path":"saves/one.json","sha256":"{s}","size":12}}
        , .{ version, &hexDigestOf("something else") });
        defer allocator.free(marker);
        try world.write(&.{ update.dir_name, update.pending_name }, marker);
        try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        try expect(!world.has(&.{ update.dir_name, update.pending_name }));
        try expectEqualStrings("the player's", try world.read(&.{ "saves", "one.json" }));
        try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
    }
}

test "what zigame 1.0.1 left beside a game whose update was cut goes when the next start ends it" {
    // It put the launcher in place first, and the old files beside the new ones.
    var world = try stagedFolder();
    defer world.deinit();
    try Step.launcher.do(&world);
    try world.move(&.{launch.file_name}, &.{launch.file_name ++ update.old_suffix});
    try Step.launch_file.do(&world);
    try world.move(&.{"game"}, &.{"game" ++ update.old_suffix});
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
    for ([_][]const u8{ "game", launch.file_name }) |name| {
        const old = try std.mem.concat(allocator, u8, &.{ name, update.old_suffix });
        defer allocator.free(old);
        try expect(!world.has(&.{old}));
    }
}

test "a folder called game.old that this zigame did not make stays" {
    // The last two: zigame 1.0.1 began, and had not come to `game/`.
    for ([_][]const Step{ &.{}, &.{ .game_aside, .game_in, .launcher }, &.{.launcher}, &.{ .launcher, .launch_file } }) |steps| {
        var world = try stagedFolder();
        defer world.deinit();
        try world.write(&.{ "game" ++ update.old_suffix, "notes.txt" }, "the player's");
        for (steps) |step| try step.do(&world);
        try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        try expectWhole(&world, .new);
        try expectEqualStrings("the player's", try world.read(&.{ "game" ++ update.old_suffix, "notes.txt" }));
    }
}

test "starts at the same moment take the next version once, and whole" {
    for (0..40) |round| {
        errdefer std.debug.print("in round {d}\n", .{round});
        var world = try stagedFolder();
        defer world.deinit();
        var starts: [3]Start = @splat(.{ .dir = world.exeDir() });
        var threads: [starts.len]std.Thread = undefined;
        for (&starts, &threads) |*start, *thread| thread.* = try std.Thread.spawn(.{}, Start.play, .{start});
        for (threads) |thread| thread.join();
        try expectWhole(&world, .new);
        try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    }
}

/// A folder's whole swap, with time for another start before every step.
fn swapSlowly(world: *const World) !void {
    for ([_]Step{ .game_aside, .game_in, .launcher, .launch_file }) |step| {
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
        try step.do(world);
    }
    const marker = try world.join(&.{ update.dir_name, update.pending_name });
    defer allocator.free(marker);
    try std.Io.Dir.cwd().deleteFile(io, marker);
}

test "a start that comes while another one swaps waits for it, and the new version's program plays" {
    var world = try stagedFolder();
    defer world.deinit();
    const path = try world.join(&.{ update.dir_name, update.swap_lock_name });
    defer allocator.free(path);
    const lock = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive });
    var second: Start = .{ .dir = world.exeDir() };
    const thread = std.Thread.spawn(.{}, Start.play, .{&second}) catch |err| {
        lock.close(io);
        return err;
    };
    const first = swapSlowly(&world);
    lock.close(io);
    thread.join();
    try first;
    try expect(second.swap.swapped and second.swap.settled);
    try expectWhole(&world, .new);
}

test "a start that comes while another one hangs in its swap plays what is there, and the next one ends it" {
    const usual = patient_lock.quiet_ms;
    patient_lock.quiet_ms = 300;
    defer patient_lock.quiet_ms = usual;
    var world = try stagedFolder();
    defer world.deinit();
    const path = try world.join(&.{ update.dir_name, update.swap_lock_name });
    defer allocator.free(path);
    const lock = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive });
    var second: Start = .{ .dir = world.exeDir() };
    const thread = std.Thread.spawn(.{}, Start.play, .{&second}) catch |err| {
        lock.close(io);
        return err;
    };
    // One that waits for ever is let go after twenty seconds.
    const began: std.Io.Timestamp = .now(io, .awake);
    while (!second.done.load(.acquire) and began.durationTo(.now(io, .awake)).toMilliseconds() < 20_000) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    const played = second.done.load(.acquire);
    lock.close(io);
    thread.join();
    try expect(played);
    try expect(!second.swap.swapped);
    try expectWhole(&world, .old);
    try expect(world.has(&.{ update.dir_name, update.pending_name }));
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
}

test "a swap whose marker cannot be deleted says so" {
    // Elsewhere a folder that may not be written in still lets go of its files.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    // One file: a folder is not swapped where its marker cannot be written.
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try expectEqual(update.Outcome.available, world.run());
    const path = try world.join(&.{update.dir_name});
    defer allocator.free(path);
    var staging = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer staging.close(io);
    try staging.setPermissions(io, .fromMode(0o555));
    defer staging.setPermissions(io, .fromMode(0o755)) catch {};
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    try expect(!swap.settled);
}

test "a folder's swap is refused while a file of the game is open, and changes nothing" {
    // Elsewhere a file that is open can be moved.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var world = try stagedFolder();
    defer world.deinit();
    const playing = try world.join(&.{ "game", "project.json" });
    defer allocator.free(playing);
    {
        var held = try std.Io.Dir.cwd().openFile(io, playing, .{});
        defer held.close(io);
        try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    }
    try expectWhole(&world, .old);
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
}

test "a folder's launcher that cannot be replaced keeps its own game" {
    var world = try stagedFolder();
    defer world.deinit();
    // In the way of the old launcher, which goes there while it runs.
    try world.write(&.{ exe_name ++ update.old_suffix, "in the way" }, "x");
    for ([_][]const Step{ &.{}, &.{ .game_aside, .game_in } }) |steps| {
        for (steps) |step| try step.do(&world);
        try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        try expectWhole(&world, .old);
    }
    const aside = try world.join(&.{exe_name ++ update.old_suffix});
    defer allocator.free(aside);
    try std.Io.Dir.cwd().deleteTree(io, aside);
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
}

test "a staged folder that is dropped in the middle of its swap gives the old game back" {
    var world = try stagedFolder();
    defer world.deinit();
    for ([_]Step{ .game_aside, .game_in }) |step| try step.do(&world);
    try world.write(&(staged_parts ++ .{exe_name}), "cut short as the power went");
    try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .old);
    try expect(!world.has(&.{ update.dir_name, "1.2.0", "bundle" }));
    try expect(!world.has(&.{ update.dir_name, update.pending_name }));
}

/// A game that its maker published as one file before, and 1.2.0 of it as a
/// folder, staged for the next start.
fn stagedFolderForOneFile() !World {
    var world = try World.init("1.0.0", "1.2.0");
    errdefer world.deinit();
    try world.packOneFile(exe_name, "old");
    world.one_file = exe_name;
    try world.makeBundleArtefact();
    try expectEqual(update.Outcome.available, world.run());
    return world;
}

test "two games of one file in the same folder take only their own next version" {
    const other_name = "Other Game" ++ update.single_file_extension;
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try world.packOneFile(exe_name, "old");
    try world.packOneFile(other_name, "other");
    const other_installed = try world.read(&.{other_name});

    // Staged by an older zigame, which does not say for which of them.
    try expectEqual(update.Outcome.available, world.run());
    for ([_][]const u8{ other_name, exe_name }) |name| {
        try expect(!update.applyPendingIn(allocator, io, world.exeDir(), name).swapped);
    }

    // Staged by this one, and the other game is the next one to start.
    world.one_file = exe_name;
    try expectEqual(update.Outcome.available, world.run());
    try expect(!update.applyPendingIn(allocator, io, world.exeDir(), other_name).swapped);
    try expectEqualStrings(other_installed, try world.read(&.{other_name}));

    // The other one's next version has the same number, and does not push the first one's out.
    var other = try World.init("1.0.0", "1.2.0");
    defer other.deinit();
    allocator.free(other.dir);
    other.dir = try allocator.dupe(u8, world.dir);
    other.one_file = other_name;
    other.artefact = "MZ the other game's next version";
    try expectEqual(update.Outcome.available, other.run());
    for ([_][]const u8{ other_name, exe_name }) |name| {
        try expect(update.applyPendingIn(allocator, io, world.exeDir(), name).swapped);
    }
    try expectEqualStrings(new_executable, try world.read(&.{exe_name}));
    try expectEqualStrings(other.artefact, try world.read(&.{other_name}));
}

test "a game of one file replaces nothing beside it when its next version is a folder" {
    var world = try stagedFolderForOneFile();
    defer world.deinit();
    try world.write(&(staged_parts ++ .{ update.beside_dir, "icon.png" }), "the game's own");
    const installed = try world.read(&.{exe_name});
    for ([_][]const []const u8{ &.{ "game", "notes.txt" }, &.{launch.file_name}, &.{"icon.png"} }) |theirs| {
        errdefer std.debug.print("with {s} in the way\n", .{theirs[0]});
        try world.write(theirs, "somebody else's");
        try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        try expectEqualStrings("somebody else's", try world.read(theirs));
        try expectEqualStrings(installed, try world.read(&.{exe_name}));
        // It is not downloaded again at every start that cannot swap it in: one call, for the manifest.
        try expectEqual(update.Outcome.available, world.run());
        try expectEqual(@as(usize, 1), world.fetcher.calls);
        const path = try world.join(theirs[0..1]);
        defer allocator.free(path);
        try std.Io.Dir.cwd().deleteTree(io, path);
    }
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
    try expectEqualStrings("the game's own", try world.read(&.{"icon.png"}));
}

/// The folder a copy was before its publisher made it one file: `game/` and the
/// launch file, which that version left beside it.
const FolderBefore = struct {
    /// Null for the key of this game.
    public_key: ?[]const u8 = null,
    url: []const u8 = World.manifest_url,
    title: []const u8 = "My Game",

    fn put(self: FolderBefore, world: *const World) !void {
        const launch_json = try launch.render(allocator, .{
            .title = self.title,
            .version = "0.9.0",
            .update = .{ .url = self.url, .public_key = self.public_key orelse &world.public },
        });
        defer allocator.free(launch_json);
        try world.write(&.{launch.file_name}, launch_json);
        try world.write(&.{ "game", "project.json" }, "{\"name\":\"older\"}");
        try world.write(&.{"icon.png"}, "the older icon");
    }
};

test "a copy that was a folder, then one file, takes a version that is a folder again" {
    const moved: FolderBefore = .{ .url = "https://old.example.test/latest.json" };
    const renamed: FolderBefore = .{ .title = "My Game, the beta" };
    for ([_]FolderBefore{ .{}, moved, renamed }) |before| {
        errdefer std.debug.print("from {s}, called {s}\n", .{ before.url, before.title });
        var world = try stagedFolderForOneFile();
        defer world.deinit();
        try world.write(&(staged_parts ++ .{ update.beside_dir, "icon.png" }), "the new icon");
        try before.put(&world);
        const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
        try expect(swap.swapped);
        try expect(swap.in_the_way == null);
        try expectWhole(&world, .new);
        try expectEqualStrings("the new icon", try world.read(&.{"icon.png"}));
    }
}

test "a folder that is not this copy's own is told to the player once a version, and stays" {
    const other_key = sign.publicText(sign.generate(io));
    const another_game: FolderBefore = .{ .url = "https://example.test/another/latest.json", .title = "Another Game" };
    for ([_]FolderBefore{ .{ .public_key = &other_key }, .{ .public_key = "" }, another_game }) |before| {
        errdefer std.debug.print("from {s}, called {s}\n", .{ before.url, before.title });
        var world = try stagedFolderForOneFile();
        defer world.deinit();
        try before.put(&world);
        for ([_][]const u8{ "1.2.0", "1.3.0" }) |version| {
            world.published_version = version;
            try expectEqual(update.Outcome.available, world.run());
            const first = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
            try expect(!first.swapped);
            try expectEqualStrings("game", first.in_the_way orelse return error.NotTold);
            try expectEqualStrings(version, first.version());
            const second = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
            try expect(!second.swapped and second.in_the_way == null);
        }
        try expectEqualStrings("{\"name\":\"older\"}", try world.read(&.{ "game", "project.json" }));
    }
}

test "a copy that was downloaded beside its game's folder leaves that folder alone" {
    // The folder's own launcher is there, and plays what lies beside it.
    const copy_name = "My Game (1)" ++ update.single_file_extension;
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try (FolderBefore{}).put(&world);
    try world.packOneFile(copy_name, "old");
    world.one_file = copy_name;
    try world.makeBundleArtefact();
    try expectEqual(update.Outcome.available, world.run());
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), copy_name);
    try expect(!swap.swapped);
    try expectEqualStrings("game", swap.in_the_way orelse return error.NotTold);
    try expectEqualStrings("{\"name\":\"older\"}", try world.read(&.{ "game", "project.json" }));
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
}

test "a game of one file with its licences beside it, as `zigame build` puts them there, takes a folder too" {
    var world = try stagedFolderForOneFile();
    defer world.deinit();
    const licences = [_]notices.File{
        .{ .name = notices.notices_name, .bytes = notices.third_party },
        .{ .name = notices.license_name, .bytes = notices.license },
    };
    for (licences) |file| {
        try world.write(&(staged_parts ++ .{ update.beside_dir, file.name }), "the new version's");
        try world.write(&.{file.name}, file.bytes);
    }
    // Another program's file of the same name stays, and the game with it.
    try world.write(&.{notices.notices_name}, "# Third-party notices\n\nof somebody else's program");
    try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try world.write(&.{notices.notices_name}, notices.third_party);
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
    for (licences) |file| try expectEqualStrings("the new version's", try world.read(&.{file.name}));
}

test "a start that is stopped while a game of one file becomes a folder is ended by the next one" {
    const stops = [_][]const Step{ &.{.game_in}, &.{ .game_in, .launcher }, &.{ .game_in, .launcher, .launch_file } };
    for (stops, 0..) |steps, stop| {
        errdefer std.debug.print("of stop {d}\n", .{stop});
        var world = try stagedFolderForOneFile();
        defer world.deinit();
        for (steps) |step| try step.do(&world);
        try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        try expectWhole(&world, .new);
        try expect(!world.has(&.{ update.dir_name, update.pending_name }));
    }
}

/// The disk under an update, up to a change of it that does not land: that one alone, as Windows
/// refuses to rename a folder while another program has a file of it open, or that one and every
/// later one, as when the power goes.
const Stop = struct {
    vtable: std.Io.VTable,

    const How = enum { refused, power_gone };
    var how: How = .refused;
    /// Changes that still land before it.
    var left: usize = 0;
    var stopped = false;

    fn set(self: *Stop, kind: How, after: usize) std.Io {
        how = kind;
        left = after;
        stopped = false;
        self.vtable = io.vtable.*;
        self.vtable.dirRename = rename;
        self.vtable.dirDeleteFile = deleteFile;
        self.vtable.dirDeleteDir = deleteDir;
        return .{ .userdata = io.userdata, .vtable = &self.vtable };
    }

    fn lands() bool {
        if (stopped) return how == .refused;
        stopped = left == 0;
        left -|= 1;
        return !stopped;
    }

    fn rename(ctx: ?*anyopaque, old_dir: std.Io.Dir, old: []const u8, new_dir: std.Io.Dir, new: []const u8) std.Io.Dir.RenameError!void {
        return if (lands()) io.vtable.dirRename(ctx, old_dir, old, new_dir, new) else error.AccessDenied;
    }

    fn deleteFile(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
        return if (lands()) io.vtable.dirDeleteFile(ctx, dir, path) else error.AccessDenied;
    }

    fn deleteDir(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteDirError!void {
        return if (lands()) io.vtable.dirDeleteDir(ctx, dir, path) else error.AccessDenied;
    }
};

/// What is wrong with the copy a player is left with; null for one whole version, or an older
/// number, which fetches the update again.
fn whatIsBroken(world: *World) !?[]const u8 {
    if (!world.has(&.{launch.file_name})) return "no launch file, so the editor opens and not the game";
    if (!world.has(&.{ "game", "project.json" })) return "no game/, so nothing starts";
    const new_number = std.mem.indexOf(u8, try world.read(&.{launch.file_name}), "\"version\": \"1.2.0\"") != null;
    const new_launcher = std.mem.eql(u8, new_executable, try world.read(&.{exe_name}));
    const new_game = std.mem.eql(u8, "{\"name\":\"new\"}", try world.read(&.{ "game", "project.json" }));
    if (new_number and !new_game) return "the new number on the old game, so this update is never asked for again";
    if (new_game and !new_launcher) return "the new game under the old launcher, which may not know its files";
    return null;
}

test "a folder update that is refused halfway, or loses its power there, is one whole version at the next start" {
    var wrong: usize = 0;
    for (std.enums.values(Stop.How)) |how| {
        var after: usize = 0;
        while (true) : (after += 1) {
            var world = try World.init("1.0.0", "1.2.0");
            defer world.deinit();
            try world.write(&.{launch.file_name}, "{\"zigame_launch\":1,\"version\": \"1.0.0\",\"project\":\"game\"}");
            try world.write(&.{ "game", "project.json" }, "{\"name\":\"old\"}");
            try world.makeBundleArtefact();
            try expectEqual(update.Outcome.available, world.run());

            var stop: Stop = undefined;
            const swap = update.applyPendingIn(allocator, stop.set(how, after), world.exeDir(), exe_name);
            if (!Stop.stopped) {
                try expect(swap.swapped);
                break;
            }
            // Between the two renames of the launcher there is none, and so nothing that could mend it.
            if (how == .power_gone and !world.has(&.{exe_name})) continue;

            _ = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
            const broken = try whatIsBroken(&world) orelse continue;
            std.debug.print("{s} after {d} changes of the disk: {s}\n", .{ @tagName(how), after, broken });
            wrong += 1;
        }
    }
    try expectEqual(0, wrong);
}

/// What a start does around the swap: the sweep before the game plays, and its check in the background, which
/// goes by the number in the launch file. A copy that lost its launcher or its launch file starts nothing.
fn playedOn(world: *World) !void {
    update.sweepIn(allocator, io, world.exeDir(), exe_name);
    if (!world.has(&.{launch.file_name})) return;
    world.installed_version = if (std.mem.indexOf(u8, try world.read(&.{launch.file_name}), "\"version\": \"1.2.0\"") != null) "1.2.0" else "1.0.0";
    _ = world.run();
}

/// How far zigame 1.0.0 came in its own order before the power went: the launcher, the launch file, the game.
fn cutBy100(world: *World, steps: usize) !void {
    const staged = try world.join(&staged_parts);
    defer allocator.free(staged);
    const moves = [_][2][]const u8{
        .{ exe_name, exe_name ++ ".old" },
        .{ "", exe_name },
        .{ launch.file_name, launch.file_name ++ ".old" },
        .{ "", launch.file_name },
        .{ "game", "game.old" },
        .{ "", "game" },
    };
    for (moves[0..steps]) |move| {
        const from = if (move[0].len > 0) try world.join(&.{move[0]}) else try std.fs.path.join(allocator, &.{ staged, move[1] });
        defer allocator.free(from);
        const to = try world.join(&.{move[1]});
        defer allocator.free(to);
        try std.Io.Dir.cwd().rename(from, std.Io.Dir.cwd(), to, io);
    }
}

test "a folder update that two starts in a row could not finish is one whole version after the third" {
    var wrong: usize = 0;
    var tried: usize = 0;
    // 0: a copy nothing happened to; 2, 4 and 6: one that 1.0.0 left with a launcher, cut after that many of its steps.
    for ([_]usize{ 0, 2, 4, 6 }) |begun| for (std.enums.values(Stop.How)) |first| for (std.enums.values(Stop.How)) |second| {
        var after: usize = 0;
        while (true) : (after += 1) {
            var ended = false;
            var then: usize = 0;
            while (true) : (then += 1) {
                var world = try stagedFolder();
                defer world.deinit();
                try cutBy100(&world, begun);
                var stop: Stop = undefined;
                _ = update.applyPendingIn(allocator, stop.set(first, after), world.exeDir(), exe_name);
                ended = !Stop.stopped;
                if (first == .refused) try playedOn(&world);
                if (!world.has(&.{exe_name})) break;
                _ = update.applyPendingIn(allocator, stop.set(second, then), world.exeDir(), exe_name);
                const last = !Stop.stopped;
                if (second == .refused) try playedOn(&world);
                if (world.has(&.{exe_name})) {
                    _ = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
                    try playedOn(&world);
                    _ = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
                    tried += 1;
                    if (try whatIsBroken(&world) orelse notYetNew(&world)) |broken| {
                        std.debug.print("begun {d}, {s} after {d}, {s} after {d}: {s}\n", .{ begun, @tagName(first), after, @tagName(second), then, broken });
                        wrong += 1;
                    }
                }
                if (last) break;
            }
            if (ended) break;
        }
    };
    try expect(tried > 100);
    try expectEqual(0, wrong);
}

/// Four starts, of which two were left alone with the network there, end in the new version.
fn notYetNew(world: *World) ?[]const u8 {
    const number = world.read(&.{launch.file_name}) catch return "no launch file";
    return if (std.mem.indexOf(u8, number, "\"version\": \"1.2.0\"") == null) "still the old version, after two starts nothing disturbed" else null;
}

test "a game built as a folder takes the next version, published as a folder" {
    try takesNextVersion("My Game", "zigame.exe");
}

test "a folder game whose launcher is called as the folder an update has its licences in takes the next version too" {
    try takesNextVersion(update.beside_dir, "zigame");
}

fn takesNextVersion(game: []const u8, engine: []const u8) !void {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, game, null);
    defer allocator.free(project_dir);
    try addIconAndCredit(project_dir);
    try writeVersion(project_dir, game, "1.0.0");
    const executable = try sandbox.sub(engine);
    defer allocator.free(executable);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = old_executable });
    try sign.writeSecret(allocator, io, project_dir, sign.generate(io));

    // The copy a player has, from an engine whose licence said something else.
    const installed_out = try sandbox.sub("installed");
    defer allocator.free(installed_out);
    var installed = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .out_dir = installed_out,
        .executable = executable,
        .customize_windows_executable = false,
        .update_url = "https://example.test/mygame/",
    }, null);
    defer installed.deinit();
    try writeUnder(installed.root, &.{"THIRD_PARTY_NOTICES.md"}, "the notices of the old version");
    // Such a launcher takes the folder's name in the archive, and the player keeps the texts they have.
    const texts_too = !std.mem.eql(u8, installed.executable_name, update.beside_dir);

    // The next version, on its way to the player.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = new_executable });
    try writeVersion(project_dir, game, "1.1.0");
    const published_out = try sandbox.sub("published");
    defer allocator.free(published_out);
    var published = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .out_dir = published_out,
        .executable = executable,
        .customize_windows_executable = false,
        .update_url = "https://example.test/mygame/",
    }, null);
    defer published.deinit();
    const emitted = &published.update.?;
    const manifest_body = try std.Io.Dir.cwd().readFileAlloc(io, emitted.manifest_path, allocator, .limited(1 << 20));
    defer allocator.free(manifest_body);
    const artefact_body = try std.Io.Dir.cwd().readFileAlloc(io, emitted.artefact_path, allocator, .limited(1 << 26));
    defer allocator.free(artefact_body);

    var network = FakeFetcher{
        .manifest_url = emitted.manifest_url,
        .manifest_body = manifest_body,
        .artefact_url = emitted.artefact_url,
        .artefact_body = artefact_body,
    };
    var launched = (try launch.findIn(allocator, io, installed.root)).?;
    defer launched.deinit(allocator);
    try expectEqual(update.Outcome.available, update.runForLaunch(allocator, io, network.fetcher(), .{ .exe_dir = installed.root }, launched.config()));

    // A game built with zigame 1.0 takes the one file beside the launch file for its launcher.
    {
        var pending = (try update.readPending(allocator, io, .{ .exe_dir = installed.root })).?;
        defer pending.deinit();
        const staged = try std.fs.path.join(allocator, &.{ installed.root, pending.value.path });
        defer allocator.free(staged);
        try expectEqual(2, try countFiles(staged));
        // Put there between the two starts: only the launcher at the top is checked again.
        if (texts_too) try writeUnder(staged, &.{ update.beside_dir, installed.executable_name }, "MZ nobody checked this one");
    }

    const swap = update.applyPendingIn(allocator, io, installed.root, installed.executable_name);
    try expect(swap.swapped);
    var updated = (try launch.findIn(allocator, io, installed.root)).?;
    defer updated.deinit(allocator);
    try expectEqualStrings("1.1.0", updated.config().version);
    try expectSameFile(published.root, installed.root, installed.executable_name);
    if (texts_too) for ([_][]const u8{ "THIRD_PARTY_NOTICES.md", "CREDITS.md", "icon.png" }) |name| {
        try expectSameFile(published.root, installed.root, name);
    };
    // What the installed folder holds is what the build made, and the old launcher until the next start.
    try expectEqual(try countFiles(published.root) + 1, try countFiles(installed.root));
}

test "an update a game takes may have the licences beside its launcher, as zigame 1.0 published it" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try world.write(&.{launch.file_name}, "{\"zigame_launch\":1,\"project\":\"game\"}");
    try world.write(&.{ "game", "project.json" }, "{\"name\":\"old\"}");
    world.beside_launcher = &.{ "THIRD_PARTY_NOTICES.md", "zigame-LICENSE.txt", "CREDITS.md", "icon.png", "icon.ico", "icon.icns" };
    try world.makeBundleArtefact();

    try expectEqual(update.Outcome.available, world.run());
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectEqualStrings(new_executable, try world.read(&.{exe_name}));
}

test "an update with two files that could be its launcher changes nothing" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    world.beside_launcher = &.{"Another Game" ++ update.single_file_extension};
    try world.makeBundleArtefact();

    try expectEqual(update.Outcome.not_staged, world.run());
    try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
}

// ─── Publishing ──────────────────────────────────────────────────────────────

test "the emitted update folder holds the artefact and a manifest that verifies" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const artefact = try sandbox.sub("My Game.exe");
    defer allocator.free(artefact);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = artefact, .data = new_executable });
    const out_dir = try sandbox.sub("My Game-update");
    defer allocator.free(out_dir);

    const pair = sign.generate(io);
    var emitted = try update.emit(.{
        .allocator = allocator,
        .io = io,
        .out_dir = out_dir,
        .name = "My Game",
        .version = "1.2.0",
        .notes = "First update.",
        .base_url = "https://example.test/mygame/",
        .artefact_path = artefact,
        .kind = .single_file,
        .key = pair,
        .target_key = "windows-x86_64",
    });
    defer emitted.deinit();

    // The base URL's trailing slash is not doubled, and the published name has
    // no spaces in it (a URL would have to escape them).
    try expectEqualStrings("https://example.test/mygame/latest.json", emitted.manifest_url);
    // `.target_key` above is just the manifest's label; the artefact this
    // machine actually builds keeps ITS OWN host's extension regardless of
    // what that label says (`kind.extension()`, `.exe` only on Windows) —
    // hardcoding ".exe" here passed on Windows and failed every non-Windows
    // CI runner.
    try expectEqualStrings("https://example.test/mygame/My_Game-1.2.0-windows-x86_64" ++ update.single_file_extension, emitted.artefact_url);
    try expect(emitted.signed);

    const body = try std.Io.Dir.cwd().readFileAlloc(io, emitted.manifest_path, allocator, .limited(1 << 20));
    defer allocator.free(body);
    var manifest = try update.parseManifest(allocator, body);
    defer manifest.deinit();
    try expectEqualStrings("1.2.0", manifest.version);
    try expectEqualStrings("First update.", manifest.notes);
    try expectEqual(update.Signature.verified, update.checkSignature(&manifest, &emitted.public_key.?));

    // The targets table is only read once the signature has been checked.
    try expect(manifest.target("windows-x86_64") == null);
    try manifest.readTargets();
    const target = manifest.target("windows-x86_64").?;
    try expectEqualStrings(emitted.artefact_url, target.url);
    try expectEqual(@as(u64, new_executable.len), target.size);
    try expectEqualStrings(&(try update.hashFile(allocator, io, artefact)), target.sha256);
}

test "an unsigned publish says so, and a game with a key ignores it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const artefact = try sandbox.sub("game.exe");
    defer allocator.free(artefact);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = artefact, .data = "x" });
    const out_dir = try sandbox.sub("out");
    defer allocator.free(out_dir);

    var emitted = try update.emit(.{
        .allocator = allocator,
        .io = io,
        .out_dir = out_dir,
        .name = "game",
        .version = "0.2.0",
        .base_url = "https://example.test",
        .artefact_path = artefact,
        .kind = .single_file,
    });
    defer emitted.deinit();
    try expect(!emitted.signed);
    try expect(emitted.public_key == null);
}

test "a publish into a folder with files of earlier versions leaves them there and says that only two are the update" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const artefact = try sandbox.sub("My Game.exe");
    defer allocator.free(artefact);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = artefact, .data = new_executable });
    const out_dir = try sandbox.sub("My Game-update");
    defer allocator.free(out_dir);
    var buffer: [256]u8 = undefined;
    var first_file: []u8 = &.{};
    defer allocator.free(first_file);
    for ([_][]const u8{ "1.0.0", "1.0.0", "1.1.0", "1.2.0" }, [_]?[]const u8{ null, null, "1 other file there is from before", "2 other files there are from before" }) |version, said| {
        var emitted = try update.emit(.{
            .allocator = allocator,
            .io = io,
            .out_dir = out_dir,
            .name = "My Game",
            .version = version,
            .base_url = "https://example.test/mygame",
            .artefact_path = artefact,
            .kind = .single_file,
            .key = sign.generate(io),
        });
        defer emitted.deinit();
        if (first_file.len == 0) first_file = try allocator.dupe(u8, emitted.artefact_path);
        const words = emitted.others(&buffer);
        try expectEqual(said != null, words != null);
        if (said) |start| try expect(std.mem.startsWith(u8, words.?, start));
        try std.Io.Dir.cwd().access(io, first_file, .{});
    }
}

// ─── `zigame build --update` (bundle.zig) ────────────────────────────────────

test "a plain build carries no update block, but still carries a version" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, "My Game", "1.4.0");
    defer allocator.free(project_dir);
    const executable = try buildFakeExecutable(&sandbox);
    defer allocator.free(executable);

    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, null);
    defer result.deinit();
    try expect(result.update == null);

    var found = (try launch.findIn(allocator, io, result.root)).?;
    defer found.deinit(allocator);
    try expectEqualStrings("1.4.0", found.config().version);
    try expect(found.config().update == null);
}

test "a project with no version publishes 0.0.0, the updater's default" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, "My Game", null);
    defer allocator.free(project_dir);
    const executable = try buildFakeExecutable(&sandbox);
    defer allocator.free(executable);

    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, null);
    defer result.deinit();
    var found = (try launch.findIn(allocator, io, result.root)).?;
    defer found.deinit(allocator);
    try expectEqualStrings(update.unknown_version, found.config().version);
}

test "--update with no signing key refuses to build, and nothing is published" {
    // Publishing unsigned is not a lesser version of publishing: a game with
    // the key ignores such a manifest, and a game without one accepts anybody's.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, "My Game", "2.0.0");
    defer allocator.free(project_dir);
    const executable = try buildFakeExecutable(&sandbox);
    defer allocator.free(executable);

    try expectError(bundle.Error.NoSigningKey, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .update_url = "https://example.test/mygame",
    }, null));

    // A build with no `--update` at all is unaffected: no key is needed.
    var plain = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, null);
    defer plain.deinit();
    try expect(plain.update == null);
}

test "--update refuses a plain-http base URL" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, "My Game", "2.0.0");
    defer allocator.free(project_dir);
    const executable = try buildFakeExecutable(&sandbox);
    defer allocator.free(executable);
    try sign.writeSecret(allocator, io, project_dir, sign.generate(io));

    try expectError(update.EmitError.InsecureUpdateUrl, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .update_url = "http://example.test/mygame",
    }, null));
}

test "--new-update-key, then --update, publishes a manifest the launch file's own key verifies" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, "My Game", "3.1.0");
    defer allocator.free(project_dir);
    const executable = try buildFakeExecutable(&sandbox);
    defer allocator.free(executable);

    const pair = sign.generate(io);
    try sign.writeSecret(allocator, io, project_dir, pair);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .update_url = "https://example.test/mygame/",
    }, null);
    defer result.deinit();

    const published = &result.update.?;
    try expect(published.signed);
    try expectEqualStrings(&sign.publicText(pair), published.public_key.?[0..]);

    var found = (try launch.findIn(allocator, io, result.root)).?;
    defer found.deinit(allocator);
    // The launch file's own public key is what the game will check its
    // updates against — it must be the same key the manifest is signed with.
    var manifest = try readManifest(published.manifest_path);
    defer manifest.deinit();
    try expectEqual(update.Signature.verified, update.checkSignature(&manifest, found.config().update.?.public_key));

    // No `--single-file`: the published artefact is a `.tar.gz` of the folder
    // bundle (entries prefixed with `<Name>/`, `targz.zig`'s convention), and
    // it unpacks back to an equivalent bundle.
    try expectEqual(update.Kind.bundle, update.kindFromUrl(published.artefact_url));
    // Whoever has published one file until now is told what a folder does beside an older copy.
    try expect(std.mem.indexOf(u8, published.warning().?, "--single-file") != null);
    var unpack_sandbox = try Sandbox.init();
    defer unpack_sandbox.deinit();
    const unpacked = try unpack_sandbox.sub("unpacked");
    defer allocator.free(unpacked);
    const files = try update.unpackTarGz(allocator, io, published.artefact_path, unpacked);
    try expect(files > 0);
    const rooted = try std.fs.path.join(allocator, &.{ unpacked, "My Game" });
    defer allocator.free(rooted);
    var reopened = (try launch.findIn(allocator, io, rooted)).?;
    defer reopened.deinit(allocator);
    try expectEqualStrings("3.1.0", reopened.config().version);
}

test "--single-file --update publishes the single-file executable itself" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, "My Game", "4.0.0");
    defer allocator.free(project_dir);
    const executable = try buildFakeExecutable(&sandbox);
    defer allocator.free(executable);
    try sign.writeSecret(allocator, io, project_dir, sign.generate(io));

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .single_file = true,
        .update_url = "https://example.test/mygame",
    }, null);
    defer result.deinit();

    const published = &result.update.?;
    try expectEqual(update.Kind.single_file, update.kindFromUrl(published.artefact_url));
    try expectEqual(null, published.warning());
    try expectEqual(result.single_file.?.total_bytes, published.size);
    // The published artefact is a COPY under the published name (`update.emit`),
    // not the `--single-file` build in place — a different path that hashes to
    // what the manifest promises.
    try expect(!std.mem.eql(u8, result.single_file.?.path, published.artefact_path));
    const digest = try update.hashFile(allocator, io, published.artefact_path);
    var manifest = try readManifest(published.manifest_path);
    defer manifest.deinit();
    try manifest.readTargets();
    const target = manifest.target(update.hostTargetKey()).?;
    try expectEqualStrings(&digest, target.sha256);
    try expectEqual(result.single_file.?.total_bytes, target.size);
}

test "a corrupt signing key fails the build rather than publishing unsigned" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try buildProject(&sandbox, "My Game", "1.0.0");
    defer allocator.free(project_dir);
    const executable = try buildFakeExecutable(&sandbox);
    defer allocator.free(executable);
    try writeUnder(project_dir, &.{ sign.key_dir, sign.secret_file_name }, "not a key file");

    try expectError(sign.ParseSecretError.NotAKeyFile, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .update_url = "https://example.test/mygame",
    }, null));
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// A sandbox3d project for `bundle.build` tests. `version`, when given, is
/// written as a literal `"version"` key in `project.json` — the typed
/// `Manifest` (`project/manifest.zig`) does not carry one, so `bundle.zig`'s
/// `readVersion` reads it as raw JSON, the same way `readWindow` reads
/// `"window"`. Caller frees the returned directory.
fn buildProject(sandbox: *Sandbox, name: []const u8, version: ?[]const u8) ![]u8 {
    const dir = try sandbox.sub("project");
    errdefer allocator.free(dir);
    var created = try project_mod.Project.createWithOptions(allocator, dir, "sandbox3d", name, .{ .git = false });
    created.deinit();
    if (version) |text| try writeVersion(dir, name, text);
    return dir;
}

/// A `project.json` of this version, with the icon `addIconAndCredit` puts in place when it is there.
fn writeVersion(project_dir: []const u8, name: []const u8, version: []const u8) !void {
    const icon = try std.fs.path.join(allocator, &.{ project_dir, "assets", "icon.png" });
    defer allocator.free(icon);
    const has_icon = if (std.Io.Dir.cwd().access(io, icon, .{})) |_| true else |_| false;
    const contents = try std.fmt.allocPrint(allocator,
        \\{{"name":"{s}","engine":"{s}","default_scene":"scenes/main.json","version":"{s}"{s}}}
    , .{ name, manifest_mod.engine_version, version, if (has_icon) ",\"icon\":\"assets/icon.png\"" else "" });
    defer allocator.free(contents);
    try writeUnder(project_dir, &.{manifest_mod.file_name}, contents);
}

/// What puts more files at the top of a bundle: an icon, and an asset with a credit.
fn addIconAndCredit(project_dir: []const u8) !void {
    const pixels: [32 * 32 * 4]u8 = @splat(200);
    const icon = try png.encodeRgba(allocator, 32, 32, &pixels);
    defer allocator.free(icon);
    try writeUnder(project_dir, &.{ "assets", "icon.png" }, icon);
    try writeUnder(project_dir, &.{"credits.json"},
        \\{"credits":[{"path":"assets/icon.png","author":"A. Person","license":"CC-BY-4.0","source":"https://example.org/icon"}]}
    );
}

/// How many files, folders left out, lie at the top of `dir_path`.
fn countFiles(dir_path: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .file) count += 1;
    }
    return count;
}

/// The file `name` holds the same bytes in both folders.
fn expectSameFile(expected_dir: []const u8, actual_dir: []const u8, name: []const u8) !void {
    var texts: [2][]u8 = undefined;
    for ([_][]const u8{ expected_dir, actual_dir }, &texts) |dir, *text| {
        const path = try std.fs.path.join(allocator, &.{ dir, name });
        defer allocator.free(path);
        text.* = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 22)) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
    }
    defer for (texts) |text| allocator.free(text);
    try expect(std.mem.eql(u8, texts[0], texts[1]));
}

/// The stand-in for the running binary (`bundle.build` tests must not copy
/// the real, tens-of-megabytes engine executable). Caller frees the path.
fn buildFakeExecutable(sandbox: *Sandbox) ![]u8 {
    const path = try sandbox.sub("zigame.exe");
    errdefer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "MZ stands in for the zigame binary" });
    return path;
}

/// Read and parse a manifest `emit`/`bundle.build` wrote to disk.
fn readManifest(path: []const u8) !update.Manifest {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    return update.parseManifest(allocator, bytes);
}

const exe_name = "My Game" ++ update.single_file_extension;
const old_executable = "MZ the installed build";
const new_executable = "MZ the published build";

fn canonicalOf(text: []const u8) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    return update.canonicalize(allocator, parsed.value);
}

fn hexDigestOf(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{digest}) catch unreachable;
    return hex;
}

// ─── What is the player's, and what no start may give up ─────────────────────

test "a version an older zigame fetched twice is dropped by the game that has it, and no other game there takes it" {
    const other_name = "Other Game" ++ update.single_file_extension;
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    // 1.0.1 put this version in place, went on playing the old one, and fetched it once more, into the old place.
    try world.packOneFile(exe_name, "old");
    try world.packOneFile(other_name, "other");
    const other_installed = try world.read(&.{other_name});
    world.artefact = try world.read(&.{exe_name});
    try expectEqual(update.Outcome.available, world.run());
    // The other one starts first, and leaves it alone.
    for ([_][]const u8{ other_name, exe_name }) |name| {
        try expect(world.has(&marker_parts));
        try expect(!update.applyPendingIn(allocator, io, world.exeDir(), name).swapped);
    }
    try expect(!world.has(&marker_parts));
    try expect(!world.has(&.{ update.dir_name, "1.2.0" }));
    try expectEqualStrings(other_installed, try world.read(&.{other_name}));
}

test "a game.old of the player's stays, wherever an update is stopped" {
    const Update = enum { one_file_to_folder, folder_taken_back };
    var gone: usize = 0;
    for (std.enums.values(Update)) |begun| for (std.enums.values(Stop.How)) |how| {
        var after: usize = 0;
        while (true) : (after += 1) {
            var world = switch (begun) {
                .one_file_to_folder => try stagedFolderForOneFile(),
                .folder_taken_back => try stagedFolder(),
            };
            defer world.deinit();
            try world.write(&.{ "game" ++ update.old_suffix, "notes.txt" }, "the player's");
            if (begun == .folder_taken_back) {
                const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
                try expect(swap.swapped);
                update.takeBack(allocator, io, world.exeDir(), exe_name, swap);
            }
            var stop: Stop = undefined;
            _ = update.applyPendingIn(allocator, stop.set(how, after), world.exeDir(), exe_name);
            const whole = !Stop.stopped;
            if (world.has(&.{exe_name})) _ = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
            if (!world.has(&.{ "game" ++ update.old_suffix, "notes.txt" })) {
                std.debug.print("{t}, {t} after {d} changes: the player's folder is gone\n", .{ begun, how, after });
                gone += 1;
            }
            if (whole) break;
        }
    };
    try expectEqual(@as(usize, 0), gone);
}

/// The check at a start of a folder: it goes by the launch file that lies there.
fn checkAsInstalled(world: *World) !update.Outcome {
    var found = (try launch.findIn(allocator, io, world.exeDir())) orelse return error.NoLaunchFile;
    defer found.deinit(allocator);
    world.serve();
    return update.runForLaunch(allocator, io, world.fetcher.fetcher(), world.home(), found.config());
}

test "a folder's new program that a virus scanner took away is fetched again, with the folder" {
    var world = try stagedFolder();
    defer world.deinit();
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    const live = try world.join(&.{exe_name});
    defer allocator.free(live);
    try std.Io.Dir.cwd().deleteFile(io, live);
    update.takeBack(allocator, io, world.exeDir(), exe_name, swap);
    // Until then the old program plays.
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
    try expect(!world.has(&marker_parts));

    try expectEqual(update.Outcome.available, try checkAsInstalled(&world));
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
    try expectEqual(update.Outcome.up_to_date, try checkAsInstalled(&world));
}

/// Three starts without a stop, each with its sweep and its check, as a player makes them.
fn startThrice(world: *World, folder: bool) !void {
    for (0..3) |_| {
        _ = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
        update.sweepIn(allocator, io, world.exeDir(), exe_name);
        if (std.mem.eql(u8, new_executable, try world.read(&.{exe_name}))) continue;
        _ = if (folder) try checkAsInstalled(world) else world.run();
    }
}

test "a folder's new program that a virus scanner takes while it waits, after the old one went back, is fetched again" {
    const Taken = enum { gone, cut_short, its_folder_gone };
    for (std.enums.values(Taken)) |taken| {
        errdefer std.debug.print("taken: {t}\n", .{taken});
        var world = try stagedFolder();
        defer world.deinit();
        const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
        try expect(swap.swapped);
        update.takeBack(allocator, io, world.exeDir(), exe_name, swap);
        const waits = [_][]const u8{ update.dir_name, "1.2.0", "bundle", exe_name };
        try expect(world.has(&waits));
        const path = try world.join(waits[0..if (taken == .its_folder_gone) 2 else waits.len]);
        defer allocator.free(path);
        switch (taken) {
            .gone => try std.Io.Dir.cwd().deleteFile(io, path),
            .cut_short => try world.write(&waits, ""),
            .its_folder_gone => try std.Io.Dir.cwd().deleteTree(io, path),
        }
        try startThrice(&world, true);
        try expectWhole(&world, .new);
        try expectEqual(update.Outcome.up_to_date, try checkAsInstalled(&world));
    }
}

test "a game.old of the player's stays, wherever the old program's way back is stopped" {
    for ([_]bool{ true, false }) |folder| for (std.enums.values(Stop.How)) |how| {
        var after: usize = 0;
        while (true) : (after += 1) {
            errdefer std.debug.print("folder {}, {t} after {d} changes\n", .{ folder, how, after });
            var world = if (folder) try stagedFolder() else try stagedFolderForOneFile();
            defer world.deinit();
            try world.write(&.{ "game" ++ update.old_suffix, "notes.txt" }, "the player's");
            const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
            try expect(swap.swapped);
            var stop: Stop = undefined;
            update.takeBack(allocator, FullDisk.set(&stop, how, after), world.exeDir(), exe_name, swap);
            const whole = !Stop.stopped;
            if (world.has(&.{exe_name})) try startThrice(&world, folder);
            try expect(world.has(&.{ "game" ++ update.old_suffix, "notes.txt" }));
            if (whole) break;
        }
    };
}

/// A disk with no room for the marker, and with `Stop` in it for all else.
const FullDisk = struct {
    fn set(stop: *Stop, how: Stop.How, after: usize) std.Io {
        const disk = stop.set(how, after);
        stop.vtable.dirCreateFile = createFile;
        stop.vtable.dirCreateFileAtomic = createAtomic;
        return disk;
    }

    fn createFile(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        if (std.mem.endsWith(u8, path, update.pending_name) and !Stop.lands()) return error.NoSpaceLeft;
        return io.vtable.dirCreateFile(ctx, dir, path, options);
    }

    fn createAtomic(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileAtomicOptions) std.Io.Dir.CreateFileAtomicError!std.Io.File.Atomic {
        if (std.mem.endsWith(u8, path, update.pending_name) and !Stop.lands()) return error.NoSpaceLeft;
        return io.vtable.dirCreateFileAtomic(ctx, dir, path, options);
    }
};

test "a folder's update whose marker cannot be written moves nothing, nor does taking it back" {
    var world = try stagedFolder();
    defer world.deinit();
    var stop: Stop = undefined;
    try expect(!update.applyPendingIn(allocator, FullDisk.set(&stop, .refused, 0), world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .old);

    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    update.takeBack(allocator, FullDisk.set(&stop, .refused, 0), world.exeDir(), exe_name, swap);
    try expectWhole(&world, .new);

    // There is room again.
    update.takeBack(allocator, io, world.exeDir(), exe_name, swap);
    try expectEqualStrings(old_executable, try world.read(&.{exe_name}));
    try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    try expectWhole(&world, .new);
}

test "a program that is taken back, and stopped in that, is one whole version some starts later" {
    const Copy = enum { one_file, folder };
    var wrong: usize = 0;
    for (std.enums.values(Copy)) |copy| for (std.enums.values(Stop.How)) |how| {
        var after: usize = 0;
        while (true) : (after += 1) {
            var world = switch (copy) {
                .folder => try stagedFolder(),
                .one_file => one: {
                    var one = try World.init("1.0.0", "1.2.0");
                    errdefer one.deinit();
                    try one.packOneFile(exe_name, "old");
                    one.one_file = exe_name;
                    try expectEqual(update.Outcome.available, one.run());
                    break :one one;
                },
            };
            defer world.deinit();
            const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
            try expect(swap.swapped);
            var stop: Stop = undefined;
            update.takeBack(allocator, FullDisk.set(&stop, how, after), world.exeDir(), exe_name, swap);
            if (!Stop.stopped) break;
            // Between its two renames there is no launcher, and so nothing that could mend it.
            if (how == .power_gone and !world.has(&.{exe_name})) continue;
            for (0..3) |_| {
                _ = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
                update.sweepIn(allocator, io, world.exeDir(), exe_name);
                const has_new = std.mem.eql(u8, new_executable, try world.read(&.{exe_name}));
                _ = if (copy == .folder) try checkAsInstalled(&world) else if (has_new) update.Outcome.up_to_date else world.run();
            }
            if (std.mem.eql(u8, new_executable, try world.read(&.{exe_name}))) continue;
            std.debug.print("{t}, {t} after {d} changes: still the old program after three starts\n", .{ copy, how, after });
            wrong += 1;
        }
    };
    try expectEqual(@as(usize, 0), wrong);
}

/// A file nobody may read, as while a virus scanner has it.
const Unreadable = struct {
    file: std.Io.File,

    fn set(world: *World, name: []const u8) !Unreadable {
        const path = try world.join(&.{name});
        defer allocator.free(path);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        try file.setPermissions(io, .fromMode(0o000));
        return .{ .file = file };
    }

    fn end(self: *Unreadable) !void {
        defer self.file.close(io);
        try self.file.setPermissions(io, .fromMode(0o755));
    }
};

test "a game of one file that cannot be read for a moment takes no other game's version, and replaces no folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // No such mode there.
    if (builtin.os.tag == .linux and std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const other_name = "Other Game" ++ update.single_file_extension;
    {
        var world = try World.init("1.0.0", "1.2.0");
        defer world.deinit();
        try world.packOneFile(exe_name, "old");
        try world.packOneFile(other_name, "other");
        const other_installed = try world.read(&.{other_name});
        // Staged by an older zigame, for the first of them.
        try expectEqual(update.Outcome.available, world.run());
        var unreadable: Unreadable = try .set(&world, other_name);
        const swap = update.applyPendingIn(allocator, io, world.exeDir(), other_name);
        try unreadable.end();
        try expect(!swap.swapped);
        try expectEqualStrings(other_installed, try world.read(&.{other_name}));
    }
    var world = try stagedFolderForOneFile();
    defer world.deinit();
    try world.write(&.{ "game", "notes.txt" }, "the player's");
    var unreadable: Unreadable = try .set(&world, exe_name);
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try unreadable.end();
    try expect(!swap.swapped);
    try expectEqualStrings("the player's", try world.read(&.{ "game", "notes.txt" }));
    // Nothing is given up: the next start looks again, and says what is in the way.
    try expectEqualStrings("game", update.applyPendingIn(allocator, io, world.exeDir(), exe_name).in_the_way.?);
}

/// A disk whose files cannot be locked, as a share of another computer may be.
const NoLocks = struct {
    var vtable: std.Io.VTable = undefined;

    fn set() std.Io {
        vtable = io.vtable.*;
        vtable.fileLock = lock;
        vtable.fileTryLock = tryLock;
        vtable.dirCreateFile = create;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn lock(_: ?*anyopaque, _: std.Io.File, _: std.Io.File.Lock) std.Io.File.LockError!void {
        return error.FileLocksUnsupported;
    }

    fn tryLock(_: ?*anyopaque, _: std.Io.File, _: std.Io.File.Lock) std.Io.File.LockError!bool {
        return error.FileLocksUnsupported;
    }

    fn create(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        if (options.lock != .none) return error.FileLocksUnsupported;
        return io.vtable.dirCreateFile(ctx, dir, path, options);
    }
};

test "a game on a disk that keeps no locks takes its next version, and one copy at a time fetches it" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    const no_locks = NoLocks.set();
    const launch_config = world.config();
    // Another copy has just begun: its file is all that says so.
    try world.write(&.{ update.dir_name, update.stage_lock_name }, "");
    world.serve();
    try expectEqual(update.Outcome.busy, update.runForLaunch(allocator, no_locks, world.fetcher.fetcher(), world.home(), &launch_config));
    const path = try world.join(&.{ update.dir_name, update.stage_lock_name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteFile(io, path);

    world.serve();
    try expectEqual(update.Outcome.available, update.runForLaunch(allocator, no_locks, world.fetcher.fetcher(), world.home(), &launch_config));
    try expect(!world.has(&.{ update.dir_name, update.stage_lock_name }));
    try expect(update.applyPendingIn(allocator, no_locks, world.exeDir(), exe_name).swapped);
}

test "a game in the root of a drive takes its next version" {
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    // The path of `E:\` ends with its separator, and that of no other folder.
    const root = try std.mem.concat(allocator, u8, &.{ world.dir, std.fs.path.sep_str });
    defer allocator.free(root);
    world.serve();
    const launch_config = world.config();
    try expectEqual(update.Outcome.available, update.runForLaunch(allocator, io, world.fetcher.fetcher(), .{ .exe_dir = root }, &launch_config));
    try expect(std.mem.indexOf(u8, try world.read(&marker_parts), "\"" ++ update.dir_name ++ "/") != null);
    try expect(update.applyPendingIn(allocator, io, root, exe_name).swapped);
    try expectEqualStrings(new_executable, try world.read(&.{exe_name}));
}

test "another game that the player put there under the same name does not take the version that waits" {
    const Next = enum { one_file, folder };
    for (std.enums.values(Next)) |next| {
        errdefer std.debug.print("the next version is {t}\n", .{next});
        var world = switch (next) {
            .folder => try stagedFolderForOneFile(),
            .one_file => one: {
                var one = try World.init("1.0.0", "1.2.0");
                errdefer one.deinit();
                try one.packOneFile(exe_name, "old");
                one.one_file = exe_name;
                try expectEqual(update.Outcome.available, one.run());
                break :one one;
            },
        };
        defer world.deinit();
        const before = try world.read(&.{exe_name});
        // Or a newer copy of the same game, downloaded by hand.
        try world.packOneFile(exe_name, "another game");
        const theirs = try world.read(&.{exe_name});
        try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
        try expectEqualStrings(theirs, try world.read(&.{exe_name}));
        try expect(!world.has(&marker_parts));
        try expect(!world.has(&.{ update.dir_name, "1.2.0" }));

        // The one it was for would have taken it.
        try world.write(&.{exe_name}, before);
        try expectEqual(update.Outcome.available, world.run());
        try expect(update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    }
}

test "one file whose next version is a folder, and whose launcher was refused once, takes the version after it" {
    var world = try stagedFolderForOneFile();
    defer world.deinit();
    // In the way of the old launcher, which goes there while it runs.
    try world.write(&.{ exe_name ++ update.old_suffix, "in the way" }, "x");
    try expect(!update.applyPendingIn(allocator, io, world.exeDir(), exe_name).swapped);
    // Its own new `game/` lies beside no old launcher.
    try expect(!world.has(&.{"game"}));
    const aside = try world.join(&.{exe_name ++ update.old_suffix});
    defer allocator.free(aside);
    try std.Io.Dir.cwd().deleteTree(io, aside);
    world.published_version = "1.3.0";
    try expectEqual(update.Outcome.available, world.run());
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expectEqual(@as(?[]const u8, null), swap.in_the_way);
    try expect(swap.swapped);
}

/// A disk that does something of its own when a file is moved or locked.
const Meddling = struct {
    var vtable: std.Io.VTable = undefined;
    /// `stage.lock`, for `lockReplaced`.
    var lock_path: []const u8 = "";

    /// The old launcher cannot go back in its place.
    fn keepingOld() std.Io {
        vtable = io.vtable.*;
        vtable.dirRename = renameButOld;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn renameButOld(ctx: ?*anyopaque, old_dir: std.Io.Dir, old: []const u8, new_dir: std.Io.Dir, new: []const u8) std.Io.Dir.RenameError!void {
        if (std.mem.endsWith(u8, old, update.old_suffix)) return error.AccessDenied;
        return io.vtable.dirRename(ctx, old_dir, old, new_dir, new);
    }

    /// The copy that had the lock lets go of it just now, and a third one makes its own.
    fn lockReplaced(path: []const u8) std.Io {
        lock_path = path;
        vtable = io.vtable.*;
        vtable.fileTryLock = replaceAndLock;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn replaceAndLock(ctx: ?*anyopaque, file: std.Io.File, kind: std.Io.File.Lock) std.Io.File.LockError!bool {
        if (lock_path.len > 0) {
            std.Io.Dir.cwd().deleteFile(io, lock_path) catch return error.Unexpected;
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lock_path, .data = "" }) catch return error.Unexpected;
            lock_path = "";
        }
        return io.vtable.fileTryLock(ctx, file, kind);
    }
};

test "when the old program cannot go back, the new one stays in its place" {
    // There a running program is moved past the library (`rename_running.zig`).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var world = try stagedFolder();
    defer world.deinit();
    const swap = update.applyPendingIn(allocator, io, world.exeDir(), exe_name);
    try expect(swap.swapped);
    update.takeBack(allocator, Meddling.keepingOld(), world.exeDir(), exe_name, swap);
    try expectWhole(&world, .new);
}

test "a lock file that is another one's by the time it is locked is no lock" {
    // There a file that is open is not gone until it is closed.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    try world.write(&.{ update.dir_name, update.stage_lock_name }, "held\n");
    const path = try world.join(&.{ update.dir_name, update.stage_lock_name });
    defer allocator.free(path);
    world.serve();
    const launch_config = world.config();
    const outcome = update.runForLaunch(allocator, Meddling.lockReplaced(path), world.fetcher.fetcher(), world.home(), &launch_config);
    try expectEqual(update.Outcome.busy, outcome);
    try expect(!world.has(&marker_parts));
}

test "a folder's download leaves the place of a game of one file that is being swapped beside it" {
    const other_name = "Other Game" ++ update.single_file_extension;
    const artefact = update.Kind.single_file.stagedName();
    var world = try World.init("1.0.0", "1.2.0");
    defer world.deinit();
    // Between the two renames of its launcher.
    try world.write(&.{other_name ++ update.old_suffix}, "MZ another game");
    try world.write(&.{ update.dir_name, other_name, "1.1.0", artefact }, "MZ its next version");
    try expectEqual(update.Outcome.available, world.run());
    try expect(world.has(&.{ update.dir_name, other_name, "1.1.0", artefact }));
}

/// A fetcher that answers from memory and counts what it was asked for.
/// Another copy of the game that wants to update while the first one downloads.
const Beside = struct {
    world: *World,
    /// What it was told, once the first one's artefact was asked for.
    second_copy: ?update.Outcome = null,
    /// When a copy made with an older zigame comes by, after the start.
    older_copy_after_ms: i64 = 0,
    /// Whether that one takes the first one's folder.
    older_copy_takes: ?bool = null,

    fn look(context: *anyopaque) void {
        const self: *Beside = @ptrCast(@alignCast(context));
        var own: FakeFetcher = self.world.fetcher;
        own.during = null;
        const launch_config = self.world.config();
        self.second_copy = update.runForLaunch(allocator, io, own.fetcher(), self.world.home(), &launch_config);
        self.older_copy_takes = self.olderTakes() catch null;
    }

    /// What zigame 1.0 asks before it deletes `stage.lock` and the folder.
    fn olderTakes(self: *const Beside) !bool {
        const path = try self.world.join(&.{ update.dir_name, update.stage_lock_name });
        defer allocator.free(path);
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return if (err == error.FileNotFound) true else err;
        const now_ms = std.Io.Clock.now(.real, io).toMilliseconds() + self.older_copy_after_ms;
        return now_ms - stat.mtime.toMilliseconds() >= update.stage_lock_stale_ms;
    }
};

const FakeFetcher = struct {
    manifest_url: []const u8,
    manifest_body: []const u8,
    artefact_url: []const u8,
    artefact_body: []const u8,
    calls: usize = 0,
    /// Every request fails, the way a machine with no network answers.
    offline: bool = false,
    /// Called once the artefact is asked for, before its bytes come.
    during: ?struct { context: *anyopaque, call: *const fn (context: *anyopaque) void } = null,

    fn fetcher(self: *FakeFetcher) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeFetcher = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.offline) return update.FetchError.FetchFailed;
        const body = if (std.mem.eql(u8, url, self.manifest_url))
            self.manifest_body
        else if (std.mem.eql(u8, url, self.artefact_url)) blk: {
            if (self.during) |during| during.call(during.context);
            break :blk self.artefact_body;
        } else return update.FetchError.FetchFailed;
        sink.writeAll(body) catch return update.FetchError.WriteFailed;
    }
};

/// An installed game, a published one, and the fake network between them.
const World = struct {
    sandbox: Sandbox,
    dir: []u8,
    /// The key the installed game trusts (its base64 form lives in `public`, so
    /// the launch file can point at storage that outlives the call).
    key: sign.Ed25519.KeyPair,
    public: sign.PublicText,
    /// The key the manifest is actually signed with; a test makes them differ.
    publisher: sign.Ed25519.KeyPair,
    installed_version: []const u8,
    published_version: []const u8,
    /// What the manifest is published against (its declared size and digest
    /// both come from this).
    artefact: []const u8 = new_executable,
    /// What the artefact URL actually hands back, when it differs from
    /// `artefact` — simulates a corrupted or substituted download without
    /// changing what the manifest promised. Null serves `artefact` itself.
    served: ?[]const u8 = null,
    /// What the manifest promises (changed by a test to break the size).
    declared_size: ?u64 = null,
    /// Which key the manifest is published under; false publishes it unsigned.
    signed: bool = true,
    target_key: []const u8 = update.hostTargetKey(),
    manifest_override: ?[]const u8 = null,
    /// Edit the manifest after it was signed (a mirror rewriting its notes).
    tamper: bool = false,
    // NOT `undefined`: a few tests (the no-`update`-block ones, and any
    // `offline`/other-field set on `world.fetcher` before the first `run()`)
    // read this before `run()` ever assigns it a real value. `undefined` read
    // as zero often enough on Windows to hide it; Zig's 0xAA debug fill on
    // Linux CI turned `.calls` into 12297829382473034410 instead of 0, and
    // `run()`'s own `.offline = self.fetcher.offline` carry-forward read
    // uninitialised memory on every test's first call, occasionally reading
    // "true" and failing every fetch with `FetchFailed` (Outcome.available
    // never happened). Every field here is overwritten by `run()` anyway;
    // these are just real, valid values to read before that.
    fetcher: FakeFetcher = .{ .manifest_url = "", .manifest_body = "", .artefact_url = "", .artefact_body = "" },
    manifest_body: ?[]u8 = null,
    artefact_url: []u8 = &.{},
    bundle_artefact: ?[]u8 = null,
    /// The launcher's name when the game is one file. A path of a test that
    /// begins with `.update/` is then one in the game's own place in there.
    one_file: []const u8 = "",
    /// Names of files `makeBundleArtefact` puts at the top of the folder too, beside the launcher.
    beside_launcher: []const []const u8 = &.{},

    const manifest_url = "https://example.test/mygame/latest.json";

    fn init(installed: []const u8, published: []const u8) !World {
        var sandbox = try Sandbox.init();
        errdefer sandbox.deinit();
        const dir = try sandbox.sub("install");
        errdefer allocator.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const key = sign.generate(io);
        var world = World{
            .sandbox = sandbox,
            .dir = dir,
            .key = key,
            .public = sign.publicText(key),
            .publisher = key,
            .installed_version = installed,
            .published_version = published,
            .artefact_url = try std.fmt.allocPrint(allocator, "https://example.test/mygame/game-{s}{s}", .{ published, update.single_file_extension }),
        };
        try world.write(&.{exe_name}, old_executable);
        return world;
    }

    fn exeDir(self: *const World) []const u8 {
        return self.dir;
    }

    fn home(self: *const World) update.Home {
        return .{ .exe_dir = self.dir, .one_file = self.one_file };
    }

    /// Put a game of one file there, whose project is called `project`.
    fn packOneFile(self: *const World, name: []const u8, project: []const u8) !void {
        const source = try self.sandbox.sub(project);
        defer allocator.free(source);
        try writeUnder(source, &.{launch.file_name}, "{\"zigame_launch\":1}");
        const project_json = try std.fmt.allocPrint(allocator, "{{\"name\":\"{s}\"}}", .{project});
        defer allocator.free(project_json);
        try writeUnder(source, &.{ "game", "project.json" }, project_json);
        try writeUnder(source, &.{"launcher"}, old_executable);
        const host = try std.fs.path.join(allocator, &.{ source, "launcher" });
        defer allocator.free(host);
        const out_path = try self.join(&.{name});
        defer allocator.free(out_path);
        _ = try single_file.pack(.{
            .allocator = allocator,
            .io = io,
            .host = host,
            .bundle_root = source,
            .launch_file = launch.file_name,
            .game_dir = "game",
            .out_path = out_path,
        });
    }

    /// The launch file a bundle built with `--update` would carry.
    fn config(self: *const World) launch.Config {
        return .{
            .zigame_launch = launch.format_version,
            .version = self.installed_version,
            .update = .{
                .url = manifest_url,
                .public_key = &self.public,
            },
        };
    }

    /// Publish the manifest, then run one whole check-and-stage.
    fn run(self: *World) update.Outcome {
        const body = self.manifest_override orelse self.publish() catch @panic("manifest");
        self.fetcher = .{
            .manifest_url = manifest_url,
            .manifest_body = body,
            .artefact_url = self.artefact_url,
            .artefact_body = self.served orelse self.artefact,
            .offline = self.fetcher.offline,
            .during = self.fetcher.during,
        };
        var launch_config = self.config();
        return update.runForLaunch(allocator, io, self.fetcher.fetcher(), self.home(), &launch_config);
    }

    /// Serve the manifest and the artefact on the fake network.
    fn serve(self: *World) void {
        const body = self.manifest_override orelse self.publish() catch @panic("manifest");
        self.fetcher = .{
            .manifest_url = manifest_url,
            .manifest_body = body,
            .artefact_url = self.artefact_url,
            .artefact_body = self.served orelse self.artefact,
            .offline = self.fetcher.offline,
        };
    }

    /// One whole check-and-stage through `update.run` with this key — the
    /// call `commands.zig`'s launched-game worker used to make.
    fn runDirect(self: *World, public_key: ?[]const u8) update.Outcome {
        self.serve();
        return update.run(.{
            .allocator = allocator,
            .io = io,
            .fetcher = self.fetcher.fetcher(),
            .home = self.home(),
            .url = manifest_url,
            .public_key = public_key,
            .current_version = self.installed_version,
        });
    }

    /// One whole check-and-stage the way a launched game's thread runs it.
    fn runBackground(self: *World) !update.Outcome {
        self.serve();
        const launch_config = self.config();
        var check = (try update.LaunchCheck.init(allocator, self.home(), &launch_config)) orelse return error.NothingToCheck;
        defer check.deinit(allocator);
        return check.run(allocator, io, self.fetcher.fetcher());
    }

    fn publish(self: *World) ![]const u8 {
        const digest = hexDigestOf(self.artefact);
        const body = try update.renderManifest(allocator, .{
            .version = self.published_version,
            .notes = "the published notes",
            .target_key = self.target_key,
            .url = self.artefact_url,
            .size = self.declared_size orelse self.artefact.len,
            .sha256 = &digest,
            .key = if (self.signed) self.publisher else null,
        });
        if (self.manifest_body) |old| allocator.free(old);
        self.manifest_body = body;
        if (self.tamper) {
            const edited = try std.mem.replaceOwned(u8, allocator, body, "the published notes", "a mirror's own notes");
            allocator.free(body);
            self.manifest_body = edited;
            return edited;
        }
        return body;
    }

    /// Replace the published artefact with a real `.tar.gz` of a folder bundle.
    fn makeBundleArtefact(self: *World) !void {
        const source = try self.sandbox.sub("published");
        defer allocator.free(source);
        try writeUnder(source, &.{exe_name}, new_executable);
        const launch_json = try launch.render(allocator, .{
            .title = "My Game",
            .version = self.published_version,
            .update = self.config().update,
        });
        defer allocator.free(launch_json);
        try writeUnder(source, &.{launch.file_name}, launch_json);
        try writeUnder(source, &.{ "game", "project.json" }, "{\"name\":\"new\"}");
        for (self.beside_launcher) |name| try writeUnder(source, &.{name}, "neither the launcher nor the launch file");

        const tarball = try self.sandbox.sub("published.tar.gz");
        defer allocator.free(tarball);
        _ = try targz.write(allocator, io, source, tarball, .{ .prefix = "My Game", .executable_name = exe_name });
        self.bundle_artefact = try std.Io.Dir.cwd().readFileAlloc(io, tarball, allocator, .limited(1 << 22));
        self.artefact = self.bundle_artefact.?;
        allocator.free(self.artefact_url);
        self.artefact_url = try std.fmt.allocPrint(allocator, "https://example.test/mygame/game-{s}.tar.gz", .{self.published_version});
    }

    /// The staged artefact's absolute path. Caller frees.
    fn stagedPath(self: *const World) ![]u8 {
        return self.join(&.{ update.dir_name, self.published_version, update.Kind.single_file.stagedName() });
    }

    fn join(self: *const World, parts: []const []const u8) ![]u8 {
        var joined: std.ArrayList([]const u8) = .empty;
        defer joined.deinit(allocator);
        try joined.append(allocator, self.dir);
        for (parts, 0..) |part, index| {
            try joined.append(allocator, part);
            if (index == 0 and std.mem.eql(u8, part, update.dir_name)) try joined.append(allocator, self.one_file);
        }
        return std.fs.path.join(allocator, joined.items);
    }

    fn has(self: *const World, parts: []const []const u8) bool {
        const path = self.join(parts) catch return false;
        defer allocator.free(path);
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }

    fn move(self: *const World, from: []const []const u8, to: []const []const u8) !void {
        const source = try self.join(from);
        defer allocator.free(source);
        const destination = try self.join(to);
        defer allocator.free(destination);
        try std.Io.Dir.cwd().rename(source, std.Io.Dir.cwd(), destination, io);
    }

    /// File contents, kept alive until the world is torn down (so a test can
    /// compare without juggling frees).
    fn read(self: *World, parts: []const []const u8) ![]const u8 {
        const path = try self.join(parts);
        defer allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 22));
        try self.sandbox.keep(bytes);
        return bytes;
    }

    fn write(self: *const World, parts: []const []const u8, contents: []const u8) !void {
        const path = try self.join(parts);
        defer allocator.free(path);
        try writeUnder(path, &.{}, contents);
    }

    fn deinit(self: *World) void {
        if (self.manifest_body) |body| allocator.free(body);
        if (self.bundle_artefact) |body| allocator.free(body);
        allocator.free(self.artefact_url);
        allocator.free(self.dir);
        self.sandbox.deinit();
    }
};

/// A fresh temp directory plus its absolute path, and a list of buffers to free
/// when it goes away.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,
    kept: std.ArrayList([]u8),

    fn init() !Sandbox {
        var sandbox: Sandbox = .{
            .tmp = std.testing.tmpDir(.{}),
            .buffer = undefined,
            .len = 0,
            .kept = .empty,
        };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), relative });
    }

    fn keep(self: *Sandbox, bytes: []u8) !void {
        try self.kept.append(allocator, bytes);
    }

    fn deinit(self: *Sandbox) void {
        for (self.kept.items) |bytes| allocator.free(bytes);
        self.kept.deinit(allocator);
        self.tmp.cleanup();
    }
};

fn writeUnder(root: []const u8, parts: []const []const u8, contents: []const u8) !void {
    var joined: std.ArrayList([]const u8) = .empty;
    defer joined.deinit(allocator);
    try joined.append(allocator, root);
    try joined.appendSlice(allocator, parts);
    const path = try std.fs.path.join(allocator, joined.items);
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
}
