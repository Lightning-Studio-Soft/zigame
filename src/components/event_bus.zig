//! **The event bus** — what a behaviour component says happened, and what a
//! reaction row reacts to (docs/ARCHITECTURE.md → the tick order).
//!
//! An event is a fixed struct with inline buffers: emitting one never
//! allocates, never fails and never reorders anything, which is what lets a
//! `Trigger` emit from inside its own tick and a reaction emit from inside the
//! drain. Two queues:
//!
//! - `queue` is what this frame's behaviours emitted; `run` drains it in
//!   emission order, so the order is entity id then row order and two runs of
//!   the same game agree on it;
//! - `next` is what the drain itself emitted (an `emit_event` reaction, a
//!   script's `zigame.emit`), delivered at the START of the next frame. That is
//!   the same rule the Lua bus follows, and it is what makes a reaction that
//!   emits the event it reacts to cost one frame per hop instead of hanging.
//!
//! The engine's own trace (`harness/events.zig`) and the Lua bus both watch the
//! drain through `Watch`, so `zigame events`, `t.events{}` and `zigame.on` see
//! exactly the events the reactions saw.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const letters = @import("../util/letters.zig");

pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;

/// Longest custom event or variable name an event carries, in bytes.
pub const max_name_len: usize = 31;

/// What an event keeps of `name`: a longer one ends with a whole letter. Who looks for an event
/// by its name compares with this.
pub fn kept(name: []const u8) []const u8 {
    return letters.whole(name, max_name_len);
}

/// What happened. The names are the strings a `Reactions` row's `on` column
/// holds, the strings `zigame.on` subscribes to, and the strings the trace
/// shows — one vocabulary, spelled once.
pub const Kind = enum(u8) {
    /// Something entered a `Trigger`'s volume.
    enter = 0,
    /// Something left it.
    exit = 1,
    /// Something is still inside it (every frame).
    stay = 2,
    /// A hit landed: a `Hitbox` (or a `Projectile`) applied `Damage` to this
    /// entity's `Health`. `other` is what hit it, `number` the amount.
    hit = 3,
    /// A `Timer` reached its interval.
    timer = 4,
    /// A `Lifetime` ran out, or something else died.
    death = 5,
    /// A `Collectible` was picked up.
    collect = 6,
    /// A game variable changed (`event.name` is the variable).
    variable = 7,
    /// Anything a script or a reaction named itself (`event.name`).
    custom = 8,
    /// A `Mover` reached a waypoint (`number` is which one).
    arrived = 9,
    /// A `Mover` finished its path and started over, or turned round.
    loop = 10,
    /// A `Spawner` made something (`other` is the new entity).
    spawned = 11,
    /// A `Shooter` let one go (`other` is the projectile).
    fire = 12,
    /// A `SpriteAnimator` reached the last frame of its clip.
    clip_end = 13,
    /// A `Button` was pressed - by the mouse, by `ui_accept` or by the
    /// gamepad's south button (docs/UI.md).
    click = 14,
    /// The focus landed on a `Button` (the keyboard walk, the gamepad walk, or
    /// the pointer moving over it).
    focus = 15,
    /// A row of a `List` became a chosen one, or is one no more.
    select = 16,
    /// A chosen row was pressed again, or a row pressed twice: use it.
    activate = 17,
    /// What stands in a `TextField` is other than it was: a letter was typed,
    /// something pasted or taken away. Not when a script sets it.
    change = 18,
    /// Enter in a `TextField` whose text is as its pattern says.
    submit = 19,
    /// A link in a rich `Text` was pressed (`event.name` is what it stands for).
    link = 20,
    /// A line of a `ContextMenu` was taken (`event.name` is its value).
    menu = 21,
    /// What an `ask` row asked was answered with yes, or with no (`event.name` is the
    /// question's name). About whoever carries that row.
    yes = 22,
    no = 23,
    /// Something was put into this `DropSlot` (`event.name` is what it is called).
    drop = 24,
    /// This `Draggable` was taken into the hand.
    drag = 25,
    /// The rule of this `DropSlot` said no to what was let go on it.
    refuse = 26,
    /// This `Draggable` was let go where nothing takes it.
    discard = 27,

    /// The name used in reaction rows, in `zigame.on` and in the trace.
    pub fn eventName(self: Kind) []const u8 {
        return @tagName(self);
    }

    /// What a script listens for when this happens on a screen (`zigame.on("ui_click", …)`);
    /// null for what only the rows of a screen hear.
    pub fn screenEventName(self: Kind) ?[]const u8 {
        return switch (self) {
            .click => "ui_click",
            .focus => "ui_focus",
            .select => "ui_select",
            .activate => "ui_activate",
            .change => "ui_change",
            .submit => "ui_submit",
            .link => "ui_link",
            .menu => "ui_menu",
            .yes => "ui_yes",
            .no => "ui_no",
            .drop => "ui_drop",
            .drag => "ui_drag",
            .refuse => "ui_refuse",
            .discard => "ui_discard",
            else => null,
        };
    }

    /// Whether what a widget stands in hears it too, from the nearest to the screen: the
    /// words a link is in have no rows, and a menu or a question may have more answers
    /// than one table has rows.
    pub fn isHeardAround(self: Kind) bool {
        return switch (self) {
            .link, .menu, .yes, .no, .drop, .drag, .refuse, .discard => true,
            else => false,
        };
    }

    /// The kind a name spells, or null.
    pub fn parse(text: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, text);
    }
};

