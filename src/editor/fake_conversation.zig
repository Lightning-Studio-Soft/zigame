//! The scripted conversation the Phase 1 shell shows: one entry per chat message
//! kind plus an assistant reply that streams in character by
//! character over about three seconds, the Phase 1 gate demo. Phase 3 replaces this
//! with the agent host's real stream; the model and the pane stay.
const std = @import("std");
const ds = @import("dvui_ds");
const conversation = @import("conversation.zig");

const Conversation = conversation.Conversation;

/// Duration of the scripted stream.
pub const stream_seconds: f32 = 3.0;
/// Duration of the canned reply to a composer submit.
pub const reply_seconds: f32 = 1.6;

/// Size of the generated screenshot image.
pub const screenshot_width: usize = 192;
pub const screenshot_height: usize = 108;

const user_prompt = "make the ball red and bounce on the floor";

const set_component_details =
    \\entity: Ball
    \\component: MeshRenderer
    \\albedo: [0.9, 0.15, 0.1]  (was [0.8, 0.8, 0.8])
;

const edit_details =
    \\scripts/ball.lua
    \\@@ -8,3 +8,12 @@
    \\+ ball.restitution = 0.8
    \\+ function on_update(dt)
    \\+   ball.velocity.y = ball.velocity.y - 9.8 * dt
    \\+ end
;

const check_running_summary = "zigame check · building the project…";
const check_done_summary = "zigame check · build ok, 3 tests, 0 scene errors";

const first_reply = "The ball is red and the floor has a collider now. Let me check the bounce and run the project checks before I call it done.";

const questions = [_]conversation.Question{
    .{
        .header = "Rest",
        .question = "What should the ball do once it stops bouncing?",
        .options = &.{
            .{ .label = "Stay where it lands", .description = "Physics keeps simulating; nothing else happens." },
            .{ .label = "Respawn at the start", .description = "Teleport back to (0, 3, 0) after a short pause." },
            .{ .label = "Fade out", .description = "Shrink and destroy the entity." },
        },
    },
};

/// The scripted script failure: what the Lua runtime records when a coin's
/// `on_update` indexes a nil, built through the real `appendScriptError` path so
/// the demo card is shaped exactly like a live one.
const demo_script_error: conversation.ScriptError = .{
    .entity = 0,
    .path = "scripts/coin.lua",
    .phase = .update,
    .message = "scripts/coin.lua:12: attempt to index a nil value (local 'nothing')",
    .line = 12,
    .traceback =
    \\stack traceback:
    \\  [C]: in metamethod 'index'
    \\  scripts/coin.lua:12: in function 'on_update'
    \\  [C]: in function 'xpcall'
    ,
};

/// The failures the collapsed row stands for once a script fails on many
/// entities at once (the sixth onward in one play session).
const demo_grouped_errors = [_]conversation.ScriptError{
    .{ .entity = 0, .path = "scripts/spawner.lua", .phase = .start, .message = "scripts/spawner.lua:3: attempt to call a nil value (global 'spwn')", .line = 3, .traceback = "" },
    .{ .entity = 0, .path = "scripts/hud.lua", .phase = .timer, .message = "scripts/hud.lua:21: bad argument #1 to 'after' (number expected)", .line = 21, .traceback = "" },
};

const plan_body =
    \\1. Give the floor a `Collider` and the ball a `RigidBody`.
    \\2. Set `restitution = 0.8` on the ball.
    \\3. Screenshot the first bounce and compare the contact height.
    \\
    \\Touches `scenes/main.json` and `scripts/ball.lua`.
;

const streamed_reply = "Done. The ball is **red** (`albedo = 0.9, 0.15, 0.1`) and it bounces: the floor got a `Collider`, the ball a `RigidBody` with `restitution = 0.8`, so every bounce keeps about 80 % of its height and it settles after six bounces. I took a screenshot to confirm the colour and the contact point — see above. Say *make it heavier* to stop it sooner, or ask for a soft shadow under it.";

const canned_reply = "I can't act on that yet: the agent host arrives in Phase 3. Until then this pane plays a scripted conversation, and what you typed is in the list as a user message so the layout and scrolling get exercised.";

