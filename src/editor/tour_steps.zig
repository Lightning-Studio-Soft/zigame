//! **What the tour says and where it points**, as rows of data. How it moves,
//! draws and answers keys is `tour.zig`'s.
//!
//! A step is about a feature of the list (`project/features.zig`): it opens the
//! feature's real sheet or settings page, points at a real control there, says
//! one or two short sentences and may offer one thing. Nothing starts by itself:
//! an offer puts words into the chat box or leaves the person on the page.
//!
//! ## A new step, in a minute
//!
//! 1. Add a row to the chapter it belongs to: the feature's `key`, a `title` of
//!    a few words and a `text` of one or two short sentences. It opens what the
//!    feature opens and points at the control that place is known by.
//! 2. When the control is somewhere else, say where with `at`. One that is pressed
//!    says in `tour_points_tests.zig` what pressing it does.
//! 3. `tools/zig build test:engine -Dtest-filter=tour`: every step is drawn in two
//!    window sizes at 1.0 and 1.75, and one whose control is not on screen, or is
//!    under its own bubble, fails by its name.
//!
//! The same steps are what "Show me" of a feature shows, and "Show me around" on a
//! page of the list: those about it (`About`). A feature with no step of its own
//! still has a "Show me": its name, how it is done, and the control `controls`
//! gives it (the chat box when there is none).
const std = @import("std");
const ds = @import("dvui_ds");
const features = @import("../project/features.zig");
const host_look = @import("host_look.zig");
const chat_pane = @import("chat_pane.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const help_menu = @import("help_menu.zig");
const preview_pane = @import("preview_pane.zig");
const publish_sheet = @import("publish_sheet.zig");
const title_bar = @import("title_bar.zig");
const Side = @import("tour_place.zig").Side;
const Tool = preview_pane.Tool;

/// What a bubble points at.
pub const Target = union(enum) {
    /// The control its place is known by: a setting's row, a sheet's first or
    /// main control (`feature_door.control`).
    place,
    /// The picture the game is drawn in.
    picture,
    /// A chip of the tool bar; in a window too narrow for it, the `⋯` it is
    /// behind, and the bubble says so.
    tool: Tool,
    /// A control by its tag: the first of these that is on screen.
    control: []const []const u8,
    /// Nothing in this window.
    nowhere,

    /// Where one talks to the agent, or what stands there while none runs.
    const chat_box: Target = .{ .control = &.{ chat_pane.composer_tag, chat_pane.agent_row_tag } };
};

/// Beside the chat box, over the game: the agent's answer and what it asks come
/// right above the box.
const beside_chat: []const Side = &.{ .right, .above };

/// The one thing a step may offer besides going on.
pub const Offer = union(enum) {
    none,
    /// The feature's own sentence into the chat box, never sent.
    ask,
    /// Stay on the page the step opened, ready to connect: the words of the
    /// button. Once it is connected the step offers `ask` instead.
    connect: []const u8,
};

/// A line of the list under a step's text: an icon and a few words.
pub const Line = struct {
    icon: []const u8,
    text: []const u8,
};

/// Where the filled button goes.
pub const Onward = enum {
    /// To the next step, or to the end.
    next,
    /// To the sheet "What zigame can do".
    features,
};

/// One bubble.
pub const Step = struct {
    /// The feature it is about, by its key.
    feature: []const u8,
    title: []const u8,
    text: []const u8,
    /// Said instead of `text` while no agent is on this computer yet, while the one
    /// there is has to be signed in to, and while it does not run.
    no_agent: []const u8 = "",
    signed_out: []const u8 = "",
    stopped: []const u8 = "",
    at: Target = .place,
    /// What opens for it; null opens what the feature opens.
    door: ?features.Door = null,
    /// The sides to try first; the others are tried after them.
    sides: []const Side = &.{},
    offer: Offer = .none,
    /// It says to type: the caret waits in the chat box as it comes up.
    typing: bool = false,
    lines: []const Line = &.{},
    onward: Onward = .next,

    pub fn about(self: Step) *const features.Feature {
        return find(self.feature) orelse &features.all[0];
    }

    /// What it says to somebody whose agent still needs `need`.
    pub fn words(self: Step, need: chat_pane.AgentNeed) []const u8 {
        const instead = switch (need) {
            .nothing => "",
            .install => self.no_agent,
            .sign_in => self.signed_out,
            .restart => self.stopped,
        };
        return if (instead.len > 0) instead else self.text;
    }

    /// The place it opens. A `/` command is never run for a person, so a
    /// feature that has only a command opens nothing.
    pub fn place(self: Step) features.Door {
        const door = self.door orelse self.about().opens;
        return if (door == .command) .none else door;
    }
};

/// A walk of three to six steps.
pub const Chapter = struct {
    /// What `/tour` calls it.
    key: []const u8,
    title: []const u8,
    steps: []const Step,
};

/// The feature called `key`, with the key names of the system the editor is
/// drawn for (`host_look`).
pub fn find(key: []const u8) ?*const features.Feature {
    for (list()) |*feature| {
        if (std.mem.eql(u8, feature.key, key)) return feature;
    }
    return null;
}

/// The list, with the key names of the system the editor is drawn for.
pub fn list() []const features.Feature {
    return if (host_look.system == .macos) features.all else features.documented;
}

/// The first launch: the window, in under a minute.
pub fn basics() []const Step {
    return if (host_look.system == .macos) &basics_mac else &basics_others;
}

const basics_mac = basicSteps("Cmd");
const basics_others = basicSteps("Ctrl");

/// **The first launch's walk**: the first tour without its first bubble. It comes once
/// the person has said what they want and got it (`Tour.wait`), so it begins with the
/// thing they asked for, and the caret waits in the chat box for what they say of it.
pub fn firstLaunch() []const Step {
    return if (host_look.system == .macos) &first_mac else &first_others;
}

const first_mac = withoutTheFirst(basics_mac);
const first_others = withoutTheFirst(basics_others);

fn withoutTheFirst(comptime steps: [6]Step) [5]Step {
    var rest = steps[1..].*;
    rest[0].typing = true;
    return rest;
}

fn basicSteps(comptime mod: []const u8) [6]Step {
    return .{
        .{
            .feature = "describe",
            .title = "Say what you want",
            .text = "Type it here, like \"make the ball bounce\", and press Enter. The agent changes the game while you watch.",
            .no_agent = "You say it here, like \"make the ball bounce\". First it needs an agent: the card in the chat gets you one.",
            .signed_out = "You say it here, like \"make the ball bounce\". First sign in to your agent, on the card in the chat.",
            .stopped = "You say it here, like \"make the ball bounce\". First start your agent again: press Restart agent.",
            .at = .chat_box,
            .sides = beside_chat,
            .typing = true,
        },
        .{
            .feature = "place",
            .title = "Click a thing, then talk about it",
            .text = "The agent knows what you selected: say \"make this one bigger\". Or drag its handles yourself.",
            .no_agent = "Click it, then drag its handles to move, turn or grow it. For finished games to try that on, start zigame again and press Examples.",
            .at = .picture,
            .sides = &.{ .inside, .left },
        },
        .{
            .feature = "play",
            .title = "Press Play",
            .text = "The game runs right here, and Stop puts everything back. " ++ mod ++ "+P starts it from anywhere.",
            .door = .none,
            .at = .{ .tool = .play },
        },
        .{
            .feature = "undo",
            .title = "Everything can be undone",
            .text = "Undo takes back the last step, the agent's or yours. The clock beside it has them all, with a picture each.",
            .at = .{ .control = &.{chat_pane.checkpoint_strip_tag} },
        },
        .{
            .feature = "agent",
            .title = "Your agent and its model",
            .text = "Claude Code, Codex or Antigravity CLI, on your own account. Click here to change the model or how hard it thinks.",
            .no_agent = "Claude Code, Codex or Antigravity CLI, on your own account. Install one on the card in the chat, then choose its model here.",
            .door = .none,
            .at = .{ .control = &.{ chat_model_picker.caption_tag, chat_pane.model_pill_tag } },
        },
        .{
            .feature = "answers",
            .title = "That was the window",
            .text = "zigame can do much more, all of it behind this button:",
            .door = .none,
            .at = .{ .control = &.{help_menu.button_tag} },
            .sides = &.{.above},
            .onward = .features,
            .lines = &.{
                .{ .icon = ds.icons.box, .text = "Models made for your game, in Blender" },
                .{ .icon = ds.icons.image, .text = "Models from your pictures" },
                .{ .icon = ds.icons.music, .text = "Sounds and music it makes itself" },
                .{ .icon = ds.icons.bot, .text = "Several agents at once" },
                .{ .icon = ds.icons.globe, .text = "Matches over the internet" },
                .{ .icon = ds.icons.package, .text = "A game people can download" },
            },
        },
    };
}

/// The chapters, in the order the sheet offers them. Each step is one row.
pub const chapters = [_]Chapter{
    .{ .key = "making", .title = "Making things", .steps = &.{
        .{
            .feature = "blender",
            .title = "Models, made in Blender",
            .text = "The agent builds, colours and animates them for your game. Blender is free: set it up here, once.",
            .offer = .ask,
        },
        .{
            .feature = "tripo",
            .title = "Models from your pictures",
            .text = "Tripo turns a photo or a drawing into a 3D model. It runs on your own account, which costs credits.",
            .offer = .{ .connect = "Connect Tripo" },
        },
        .{
            .feature = "kits",
            .title = "Free kits, and your own files",
            .text = "Drop a model, a picture or a sound on the game. Or ask for a free kit: each download waits for your yes.",
            .door = .{ .sheet = "assets" },
            .offer = .ask,
        },
        .{
            .feature = "sounds",
            .title = "Sounds and music",
            .text = "zigame makes them itself. Pick a sound or a mood, and press Play to hear it.",
            .offer = .ask,
        },
        .{
            .feature = "art_style",
            .title = "One art style for the whole game",
            .text = "Click one and everything wears it. Undo takes it off again.",
        },
    } },
    .{ .key = "playing", .title = "Playing and testing", .steps = &.{
        .{
            .feature = "play",
            .title = "Slow it down, or step through it",
            .text = "While the game runs: slow motion, one frame at a time, or a start from where you are looking.",
            .door = .none,
            .at = .{ .tool = .speed },
        },
        .{
            .feature = "record",
            .title = "A video of your game",
            .text = "Press it and your game starts from the beginning, recorded; press it again to stop. You get a video with the sound.",
            .at = .{ .tool = .record },
        },
        .{
            .feature = "tests",
            .title = "Let the agent play it",
            .text = "It presses the keys, looks at the pictures and fixes what goes wrong.",
            .at = .chat_box,
            .sides = beside_chat,
            .offer = .ask,
        },
        .{
            .feature = "controls",
            .title = "Keys and controllers",
            .text = "Every action of the game and what is pressed for it. Click a key to change it.",
            .offer = .ask,
        },
        .{
            .feature = "online",
            .title = "Matches over the network",
            .text = "Up to 8 players, over the internet or at home. The agent makes the game ready for it.",
            .at = .chat_box,
            .sides = beside_chat,
            .offer = .ask,
        },
    } },
    .{ .key = "agent", .title = "Working with the agent", .steps = &.{
        .{
            .feature = "attach",
            .title = "Show it what you mean",
            .text = "Give it a picture, a sound or any file. @ and a name points at a thing in the game.",
            .at = .{ .control = &.{chat_pane.attach_tag} },
            .sides = &.{.above},
        },
        .{
            .feature = "lanes",
            .title = "Several agents at once",
            .text = "Ask Claude Code for several things together: each helper works on its own copy, and you keep what you like.",
            .at = .chat_box,
            .sides = beside_chat,
            .offer = .ask,
        },
        .{
            .feature = "permissions",
            .title = "What it may do unasked",
            .text = "What needs your yes asks first. What you always allow is listed here, and you can take it back.",
        },
        .{
            .feature = "history",
            .title = "Back to any step",
            .text = "Every change is kept with a picture. Click one to go back; what you leave is kept as well.",
            .at = .{ .control = &.{chat_pane.history_button_tag} },
        },
        .{
            .feature = "answers",
            .title = "Ask it about zigame",
            .text = "How something is done, or whether it can be done. /help and a few words answer without the agent.",
            .at = .chat_box,
            .sides = beside_chat,
            .offer = .ask,
        },
    } },
    .{ .key = "sharing", .title = "Sharing the game", .steps = &.{
        .{
            .feature = "publish",
            .title = "A game people can download",
            .text = "Tick the systems and press Build: Windows, Linux and Mac. Send the files, or upload them.",
        },
        .{
            .feature = "web",
            .title = "Or one they open in a browser",
            .text = "Tick Web: the same game as a page, for itch.io or a site of your own.",
            .at = .{ .control = &.{publish_sheet.web_target_tag} },
        },
        .{
            .feature = "signing",
            .title = "Signed with your name",
            .text = "Windows and Macs warn about a game nobody signed. With a certificate, paid by the year, your name is on it: choose yours here.",
        },
    } },
};

/// Steps that no chapter has room for: the page of the list they are about shows
/// them, and their own "Show me".
const more_steps = [_]Step{
    .{
        .feature = "levels",
        .title = "Levels, one after the other",
        .text = "Every scene of the game is on this list. Open one, make a new one, or choose the one the game starts with.",
        .offer = .ask,
    },
    .{
        .feature = "screens",
        .title = "Menus and health bars",
        .text = "Open a screen here, click a part of it and drag it. The agent makes new ones.",
        .offer = .ask,
    },
};

/// Where a feature's control is, for the ones whose place says nothing (or that
/// have no place) and that no chapter shows: what their "Show me" points at, and
/// what opens for it when that is not what the feature opens.
const controls = [_]struct { feature: []const u8, at: Target, door: ?features.Door = null }{
    // Chosen on the first screen, before a project is open.
    .{ .feature = "templates", .at = .nowhere },
    .{ .feature = "itch", .at = .{ .control = &.{publish_sheet.itch_field_tag} }, .door = .{ .sheet = "publish" } },
    .{ .feature = "behaviours", .at = .{ .tool = .inspect } },
    .{ .feature = "copies", .at = .{ .tool = .inspect } },
    .{ .feature = "materials", .at = .{ .tool = .inspect } },
    .{ .feature = "particles", .at = .{ .tool = .inspect } },
    .{ .feature = "pictures", .at = .{ .tool = .screenshot } },
    .{ .feature = "faults", .at = .{ .tool = .debug } },
    // The button under the message box, which only an agent that is there has.
    .{ .feature = "plan_first", .at = .{ .control = &.{ chat_pane.model_pill_tag, chat_model_picker.caption_tag } } },
};

/// The most steps a "Show me" has.
const max_shown = 3;

/// How many steps show `feature`: its own, or one made from its row.
pub fn countFor(feature: *const features.Feature) usize {
    return std.math.clamp((About{ .feature = feature.key }).count(), 1, max_shown);
}

/// The `index`th step that shows `feature`.
pub fn stepFor(feature: *const features.Feature, index: usize) Step {
    const step = (About{ .feature = feature.key }).at(index) orelse return madeFrom(feature);
    return step.*;
}

/// How many steps show the page of the list that `area` is; none for zigame
/// itself, whose tour is the first one.
pub fn countOf(area: features.Area) usize {
    return (About{ .area = area }).count();
}

/// **The steps about one thing of the list**, in the order of `Walk`: the first
/// tour's come first, so a person hears of Play before slow motion.
const About = union(enum) {
    feature: []const u8,
    area: features.Area,

    fn has(self: About, step: *const Step) bool {
        // The first tour's goodbye shows nothing.
        if (step.onward == .features) return false;
        return switch (self) {
            .feature => |key| std.mem.eql(u8, step.feature, key),
            .area => |area| step.about().area == area,
        };
    }

    fn count(self: About) usize {
        var found: usize = 0;
        var walk: Walk = .{};
        while (walk.next()) |step| found += @intFromBool(self.has(step));
        return found;
    }

    fn at(self: About, index: usize) ?*const Step {
        var passed: usize = 0;
        var walk: Walk = .{};
        while (walk.next()) |step| {
            if (!self.has(step)) continue;
            if (passed == index) return step;
            passed += 1;
        }
        return null;
    }
};

/// A step from the row alone: its name, how it is done, and its own sentence to
/// try.
fn madeFrom(feature: *const features.Feature) Step {
    var step: Step = .{
        .feature = feature.key,
        .title = feature.name,
        .text = feature.how,
        .offer = .ask,
    };
    for (controls) |row| {
        if (!std.mem.eql(u8, row.feature, feature.key)) continue;
        step.at = row.at;
        step.door = row.door;
        return step;
    }
    step.at = if (step.place() == .none) .chat_box else .place;
    return step;
}

/// Every step that is written here: the first tour's, the chapters', and the rest.
pub const Walk = struct {
    part: usize = 0,
    index: usize = 0,

    pub fn next(self: *Walk) ?*const Step {
        while (self.part < chapters.len + 2) {
            const steps = if (self.part == 0) basics() else if (self.part <= chapters.len) chapters[self.part - 1].steps else &more_steps;
            if (self.index < steps.len) {
                self.index += 1;
                return &steps[self.index - 1];
            }
            self.part += 1;
            self.index = 0;
        }
        return null;
    }
};

/// What somebody asked the tour for.
pub const Request = union(enum) {
    /// The window.
    basics,
    /// The same without its first step, when it comes by itself (`firstLaunch`).
    first_launch,
    chapter: *const Chapter,
    /// "Show me around" on a page of the list.
    area: features.Area,
    /// "Show me" on one feature.
    feature: *const features.Feature,

    /// What the words after `/tour` mean: nothing is the basics, else a
    /// chapter's or a feature's key. Null for a word that is neither.
    pub fn parse(words: []const u8) ?Request {
        const word = std.mem.trim(u8, words, " \t");
        if (word.len == 0) return .basics;
        for (&chapters) |*chapter| {
            if (std.ascii.eqlIgnoreCase(word, chapter.key)) return .{ .chapter = chapter };
        }
        return if (find(word)) |feature| .{ .feature = feature } else null;
    }

    pub fn count(self: Request) usize {
        return switch (self) {
            .basics => basics().len,
            .first_launch => firstLaunch().len,
            .chapter => |chapter| chapter.steps.len,
            .area => |area| countOf(area),
            .feature => |feature| countFor(feature),
        };
    }

    pub fn step(self: Request, index: usize) Step {
        return switch (self) {
            .basics => basics()[index],
            .first_launch => firstLaunch()[index],
            .chapter => |chapter| chapter.steps[index],
            .area => |area| (About{ .area = area }).at(index).?.*,
            .feature => |feature| stepFor(feature, index),
        };
    }

    /// What the bubble's caption calls it, or empty for the first tour.
    pub fn title(self: Request) []const u8 {
        return switch (self) {
            .basics, .first_launch => "",
            .chapter => |chapter| chapter.title,
            .area => |area| area.title(),
            .feature => |feature| feature.area.title(),
        };
    }
};
