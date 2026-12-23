//! **The key zigame's own updates are signed with**: the public half, base64
//! (`manifest_sign.publicText`), built into every zigame (docs/PACKAGING.md →
//! "zigame updates itself").
//!
//! `zigame update apply` installs a release only when its `zigame-update.json`
//! verifies against this key. Empty means this build has no key: it never
//! updates itself, and its newer-version line offers the download page only.
//! The secret half is made once with `zigame update new-key <file>`, kept
//! off every repository, and used at release time by `zigame update sign
//! <downloads-dir> <version> <file>` (a signed list is good for 180 days:
//! sign the release again before then). Changing this value orphans every
//! copy built with the old one, unless the first release that has the new one
//! is signed with the old key (docs/PACKAGING.md → "Signing a release's list").
pub const public_key: []const u8 = "iAQJW6M3VO3ieyxW8ZbpkNIn/V7Tww+l4NLgHfjRa/o=";
