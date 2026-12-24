//! **Stories: scenes that play on a time line, talk and quests**
//! (docs/STORY.md). The pure half: file formats, and what a file says at a
//! moment. The components that play them are `components/timeline.zig` and its
//! neighbours; `ops/story_ops.zig` runs them, once a tick.
const std = @import("std");

pub const story_json = @import("story_json.zig");
pub const condition = @import("condition.zig");
pub const deed = @import("deed.zig");
pub const story_cache = @import("story_cache.zig");
pub const talk_file = @import("talk_file.zig");
pub const facts = @import("facts.zig");
pub const film_falls = @import("film_falls.zig");
pub const film_lens = @import("film_lens.zig");
pub const film_stage = @import("film_stage.zig");
pub const by_name = @import("by_name.zig");
pub const talk_control = @import("talk_control.zig");
pub const talk_runner = @import("talk_runner.zig");
pub const quest_file = @import("quest_file.zig");
pub const quest_name = @import("quest_name.zig");
pub const quest_control = @import("quest_control.zig");
pub const quest_runner = @import("quest_runner.zig");
pub const ease = @import("ease.zig");
pub const sway = @import("sway.zig");
pub const camera_path = @import("camera_path.zig");
pub const camera_rig = @import("camera_rig.zig");
pub const field_key = @import("field_key.zig");
pub const clip_track = @import("clip_track.zig");
pub const timeline_file = @import("timeline_file.zig");
pub const timeline_plan = @import("timeline_plan.zig");
pub const timeline_eval = @import("timeline_eval.zig");
pub const timeline_cache = @import("timeline_cache.zig");
pub const timeline_cast = @import("timeline_cast.zig");
pub const timeline_runner = @import("timeline_runner.zig");
pub const timeline_control = @import("timeline_control.zig");
pub const timeline_text = @import("timeline_text.zig");
pub const timeline_edit = @import("timeline_edit.zig");
pub const timeline_tell = @import("timeline_tell.zig");
pub const shot_vocabulary = @import("shot_vocabulary.zig");
pub const shot_words = @import("shot_words.zig");

test {
    std.testing.refAllDecls(@This());
}