/// One thing that happened.
pub const Event = struct {
    kind: Kind = .custom,
    /// The custom event's name, or the variable's name. Empty otherwise.
    name_buffer: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    /// The entity the event is about: the trigger, the timer, the collectible.
    /// A reaction row on THIS entity is the one that runs.
    source: Entity = null_entity,
    /// The other party: who entered the trigger, who picked the coin up.
    other: Entity = null_entity,
    /// One number: the variable's new value, the collectible's amount.
    number: f64 = 0,
    /// The row of a `List` it happened to or in, by its identity in the list's
    /// table; 0 outside one.
    row: u32 = 0,
    /// True when a script emitted it (`zigame.emit`), so the forwarder does not
    /// hand it back to Lua a second time.
    from_script: bool = false,
    /// What this machine's player did to something of the host's, shown before
    /// the host has said anything (`ops/action_handlers.zig`), and what the
    /// rows made of it. A script hears of it when it asked to:
    /// `zigame.on(name, fn, { predicted = true })`.
    predicted: bool = false,
    /// True of a `variable` event whose write came from outside the behaviours (a
    /// script's `zigame.vars`, the `set_variable` op): see `noteWritten`.
    written: bool = false,
    /// Its rows ran already, in the action that said it (`reactions.answerSaid`):
    /// this frame's drain only tells of it.
    answered: bool = false,

    /// The custom event or variable name ("" when the kind carries none).
    pub fn name(self: *const Event) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    /// Set the name, as much of it as an event keeps (`kept`).
    pub fn setName(self: *Event, text: []const u8) void {
        const whole = kept(text);
        @memcpy(self.name_buffer[0..whole.len], whole);
        @memset(self.name_buffer[whole.len..], 0);
        self.name_len = @intCast(whole.len);
    }

    /// The name a listener matches on: the custom name when there is one, else
    /// the kind's own name (`"timer"`, `"collect"`).
    pub fn topic(self: *const Event) []const u8 {
        if (self.name_len != 0) return self.name();
        return self.kind.eventName();
    }
};

/// Most events one frame may carry. Past this the newest are dropped with one
/// log line: a runaway emitter must not grow the queue without bound.
pub const max_events_per_frame: usize = 512;

