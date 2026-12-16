//! The fighting kit's ops (docs/FIGHTING.md): `fighter_frames`, a moveset's
//! frame data as the file says it and as the simulation plays it — the check
//! behind "make her crouching heavy two frames faster".
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const log = @import("../util/log.zig").scoped(.fighting);
const frame_data = @import("../fighting/frame_data.zig");
const training = @import("../fighting/training.zig");
const system = @import("../fighting/system.zig");
const asset_path = @import("../assets/asset_path.zig");

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;

/// **`fighter_frames`**: read `request.path`, parse it, and for each move (or
/// the one named) report its frame data from the file and measured by
/// `training.measure`. Everything in the result is allocated with `allocator`.
pub fn frames(session: *Session, allocator: Allocator, request: api.FighterFramesRequest) api.Error!api.FighterFramesResult {
    if (request.path.len == 0 or asset_path.escapesProject(request.path)) {
        log.err("fighter_frames: \"{s}\" is not a project-relative moveset", .{request.path});
        return error.NotFound;
    }
    const bytes = session.project.readFile(allocator, request.path, system.max_moveset_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {
            log.err("fighter_frames: {s} does not exist", .{request.path});
            return error.NotFound;
        },
        else => {
            log.err("fighter_frames: cannot read {s} ({s})", .{ request.path, @errorName(err) });
            return error.IoFailed;
        },
    };
    defer allocator.free(bytes);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var diagnostic: frame_data.Diagnostic = .{};
    const set = frame_data.parse(arena_state.allocator(), bytes, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMoveset => {
            log.err("{s}: {s}{s}{s}", .{ request.path, diagnostic.pathText(), if (diagnostic.path_len > 0) ": " else "", diagnostic.messageText() });
            return error.InvalidJson;
        },
    };
    return report(allocator, &set, request.move);
}

/// The frame data of `set`'s moves (or the one named `only`), measured.
pub fn report(allocator: Allocator, set: *const frame_data.Moveset, only: []const u8) api.Error!api.FighterFramesResult {
    var moves: std.ArrayList(api.MoveFrames) = .empty;
    defer moves.deinit(allocator);
    // Registered after the `defer`, so on an error it runs FIRST, while the
    // list still holds the names it frees.
    errdefer freeMoves(allocator, moves.items);
    for (set.moves, 0..) |move, index| {
        if (only.len > 0 and !std.mem.eql(u8, only, move.name)) continue;
        const measured = training.measure(set, @intCast(index));
        const name = try allocator.dupe(u8, move.name);
        errdefer allocator.free(name);
        const command = try allocator.dupe(u8, move.notation);
        errdefer allocator.free(command);
        try moves.append(allocator, .{
            .name = name,
            .command = command,
            .level = @tagName(move.level),
            .startup = move.startup(),
            .active = move.active(),
            .recovery = move.recovery(),
            .total = move.total,
            .on_hit = move.advantage(false),
            .on_block = move.advantage(true),
            .damage = move.hit.damage,
            .guard = @tagName(move.hit.guard),
            .measured_startup = measured.startup,
            .measured_active = measured.active,
            .measured_recovery = measured.recovery,
            .measured_total = measured.total,
            .agrees = agrees(move, measured),
        });
    }
    if (only.len > 0 and moves.items.len == 0) {
        log.err("fighter_frames: no move named \"{s}\" in {s}", .{ only, set.name });
        return error.NotFound;
    }
    const name = try allocator.dupe(u8, set.name);
    errdefer allocator.free(name);
    return .{ .name = name, .moves = try moves.toOwnedSlice(allocator) };
}

/// A move agrees when the measurement matches the file. An air move's
/// recovery depends on where the jump lands it, so only its startup and
/// active frames are compared.
fn agrees(move: frame_data.Move, measured: training.Measured) bool {
    if (move.startup() != measured.startup or move.active() != measured.active) return false;
    const air_only = move.from.airborne and !move.from.standing and !move.from.crouching;
    if (air_only) return true;
    return move.recovery() == measured.recovery and move.total == measured.total;
}

/// Free what `frames` returned.
pub fn free(allocator: Allocator, result: api.FighterFramesResult) void {
    allocator.free(result.name);
    freeMoves(allocator, result.moves);
    allocator.free(result.moves);
}

fn freeMoves(allocator: Allocator, moves: []const api.MoveFrames) void {
    for (moves) |move| {
        allocator.free(move.name);
        allocator.free(move.command);
    }
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// `fighter_frames` (docs/FIGHTING.md): a moveset's frame data, from the
/// file and measured by playing each move. Free with `freeFighterFrames`.
pub fn opFighterFrames(ctx: *anyopaque, allocator: Allocator, request: api.FighterFramesRequest) api.Error!api.FighterFramesResult {
    return frames(from(ctx), allocator, request);
}

/// Free what `fighter_frames` returned.
pub fn freeFighterFrames(allocator: Allocator, result: api.FighterFramesResult) void {
    free(allocator, result);
}
