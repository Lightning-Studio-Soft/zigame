//! The request of `upgrade_project` and `zigame upgrade` (`ops/upgrade_ops.zig`,
//! docs/PACKAGING.md → "Upgrading a project").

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