/// The queue behaviours emit into and reactions drain.
pub const Bus = struct {
    allocator: std.mem.Allocator,
    /// Emitted this frame, drained this frame.
    queue: std.ArrayList(Event) = .empty,
    /// Emitted DURING the drain, delivered at the start of the next frame.
    next: std.ArrayList(Event) = .empty,
    /// Events dropped because the frame's queue was full.
    dropped: u32 = 0,
    /// Whether what is emitted now is `Event.predicted`.
    predicting: bool = false,
    /// While an action's handler runs, how long `next` was before it: what the
    /// handler writes is no part of what was written before (`noteWritten`), so
    /// that it can be taken back alone.
    action_from: usize = 0,
    /// Whether `noteWritten` is heard, and a script's `zigame.on("variable")`:
    /// `hear_script_variables` in `project/behaviour.zig`, set as a run begins.
    hears_written: bool = true,
    /// Whether `dawn` and `dusk` are told (`environment/daylight.zig`):
    /// `day_events` in `project/behaviour.zig`, set as a run begins.
    tells_day: bool = true,

    pub fn init(allocator: std.mem.Allocator) Bus {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Bus) void {
        self.queue.deinit(self.allocator);
        self.next.deinit(self.allocator);
    }

    /// Queue an event for THIS frame's drain.
    pub fn emit(self: *Bus, event: Event) void {
        if (self.queue.items.len >= max_events_per_frame) {
            self.dropped += 1;
            return;
        }
        self.queue.append(self.allocator, self.marked(event)) catch {
            self.dropped += 1;
        };
    }

    fn marked(self: *const Bus, event: Event) Event {
        var out = event;
        out.predicted = event.predicted or self.predicting;
        return out;
    }

    /// Queue an event for the NEXT frame (what a reaction or a script emits).
    pub fn emitNextFrame(self: *Bus, event: Event) void {
        if (self.next.items.len >= max_events_per_frame) {
            self.dropped += 1;
            return;
        }
        self.next.append(self.allocator, self.marked(event)) catch {
            self.dropped += 1;
        };
    }

    /// **A script or an op wrote the variable `name`.** Both run outside the behaviour
    /// phase, when this frame's queue was drained already, so what `emit` puts there is
    /// thrown away by the next `beginFrame`: the change waits for the next frame's drain
    /// instead. However often a frame writes it, it is one event with the last value, so
    /// a loop of writes leaves room for what else happened.
    pub fn noteWritten(self: *Bus, name: []const u8, source: Entity, number: f64) void {
        if (!self.hears_written) return;
        var event = self.marked(.{ .kind = .variable, .source = source, .number = number, .written = true });
        event.setName(name);
        var index = self.next.items.len;
        while (index > self.action_from) {
            index -= 1;
            const queued = &self.next.items[index];
            if (!queued.written or !std.mem.eql(u8, queued.name(), event.name())) continue;
            // An action's was answered in it, and a guess is not the host's word.
            if (queued.answered or queued.predicted != event.predicted) break;
            queued.* = event;
            return;
        }
        self.emitNextFrame(event);
    }

    /// Move what was emitted during the last drain into this frame's queue.
    /// Called once at the start of the behaviour phase.
    pub fn beginFrame(self: *Bus) void {
        self.queue.clearRetainingCapacity();
        std.mem.swap(std.ArrayList(Event), &self.queue, &self.next);
        self.next.clearRetainingCapacity();
    }

    /// What waits for the next frame's drain: a rollback's capture keeps a copy, since a
    /// frame it goes back to must hear what the frame before it said.
    pub fn waiting(self: *const Bus) []const Event {
        return self.next.items;
    }

    /// Drop everything, then let `events` wait for the next frame's drain.
    pub fn restoreWaiting(self: *Bus, saved: []const Event) error{OutOfMemory}!void {
        self.clear();
        try self.next.appendSlice(self.allocator, saved);
    }

    /// Everything queued for this frame.
    pub fn events(self: *const Bus) []const Event {
        return self.queue.items;
    }

    /// Drop everything (Stop, a scene load).
    pub fn clear(self: *Bus) void {
        self.queue.clearRetainingCapacity();
        self.next.clearRetainingCapacity();
        self.dropped = 0;
    }

    /// A convenience for the components: emit `kind` about `source`.
    pub fn emitAbout(self: *Bus, kind: Kind, source: Entity, other: Entity, number: f64) void {
        self.emit(.{ .kind = kind, .source = source, .other = other, .number = number });
    }

    /// A convenience for named events (`custom`, `variable`).
    pub fn emitNamed(self: *Bus, kind: Kind, name: []const u8, source: Entity, number: f64) void {
        var event = Event{ .kind = kind, .source = source, .number = number };
        event.setName(name);
        self.emit(event);
    }
};

/// The host's window onto the drain: every event the reactions saw, in the
/// order they saw it. The Session points this at its event trace and at the Lua
/// bus, so nothing else in the engine has to know either exists.
pub const Watch = struct {
    ctx: *anyopaque,
    /// Runs on the owner thread inside the drain: it must not fail.
    call: *const fn (ctx: *anyopaque, event: *const Event) void,
};

test {
    _ = @import("event_bus_tests.zig");
}
