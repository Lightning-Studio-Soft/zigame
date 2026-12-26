//! **The sounds a tick let go of, for as long as that tick can be taken back**
//! (docs/AUDIO.md → "Where audio runs in a frame").
//!
//! A tick of a rollback match runs on a guess of what the others press. What
//! it started is taken up or stopped when it runs again (`rerun.zig`). This is
//! the other half: a sound that was there before it, which it stopped, whose
//! entity or component went, or which gave way to another clip. Such a sound
//! goes on where nobody hears it and nothing counts it, so a match that goes
//! back puts it where it would be now, to the sample. Once its tick can't be
//! taken back any more it is released, as it is at once outside a match.
const std = @import("std");
const ma = @import("miniaudio");
const engine_mod = @import("engine.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;

const AudioEngine = engine_mod.AudioEngine;
const SoundRecord = engine_mod.SoundRecord;
const Track = engine_mod.Track;

/// Most sounds kept at once: one more, and the oldest is gone for good.
pub const most: usize = 128;

/// The tick of a sound that no tick has let go of.
const never: u64 = std.math.maxInt(u64);

pub const What = union(enum) {
    one_shot: engine_mod.OneShot,
    source: struct { entity: Entity, record: SoundRecord },
    track: struct { entity: Entity, track: Track },

    /// The tick it began in; null for before the match, and for a sound with a
    /// handle, whose handle says it.
    fn born(self: *const What) ?u64 {
        return switch (self.*) {
            .one_shot => null,
            .source => |*source| source.record.born,
            .track => |*track| track.track.born,
        };
    }

    fn silence(self: *What) void {
        switch (self.*) {
            .one_shot => |*shot| shot.setQuiet(true),
            .source => |*source| source.record.setQuiet(true),
            .track => |*track| track.track.setQuiet(true),
        }
    }
};

pub const Kept = struct {
    /// The tick that let go of it.
    gone: u64,
    /// It began in a tick that runs again, which may ask for it again; until
    /// then it is heard as it was.
    waits: bool = false,
    what: What,
};

/// Whether something that happened in `moment` (null: before the match) had not
/// yet when `tick` began.
fn since(moment: ?u64, tick: u64) bool {
    return (moment orelse return false) >= tick;
}

/// A sound is over: at once, or, when a tick that can be taken back says so,
/// silent at once and released later.
pub fn letGo(self: *AudioEngine, what: What) void {
    const tick = self.tickNow() orelse return release(self, what);
    if (what == .one_shot and what.one_shot.goesByItself()) return release(self, what);
    if (self.kept.items.len >= most) {
        const oldest = for (self.kept.items, 0..) |*item, index| {
            if (!item.waits) break index;
        } else return release(self, what);
        release(self, self.kept.orderedRemove(oldest).what);
    }
    self.kept.ensureUnusedCapacity(self.allocator, 1) catch return release(self, what);
    var silent = what;
    silent.silence();
    self.kept.appendAssumeCapacity(.{ .gone = tick, .what = silent });
}

fn release(self: *AudioEngine, what: What) void {
    switch (what) {
        .one_shot => |shot| self.releaseSound(shot.sound, null, null),
        .source => |source| self.releaseSound(source.record.sound, source.record.decoder, source.record.filter),
        .track => |track| self.releaseSound(track.track.sound, track.track.decoder, null),
    }
}

/// The match went back to before `tick`: what was there then is there again, and
/// what began since waits to be asked for. Nobody hears of it before every tick
/// has run again (`AudioEngine.caughtUp`), so one that rightly stops stays silent.
pub fn goBack(self: *AudioEngine, tick: u64) void {
    takeDown(self, tick);
    var index: usize = 0;
    while (index < self.kept.items.len) {
        const item = &self.kept.items[index];
        if (item.waits or item.gone < tick) {
            index += 1;
        } else if (since(item.what.born(), tick)) {
            item.waits = true;
            index += 1;
        } else putBack(self, self.kept.orderedRemove(index).what, tick);
    }
}

/// Take what is there now out of its list: every sound of an entity that began
/// since, and every track, whose place `putBack` finds. One there is no memory
/// for stays, and the entity's next sync looks at it.
fn takeDown(self: *AudioEngine, tick: u64) void {
    var began: std.ArrayList(Entity) = .empty;
    defer began.deinit(self.allocator);
    var records = self.sounds.iterator();
    while (records.next()) |entry| {
        if (since(entry.value_ptr.born, tick)) began.append(self.allocator, entry.key_ptr.*) catch break;
    }
    self.kept.ensureUnusedCapacity(self.allocator, began.items.len + 2 * self.music.count()) catch return;
    for (began.items) |entity| {
        const record = self.sounds.fetchRemove(entity).?.value;
        self.kept.appendAssumeCapacity(.{ .gone = never, .waits = true, .what = .{ .source = .{ .entity = entity, .record = record } } });
    }
    var players = self.music.iterator();
    while (players.next()) |entry| {
        const record = entry.value_ptr;
        for ([_]*?Track{ &record.previous, &record.active }) |place| {
            const track = place.* orelse continue;
            place.* = null;
            self.kept.appendAssumeCapacity(.{ .gone = never, .what = .{ .track = .{ .entity = entry.key_ptr.*, .track = track } } });
        }
    }
}

/// Where it was when `tick` began.
fn putBack(self: *AudioEngine, what: What, tick: u64) void {
    switch (what) {
        .one_shot => |shot| {
            self.one_shots.ensureUnusedCapacity(self.allocator, 1) catch return release(self, what);
            // The oldest is the first to go when there are too many.
            const place = for (self.one_shots.items, 0..) |item, index| {
                if (item.id > shot.id) break index;
            } else self.one_shots.items.len;
            self.one_shots.insertAssumeCapacity(place, shot);
        },
        .source => |source| {
            const place = self.sounds.getOrPut(self.allocator, source.entity) catch return release(self, what);
            if (place.found_existing) return release(self, what);
            place.value_ptr.* = source.record;
            // It has moved since; how fast is for the next two places to say.
            place.value_ptr.has_last = false;
        },
        .track => |kept| {
            var track = kept.track;
            const place = self.music.getOrPut(self.allocator, kept.entity) catch return release(self, what);
            if (!place.found_existing) place.value_ptr.* = .{};
            if (since(track.moved, tick)) track.is_previous = false;
            if (since(track.let_go_in, tick)) track.let_go = false;
            const slot = if (track.is_previous) &place.value_ptr.previous else &place.value_ptr.active;
            if (slot.* != null) return release(self, what);
            slot.* = track;
        },
    }
}

/// The sound of `entity` that waits, if it is the one `signature` and the play
/// switch ask for: it is the entity's again, and goes on.
pub fn claimSource(self: *AudioEngine, entity: Entity, signature: *const engine_mod.ClipSignature, plays: bool) void {
    const index = lastWaiting(self, .{ .source = .{ .entity = entity, .signature = signature, .plays = plays } }) orelse return;
    const place = self.sounds.getOrPut(self.allocator, entity) catch return;
    if (place.found_existing) return;
    var record = self.kept.orderedRemove(index).what.source.record;
    record.born = self.rerun.tick;
    record.has_last = false;
    record.seen = true;
    place.value_ptr.* = record;
}

/// The track `name` of `entity` that waits.
pub fn claimTrack(self: *AudioEngine, entity: Entity, name: []const u8, bus: u8) ?Track {
    const index = lastWaiting(self, .{ .track = .{ .entity = entity, .name = name, .bus = bus } }) orelse return null;
    var track = self.kept.orderedRemove(index).what.track.track;
    track.born = self.rerun.tick;
    track.is_previous = false;
    track.let_go = false;
    return track;
}

const Wanted = union(enum) {
    source: struct { entity: Entity, signature: *const engine_mod.ClipSignature, plays: bool },
    track: struct { entity: Entity, name: []const u8, bus: u8 },
};

/// An id is handed out again, so an entity can have had several: the last.
fn lastWaiting(self: *AudioEngine, wanted: Wanted) ?usize {
    var index = self.kept.items.len;
    while (index > 0) {
        index -= 1;
        const item = &self.kept.items[index];
        if (!item.waits) continue;
        switch (wanted) {
            .source => |ask| {
                if (item.what != .source) continue;
                const source = &item.what.source;
                if (source.entity == ask.entity and source.record.applied.play_on_start == ask.plays and std.meta.eql(source.record.signature, ask.signature.*)) return index;
            },
            .track => |ask| {
                if (item.what != .track) continue;
                const track = &item.what.track;
                if (track.entity == ask.entity and track.track.bus == ask.bus and track.track.is(ask.name)) return index;
            },
        }
    }
    return null;
}

/// Every tick has run again: what still waits did not happen. The next tick may
/// be long in coming (the match waits for the others), so it goes now.
pub fn endWaiting(self: *AudioEngine) void {
    var index: usize = 0;
    while (index < self.kept.items.len) {
        if (self.kept.items[index].waits) release(self, self.kept.orderedRemove(index).what) else index += 1;
    }
}

/// Release what no tick of the last ones can bring back. A track that ended in silence
/// is noted: this is the tick that finds it so.
pub fn expire(self: *AudioEngine) void {
    const ticks = self.rerun.ticks();
    if (ticks.len == 0) return;
    const oldest = ticks[0].tick;
    var index: usize = 0;
    while (index < self.kept.items.len) {
        const item = &self.kept.items[index];
        if (item.what == .track) item.what.track.track.noteEnd(self.rerun.tick);
        if (item.gone < oldest) release(self, self.kept.orderedRemove(index).what) else index += 1;
    }
}

/// Nothing is taken back any more.
pub fn releaseAll(self: *AudioEngine) void {
    for (self.kept.items) |*item| release(self, item.what);
    self.kept.clearRetainingCapacity();
}

/// The match is over: what plays was there before whatever comes next.
pub fn endMatch(self: *AudioEngine) void {
    releaseAll(self);
    var records = self.sounds.valueIterator();
    while (records.next()) |record| record.born = null;
    var players = self.music.valueIterator();
    while (players.next()) |record| {
        for ([_]*?Track{ &record.previous, &record.active }) |place| {
            const track = if (place.*) |*track| track else continue;
            track.born = null;
            track.moved = null;
            track.let_go_in = null;
            track.ended = null;
        }
    }
}

/// The world's numbers moved (`AudioEngine.shiftOrigin`).
pub fn shiftOrigin(self: *AudioEngine, offset: [3]f32) void {
    for (self.kept.items) |*item| switch (item.what) {
        .one_shot => |*shot| shot.shift(offset),
        // They get their place from the world when they are back.
        .source, .track => {},
    };
    for (self.rerun.ticks()) |one| {
        const desk = self.rerun.desk(one.tick);
        for (desk.sounds[0..desk.count]) |*setting| {
            if (setting.place) |*place| for (place, offset) |*axis, by| {
                axis.* += by;
            };
        }
    }
}
