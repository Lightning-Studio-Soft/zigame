//! The guide's block, its stamp and the merge that keeps a person's text
//! (`agent_files.zig`; docs/PROJECT_FORMAT.md → "The agent guide"). Pure: no
//! file is touched here — `agent_guide_tests.zig` drives the same rules
//! through `Project.writeAgentFiles` and `zigame check`.
const std = @import("std");
const agent_files = @import("agent_files.zig");
const manifest_mod = @import("manifest.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn block(name: []const u8) ![]u8 {
    const manifest = manifest_mod.Manifest{ .name = name };
    return agent_files.renderGuide(allocator, &manifest);
}

test "the block opens with the stamp this engine's descriptions hash to and closes with the end marker" {
    const digest = try agent_files.descriptionsDigest(allocator);
    const text = try block("Stamped");
    defer allocator.free(text);
    try expect(std.mem.startsWith(u8, text, agent_files.begin_prefix ++ "engine=" ++ agent_files.engine_version ++ " digest="));
    try expect(std.mem.endsWith(u8, text, agent_files.end_marker ++ "\n"));
    var hex: [16]u8 = undefined;
    try expect(std.mem.indexOf(u8, text[0..std.mem.indexOfScalar(u8, text, '\n').?], agent_files.digestHex(&hex, digest)) != null);
    try expect(std.mem.indexOf(u8, text, "# Stamped — a zigame project") != null);

    const found = agent_files.locate(text);
    try expectEqual(agent_files.Located.Kind.stamped, found.kind);
    try expectEqual(@as(usize, 0), found.start);
    try expectEqual(text.len, found.end);
    try expectEqualStrings(agent_files.engine_version, found.engine);
    try expectEqual(@as(?u64, digest), found.digest);
    try expectEqual(agent_files.GuideState.fresh, agent_files.inspect(text, digest).state);
}

test "the digest is the engine's, not the project's: a name does not change it (no port reaches the guide: agent_guide_tests)" {
    const first = try agent_files.descriptionsDigest(allocator);
    const second = try agent_files.descriptionsDigest(allocator);
    try expectEqual(first, second);
    const one = try block("One");
    defer allocator.free(one);
    const other = try block("Another name entirely");
    defer allocator.free(other);
    try expectEqual(agent_files.locate(one).digest, agent_files.locate(other).digest);
    try expect(!std.mem.eql(u8, one, other));
}

test "inspect tells fresh, stale, legacy, a person's own file and no file apart" {
    const digest: u64 = 0x1234_5678_9abc_def0;
    const fresh = "<!-- zigame:guide engine=" ++ agent_files.engine_version ++ " digest=123456789abcdef0 | x -->\nbody\n<!-- /zigame:guide -->\n";
    try expectEqual(agent_files.GuideState.fresh, agent_files.inspect(fresh, digest).state);

    const other_digest = "<!-- zigame:guide engine=" ++ agent_files.engine_version ++ " digest=00000000000000ff | x -->\nbody\n<!-- /zigame:guide -->\n";
    const stale_digest = agent_files.inspect(other_digest, digest);
    try expectEqual(agent_files.GuideState.stale, stale_digest.state);
    try expectEqual(@as(?u64, 0xff), stale_digest.digest);

    const other_engine = "notes\n<!-- zigame:guide engine=0.0.1 digest=123456789abcdef0 | x -->\nbody\n<!-- /zigame:guide -->\n";
    const stale_engine = agent_files.inspect(other_engine, digest);
    try expectEqual(agent_files.GuideState.stale, stale_engine.state);
    try expectEqualStrings("0.0.1", stale_engine.engine);
    try expectEqual(@as(u32, 2), stale_engine.line);

    const unreadable = "<!-- zigame:guide engine=" ++ agent_files.engine_version ++ " digest=zz | x -->\n<!-- /zigame:guide -->\n";
    try expectEqual(agent_files.GuideState.stale, agent_files.inspect(unreadable, digest).state);

    const legacy = "# Old — a zigame project\n\n" ++ agent_files.legacy_marker ++ "\n\nold\n";
    const old = agent_files.inspect(legacy, digest);
    try expectEqual(agent_files.GuideState.legacy, old.state);
    try expectEqual(@as(u32, 3), old.line);

    try expectEqual(agent_files.GuideState.no_block, agent_files.inspect("# My own notes\n", digest).state);
    try expectEqual(agent_files.GuideState.missing, agent_files.inspect(null, digest).state);
}