/// Drives the script: populates the conversation, streams one message at a time.
pub const Script = struct {
    /// Entry index of the message currently streaming.
    streaming: ?usize = null,
    /// Code points per second for the current stream.
    rate: f32 = 0,
    /// Fractional code points owed to the stream.
    accumulator: f32 = 0,
    /// RGBA pixels behind the screenshot card (owned).
    screenshot_pixels: []u8 = &.{},
    /// The "running" tool card that completes when the scripted stream ends.
    check_tool_index: ?usize = null,
    /// Append the closing checkpoint once the scripted stream ends.
    epilogue_pending: bool = false,

    /// Append every entry kind and start the scripted stream.
    pub fn populate(self: *Script, allocator: std.mem.Allocator, convo: *Conversation) !void {
        self.screenshot_pixels = try allocator.alloc(u8, screenshot_width * screenshot_height * 4);
        paintScreenshot(self.screenshot_pixels, screenshot_width, screenshot_height);

        try convo.appendUser(user_prompt);
        try convo.append(.{ .tool = .{
            .name = "set_component",
            .summary = "Ball · MeshRenderer.albedo → red",
            .status = .ok,
            .details = set_component_details,
        } });
        try convo.append(.{ .tool = .{
            .name = "edit",
            .summary = "scripts/ball.lua · +12 −3",
            .status = .ok,
            .details = edit_details,
        } });
        try convo.append(.{ .tool = .{
            .name = "screenshot",
            .summary = "preview · 1280×720 · 41 ms",
            .status = .ok,
        } });
        try convo.append(.{ .screenshot = .{
            .caption = "preview after the change",
            .image = ds.Source.pixels(self.screenshot_pixels, screenshot_width, screenshot_height),
        } });
        try convo.appendAssistant(first_reply);
        try convo.append(.{ .approval = .{
            .title = "Run a shell command?",
            .about = "$ zig build test   — outside the safe allowlist",
        } });
        self.check_tool_index = convo.count();
        try convo.append(.{ .tool = .{
            .name = "check",
            .summary = check_running_summary,
            .status = .running,
        } });
        try convo.append(.{ .question = .{ .questions = &questions, .words = try convo.wordBuffers(questions.len) } });
        try convo.append(.{ .plan = .{ .title = "Bouncing red ball", .body = plan_body } });
        try convo.appendScriptError(demo_script_error, "Coin");
        // The compact row many failures collapse into: the feed's own grouping,
        // primed past `max_error_cards` so one poll produces the row alone.
        var feed: conversation.ScriptErrorFeed = .{ .cards = conversation.max_error_cards };
        try feed.poll(convo, &demo_grouped_errors, null);
        try convo.append(.{ .checkpoint = .{ .label = "Turn 7 · 2 files changed" } });
        try convo.appendSystem("session resumed · claude · 14 tools");

        const index = try convo.appendAssistantStreaming(streamed_reply);
        self.epilogue_pending = true;
        self.start(convo, index, stream_seconds);
    }

    /// Free the generated image. The conversation must not be drawn afterwards.
    pub fn deinit(self: *Script, allocator: std.mem.Allocator) void {
        allocator.free(self.screenshot_pixels);
        self.screenshot_pixels = &.{};
    }

    /// Reveal the streaming message at its rate.
    pub fn update(self: *Script, convo: *Conversation, dt: f32) !void {
        const index = self.streaming orelse return;
        const assistant = convo.assistantAt(index) orelse {
            self.streaming = null;
            return;
        };
        self.accumulator += dt * self.rate;
        while (self.accumulator >= 1.0) : (self.accumulator -= 1.0) {
            if (!assistant.revealOne()) break;
        }
        if (assistant.streaming) return;
        self.streaming = null;
        self.accumulator = 0;
        if (self.epilogue_pending) {
            self.epilogue_pending = false;
            try self.epilogue(convo);
        }
    }

    /// Answer a composer submit with a canned streamed reply.
    pub fn reply(self: *Script, convo: *Conversation) !void {
        if (self.streaming) |index| {
            if (convo.assistantAt(index)) |assistant| assistant.revealAll();
            self.streaming = null;
        }
        const index = try convo.appendAssistantStreaming(canned_reply);
        self.start(convo, index, reply_seconds);
    }

    /// True while a message is still arriving.
    pub fn isStreaming(self: *const Script) bool {
        return self.streaming != null;
    }

    fn start(self: *Script, convo: *Conversation, index: usize, seconds: f32) void {
        const assistant = convo.assistantAt(index) orelse return;
        const code_points: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(assistant.text) catch assistant.text.len);
        self.streaming = index;
        self.rate = code_points / seconds;
        self.accumulator = 0;
    }

    fn epilogue(self: *Script, convo: *Conversation) !void {
        if (self.check_tool_index) |index| {
            switch (convo.entries.items[index]) {
                .tool => |*tool| {
                    tool.status = .ok;
                    tool.summary = check_done_summary;
                },
                else => {},
            }
        }
        try convo.append(.{ .checkpoint = .{ .label = "Turn 8 · 1 file changed" } });
    }
};

/// A tiny synthetic "preview": dark ground, a red ball, its shadow.
fn paintScreenshot(pixels: []u8, width: usize, height: usize) void {
    for (0..height) |row| {
        const fy: f32 = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(height));
        for (0..width) |col| {
            const fx: f32 = @as(f32, @floatFromInt(col)) / @as(f32, @floatFromInt(width));
            var red: f32 = 0.07 + fy * 0.05;
            var green: f32 = 0.08 + fy * 0.05;
            var blue: f32 = 0.11 + fy * 0.07;
            if (fy > 0.66) {
                red = 0.16;
                green = 0.17;
                blue = 0.20;
            }
            const dx = (fx - 0.5) * 1.78;
            const dy = fy - 0.48;
            const dist = @sqrt(dx * dx + dy * dy);
            if (dist < 0.19) {
                const shade = 1.0 - dist / 0.19 * 0.55;
                red = 0.9 * shade;
                green = 0.15 * shade;
                blue = 0.1 * shade;
            } else if (fy > 0.66 and @abs(dx) < 0.22 and @abs(fy - 0.7) < 0.03) {
                red *= 0.6;
                green *= 0.6;
                blue *= 0.6;
            }
            const base = (row * width + col) * 4;
            pixels[base] = @intFromFloat(@min(255.0, red * 255.0));
            pixels[base + 1] = @intFromFloat(@min(255.0, green * 255.0));
            pixels[base + 2] = @intFromFloat(@min(255.0, blue * 255.0));
            pixels[base + 3] = 255;
        }
    }
}
