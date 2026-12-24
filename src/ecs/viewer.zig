//! **What the person who looks has asked of the picture**
//! (docs/CONTROLS.md → "The options"): a player's own shares of what shakes
//! and flashes, and how large they want the words.
//!
//! It lies on the World because that is what every host hands a renderer, and
//! the Session puts it there (`player_ops.showAs`). It is about one pair of
//! eyes at one machine: nothing in the simulation may read it, no digest and
//! no save has it, and it is never sent.

/// All 1 is the game as it was made.
pub const Viewer = struct {
    /// How much of a camera's shake is shown; 0 none of it.
    shake: f32 = 1,
    /// How much of a hit's flash and of an impact frame; 0 none.
    flash: f32 = 1,
    /// How many seconds of the game one of theirs holds: over 1, what counts its
    /// light in ticks would flash more often than it was made to.
    pace: f32 = 1,
    /// How much larger a `Label` is drawn, as far as it stays in the picture.
    text: f32 = 1,
};