test "an opening marker counts only at the start of a line, and a closing one may be missing" {
    // Quoted in a person's prose, the marker is text, not a block.
    const quoted = "we keep `<!-- zigame:guide engine=0.1.0` out of our notes\n";
    try expectEqual(agent_files.Located.Kind.none, agent_files.locate(quoted).kind);

    // No closing line: the block runs to the end of the file.
    const open = "top\n<!-- zigame:guide engine=0.1.0 digest=0000000000000001 -->\nold body\nmore\n";
    const found = agent_files.locate(open);
    try expectEqual(agent_files.Located.Kind.stamped, found.kind);
    try expectEqual(@as(usize, 4), found.start);
    try expectEqual(open.len, found.end);
    try expectEqual(@as(?u64, 1), found.digest);
}

test "merging keeps every byte a person wrote above and below the block" {
    const digest = try agent_files.descriptionsDigest(allocator);
    const text = try block("Merge");
    defer allocator.free(text);
    const above = "# Ours\n\nKeep the jump short.\n\n";
    const below = "\n## Also ours\n\nThe boss is in scenes/boss.json.\n";
    const old_block = "<!-- zigame:guide engine=0.0.1 digest=0000000000000000 | x -->\nold guide\n<!-- /zigame:guide -->\n";
    const existing = above ++ old_block ++ below;

    const merged = try agent_files.mergeGuide(allocator, existing, text, digest);
    defer allocator.free(merged.bytes);
    try expectEqual(agent_files.GuideState.stale, merged.before);
    try expectEqual(above.len + below.len, merged.kept);
    const expected = try std.mem.concat(allocator, u8, &.{ above, text, below });
    defer allocator.free(expected);
    try expectEqualStrings(expected, merged.bytes);

    // Merging again changes nothing: regeneration is idempotent.
    const again = try agent_files.mergeGuide(allocator, merged.bytes, text, digest);
    defer allocator.free(again.bytes);
    try expectEqual(agent_files.GuideState.fresh, again.before);
    try expectEqualStrings(merged.bytes, again.bytes);
}

test "merging replaces a pre-stamp guide whole, puts the block over a person's own file, and writes a new one" {
    const digest = try agent_files.descriptionsDigest(allocator);
    const text = try block("Merge");
    defer allocator.free(text);

    const legacy = "# Merge — a zigame project\n\n" ++ agent_files.legacy_marker ++ "\n\nthe old generated guide\n";
    const replaced = try agent_files.mergeGuide(allocator, legacy, text, digest);
    defer allocator.free(replaced.bytes);
    try expectEqual(agent_files.GuideState.legacy, replaced.before);
    try expectEqual(@as(usize, 0), replaced.kept);
    try expectEqualStrings(text, replaced.bytes);

    const own = "# Team notes\n\nBritish spelling.\n";
    const topped = try agent_files.mergeGuide(allocator, own, text, digest);
    defer allocator.free(topped.bytes);
    try expectEqual(agent_files.GuideState.no_block, topped.before);
    try expectEqual(own.len, topped.kept);
    try expect(std.mem.startsWith(u8, topped.bytes, text));
    try expect(std.mem.endsWith(u8, topped.bytes, "\n" ++ own));

    const fresh = try agent_files.mergeGuide(allocator, null, text, digest);
    defer allocator.free(fresh.bytes);
    try expectEqual(agent_files.GuideState.missing, fresh.before);
    try expectEqualStrings(text, fresh.bytes);
}

test "the stale warning names what is wrong and the fix, and says nothing for a current guide" {
    const digest: u64 = 0xabc;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try agent_files.writeStaleWarning(&out.writer, "AGENTS.md", .{ .state = .stale, .engine = "0.0.9", .digest = 0x1 }, ".claude/CLAUDE.md", digest);
    const stale = out.written();
    try expect(std.mem.indexOf(u8, stale, "engine 0.0.9 (digest 0000000000000001)") != null);
    try expect(std.mem.indexOf(u8, stale, "this engine is " ++ agent_files.engine_version ++ " (digest 0000000000000abc)") != null);
    try expect(std.mem.indexOf(u8, stale, ".claude/CLAUDE.md is out of date too") != null);
    try expect(std.mem.indexOf(u8, stale, "`zigame agent-files <dir>`") != null);
    try expect(std.mem.indexOf(u8, stale, "`write_agent_files`") != null);
    try expect(std.mem.indexOf(u8, stale, "outside the zigame:guide markers in AGENTS.md is kept") != null);

    out.clearRetainingCapacity();
    try agent_files.writeStaleWarning(&out.writer, "AGENTS.md", .{ .state = .fresh }, null, digest);
    try expectEqual(@as(usize, 0), out.written().len);
    try agent_files.writeStaleWarning(&out.writer, "AGENTS.md", .{ .state = .missing }, null, digest);
    try expectEqual(@as(usize, 0), out.written().len);
}
