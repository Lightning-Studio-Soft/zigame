//! The requests of `upgrade_project` and `zigame upgrade` (`ops/upgrade_ops.zig`,
//! docs/PACKAGING.md → "Upgrading a project"), and of `set_behaviour` and
//! `zigame behaviour` (`ops/behaviour_ops.zig`, docs/PROJECT_FORMAT.md →
//! "Behaviour").

/// What one call does to the project's try.
pub const UpgradeAction = enum {
    /// Copy the project, play it on its own engine, bring the copy forward,
    /// play it on the new one, report. Never touches the project.
    start,
    /// Play the copy again on the new engine after a fix in it (and on the old
    /// one, when it was missing before), and report again.
    again,
    /// What the try found, or how far it is. Changes nothing.
    report,
    /// Write the copy's changes into the project as one `upgrade:` checkpoint,
    /// then delete the copy.
    take,
    /// Delete the copy; the project stays as it is.
    leave,
};

pub const UpgradeRequest = struct {
    action: UpgradeAction = .start,
    /// The version to upgrade to; null is the zigame running.
    to: ?[]const u8 = null,
    /// Every difference, not the worst few.
    detail: bool = false,
};

pub const BehaviourRequest = struct {
    /// The change to turn, or `all`; null only lists them.
    turn: ?[]const u8 = null,
    on: bool = true,
};

pub const SampleSavesAction = enum {
    /// Copy a saved game, or the player's progress, into `tests/saves/`.
    keep,
    /// Load the samples and say what is lost.
    check,
};

/// The project's sample saves (docs/PROJECT_FORMAT.md → "Sample saves").
pub const SampleSavesRequest = struct {
    action: SampleSavesAction = .check,
    /// `keep`: the save slot, or `progress`.
    slot: ?[]const u8 = null,
    /// `keep`: what to call the sample (null: as the slot is called). `check`:
    /// the only sample to load (null: all of them).
    name: ?[]const u8 = null,
    /// `check`: everything each one loses, not the first few.
    detail: bool = false,
};
