//! **`how_to`: ask the engine how to do something, get it in a few lines**.
//!
//! agents should "use less token and be faster and more
//! accurate … know better our engines available code and features". In the
//! Lamplighter run 38 % of every character the tools gave back was an agent
//! learning the engine: 206 reads and searches of the guides and 12 schema
//! calls. One question now answers with ranked hits: the component and the
//! fields that matter, the Lua function with its signature, the tool, the
//! recipe, a real use from a shipped game, and the lines of the doc that say
//! more.
//!
//! `sources.zig` reads what the engine knows from its own tables, `search.zig`
//! ranks it, `games.zig` finds the example, `answer.zig` writes the text. Pure:
//! no I/O, no network, no model; the op (`ops/how_to_ops.zig`) brings the
//! project's own files.
const std = @import("std");

pub const words = @import("words.zig");
pub const entry = @import("entry.zig");
pub const sources = @import("sources.zig");
pub const search = @import("search.zig");
pub const games = @import("games.zig");
pub const answer = @import("answer.zig");

pub const Entry = entry.Entry;
pub const Kind = entry.Kind;
pub const Request = answer.Request;

/// Everything the engine knows, indexed. One a session: built at the first
/// question (the docs are 1.9 MB), kept until the session closes.
pub const Engine = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    index: search.Index,
    blocks: []const entry.Block,

    pub fn create(gpa: std.mem.Allocator) error{OutOfMemory}!*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .arena = .init(gpa), .index = undefined, .blocks = undefined };
        errdefer self.arena.deinit();
        const lists = try sources.engine(self.arena.allocator());
        self.index = try .build(self.arena.allocator(), lists.entries.items);
        self.blocks = lists.blocks.items;
        return self;
    }

    pub fn destroy(self: *Engine) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

test {
    _ = words;
    _ = sources;
    _ = search;
    _ = games;
    _ = answer;
    _ = @import("project_entries.zig");
    _ = @import("knowhow_tests.zig");
    _ = @import("knowhow_lua_tests.zig");
}
