//! **Auto-update** — the rule (5), docs/PACKAGING.md → "Updates".
//!
//! A packaged game keeps itself current without an installer and without a
//! service. The whole mechanism is four files and one rule:
//!
//! ```
//! zigame-launch.json   "update": { "url": ".../latest.json", "public_key": "…" }
//! latest.json          the signed manifest, served static (S3, a Release, any CDN)
//! .update/<version>/   what was downloaded and verified, next to the executable
//! .update/pending.json the marker that says "swap this in on the next start"
//! ```
//!
//! > **No `update` block in the launch file means no network, ever.** That is
//! > the default and it stays the default: a game that phones home without
//! > being told to is a bug, not a feature (there is a test for it).
//!
//! The lifecycle, in the order it happens:
//!
//!   1. **start** — before anything else, `applyPendingIn` swaps in a staged
//!      version if the marker is there, and `sweepIn` deletes the `<Name>.old`
//!      left by the *previous* swap (Windows cannot delete a running
//!      executable, but it can rename one — so the swap renames, and the start
//!      after that cleans up);
//!   2. **play** — the game starts. The check runs beside it on a worker, never
//!      before it: `fetch latest.json` (3 s budget) → verify the Ed25519
//!      signature → compare versions → download the artefact for this os/arch
//!      into `.update/<version>/`, given up only when nothing comes for 30 s →
//!      verify `size` and `sha256` → write the marker. Any failure logs one
//!      warning and the current version keeps playing;
//!   3. **next start** — step 1 finds the marker and the new version is live.
//!
//! Security, deliberately more than "it came over TLS":
//!
//!   * the manifest is signed with **Ed25519** over its canonical form
//!     (`manifest_sign.zig`), so a hijacked bucket cannot publish a version.
//!     **Nothing in the document is believed before the signature verifies**:
//!     `parseManifest` reads only what the check itself needs (the format
//!     marker, the canonical bytes, the signature) and `readTargets` — which
//!     is what produces a URL to fetch — runs only after `checkSignature`
//!     answered `.verified`. `writeCanonical` has a depth limit, so a
//!     deeply-nested document cannot exhaust the stack on the way there;
//!   * a manifest with **no** signature, while the launch file carries a public
//!     key, is **ignored** — an attacker must not be able to downgrade the
//!     check by stripping a field. A launch file with an EMPTY `public_key` is
//!     "no updater", not "accept anything": `check` itself refuses to fetch
//!     without a key, so no path into the updater (`runForLaunch`, `run`, the
//!     launched game's `LaunchCheck`) can stage an unverified download;
//!   * **`https://` only**, for the manifest and for the artefact, at publish
//!     (`zigame build --update` refuses an `http://` base URL) and at check;
//!   * the artefact is checked against the manifest's `size` **and** `sha256`
//!     before it is ever staged, and a mismatch deletes what was downloaded;
//!     the marker records both again, and **`applyPendingIn` re-checks the
//!     staged file before it renames it over the running executable** — the
//!     window between staging and the next start is somebody else's to write in;
//!   * one staging run at a time (`.update/stage.lock`), so two copies of the
//!     game started together cannot `deleteTree` each other's download;
//!   * one start at a time swaps (`.update/swap.lock`): of two at the same
//!     moment the second would take a file the first has just moved for a
//!     refused one, and put the old version's back. It is waited for while it gets
//!     on: beside one that hangs a start plays what is there (`patient_lock.zig`);
//!   * everything is written under the executable's own `.update/` folder.
//!
//! Testing: everything reaches the network through the `Fetcher` vtable, so the
//! tests inject bytes (`update_tests.zig`) and only `HttpFetcher` — 40 lines —
//! talks to `std.http.Client`.
const std = @import("std");
const builtin = @import("builtin");
const copy_file = @import("../util/copy_file.zig");
const held_file = @import("../util/held_file.zig");
const http_fetch = @import("../util/http_fetch.zig");
const patient_lock = @import("../util/patient_lock.zig");
const shared_file = @import("../util/shared_file.zig");
const whole_file = @import("../util/whole_file.zig");
const archive = @import("archive.zig");
const launch_mod = @import("launch.zig");
const notices = @import("notices.zig");
const sign = @import("manifest_sign.zig");
const rename_running = @import("rename_running.zig");
const single_file = @import("single_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;
const log = @import("../util/log.zig").scoped(.update);

/// Value of `zigame_update`; a different one is not this format.
pub const format_version: u32 = 1;

/// The manifest's file name at the base URL.
pub const manifest_name = "latest.json";

/// Folder beside the executable holding staged versions and the marker.
pub const dir_name = ".update";

/// The marker inside `dir_name`.
pub const pending_name = "pending.json";

/// What a replaced executable is renamed to until the next start.
pub const old_suffix = ".old";

/// Suffix of the folder `zigame build --update` writes: `<out>/<Name>-update`.
pub const dir_suffix = "-update";

/// The folder of a published folder bundle that holds what lies beside the launcher in a bundle: the licences,
/// the credits, the icons. A game built with zigame 1.0 takes the one file it finds beside the launch file for its
/// launcher and refuses an update with more, so in the archive these cannot lie at the top.
pub const beside_dir = "beside";

/// What an update takes out of `beside_dir`: texts and pictures. Nothing else that lies there, which
/// nobody checks again before the swap as the launcher is checked (`verifyStaged`).
const beside_files = [_][]const u8{ notices.notices_name, notices.license_name, "CREDITS.md", "icon.png", "icon.ico", "icon.icns" };

/// How long the manifest fetch may take before it is abandoned (milliseconds).
/// A game must not wait on a slow CDN, and the answer is only needed by the
/// *next* start anyway.
pub const default_budget_ms: u32 = 3_000;

/// How long the download of a version may send nothing before it is abandoned
/// (milliseconds). It runs beside the game and keeps nobody waiting, so all of
/// it may take as long as the game is played: a budget for all of it is one
/// that a slow line never meets.
pub const download_stall_ms: u32 = 30_000;

/// Largest manifest accepted; it is a handful of fields per platform.
pub const max_manifest_bytes: usize = 256 * 1024;

/// Largest artefact accepted, as declared by the manifest and as received.
pub const max_artefact_bytes: u64 = 4 << 30;

/// Streaming buffer for downloads, hashing and unpacking.
const buffer_len = 64 * 1024;

/// What a published single-file artefact is called on this platform.
pub const single_file_extension = if (builtin.os.tag == .windows) ".exe" else "";

/// What a published folder bundle is called.
pub const bundle_extension = ".tar.gz";

/// Base name of the download inside `.update/<version>/`.
pub const staged_stem = "artefact";

/// The file inside `dir_name` that a game holds while it stages: one at a time.
/// It is held by the system's lock, which is gone when the game ends, however it
/// ends, and `stage_lock_mark` is in it. A game built with an older zigame only
/// makes the file, empty, and deletes it when it is done.
pub const stage_lock_name = "stage.lock";
const stage_lock_mark = "held\n";

/// The file inside `dir_name` that a start keeps locked while it swaps. The
/// file stays, the lock does not: the system lets go of it when a start is
/// stopped.
pub const swap_lock_name = "swap.lock";

/// An empty `stage.lock` older than this was left by a copy that died
/// mid-download; the next run takes it over rather than never updating again.
pub const stage_lock_stale_ms: i64 = 30 * 60 * 1000;

/// A game built with an older zigame goes by that time alone, for every
/// `stage.lock`. This one's is dated so far ahead, so that one does not take the
/// folder away from a download that runs for hours.
const stage_lock_ahead_ms: i64 = 6 * 60 * 60 * 1000;

/// Deepest JSON nesting `writeCanonical` will walk. A manifest is four levels
/// at most (`targets` → key → fields); anything deeper is a document built to
/// exhaust the stack of whoever canonicalises it — which happens BEFORE the
/// signature can be checked, so it has to be bounded here.
pub const max_canonical_depth: u32 = 8;

/// The version a launch file carries when it says nothing.
pub const unknown_version = launch_mod.default_version;

// ─── Targets ─────────────────────────────────────────────────────────────────

/// The manifest key for an operating system and architecture:
/// `windows-x86_64`, `linux-x86_64`, `macos-aarch64`.
pub fn targetKey(comptime os: std.Target.Os.Tag, comptime arch: std.Target.Cpu.Arch) []const u8 {
    return osName(os) ++ "-" ++ archName(arch);
}

/// The key of the build that is running.
pub fn hostTargetKey() []const u8 {
    return comptime targetKey(builtin.os.tag, builtin.cpu.arch);
}

fn osName(comptime os: std.Target.Os.Tag) []const u8 {
    return switch (os) {
        // `macos` rather than the tag's own name would be identical; spelled
        // out so a tag rename cannot silently change a published key.
        .windows => "windows",
        .linux => "linux",
        .macos => "macos",
        else => @tagName(os),
    };
}

fn archName(comptime arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => @tagName(arch),
    };
}

// ─── The manifest ────────────────────────────────────────────────────────────

/// One downloadable build.
pub const Target = struct {
    /// `windows-x86_64` and friends.
    key: []const u8,
    /// Absolute URL of the artefact.
    url: []const u8,
    /// Its exact size in bytes.
    size: u64,
    /// Its SHA-256, hex.
    sha256: []const u8,

    /// Whether the URL names a folder bundle (a tarball) or one executable.
    pub fn kind(self: Target) Kind {
        return kindFromUrl(self.url);
    }
};

/// What an artefact is, which decides how it is staged and swapped.
pub const Kind = enum {
    /// One executable carrying its own payload (`build --single-file`).
    single_file,
    /// A `.tar.gz` of the folder bundle.
    bundle,

    /// The name used in the marker file.
    pub fn text(self: Kind) []const u8 {
        return switch (self) {
            .single_file => "single-file",
            .bundle => "bundle",
        };
    }

    /// The extension an artefact of this kind is published with.
    pub fn extension(self: Kind) []const u8 {
        return switch (self) {
            .single_file => single_file_extension,
            .bundle => bundle_extension,
        };
    }

    /// The name the download is staged under.
    pub fn stagedName(self: Kind) []const u8 {
        return switch (self) {
            .single_file => staged_stem ++ single_file_extension,
            .bundle => staged_stem ++ bundle_extension,
        };
    }
};

/// **HTTPS only.** A signature makes the publisher provable, but a plain-HTTP
/// URL still lets anyone on the path see and shape the traffic (and downgrade
/// a redirect), and there is no reason to publish an update over one. Enforced
/// at publish (`emit`) and again at check (`check`, `stage`) — a manifest that
/// arrived over TLS can still *name* an `http://` artefact.
pub fn isSecureUrl(url: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(url, "https://");
}

/// A tarball is a folder bundle; anything else is one executable.
pub fn kindFromUrl(url: []const u8) Kind {
    const path = std.mem.sliceTo(std.mem.sliceTo(url, '#'), '?');
    if (std.mem.endsWith(u8, path, ".tar.gz") or std.mem.endsWith(u8, path, ".tar")) return .bundle;
    return .single_file;
}

/// A parsed `latest.json`, with the bytes its signature covers.
///
/// **`targets` is empty until `readTargets` is called**, and `readTargets` is
/// only called once `checkSignature` has answered (`check` does it in that
/// order). The whole point of signing is that nothing in an unverified document
/// decides anything, and `targets` is the part that produces a URL to fetch and
/// a digest to trust.
pub const Manifest = struct {
    allocator: Allocator,
    /// Owns every string below.
    parsed: std.json.Parsed(std.json.Value),
    /// The manifest with `signature` removed, keys sorted, no whitespace —
    /// what `signature` is computed over.
    canonical: []u8,
    version: []const u8,
    notes: []const u8,
    /// Base64 Ed25519 signature, or null when the manifest carries none.
    signature: ?[]const u8,
    /// Sorted by key. Empty until `readTargets`; see the type's doc comment.
    targets: []Target = &.{},

    /// Read the `targets` table out of the parsed document. Call this **after**
    /// `checkSignature`, never before.
    pub fn readTargets(self: *Manifest) ParseError!void {
        self.allocator.free(self.targets);
        self.targets = &.{};
        const root = switch (self.parsed.value) {
            .object => |map| map,
            else => return,
        };
        var targets: std.ArrayList(Target) = .empty;
        errdefer targets.deinit(self.allocator);
        if (root.get("targets")) |value| switch (value) {
            .object => |map| {
                var iterator = map.iterator();
                while (iterator.next()) |entry| {
                    const fields = switch (entry.value_ptr.*) {
                        .object => |inner| inner,
                        else => continue,
                    };
                    const url = stringOf(fields.get("url")) orelse continue;
                    const digest = stringOf(fields.get("sha256")) orelse continue;
                    const size = unsignedOf(fields.get("size")) orelse continue;
                    try targets.append(self.allocator, .{
                        .key = entry.key_ptr.*,
                        .url = url,
                        .size = size,
                        .sha256 = digest,
                    });
                }
            },
            else => {},
        };
        std.mem.sort(Target, targets.items, {}, lessThanTarget);
        self.targets = try targets.toOwnedSlice(self.allocator);
    }

    /// The build for this os/arch, or null (always null before `readTargets`).
    pub fn target(self: *const Manifest, key: []const u8) ?Target {
        for (self.targets) |candidate| {
            if (std.mem.eql(u8, candidate.key, key)) return candidate;
        }
        return null;
    }

    pub fn deinit(self: *Manifest) void {
        self.allocator.free(self.canonical);
        self.allocator.free(self.targets);
        self.parsed.deinit();
        self.* = undefined;
    }
};

pub const ParseError = error{
    /// Not JSON, not an object, or not `"zigame_update": 1`.
    NotAManifest,
    OutOfMemory,
};

/// Parse a manifest and compute the bytes its signature covers — and **only**
/// that: the format marker, the canonical bytes, the version/notes shown in a
/// report, and the signature. The `targets` table (the part that names a URL
/// and a digest) is read by `Manifest.readTargets`, after the signature check.
pub fn parseManifest(allocator: Allocator, bytes: []const u8) ParseError!Manifest {
    // `.alloc_always`: every string belongs to `parsed`, so the caller may free
    // the bytes it fetched the moment this returns.
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAManifest,
    };
    errdefer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |map| map,
        else => return error.NotAManifest,
    };
    switch (root.get("zigame_update") orelse return error.NotAManifest) {
        .integer => |number| if (number != format_version) return error.NotAManifest,
        else => return error.NotAManifest,
    }

    const canonical = canonicalize(allocator, parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAManifest,
    };
    errdefer allocator.free(canonical);

    return .{
        .allocator = allocator,
        .parsed = parsed,
        .canonical = canonical,
        .version = stringOf(root.get("version")) orelse "",
        .notes = stringOf(root.get("notes")) orelse "",
        .signature = stringOf(root.get("signature")),
    };
}

fn lessThanTarget(_: void, left: Target, right: Target) bool {
    return std.mem.lessThan(u8, left.key, right.key);
}

fn stringOf(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn unsignedOf(value: ?std.json.Value) ?u64 {
    return switch (value orelse return null) {
        .integer => |number| if (number < 0) null else @intCast(number),
        else => null,
    };
}

/// The canonical form of a manifest: the same JSON with the `signature` member
/// removed, every object's keys sorted, and no whitespace. Signing and verifying
/// both go through this, so two JSON writers that disagree about spacing or key
/// order still produce the same bytes.
///
/// It is built from the *parsed document*, not from our own struct, so a member
/// this engine does not know about is still covered by the signature.
/// (Numbers are re-emitted from their parsed value: a manifest should carry
/// integers, which round-trip exactly.)
/// Fails with `error.TooDeep` past `max_canonical_depth` (see there: this runs
/// on a document nobody has verified yet).
pub fn canonicalize(allocator: Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var stringify: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try writeCanonical(allocator, &stringify, value, true, 0);
    return out.toOwnedSlice();
}

fn writeCanonical(allocator: Allocator, stringify: *std.json.Stringify, value: std.json.Value, root: bool, depth: u32) !void {
    if (depth > max_canonical_depth) return error.TooDeep;
    switch (value) {
        .object => |map| {
            var keys: std.ArrayList([]const u8) = .empty;
            defer keys.deinit(allocator);
            var iterator = map.iterator();
            while (iterator.next()) |entry| {
                if (root and std.mem.eql(u8, entry.key_ptr.*, "signature")) continue;
                try keys.append(allocator, entry.key_ptr.*);
            }
            std.mem.sort([]const u8, keys.items, {}, lessThanKey);
            try stringify.beginObject();
            for (keys.items) |key| {
                try stringify.objectField(key);
                try writeCanonical(allocator, stringify, map.get(key).?, false, depth + 1);
            }
            try stringify.endObject();
        },
        .array => |items| {
            try stringify.beginArray();
            for (items.items) |item| try writeCanonical(allocator, stringify, item, false, depth + 1);
            try stringify.endArray();
        },
        else => try stringify.write(value),
    }
}

fn lessThanKey(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// What a signature check concluded.
pub const Signature = enum {
    /// Signed, and the signature belongs to the configured key.
    verified,
    /// The launch file carries no public key, so nothing was checked.
    unchecked,
    /// A key is configured but the manifest carries no signature.
    missing,
    /// The signature does not match (a tampered or re-signed manifest).
    bad,
};

/// Check a manifest against the configured public key (null = none configured).
pub fn checkSignature(manifest: *const Manifest, public_key: ?[]const u8) Signature {
    const key = public_key orelse return .unchecked;
    if (key.len == 0) return .unchecked;
    const signature = manifest.signature orelse return .missing;
    if (signature.len == 0) return .missing;
    sign.verify(manifest.canonical, signature, key) catch return .bad;
    return .verified;
}

// ─── Versions ────────────────────────────────────────────────────────────────

/// Is `candidate` a newer version than `current`? Dotted numbers, compared
/// left to right, missing components read as 0 (`1.2` == `1.2.0`). A `-suffix`
/// marks a pre-release, which sorts **below** the same numbers (semver's rule),
/// and `+build` metadata is ignored. Anything unparseable sorts low, so a
/// malformed manifest can never look newer than what is installed.
pub fn isNewer(candidate: []const u8, current: []const u8) bool {
    const left = splitVersion(candidate);
    const right = splitVersion(current);
    var left_numbers = std.mem.splitScalar(u8, left.numbers, '.');
    var right_numbers = std.mem.splitScalar(u8, right.numbers, '.');
    while (true) {
        const left_part = left_numbers.next();
        const right_part = right_numbers.next();
        if (left_part == null and right_part == null) break;
        const left_value = numberOf(left_part);
        const right_value = numberOf(right_part);
        if (left_value != right_value) return left_value > right_value;
    }
    // Same numbers: a release beats a pre-release, and one pre-release beats
    // another by SemVer's precedence (`preReleaseOrder`).
    if (left.pre_release == null and right.pre_release == null) return false;
    if (left.pre_release == null) return true;
    if (right.pre_release == null) return false;
    return preReleaseOrder(left.pre_release.?, right.pre_release.?) == .gt;
}

/// SemVer's order of two pre-release parts: dot-separated identifiers
/// compared left to right, digits-only ones as numbers (`rc.10` > `rc.9`),
/// below any with a letter (`1` < `alpha`), others as text (`beta` < `rc`);
/// when every identifier matches, the one with more is newer (`rc.1` > `rc`).
fn preReleaseOrder(left: []const u8, right: []const u8) std.math.Order {
    var left_parts = std.mem.splitScalar(u8, left, '.');
    var right_parts = std.mem.splitScalar(u8, right, '.');
    while (true) {
        const left_part = left_parts.next() orelse return if (right_parts.next() == null) .eq else .lt;
        const right_part = right_parts.next() orelse return .gt;
        const left_number = numericIdentifier(left_part);
        const right_number = numericIdentifier(right_part);
        const order: std.math.Order = if (left_number != null and right_number != null)
            std.math.order(left_number.?, right_number.?)
        else if (left_number != null)
            .lt
        else if (right_number != null)
            .gt
        else
            std.mem.order(u8, left_part, right_part);
        if (order != .eq) return order;
    }
}

/// The value of a digits-only identifier, or null for any other (one too long
/// for a u64 sorts as text, after every number).
fn numericIdentifier(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    for (part) |char| if (!std.ascii.isDigit(char)) return null;
    return std.fmt.parseInt(u64, part, 10) catch null;
}

const VersionParts = struct {
    numbers: []const u8,
    pre_release: ?[]const u8,
};

fn splitVersion(version: []const u8) VersionParts {
    const trimmed = std.mem.trim(u8, version, " \t\r\n");
    const without_build = std.mem.sliceTo(trimmed, '+');
    if (std.mem.indexOfScalar(u8, without_build, '-')) |dash| {
        return .{ .numbers = without_build[0..dash], .pre_release = without_build[dash + 1 ..] };
    }
    return .{ .numbers = without_build, .pre_release = null };
}

fn numberOf(part: ?[]const u8) u64 {
    const text = part orelse return 0;
    return std.fmt.parseInt(u64, text, 10) catch 0;
}

// ─── Fetching ────────────────────────────────────────────────────────────────

pub const FetchError = error{
    /// The URL is not http(s), or is not a URL at all.
    BadUrl,
    /// DNS, TLS, connection, a non-200 status, or a body that stopped early.
    FetchFailed,
    /// The budget ran out before the answer did.
    Timeout,
    /// The sink refused the bytes (out of space, over the size limit).
    WriteFailed,
    OutOfMemory,
};

/// How the updater reaches the network. One method, so a test can be five lines
/// and the real implementation forty (`HttpFetcher`).
pub const Fetcher = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// GET `url`, writing the body into `sink`. The sink is flushed by the
        /// caller; a partial body on error is the caller's to discard.
        fetch: *const fn (context: *anyopaque, url: []const u8, sink: *std.Io.Writer) FetchError!void,
        /// `request`, writing the response body into `sink` WHATEVER its
        /// status, which it answers: an API explains a refusal in the body
        /// (Tripo, docs/ASSETS.md → "Tripo"). Null for a fetcher that only
        /// GETs; `send` then refuses rather than send something else.
        send: ?*const fn (context: *anyopaque, request: SendRequest, sink: *std.Io.Writer) FetchError!u16 = null,
        /// `fetch` within `limits`. Null for a fetcher with no clock of its
        /// own, as a test's is: it is asked through `fetch`.
        fetchWithin: ?*const fn (context: *anyopaque, url: []const u8, sink: *std.Io.Writer, limits: Limits) FetchError!void = null,
    };

    pub fn fetch(self: Fetcher, url: []const u8, sink: *std.Io.Writer) FetchError!void {
        return self.vtable.fetch(self.context, url, sink);
    }

    /// `fetch`, given up when `limits` say so.
    pub fn fetchWithin(self: Fetcher, url: []const u8, sink: *std.Io.Writer, limits: Limits) FetchError!void {
        const function = self.vtable.fetchWithin orelse return self.fetch(url, sink);
        return function(self.context, url, sink, limits);
    }

    /// `VTable.send`, or `FetchFailed` from a fetcher without it.
    pub fn send(self: Fetcher, request: SendRequest, sink: *std.Io.Writer) FetchError!u16 {
        const function = self.vtable.send orelse return FetchError.FetchFailed;
        return function(self.context, request, sink);
    }
};

/// What one download may take, and who may stop it (`Fetcher.fetchWithin`).
pub const Limits = struct {
    /// Milliseconds, when that is less than the fetcher's own budget.
    budget_ms: ?u32 = null,
    /// Read all the time, so a stop ends it even while nothing arrives.
    watch: ?*const Watch = null,
    /// Of a file that may take long: how much of it has come
    /// (`Guarded.arrived`). As long as this grows, the time begins again.
    arrived: ?*const usize = null,
};

/// One request beyond a plain download (`Fetcher.send`): a method, a bearer
/// token and a body — an API call on the person's own key.
pub const SendRequest = struct {
    method: std.http.Method = .GET,
    url: []const u8,
    /// Sent as `Authorization: Bearer <token>`. Never logged; a request that
    /// carries one follows no redirect, so the token reaches only `url`'s host.
    bearer: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    body: ?[]const u8 = null,
};

/// The real fetcher: `std.http.Client` with a wall-clock budget.
///
/// The budget is a race between the request and a timer (`std.Io.Select`), and
/// the loser is cancelled. Measured on the pinned Zig (0.17.0-dev.1963): a
/// black-holed address is abandoned 1 ms after the 3 s timer fires — the
/// cancellation really does reach a blocked connect — an unknown host fails in
/// 33 ms, and a live HTTPS endpoint answers in 364 ms with certificate
/// validation on (an expired certificate is refused: the spike checked).
pub const HttpFetcher = struct {
    allocator: Allocator,
    io: std.Io,
    /// Milliseconds for one request. 0 means no budget.
    budget_ms: u32 = default_budget_ms,
    /// Milliseconds without a byte more of a file that may take long
    /// (`Limits.arrived`): it has these instead of a budget for all of it. 0
    /// means no limit.
    stall_ms: u32 = download_stall_ms,
    /// Sent as the request's only `user-agent`.
    user_agent: []const u8 = "zigame-updater/1",

    pub fn fetcher(self: *HttpFetcher) Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl, .send = sendImpl, .fetchWithin = fetchWithinImpl } };
    }

    /// How often a download reads whether it is told to stop.
    const watch_look_ms: u32 = 50;
    /// Of milliseconds: a download with these is never given up for its time.
    const no_limit = std.math.maxInt(u32);

    /// Which side of `send`'s budget race answered first.
    const SendRace = union(enum) {
        request: FetchError!u16,
        timer: void,
    };

    fn sendImpl(context: *anyopaque, call: SendRequest, sink: *std.Io.Writer) FetchError!u16 {
        const self: *HttpFetcher = @ptrCast(@alignCast(context));
        if (!std.mem.startsWith(u8, call.url, "http://") and !std.mem.startsWith(u8, call.url, "https://")) return FetchError.BadUrl;
        if (self.budget_ms == 0) return self.sendRequest(call, sink);

        var results: [2]SendRace = undefined;
        var select: std.Io.Select(SendRace) = .init(self.io, &results);
        select.concurrent(.request, HttpFetcher.sendRequest, .{ self, call, sink }) catch {
            select.cancelDiscard();
            return self.sendRequest(call, sink);
        };
        select.async(.timer, HttpFetcher.wait, .{ self.io, self.budget_ms });
        const first = select.await() catch {
            select.cancelDiscard();
            return FetchError.FetchFailed;
        };
        select.cancelDiscard();
        return switch (first) {
            .request => |result| result,
            .timer => FetchError.Timeout,
        };
    }

    fn sendRequest(self: *HttpFetcher, call: SendRequest, sink: *std.Io.Writer) FetchError!u16 {
        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        var authorization_buffer: [512]u8 = undefined;
        const authorization: std.http.Client.Request.Headers.Value = if (call.bearer) |token|
            .{ .override = std.fmt.bufPrint(&authorization_buffer, "Bearer {s}", .{token}) catch return FetchError.BadUrl }
        else
            .default;
        const result = http_fetch.fetch(&client, .{
            .location = .{ .url = call.url },
            .method = call.method,
            .payload = call.body,
            .response_writer = sink,
            // A bearer goes to `url`'s host and nowhere a redirect points.
            .redirect_behavior = if (call.bearer != null) .not_allowed else null,
            .headers = .{
                .user_agent = .{ .override = self.user_agent },
                .authorization = authorization,
                .content_type = if (call.content_type) |value| .{ .override = value } else .default,
            },
        }) catch |err| switch (err) {
            error.OutOfMemory => return FetchError.OutOfMemory,
            error.WriteFailed => return FetchError.WriteFailed,
            error.InvalidFormat, error.InvalidPort => return FetchError.BadUrl,
            else => {
                // The URL, never the request: its header holds the key.
                log.warn("{s}: {s}", .{ call.url, @errorName(err) });
                return FetchError.FetchFailed;
            },
        };
        return @backingInt(result.status);
    }

    /// Which side of the budget race answered first.
    const Race = union(enum) {
        request: FetchError!void,
        timer: FetchError,
    };

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) FetchError!void {
        return fetchWithinImpl(context, url, sink, .{});
    }

    fn fetchWithinImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer, limits: Limits) FetchError!void {
        const self: *HttpFetcher = @ptrCast(@alignCast(context));
        if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return FetchError.BadUrl;
        // For all of it, or, for a file that may take long, for each time that
        // brings nothing more of it.
        const own = if (limits.arrived == null) self.budget_ms else self.stall_ms;
        const most = if (own == 0) no_limit else own;
        const limit = @min(most, limits.budget_ms orelse most);
        if (limit == no_limit and limits.watch == null) return self.request(url, sink);

        var results: [2]Race = undefined;
        var select: std.Io.Select(Race) = .init(self.io, &results);
        select.concurrent(.request, HttpFetcher.request, .{ self, url, sink }) catch {
            // No spare unit of concurrency: do it in line rather than skip the
            // check. The budget then belongs to the operating system.
            select.cancelDiscard();
            return self.request(url, sink);
        };
        select.async(.timer, HttpFetcher.givenUp, .{ self.io, limit, limits });
        const first = select.await() catch {
            select.cancelDiscard();
            return FetchError.FetchFailed;
        };
        select.cancelDiscard();
        return switch (first) {
            .request => |result| result,
            .timer => |why| why,
        };
    }

    /// Answers when a download is given up, and why: `milliseconds` are over,
    /// or its `watch` was told to stop. With `arrived` they begin again as
    /// often as it grew meanwhile.
    fn givenUp(io: std.Io, milliseconds: u32, limits: Limits) FetchError {
        var before: usize = 0;
        while (true) {
            var left = milliseconds;
            while (left > 0) {
                if (limits.watch) |told| if (told.cancelled()) return FetchError.FetchFailed;
                const look = if (limits.watch == null) left else @min(left, watch_look_ms);
                std.Io.sleep(io, .fromMilliseconds(look), .awake) catch return FetchError.Timeout;
                left -= look;
            }
            const now = @atomicLoad(usize, limits.arrived orelse return FetchError.Timeout, .monotonic);
            if (now == before) return FetchError.Timeout;
            before = now;
        }
    }

    fn wait(io: std.Io, milliseconds: u32) void {
        std.Io.sleep(io, .fromMilliseconds(milliseconds), .awake) catch {};
    }

    fn request(self: *HttpFetcher, url: []const u8, sink: *std.Io.Writer) FetchError!void {
        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        const result = http_fetch.fetch(&client, .{
            .location = .{ .url = url },
            .method = .GET,
            .response_writer = sink,
            // ⚠ An OVERRIDE of the client's own user-agent, never an extra
            // header: two `user-agent` fields got HTTP 400 from GitHub's
            // release-asset host, so no update from a GitHub release could
            // ever stage (http_fetcher_tests.zig).
            .headers = .{ .user_agent = .{ .override = self.user_agent } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return FetchError.OutOfMemory,
            error.WriteFailed => return FetchError.WriteFailed,
            // `UnexpectedUriComponent` existed on an older pin; this one's
            // `http_fetch` reaches a bad URL through these two.
            error.InvalidFormat, error.InvalidPort => return FetchError.BadUrl,
            else => {
                log.warn("{s}: {s}", .{ url, @errorName(err) });
                return FetchError.FetchFailed;
            },
        };
        if (result.status != .ok) {
            log.warn("{s}: HTTP {d}", .{ url, @backingInt(result.status) });
            return FetchError.FetchFailed;
        }
    }
};

/// **A download another thread watches, and may stop**: the bytes so far, of
/// how many, and a request to stop. The download's writer reads `stop` at
/// every write and fails once it is set, and the real fetcher reads it while
/// nothing arrives (zigame's own update line, docs/EDITOR.md → "A newer
/// zigame").
pub const Watch = struct {
    // `usize`, not `u64`: wasm32 has no 64-bit atomics, and the browser
    // build compiles this file (a count past it saturates).
    received: std.atomic.Value(usize) = .init(0),
    /// The size the signed list gives (0 before the list is read).
    total: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    /// Ask the download to stop.
    pub fn cancel(self: *Watch) void {
        self.stop.store(true, .release);
    }

    pub fn cancelled(self: *const Watch) bool {
        return self.stop.load(.acquire);
    }

    /// The bytes written so far.
    pub fn tellReceived(self: *Watch, bytes: u64) void {
        self.received.store(std.math.lossyCast(usize, bytes), .release);
    }

    /// The size the signed list gives.
    pub fn tellTotal(self: *Watch, bytes: u64) void {
        self.total.store(std.math.lossyCast(usize, bytes), .release);
    }

    /// Bytes so far, and of how many.
    pub const Progress = struct { received: u64, total: u64 };

    /// Bytes so far and of how many, read on another thread.
    pub fn progress(self: *const Watch) Progress {
        return .{ .received = self.received.load(.acquire), .total = self.total.load(.acquire) };
    }
};

/// A writer that forwards to another and fails once more than `limit` bytes
/// have passed through — so a server that streams forever cannot fill the disk.
///
/// `buffer` must be non-empty: `std.http.Client.fetch` writes its response
/// body through the generic `std.Io.Reader.stream` path, which asks the
/// destination writer for a real slice via `writableSliceGreedy` before ever
/// calling `drain` — an empty buffer makes that assertion-fail (`unreachable`
/// in `std.Io.Writer.defaultRebase`), a crash the fake-fetcher tests
/// (`update_tests.zig`) cannot see because they hand `Guarded` its bytes
/// through `writeAll` and never touch that path at all. Verified against a
/// real local HTTP server (docs/PACKAGING.md → "Updates").
///
/// `drain` follows the same "forward our own pending buffer, then as much of
/// `data` as `out` accepts, keep whatever `out` short-wrote for next time" shape
/// as `std.Io.Writer.Hashed` — the only difference is counting bytes instead
/// of hashing them.
pub const Guarded = struct {
    out: *std.Io.Writer,
    limit: u64,
    written: u64 = 0,
    /// Told every byte that passes, and read for a stop request.
    watch: ?*Watch = null,
    /// Grows with `written`, for another thread that waits for it to
    /// (`Limits.arrived`). Apart from it: 32-bit systems, the browser among
    /// them, share no 64-bit number between threads.
    arrived: usize = 0,
    writer: std.Io.Writer,

    pub fn init(out: *std.Io.Writer, limit: u64, buffer: []u8) Guarded {
        return .{ .out = out, .limit = limit, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Guarded = @alignCast(@fieldParentPtr("writer", writer));
        // A stop request ends the download before another byte is written.
        if (self.watch) |watch| if (watch.cancelled()) return error.WriteFailed;
        const aux = writer.buffered();
        const aux_n = try self.out.writeSplatHeader(aux, data, splat);
        if (aux_n < writer.end) {
            // `out` short-wrote: none of `data` went through yet.
            try self.count(aux_n);
            const remaining = writer.buffer[aux_n..writer.end];
            @memmove(writer.buffer[0..remaining.len], remaining);
            writer.end = remaining.len;
            return 0;
        }
        try self.count(aux.len);
        const n = aux_n - writer.end;
        writer.end = 0;
        var remaining: usize = n;
        for (data[0 .. data.len - 1]) |slice| {
            if (remaining <= slice.len) {
                try self.count(remaining);
                return n;
            }
            remaining -= slice.len;
            try self.count(slice.len);
        }
        // Whatever is left came from the trailing splat pattern; its content
        // does not matter here, only how much of it there was.
        if (remaining > 0) try self.count(remaining);
        return n;
    }

    /// Add `bytes` to the running total; refuses once it exceeds `limit`.
    fn count(self: *Guarded, bytes: usize) std.Io.Writer.Error!void {
        self.written += bytes;
        if (self.watch) |watch| watch.tellReceived(self.written);
        @atomicStore(usize, &self.arrived, self.arrived +% bytes, .monotonic);
        if (self.written > self.limit) return error.WriteFailed;
    }
};

// ─── The check ───────────────────────────────────────────────────────────────

/// What one check concluded. Every value except `available` means "keep
/// playing what is installed".
pub const Outcome = enum {
    /// The launch file has no `update` block: nothing was fetched.
    disabled,
    /// The launch file has an `update` block but no public key, so nothing
    /// could be verified: treated as "no updater", never as "trust anything".
    no_public_key,
    /// The manifest URL, or the artefact URL the manifest names, is not
    /// `https://`.
    insecure_url,
    /// Another copy of the game is staging an update right now.
    busy,
    /// The manifest could not be fetched inside the budget.
    unreachable_manifest,
    /// It was fetched but is not a `zigame_update` document.
    malformed,
    /// A public key is configured and the manifest is not signed: ignored.
    unsigned,
    /// The signature does not match the configured key.
    bad_signature,
    /// Signed and readable, but it names no build for this os/arch.
    no_target,
    /// The published version is not newer than the installed one.
    up_to_date,
    /// A newer build exists and can be downloaded.
    available,
    /// A newer build exists but the download did not verify (or could not be
    /// written): nothing was staged and the installed game is untouched.
    not_staged,

    /// One line for a log or the `update-check` command.
    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .disabled => "no update block in the launch file; nothing was fetched",
            .no_public_key => "the update block carries no public key, so no manifest could be trusted; nothing was fetched",
            .insecure_url => "the manifest or artefact URL is not https://; nothing was fetched",
            .busy => "another copy of this game is already staging an update",
            .unreachable_manifest => "no reachable manifest",
            .malformed => "the manifest is not a zigame update manifest",
            .unsigned => "the manifest is not signed and a public key is configured; ignored",
            .bad_signature => "the manifest's signature does not match the configured key",
            .no_target => "the manifest names no build for this platform",
            .up_to_date => "already up to date",
            .available => "a newer version is available",
            .not_staged => "a newer version is published but the download did not verify",
        };
    }
};

pub const CheckOptions = struct {
    allocator: Allocator,
    fetcher: Fetcher,
    /// Absolute URL of `latest.json`.
    url: []const u8,
    /// Base64 Ed25519 public key from the launch file, or null.
    public_key: ?[]const u8 = null,
    /// The version that is installed (the launch file's `version`).
    current_version: []const u8 = unknown_version,
    /// Which build to look for; the host's by default.
    target_key: ?[]const u8 = null,
};

/// The manifest plus the conclusion. Best-effort: this never returns an error,
/// because a game must not fail to start over an update check.
pub const Check = struct {
    outcome: Outcome,
    /// Present from `no_target` onwards (the manifest parsed and passed the
    /// signature rule).
    manifest: ?Manifest = null,
    /// The build to download, set when `outcome == .available`.
    target: ?Target = null,
    /// The signature verdict, for the report.
    signature: Signature = .unchecked,

    /// The version the manifest publishes, or "" when there is no manifest.
    pub fn version(self: *const Check) []const u8 {
        const manifest = self.manifest orelse return "";
        return manifest.version;
    }

    pub fn deinit(self: *Check) void {
        if (self.manifest) |*manifest| manifest.deinit();
        self.* = undefined;
    }
};

/// Fetch the manifest and decide. One request, no retries: the next start asks
/// again.
///
/// **No key, no check.** A null or empty `public_key` answers `.no_public_key`
/// before anything is fetched, with one log line: with no key every manifest
/// that reached the game would be believed, and "check without verifying" is
/// the downgrade the signature exists to stop. This is the rule for every
/// path into the updater — `runForLaunch`, `run`, a launched game's
/// background check — not only for the launch file's (docs/PACKAGING.md →
/// "Security").
pub fn check(options: CheckOptions) Check {
    const allocator = options.allocator;
    const public_key = options.public_key orelse "";
    if (public_key.len == 0) {
        log.warn("update check: {s}", .{Outcome.no_public_key.describe()});
        return .{ .outcome = .no_public_key };
    }
    if (!isSecureUrl(options.url)) {
        log.warn("update check: {s} ({s})", .{ Outcome.insecure_url.describe(), options.url });
        return .{ .outcome = .insecure_url };
    }
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    const guard_buffer = allocator.alloc(u8, buffer_len) catch return .{ .outcome = .unreachable_manifest };
    defer allocator.free(guard_buffer);
    var guard = Guarded.init(&body.writer, max_manifest_bytes, guard_buffer);
    options.fetcher.fetch(options.url, &guard.writer) catch |err| {
        log.warn("update check: {s} ({s})", .{ Outcome.unreachable_manifest.describe(), @errorName(err) });
        return .{ .outcome = .unreachable_manifest };
    };
    guard.writer.flush() catch return .{ .outcome = .unreachable_manifest };

    var manifest = parseManifest(allocator, body.written()) catch {
        return .{ .outcome = .malformed };
    };

    const signature = checkSignature(&manifest, public_key);
    switch (signature) {
        .verified => {},
        // Only `.verified` goes on. `.unchecked` cannot happen with the key
        // required above; were it ever to, it is a manifest nobody verified.
        .unchecked => return .{ .outcome = .no_public_key, .manifest = manifest, .signature = signature },
        .missing => return .{ .outcome = .unsigned, .manifest = manifest, .signature = signature },
        .bad => return .{ .outcome = .bad_signature, .manifest = manifest, .signature = signature },
    }

    // Only now: the targets table is what names a URL to fetch and a digest to
    // trust, so it is read after the signature and never before.
    manifest.readTargets() catch {
        return .{ .outcome = .malformed, .manifest = manifest, .signature = signature };
    };

    const key = options.target_key orelse hostTargetKey();
    const target = manifest.target(key) orelse
        return .{ .outcome = .no_target, .manifest = manifest, .signature = signature };
    if (!isSecureUrl(target.url)) {
        log.warn("update check: {s} ({s})", .{ Outcome.insecure_url.describe(), target.url });
        return .{ .outcome = .insecure_url, .manifest = manifest, .signature = signature };
    }
    if (!isNewer(manifest.version, options.current_version))
        return .{ .outcome = .up_to_date, .manifest = manifest, .signature = signature };
    return .{ .outcome = .available, .manifest = manifest, .target = target, .signature = signature };
}

// ─── Staging ─────────────────────────────────────────────────────────────────

/// The marker `<exe dir>/.update/pending.json`: what to swap in on the next
/// start.
pub const Pending = struct {
    zigame_update_pending: u32 = 0,
    /// The version that was staged.
    version: []const u8 = "",
    /// `single-file` or `bundle`.
    kind: []const u8 = "",
    /// Path of the staged artefact, relative to the executable's directory and
    /// always `/`-separated: the executable for `single-file`, the unpacked
    /// bundle folder for `bundle`.
    path: []const u8 = "",
    /// SHA-256, hex, of **the file that will be renamed over the running
    /// executable** — the staged artefact for `single-file`, the launcher
    /// inside the folder for `bundle`. `applyPendingIn` re-checks it (and
    /// `size`) at the next start, because anything could have written into
    /// `.update/` in between.
    sha256: []const u8 = "",
    /// That same file's exact size in bytes. 0 in a marker written before this
    /// field existed, which `applyPendingIn` refuses rather than guesses.
    size: u64 = 0,
    /// The player was told that something keeps it out (`Swap.in_the_way`).
    told: bool = false,
    /// This zigame has begun to put it in place, a folder's `game/` first. Not
    /// so after zigame 1.0.1, which began with the launcher (`olderBegan`).
    begun: bool = false,
    /// The game of one file it was fetched for: its size and SHA-256. Another
    /// one may lie there under that name by the next start. 0 and "" for a
    /// folder, and in a marker of an older zigame.
    for_size: u64 = 0,
    for_sha256: []const u8 = "",
};

/// Where a copy's updates wait: in `.update/` beside its launcher. A folder has
/// one game in it, but a game of one file may lie among others, as in the
/// downloads. So it has a folder of its own in there, called as its file is:
/// else the next of them to start would put another game's version in its place.
pub const Home = struct {
    /// Where the launcher is.
    exe_dir: []const u8,
    /// The launcher's file name for a game of one file, "" for a folder.
    one_file: []const u8 = "",

    /// `name` in there; the place itself for "". Caller frees.
    fn path(self: Home, allocator: Allocator, name: []const u8) error{OutOfMemory}![]u8 {
        return std.fs.path.join(allocator, &.{ self.exe_dir, dir_name, self.one_file, name });
    }

    /// The one that has a version for this launcher. Null when nothing waits for it.
    fn waiting(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8) ?Home {
        // First its own, whatever the launcher is: it may be on its way out
        // while another start swaps.
        const own: Home = .{ .exe_dir = exe_dir, .one_file = exe_name };
        const waits: ?Home = if (hasMarker(allocator, io, own)) own else null;
        const folder: Home = .{ .exe_dir = exe_dir };
        if (!hasMarker(allocator, io, folder)) return waits;
        // One of a folder's, or of a game of one file that an older zigame made.
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const launcher = std.fs.path.join(arena, &.{ exe_dir, exe_name }) catch return waits;
        switch (carries(arena, io, launcher)) {
            .nothing => return waits orelse folder,
            .game => dropAgain(arena, io, folder, launcher),
            // It does not say which it is. The next start asks again.
            .unreadable => {},
        }
        return waits;
    }
};

/// A game of one file that was made with zigame 1.0.0 or 1.0.1 plays on after
/// its swap, and on Linux fetches the same version once more. That one is in
/// place, and would wait for the next older game that starts in this folder.
fn dropAgain(arena: Allocator, io: std.Io, folder: Home, launcher: []const u8) void {
    const parsed = (readPending(arena, io, folder) catch return) orelse return;
    const pending = parsed.value;
    if (!(isThatFile(arena, io, launcher, pending.size, pending.sha256) orelse false)) return;
    log.info("update {s} is in place already, and was downloaded again; it is dropped", .{pending.version});
    if (clearPending(arena, io, folder)) dropVersion(arena, io, folder, pending.version);
}

/// Whether the file at `path` has this size and digest. Null when it cannot be read.
fn isThatFile(allocator: Allocator, io: std.Io, path: []const u8, size: u64, sha256: []const u8) ?bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.size != size) return false;
    const digest = hashFile(allocator, io, path) catch return null;
    return eqlHexDigest(&digest, sha256);
}

/// What `stage` wrote.
pub const Staged = struct {
    allocator: Allocator,
    /// Absolute path of the version's folder in its `Home`.
    dir: []u8,
    /// Absolute path of the artefact (or the unpacked bundle folder).
    path: []u8,
    kind: Kind,
    bytes: u64,
    /// Files unpacked (0 for a single-file artefact).
    files: usize,

    pub fn deinit(self: *Staged) void {
        self.allocator.free(self.dir);
        self.allocator.free(self.path);
        self.* = undefined;
    }
};

pub const StageError = error{
    /// The manifest's `size` is absurd, zero, or does not match what arrived.
    SizeMismatch,
    /// The bytes do not hash to what the manifest promised.
    DigestMismatch,
    /// The tarball holds no `zigame-launch.json`, so it is not a bundle.
    NotABundle,
    /// The artefact URL is not `https://` (see `isSecureUrl`).
    InsecureUrl,
    /// Another copy of the game holds `.update/stage.lock`.
    Busy,
};

pub const StageOptions = struct {
    allocator: Allocator,
    io: std.Io,
    fetcher: Fetcher,
    home: Home,
    version: []const u8,
    target: Target,
};

/// Download the target into the version's folder in its `Home`, verify it,
/// unpack a tarball, and write the marker. Anything that fails leaves the
/// staging folder deleted and no marker — the installed game is never touched.
pub fn stage(options: StageOptions) !Staged {
    const allocator = options.allocator;
    const io = options.io;
    if (options.target.size == 0 or options.target.size > max_artefact_bytes) return StageError.SizeMismatch;
    if (!isSecureUrl(options.target.url)) {
        log.warn("{s}: not https://; refused", .{options.target.url});
        return StageError.InsecureUrl;
    }

    // One staging run at a time: `deleteTree` below would otherwise delete the
    // half-downloaded artefact of a second copy of the game started beside this
    // one (two shortcuts, a relaunch, a second monitor's session...).
    var lock = (try acquireStageLock(allocator, io, options.home)) orelse return StageError.Busy;
    defer lock.release(allocator, io);

    // Before the download: what the player puts there meanwhile is another game.
    const installed = try installedFor(allocator, io, options.home);

    const version_dir = try stagingDir(allocator, options.home, options.version);
    errdefer allocator.free(version_dir);
    try Dir.cwd().deleteTree(io, version_dir);
    try Dir.cwd().createDirPath(io, version_dir);
    errdefer Dir.cwd().deleteTree(io, version_dir) catch {};

    const kind = options.target.kind();
    const artefact_path = try std.fs.path.join(allocator, &.{ version_dir, kind.stagedName() });
    defer allocator.free(artefact_path);

    const digest = try download(allocator, io, options.fetcher, options.target, artefact_path);
    const stat = try Dir.cwd().statFile(io, artefact_path, .{});
    if (stat.size != options.target.size) {
        log.warn("{s}: {d} bytes, the manifest says {d}", .{ options.target.url, stat.size, options.target.size });
        return StageError.SizeMismatch;
    }
    if (!eqlHexDigest(&digest, options.target.sha256)) {
        log.warn("{s}: sha256 {s}, the manifest says {s}", .{ options.target.url, digest, options.target.sha256 });
        return StageError.DigestMismatch;
    }

    var staged = Staged{
        .allocator = allocator,
        .dir = version_dir,
        .path = undefined,
        .kind = kind,
        .bytes = stat.size,
        .files = 0,
    };
    switch (kind) {
        .single_file => staged.path = try allocator.dupe(u8, artefact_path),
        .bundle => {
            const unpacked = try std.fs.path.join(allocator, &.{ version_dir, "bundle" });
            defer allocator.free(unpacked);
            staged.files = try unpackTarGz(allocator, io, artefact_path, unpacked);
            staged.path = (try bundleRootIn(allocator, io, unpacked)) orelse return StageError.NotABundle;
            // The tarball has done its job; the folder is what gets swapped in.
            Dir.cwd().deleteFile(io, artefact_path) catch {};
        },
    }
    errdefer allocator.free(staged.path);

    // What the marker records is what the NEXT START will rename over the
    // running executable, not what came down the wire: for a bundle those are
    // different files (the tarball is unpacked and deleted). `applyPendingIn`
    // re-checks exactly this.
    const swap_path = try swapSourceIn(allocator, io, staged.path, kind);
    defer allocator.free(swap_path);
    const swap_stat = try Dir.cwd().statFile(io, swap_path, .{});
    const swap_digest = if (kind == .single_file) digest else try hashFile(allocator, io, swap_path);

    const marker_path = try relativeSlashPath(allocator, options.home.exe_dir, staged.path);
    defer allocator.free(marker_path);
    {
        // Another start may be putting the version before this one in place, out
        // of its folder, and deletes the marker at its end.
        const swapping = try lockSwap(allocator, io, options.home);
        defer if (swapping) |file| {
            file.unlock(io);
            file.close(io);
        };
        try writePending(allocator, io, options.home, .{
            .zigame_update_pending = format_version,
            .version = options.version,
            .kind = kind.text(),
            .path = marker_path,
            .sha256 = &swap_digest,
            .size = swap_stat.size,
            .for_size = installed.size,
            .for_sha256 = installed.text(),
        });
        sweepVersions(allocator, io, options.home, std.fs.path.basename(version_dir)) catch |err| {
            log.debug("older versions are left in {s} ({s})", .{ dir_name, @errorName(err) });
        };
    }
    log.info("staged {s} ({d} bytes) in {s}", .{ options.version, staged.bytes, staged.dir });
    return staged;
}

/// The size and digest of a file, or of none.
const Print = struct {
    size: u64 = 0,
    sha256: [Sha256.digest_length * 2]u8 = @splat('0'),

    fn text(self: *const Print) []const u8 {
        return if (self.size > 0) &self.sha256 else "";
    }

    /// From a marker; one whose digest is none is none.
    fn from(size: u64, sha256: []const u8) Print {
        var print: Print = .{ .size = size };
        if (sha256.len != print.sha256.len) return .{};
        @memcpy(&print.sha256, sha256);
        return print;
    }
};

/// The game of one file a version is fetched for. None for a folder: that one
/// has a place of its own. None either while the file cannot be read.
fn installedFor(allocator: Allocator, io: std.Io, home: Home) error{OutOfMemory}!Print {
    if (home.one_file.len == 0) return .{};
    const path = try std.fs.path.join(allocator, &.{ home.exe_dir, home.one_file });
    defer allocator.free(path);
    const stat = Dir.cwd().statFile(io, path, .{}) catch return .{};
    return .{ .size = stat.size, .sha256 = hashFile(allocator, io, path) catch return .{} };
}

/// The staged file that gets renamed over the running executable: the artefact
/// itself for `single_file`, the launcher inside the folder for `bundle`.
/// Caller frees.
fn swapSourceIn(allocator: Allocator, io: std.Io, staged_path: []const u8, kind: Kind) ![]u8 {
    return switch (kind) {
        .single_file => try allocator.dupe(u8, staged_path),
        .bundle => (try executableIn(allocator, io, staged_path)) orelse StageError.NotABundle,
    };
}

/// The `.update/stage.lock` file while this process holds it.
const StageLock = struct {
    file: std.Io.File,
    path: []u8,

    fn release(self: *StageLock, allocator: Allocator, io: std.Io) void {
        // Gone before it is let go: whoever has it open looks again (`takeStageLock`).
        Dir.cwd().deleteFile(io, self.path) catch |err| {
            log.debug("{s}: not removed ({s}); the next one takes it over", .{ self.path, @errorName(err) });
        };
        self.file.close(io);
        allocator.free(self.path);
        self.* = undefined;
    }
};

/// Take `.update/stage.lock`, or null when another copy holds it. One that
/// nobody holds any more was left by a game that was closed while it
/// downloaded, and is taken over.
fn acquireStageLock(allocator: Allocator, io: std.Io, home: Home) !?StageLock {
    const dir = try home.path(allocator, "");
    defer allocator.free(dir);
    try Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(allocator, &.{ dir, stage_lock_name });
    errdefer allocator.free(path);
    for (0..3) |_| switch (try takeStageLock(io, path)) {
        .taken => |file| return .{ .file = file, .path = path },
        .gone => {},
        .held => break,
    };
    allocator.free(path);
    return null;
}

fn takeStageLock(io: std.Io, path: []const u8) !union(enum) { taken: std.Io.File, held, gone } {
    const cwd = Dir.cwd();
    const made: ?std.Io.File = cwd.createFile(io, path, .{ .exclusive = true, .read = true }) catch |err| switch (err) {
        error.PathAlreadyExists => null,
        else => |other| return other,
    };
    const file = made orelse cwd.openFile(io, path, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => return .gone,
        // On Windows, one that is being deleted.
        error.AccessDenied, error.FileBusy => return .held,
        else => |other| return other,
    };
    var ours = false;
    defer if (!ours) file.close(io);
    // A disk may keep no locks, as a share: there the file is all there is, and its age.
    var locks = true;
    // A new one is nobody's: another copy looks into it for a moment at most.
    if (made != null) file.lock(io, .exclusive) catch |err| {
        if (err == error.Canceled) return err;
        locks = false;
    } else {
        const free = file.tryLock(io, .exclusive) catch |err| no_locks: {
            if (err == error.Canceled) return err;
            locks = false;
            break :no_locks true;
        };
        if (!free) return .held;
        // Whoever had it deleted it meanwhile, and another one may lie there now.
        const held = try file.stat(io);
        const there = cwd.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .gone,
            else => |other| return other,
        };
        if (held.inode != there.inode) return .gone;
        if (held.size == 0 or !locks) {
            const age_ms = std.Io.Clock.now(.real, io).toMilliseconds() - held.mtime.toMilliseconds();
            if (age_ms < stage_lock_stale_ms) return .held;
            log.warn("{s}: {d} minutes old; taking it over", .{ path, @divTrunc(age_ms, 60_000) });
        }
    }
    if (locks) try file.writePositionalAll(io, stage_lock_mark, 0);
    const ahead_ms: i96 = if (locks) stage_lock_ahead_ms else 0;
    const ahead: std.Io.Timestamp = .fromNanoseconds(std.Io.Clock.now(.real, io).toNanoseconds() + ahead_ms * std.time.ns_per_ms);
    file.setTimestamps(io, .{ .access_timestamp = .{ .new = ahead }, .modify_timestamp = .{ .new = ahead } }) catch |err| {
        log.debug("{s}: not dated ahead ({s})", .{ path, @errorName(err) });
    };
    ours = true;
    return .{ .taken = file };
}

/// Delete every version's folder but `kept`, the one the marker means: one that a
/// newer version replaced before it was put in place, or whose download was cut.
/// Each is as big as the game.
fn sweepVersions(allocator: Allocator, io: std.Io, home: Home, kept: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Dir.cwd().openDir(io, try home.path(arena, ""), .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory or std.mem.eql(u8, entry.name, kept)) continue;
        // In a folder's: the own place of a game of one file that lies beside it, or is being swapped there.
        const beside = try std.fs.path.join(arena, &.{ home.exe_dir, entry.name });
        if (home.one_file.len == 0 and (exists(io, beside) or exists(io, try std.mem.concat(arena, u8, &.{ beside, old_suffix })))) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    for (names.items) |name| dir.deleteTree(io, name) catch |err| {
        log.debug("{s}: left in {s} ({s})", .{ name, dir_name, @errorName(err) });
    };
}

/// Delete what is left of a version that is in place, or is dropped. Where that
/// fails it costs disk, not correctness, and only until the next version comes.
fn dropVersion(allocator: Allocator, io: std.Io, home: Home, version: []const u8) void {
    const version_dir = stagingDir(allocator, home, version) catch return;
    defer allocator.free(version_dir);
    Dir.cwd().deleteTree(io, version_dir) catch {};
}

/// The version's folder, whose name is the version made safe for one.
fn stagingDir(allocator: Allocator, home: Home, version: []const u8) ![]u8 {
    var buffer: [64]u8 = undefined;
    var length: usize = 0;
    for (version) |byte| {
        if (length == buffer.len) break;
        buffer[length] = switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_', '+' => byte,
            else => '_',
        };
        length += 1;
    }
    // Dots alone are another folder's name.
    const usable = std.mem.trimStart(u8, buffer[0..length], ".").len > 0;
    return home.path(allocator, if (usable) buffer[0..length] else "unknown");
}

/// Stream the artefact to `path`, hashing as it goes, and stop one byte past
/// `target.size`. Returns the hex digest; the caller compares it and the size.
/// Shared with `runtimes.zig`, which fetches a pinned runtime the same way.
pub fn download(
    allocator: Allocator,
    io: std.Io,
    fetcher: Fetcher,
    target: Target,
    path: []const u8,
) ![Sha256.digest_length * 2]u8 {
    var received: u64 = 0;
    return downloadCounting(allocator, io, fetcher, target, path, &received, null);
}

/// `download`, and `received` is how many bytes the server sent before it
/// stopped or was stopped: more than `target.size` means the size guard cut a
/// download longer than its manifest says (a failed write, not a full disk).
/// `watch`, when given, is told the bytes as they arrive and can stop it.
pub fn downloadCounting(
    allocator: Allocator,
    io: std.Io,
    fetcher: Fetcher,
    target: Target,
    path: []const u8,
    received: *u64,
    watch: ?*Watch,
) ![Sha256.digest_length * 2]u8 {
    const buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(buffer);
    const hash_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(hash_buffer);
    // What has come counts once this is full: small enough that a slow line
    // fills it well within `download_stall_ms`.
    const guard_buffer = try allocator.alloc(u8, 8 * 1024);
    defer allocator.free(guard_buffer);

    var file = try Dir.cwd().createFile(io, path, .{ .permissions = .executable_file });
    defer file.close(io);
    var file_writer = file.writer(io, buffer);
    var hashed = std.Io.Writer.Hashed(Sha256).initHasher(&file_writer.interface, Sha256.init(.{}), hash_buffer);
    // One byte more than promised is already a broken download: stop there.
    var guard = Guarded.init(&hashed.writer, target.size, guard_buffer);
    guard.watch = watch;
    if (watch) |told| told.tellTotal(target.size);
    defer received.* = guard.written + guard.writer.end;

    try fetcher.fetchWithin(target.url, &guard.writer, .{ .watch = watch, .arrived = &guard.arrived });
    try guard.writer.flush();
    try hashed.writer.flush();
    try file_writer.end();

    var digest: [Sha256.digest_length * 2]u8 = undefined;
    _ = std.fmt.bufPrint(&digest, "{x}", .{hashed.hasher.finalResult()}) catch unreachable;
    return digest;
}

/// Hex comparison that does not care about case and is not fooled by length.
fn eqlHexDigest(actual: []const u8, expected: []const u8) bool {
    if (actual.len != expected.len) return false;
    for (actual, expected) |left, right| {
        if (std.ascii.toLower(left) != std.ascii.toLower(right)) return false;
    }
    return true;
}

/// Unpack a `.tar.gz` (or plain `.tar`) into `destination`. The same ustar
/// reader `--single-file` extraction uses, with this pin's gzip decompressor in
/// front of it (`targz.zig` writes what this reads).
pub fn unpackTarGz(allocator: Allocator, io: std.Io, archive_path: []const u8, destination: []const u8) !usize {
    const read_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(read_buffer);
    const file_buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(file_buffer);

    var file = try Dir.cwd().openFile(io, archive_path, .{});
    defer file.close(io);
    var reader = file.reader(io, read_buffer);

    const gzipped = std.mem.endsWith(u8, archive_path, ".gz");
    var window: []u8 = &.{};
    defer allocator.free(window);
    var decompress: ?*std.compress.flate.Decompress = null;
    defer if (decompress) |handle| allocator.destroy(handle);
    if (gzipped) {
        window = try allocator.alloc(u8, std.compress.flate.max_window_len);
        const handle = try allocator.create(std.compress.flate.Decompress);
        handle.* = .init(&reader.interface, .gzip, window);
        decompress = handle;
    }
    const source = if (decompress) |handle| &handle.reader else &reader.interface;

    try Dir.cwd().createDirPath(io, destination);
    var target = try Dir.cwd().openDir(io, destination, .{});
    defer target.close(io);

    var entries = archive.Reader{ .in = source };
    var files: usize = 0;
    while (try entries.next()) |entry| {
        switch (entry.kind) {
            .directory => try target.createDirPath(io, entry.path),
            .file => {
                if (std.fs.path.dirname(entry.path)) |parent| try target.createDirPath(io, parent);
                var out = try target.createFile(io, entry.path, .{
                    .permissions = if (entry.executable) .executable_file else .default_file,
                });
                defer out.close(io);
                var writer = out.writer(io, file_buffer);
                try entries.streamEntry(&writer.interface);
                try writer.end();
                files += 1;
            },
            .other => log.warn("{s}: skipped (not a file)", .{entry.path}),
        }
    }
    return files;
}

/// The folder inside an unpacked tarball that holds `zigame-launch.json`: the
/// root itself, or its single top-level folder (which is how `targz.zig` writes
/// a bundle). Null when there is none. Caller frees.
fn bundleRootIn(allocator: Allocator, io: std.Io, root: []const u8) !?[]u8 {
    if (hasLaunchFile(allocator, io, root)) return try allocator.dupe(u8, root);
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const candidate = try std.fs.path.join(allocator, &.{ root, entry.name });
        if (hasLaunchFile(allocator, io, candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

fn hasLaunchFile(allocator: Allocator, io: std.Io, dir: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ dir, launch_mod.file_name }) catch return false;
    defer allocator.free(path);
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// `full` relative to `base`, `/`-separated (what the marker stores, so it
/// reads the same on every platform). Caller frees.
fn relativeSlashPath(allocator: Allocator, base: []const u8, full: []const u8) ![]u8 {
    // The root of a drive ends with its separator (`E:\`), any other folder does not.
    const relative = if (full.len > base.len and std.mem.startsWith(u8, full, base))
        std.mem.trimStart(u8, full[base.len..], "/\\")
    else
        full;
    const owned = try allocator.dupe(u8, relative);
    for (owned) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    return owned;
}

/// Whole or not at all: on a full disk the one before stays.
fn writePending(allocator: Allocator, io: std.Io, home: Home, pending: Pending) !void {
    const dir = try home.path(allocator, "");
    defer allocator.free(dir);
    try Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(allocator, &.{ dir, pending_name });
    defer allocator.free(path);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(pending, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try whole_file.replace(io, path, out.written(), .{});
}

/// Read the marker, or null when there is none (or it is not ours).
pub fn readPending(allocator: Allocator, io: std.Io, home: Home) !?std.json.Parsed(Pending) {
    const path = try home.path(allocator, pending_name);
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_manifest_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(bytes);
    var parsed = std.json.parseFromSlice(Pending, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;
    if (parsed.value.zigame_update_pending != format_version or parsed.value.path.len == 0) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

// ─── The swap ────────────────────────────────────────────────────────────────

/// Longest version string `Swap.version()` keeps its own copy of. Versions are
/// short semver strings; anything past this only shortens what gets logged.
pub const max_swap_version_len: usize = 64;

/// What `applyPendingIn` did.
pub const Swap = struct {
    /// True when a new version is now in place.
    swapped: bool = false,
    /// True when the marker is gone too: a program that is started now does not
    /// swap this version in again.
    settled: bool = false,
    kind: Kind = .single_file,
    /// Whether it waited in the own place of a game of one file (`Home`).
    one_file: bool = false,
    /// Files replaced beside the executable (the launch file, `game/`).
    replaced: usize = 0,
    /// The new launcher, as its marker had it (`takeBack`).
    size: u64 = 0,
    sha256: [Sha256.digest_length * 2]u8 = @splat('0'),
    /// The game of one file it was fetched for, as its marker had it.
    installed: Print = .{},
    /// The name of what lies beside a game of one file and keeps a version out
    /// that is a folder. Once a version, for the player to be told; null after it.
    in_the_way: ?[]const u8 = null,
    /// The version that was swapped in, copied out of the marker before it is
    /// freed — a borrowed slice cannot survive the `defer parsed.deinit()` that
    /// runs on the way out of `applyPendingIn`. Read through `version()`.
    version_buffer: [max_swap_version_len]u8 = undefined,
    version_len: usize = 0,

    /// The version that was swapped in, or that is kept out ("" when neither).
    pub fn version(self: *const Swap) []const u8 {
        return self.version_buffer[0..self.version_len];
    }

    fn withVersion(base: Swap, text: []const u8) Swap {
        var result = base;
        result.version_len = @min(text.len, result.version_buffer.len);
        @memcpy(result.version_buffer[0..result.version_len], text[0..result.version_len]);
        return result;
    }
};

/// **The swap**, run before anything else at start.
///
/// Windows cannot delete or overwrite a running executable, but it *can* rename
/// one — which is the whole trick, and the reason this leaves a `<Name>.old`
/// behind for `sweepIn` to remove on the start after that (Chrome and VS Code
/// do the same). On Linux and macOS a running binary can simply be replaced;
/// renaming first works there too, so there is one code path.
///
/// Order: rename the running executable aside, move the new one in; for a
/// folder bundle `swapBundle`. Best-effort throughout: a failure logs, leaves
/// a game that plays, and leaves the marker, so the next start tries again.
/// Afterwards the process is still the old version's program: the caller starts
/// the new one (`cli/launched_game.playSwapped`). So it is for a start that
/// came while another one swapped: it waits, and finds the new version there.
pub fn applyPendingIn(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8) Swap {
    const home = Home.waiting(allocator, io, exe_dir, exe_name) orelse return .{};
    const lock = lockSwap(allocator, io, home) catch {
        log.warn("this start plays what is there, and puts no new version in its place", .{});
        return .{};
    };
    defer if (lock) |file| {
        file.unlock(io);
        file.close(io);
    };
    if (!hasMarker(allocator, io, home)) return .{ .swapped = true, .settled = true };
    var parsed = (readPending(allocator, io, home) catch return .{}) orelse return .{};
    defer parsed.deinit();
    var pending = parsed.value;

    const staged = std.fs.path.join(allocator, &.{ exe_dir, pending.path }) catch return .{};
    defer allocator.free(staged);
    Dir.cwd().access(io, staged, .{}) catch {
        log.warn("update {s}: {s} is gone; the marker is dropped", .{ pending.version, staged });
        askAgain(allocator, io, home, pending);
        _ = clearPending(allocator, io, home);
        dropVersion(allocator, io, home, pending.version);
        return .{};
    };

    const kind: Kind = if (std.mem.eql(u8, pending.kind, Kind.bundle.text())) .bundle else .single_file;

    if (!(isInstalled(allocator, io, exe_dir, exe_name, pending) orelse return .{})) {
        log.warn("update {s}: {s} is another game now, or a newer copy; the version that waited for the one before is dropped", .{ pending.version, exe_name });
        if (kind == .bundle) takeBackGame(allocator, io, exe_dir, staged);
        _ = clearPending(allocator, io, home);
        dropVersion(allocator, io, home, pending.version);
        return .{};
    }

    // The staging folder has been sitting on disk since the last run, so what
    // is about to be renamed over the running executable is checked again
    // against what the (signed) manifest promised, exactly as `stage` did.
    verifyStaged(allocator, io, exe_dir, exe_name, staged, kind, pending) catch |err| {
        log.warn("update {s}: the staged build no longer matches the manifest ({s}); it is dropped", .{ pending.version, @errorName(err) });
        if (kind == .bundle) takeBackGame(allocator, io, exe_dir, staged);
        askAgain(allocator, io, home, pending);
        _ = clearPending(allocator, io, home);
        dropVersion(allocator, io, home, pending.version);
        return .{};
    };

    // Before anything is moved, so that a start that is stopped halfway is ended
    // by the next one. A disk that has no room for it has none for `takeBack`.
    if (kind == .bundle and !pending.begun) {
        pending.begun = !olderBegan(allocator, io, exe_dir, staged);
        writePending(allocator, io, home, pending) catch |err| {
            log.warn("update {s}: not swapped in, {s} cannot be written ({s}); the next start tries again", .{ pending.version, pending_name, @errorName(err) });
            return .{};
        };
    }

    var in_the_way: ?[]const u8 = null;
    const result = swapIn(allocator, io, exe_dir, exe_name, staged, kind, pending.begun, &in_the_way) catch |err| {
        log.warn("update {s}: not swapped in ({s}); the next start tries again", .{ pending.version, @errorName(err) });
        return if (in_the_way) |name| keptOut(allocator, io, home, pending, name) else .{};
    };

    const settled = clearPending(allocator, io, home);
    // The staged copy has been moved into place; what is left of its folder is
    // scaffolding.
    dropVersion(allocator, io, home, pending.version);
    log.info("update {s} swapped in ({d} files replaced)", .{ pending.version, result });
    // Copied into `Swap`'s own memory now, while `pending.version` is still
    // valid — the `defer` above already ran `clearPending` but not
    // `parsed.deinit()`, which is still pending and would otherwise free the
    // bytes this slice points to before the caller ever saw them.
    var swap: Swap = .{ .swapped = true, .settled = settled, .kind = kind, .one_file = home.one_file.len > 0, .replaced = result, .size = pending.size, .installed = .from(pending.for_size, pending.for_sha256) };
    // `verifyStaged` compared it with a whole digest.
    @memcpy(&swap.sha256, pending.sha256);
    return Swap.withVersion(swap, pending.version);
}

/// Whether the launcher is still the one the version was fetched for, or that
/// version's own: a start that was stopped put it in place. Null when it cannot
/// be read now.
fn isInstalled(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, pending: Pending) ?bool {
    if (pending.for_size == 0) return true;
    const live = std.fs.path.join(allocator, &.{ exe_dir, exe_name }) catch return null;
    defer allocator.free(live);
    if (isThatFile(allocator, io, live, pending.for_size, pending.for_sha256) orelse return null) return true;
    return isThatFile(allocator, io, live, pending.size, pending.sha256);
}

/// A version that `name` beside the game keeps out. The marker remembers that the
/// player is told: every start would say it again.
fn keptOut(allocator: Allocator, io: std.Io, home: Home, pending: Pending, name: []const u8) Swap {
    if (pending.told) return .{};
    var marker = pending;
    marker.told = true;
    writePending(allocator, io, home, marker) catch |err| {
        log.debug("{s}: not written ({s}), so nobody is told", .{ pending_name, @errorName(err) });
        return .{};
    };
    return Swap.withVersion(.{ .in_the_way = name }, pending.version);
}

/// The new version's program does not start. So the one before it goes back in
/// its place, or the player's next double click starts nothing, and the new one
/// goes back to where it waited, with its marker: that is how a swap looks that
/// was stopped before the launcher, and the next start ends it. The process that
/// asks is still the old program, and plays.
///
/// The marker first. Where it cannot be written nothing is moved, and the new
/// version stays whole: an old launcher in a folder that says the new version
/// would never be given the new one.
pub fn takeBack(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, swap: Swap) void {
    takeBackLauncher(allocator, io, exe_dir, exe_name, swap) catch |err| {
        log.warn("update {s}: the program before it is not back in its place ({s})", .{ swap.version(), @errorName(err) });
    };
}

fn takeBackLauncher(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, swap: Swap) !void {
    // Another start put it in place, and does this too.
    if (swap.version().len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home: Home = .{ .exe_dir = exe_dir, .one_file = if (swap.one_file) exe_name else "" };
    const lock = try lockSwap(arena, io, home);
    defer if (lock) |file| {
        file.unlock(io);
        file.close(io);
    };
    const live = try std.fs.path.join(arena, &.{ exe_dir, exe_name });
    const aside = try std.fmt.allocPrint(arena, "{s}{s}", .{ live, old_suffix });
    if (!exists(io, aside)) return;

    const version_dir = try stagingDir(arena, home, swap.version());
    const staged, const launcher = switch (swap.kind) {
        .single_file => blk: {
            const artefact = try std.fs.path.join(arena, &.{ version_dir, swap.kind.stagedName() });
            break :blk .{ artefact, artefact };
        },
        .bundle => blk: {
            const root = try std.fs.path.join(arena, &.{ version_dir, "bundle" });
            break :blk .{ root, try std.fs.path.join(arena, &.{ root, exe_name }) };
        },
    };
    // A virus scanner may have taken it away. Then it is fetched again.
    var there = exists(io, live);
    if (there) {
        try writePending(arena, io, home, .{
            .zigame_update_pending = format_version,
            .version = swap.version(),
            .kind = swap.kind.text(),
            .path = try relativeSlashPath(arena, exe_dir, staged),
            .sha256 = &swap.sha256,
            .size = swap.size,
            .begun = true,
            .for_size = swap.installed.size,
            .for_sha256 = swap.installed.text(),
        });
        try Dir.cwd().createDirPath(io, std.fs.path.dirname(launcher).?);
        renameHeld(arena, io, live, launcher) catch |err| if (err == error.FileNotFound) {
            there = false;
        } else return err;
    }
    renameHeld(arena, io, aside, live) catch |err| {
        if (there) rename_running.rename(arena, io, launcher, live) catch {};
        return err;
    };
    if (!there) {
        _ = clearPending(arena, io, home);
        Dir.cwd().deleteTree(io, version_dir) catch {};
        if (swap.kind == .bundle) sayOlder(arena, io, exe_dir) catch |err| {
            log.warn("{s}: still says {s} ({s}), so that version is not fetched again", .{ launch_mod.file_name, swap.version(), @errorName(err) });
        };
    }
    log.warn("update {s}: the program before it is back in its place, and the next start tries again", .{swap.version()});
}

/// A folder's version that was begun and is dropped: its launch file may say that version by now.
fn askAgain(allocator: Allocator, io: std.Io, home: Home, pending: Pending) void {
    if (!pending.begun or home.one_file.len > 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    sayOlder(arena_state.allocator(), io, home.exe_dir) catch |err| {
        log.warn("{s}: may still say {s} ({s})", .{ launch_mod.file_name, pending.version, @errorName(err) });
    };
}

/// The launch file of a folder that has no launcher of its version any more says
/// the oldest one: the next check goes by it, and fetches the whole folder.
fn sayOlder(arena: Allocator, io: std.Io, exe_dir: []const u8) !void {
    const path = try std.fs.path.join(arena, &.{ exe_dir, launch_mod.file_name });
    const bytes = try Dir.cwd().readFileAlloc(io, path, arena, .limited(launch_mod.max_bytes));
    var document = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    if (document != .object) return error.NotALaunchFile;
    try document.object.put(arena, "version", .{ .string = unknown_version });
    try whole_file.replace(io, path, try std.json.Stringify.valueAlloc(arena, document, .{ .whitespace = .indent_2 }), .{});
}

/// `rename_running`, asked again for a file that a virus scanner still has open.
fn renameHeld(allocator: Allocator, io: std.Io, from: []const u8, to: []const u8) rename_running.Error!void {
    var tries: held_file.Tries = .{};
    while (true) return rename_running.rename(allocator, io, from, to) catch |err| if (tries.again(io, err)) continue else return err;
}

/// Re-check the staged file against the marker's `size` and `sha256` before it
/// is renamed over the running executable. A marker with no `size` (written by
/// a build from before this check existed) is refused: an unverifiable swap is
/// exactly what this is here to prevent.
///
/// A bundle without a launcher is one whose swap was stopped after it: then the
/// installed launcher has to be the one the marker means, and the rest follows.
/// So a new launcher also ends what an old one began: up to zigame 1.0.1 it
/// went first, and `game/` could be refused after it.
fn verifyStaged(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, staged: []const u8, kind: Kind, pending: Pending) !void {
    if (pending.size == 0 or pending.sha256.len == 0) return error.MarkerNotVerifiable;
    const swap_path = swapSourceIn(allocator, io, staged, kind) catch |err| switch (err) {
        StageError.NotABundle => try std.fs.path.join(allocator, &.{ exe_dir, exe_name }),
        else => return err,
    };
    defer allocator.free(swap_path);
    const stat = try Dir.cwd().statFile(io, swap_path, .{});
    if (stat.size != pending.size) {
        log.warn("{s}: {d} bytes, the marker says {d}", .{ swap_path, stat.size, pending.size });
        return StageError.SizeMismatch;
    }
    const digest = try hashFile(allocator, io, swap_path);
    if (!eqlHexDigest(&digest, pending.sha256)) {
        log.warn("{s}: sha256 {s}, the marker says {s}", .{ swap_path, digest, pending.sha256 });
        return StageError.DigestMismatch;
    }
}

fn swapIn(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, staged: []const u8, kind: Kind, begun: bool, in_the_way: *?[]const u8) !usize {
    return switch (kind) {
        .single_file => swapExecutable(allocator, io, exe_dir, exe_name, staged),
        .bundle => swapBundle(allocator, io, exe_dir, exe_name, staged, begun, in_the_way),
    };
}

/// Move `staged` over `<exe_dir>/<exe_name>`, keeping the old one as
/// `<exe_name>.old` (it is still running; the next start deletes it).
///
/// ⚠ Every rename here goes through `rename_running`, never `Dir.rename`: on
/// Windows std's rename asks for write access, which a running image refuses
/// (`FileBusy`), so the swap could never move the executable it exists to move.
fn swapExecutable(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, staged: []const u8) !usize {
    const live = try std.fs.path.join(allocator, &.{ exe_dir, exe_name });
    defer allocator.free(live);
    const aside = try std.fmt.allocPrint(allocator, "{s}{s}", .{ live, old_suffix });
    defer allocator.free(aside);
    Dir.cwd().deleteFile(io, aside) catch {};
    try rename_running.rename(allocator, io, live, aside);
    rename_running.rename(allocator, io, staged, live) catch |err| {
        // Put the game back rather than leave the folder without a launcher.
        rename_running.rename(allocator, io, aside, live) catch {};
        return err;
    };
    return 1;
}

/// The folder-bundle swap, in this order:
///
///   1. `game/`, the one that can be refused: on Windows as long as a file in
///      it is open, in a second copy that still plays or in a virus scanner.
///      The old one lies in the staging folder until the end;
///   2. the launcher. When it is refused, the old `game/` goes back;
///   3. `zigame-launch.json`, which says the version, so nobody takes the
///      folder for the new one before it is;
///   4. the licences, credits and icons (`beside_dir`).
///
/// A start that is stopped anywhere in it leaves the marker, and the next one
/// does what is left. `begun` is the marker's: false when zigame 1.0.1 began it.
/// `in_the_way` is what it would replace and may not.
fn swapBundle(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, staged_root: []const u8, begun: bool, in_the_way: *?[]const u8) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    in_the_way.* = try inTheWay(arena, io, exe_dir, exe_name, staged_root);
    if (in_the_way.*) |name| {
        log.warn("{s} in {s} is not this game's, and the update would replace it", .{ name, exe_dir });
        return error.PathAlreadyExists;
    }
    // Null when it was put in place by a start that was stopped (`verifyStaged`).
    const staged_exe = try executableIn(arena, io, staged_root);
    const game: GameSwap = try .of(arena, exe_dir, staged_root);
    const kept_by_older: []const []const u8 = if (begun) &.{} else try keptByOlder(arena, io, exe_dir, staged_root);
    try game.do(io);
    var replaced: usize = 1;
    if (staged_exe) |path| replaced += swapExecutable(arena, io, exe_dir, exe_name, path) catch |err| {
        game.undo(io);
        return err;
    };
    replaced += try replaceFile(arena, io, staged_root, exe_dir, launch_mod.file_name);
    const beside = try std.fs.path.join(arena, &.{ staged_root, beside_dir });
    for (beside_files) |name| {
        // The new version is in place and whole: without this it has the old one's text or picture.
        replaced += replaceFile(arena, io, beside, exe_dir, name) catch |err| blk: {
            log.warn("{s} of the update was not put in place ({s})", .{ name, @errorName(err) });
            break :blk 0;
        };
    }
    for (kept_by_older) |path| Dir.cwd().deleteTree(io, path) catch {};
    return replaced;
}

/// Whether zigame 1.0.1 began to put this folder in place, and was stopped: it
/// put the launcher there first. A swap of this one has the old `game/` aside by
/// then, and its marker says that it has begun.
fn olderBegan(allocator: Allocator, io: std.Io, exe_dir: []const u8, staged_root: []const u8) bool {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if ((executableIn(arena, io, staged_root) catch return false) != null) return false;
    const game = GameSwap.of(arena, exe_dir, staged_root) catch return false;
    return !exists(io, game.aside);
}

/// The old files zigame 1.0.1 kept beside the new ones. Only of what it had begun
/// to replace: any other `game.old` is the player's.
fn keptByOlder(arena: Allocator, io: std.Io, exe_dir: []const u8, staged_root: []const u8) error{OutOfMemory}![]const []const u8 {
    if (!olderBegan(arena, io, exe_dir, staged_root)) return &.{};
    var kept: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ launch_mod.default_project_dir, launch_mod.file_name }) |name| {
        const installed = try std.fs.path.join(arena, &.{ exe_dir, name });
        const untouched = exists(io, installed) and exists(io, try std.fs.path.join(arena, &.{ staged_root, name }));
        if (!untouched) try kept.append(arena, try std.mem.concat(arena, u8, &.{ installed, old_suffix }));
    }
    return kept.items;
}

/// The name of what a staged bundle would replace beside a game of one file. That
/// game has nothing beside it but its licences, so it is somebody else's: the game
/// may lie in a downloads folder. Null when nothing is there, or when it is the
/// folder this copy once was (`isItsOwnFolder`). What a start that was stopped
/// has put in place already is not staged any more, and not looked at.
fn inTheWay(arena: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, staged_root: []const u8) !?[]const u8 {
    switch (carries(arena, io, try std.fs.path.join(arena, &.{ exe_dir, exe_name }))) {
        .nothing => return null,
        .game => {},
        // It may be one file, and what lies beside it the player's.
        .unreadable => return error.FileBusy,
    }
    if (try isItsOwnFolder(arena, io, exe_dir, exe_name, staged_root)) return null;
    const beside = try std.fs.path.join(arena, &.{ staged_root, beside_dir });
    const parts = [_][]const u8{ launch_mod.default_project_dir, launch_mod.file_name };
    for (parts) |name| if (try taken(arena, io, staged_root, exe_dir, name) != null) return name;
    for (beside_files) |name| {
        const path = try taken(arena, io, beside, exe_dir, name) orelse continue;
        if (!isLicence(io, path)) return name;
    }
    return null;
}

/// Whether the game folder beside a game of one file is this copy's own, from
/// before its next version came as one file: that one only took the launcher's
/// place, and nothing uses the rest any more. The folder is of the same game (the
/// key its versions are signed with, and where it looks for them or what it is
/// called), and its launcher had the name this one has. One that has another name
/// is a copy beside that folder, whose own launcher still plays it.
fn isItsOwnFolder(arena: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8, staged_root: []const u8) error{OutOfMemory}!bool {
    const launcher = (executableIn(arena, io, staged_root) catch return false) orelse return false;
    if (!std.mem.eql(u8, std.fs.path.basename(launcher), exe_name)) return false;
    const older = try launchFileIn(arena, io, exe_dir) orelse return false;
    const next = try launchFileIn(arena, io, staged_root) orelse return false;
    const from = older.update orelse return false;
    const to = next.update orelse return false;
    if (from.public_key.len == 0 or !std.mem.eql(u8, from.public_key, to.public_key)) return false;
    return std.mem.eql(u8, from.url, to.url) or (older.title.len > 0 and std.mem.eql(u8, older.title, next.title));
}

fn launchFileIn(arena: Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}!?*const launch_mod.Config {
    const found = launch_mod.findIn(arena, io, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const there = try arena.create(launch_mod.Found);
    there.* = found orelse return null;
    return there.config();
}

/// Whether it is one of the two files `zigame build --single-file` puts beside a
/// game. Another program's notices can have the same name: zigame's name zigame.
fn isLicence(io: std.Io, path: []const u8) bool {
    const name = std.fs.path.basename(path);
    if (std.mem.eql(u8, name, notices.license_name)) return true;
    if (!std.mem.eql(u8, name, notices.notices_name)) return false;
    var buffer: [128]u8 = undefined;
    const start = Dir.cwd().readFile(io, path, &buffer) catch return false;
    return std.mem.indexOf(u8, start, "zigame") != null;
}

/// `<to>/<name>` when it is there, and `<from>` has one to put in its place.
fn taken(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
    if (!exists(io, try std.fs.path.join(arena, &.{ from, name }))) return null;
    const path = try std.fs.path.join(arena, &.{ to, name });
    return if (exists(io, path)) path else null;
}

/// What an executable carries: its game, whole or damaged, or nothing, as the
/// launcher of a folder. A virus scanner may let nobody read it for a moment.
const Carries = enum { game, nothing, unreadable };

fn carries(arena: Allocator, io: std.Io, path: []const u8) Carries {
    var tries: held_file.Tries = .{};
    var file = while (true) break Dir.cwd().openFile(io, path, .{}) catch |err| {
        // On its way out while another start swaps.
        if (err == error.FileNotFound) return .nothing;
        if (tries.again(io, err)) continue;
        return .unreadable;
    };
    defer file.close(io);
    var reader = file.reader(io, arena.alloc(u8, buffer_len) catch return .unreadable);
    return switch (single_file.locate(&reader) catch return .unreadable) {
        .none => .nothing,
        .payload, .damaged => .game,
    };
}

/// `game/` of a staged bundle and the installed one. The installed one is moved
/// into the staging folder, not renamed beside the launcher: what lies there is
/// surely this swap's, and goes with the folder at the end. An empty one there
/// says that none was installed, as beside a game of one file.
const GameSwap = struct {
    staged: []const u8,
    installed: []const u8,
    aside: []const u8,

    fn of(arena: Allocator, exe_dir: []const u8, staged_root: []const u8) error{OutOfMemory}!GameSwap {
        return .{
            .staged = try std.fs.path.join(arena, &.{ staged_root, launch_mod.default_project_dir }),
            .installed = try std.fs.path.join(arena, &.{ exe_dir, launch_mod.default_project_dir }),
            .aside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(staged_root) orelse ".", ".old-game" }),
        };
    }

    /// Put the staged one in place. What a start that was stopped has done of
    /// it is not done again.
    fn do(self: *const GameSwap, io: std.Io) !void {
        if (!exists(io, self.staged)) return;
        if (exists(io, self.installed)) {
            Dir.cwd().deleteTree(io, self.aside) catch {};
            try Dir.cwd().rename(self.installed, Dir.cwd(), self.aside, io);
        } else try Dir.cwd().createDirPath(io, self.aside);
        Dir.cwd().rename(self.staged, Dir.cwd(), self.installed, io) catch |err| {
            self.undo(io);
            return err;
        };
    }

    /// The old one in its place again, and the new one where it was staged.
    fn undo(self: *const GameSwap, io: std.Io) void {
        if (!exists(io, self.aside)) return;
        if (exists(io, self.installed)) Dir.cwd().rename(self.installed, Dir.cwd(), self.staged, io) catch return;
        if (isEmptyFolder(io, self.aside)) return Dir.cwd().deleteDir(io, self.aside) catch {};
        Dir.cwd().rename(self.aside, Dir.cwd(), self.installed, io) catch |err| {
            log.warn("{s}: not put back ({s})", .{ self.installed, @errorName(err) });
        };
    }
};

/// Before a staged bundle is dropped: when its `game/` is in place and its
/// launcher is not, the old `game/` goes back to the old launcher.
fn takeBackGame(allocator: Allocator, io: std.Io, exe_dir: []const u8, staged_root: []const u8) void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const staged_exe = executableIn(arena_state.allocator(), io, staged_root) catch return;
    if (staged_exe == null) return;
    const game = GameSwap.of(arena_state.allocator(), exe_dir, staged_root) catch return;
    game.undo(io);
}

fn isEmptyFolder(io: std.Io, path: []const u8) bool {
    var folder = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer folder.close(io);
    var entries = folder.iterate();
    return (entries.next(io) catch return false) == null;
}

fn exists(io: std.Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Move the file `<from>/<name>` over `<to>/<name>`, in one step. Returns 1
/// when it did, 0 when the staged bundle simply does not carry it.
fn replaceFile(arena: Allocator, io: std.Io, from: []const u8, to: []const u8, name: []const u8) !usize {
    const source = try std.fs.path.join(arena, &.{ from, name });
    if (!exists(io, source)) return 0;
    try Dir.cwd().rename(source, Dir.cwd(), try std.fs.path.join(arena, &.{ to, name }), io);
    return 1;
}

/// The launcher inside a bundle folder: the one regular file that is neither the
/// launch file nor one of the texts and pictures a bundle has beside it. Null
/// when the folder does not look like a bundle. Caller frees.
fn executableIn(allocator: Allocator, io: std.Io, root: []const u8) !?[]u8 {
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var found: ?[]u8 = null;
    errdefer if (found) |path| allocator.free(path);
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.name, launch_mod.file_name) or liesBeside(entry.name)) continue;
        if (found) |first| {
            // Two candidates: refuse rather than guess which one is the game.
            log.warn("{s}: more than one file could be the launcher", .{root});
            allocator.free(first);
            return null;
        }
        found = try std.fs.path.join(allocator, &.{ root, entry.name });
    }
    return found;
}

/// True for one of `beside_files`: an archive that was published with zigame 1.0 has them at the
/// top, not in `beside_dir`.
fn liesBeside(name: []const u8) bool {
    for (beside_files) |file| {
        if (std.mem.eql(u8, name, file)) return true;
    }
    return false;
}

fn hasMarker(allocator: Allocator, io: std.Io, home: Home) bool {
    const path = home.path(allocator, pending_name) catch return false;
    defer allocator.free(path);
    return exists(io, path);
}

/// Wait for a start that is swapping, as long as it gets on: every step of a swap
/// but the check of the program renames, writes or deletes in these folders. Then
/// keep others out. Null where a file cannot be locked: a game updates there all
/// the same. `Busy` when the other one hangs: nothing may be moved beside it.
fn lockSwap(allocator: Allocator, io: std.Io, home: Home) error{Busy}!?std.Io.File {
    const path = home.path(allocator, swap_lock_name) catch return null;
    defer allocator.free(path);
    const file = shared_file.create(.cwd(), io, path, .{}) catch return null;
    const has_it = patient_lock.take(io, file, .exclusive, &.{
        .{ .path = home.exe_dir },
        .{ .path = std.fs.path.dirname(path) orelse home.exe_dir, .inside = true },
    }) catch {
        file.close(io);
        return null;
    };
    if (has_it) return file;
    file.close(io);
    log.warn("{s}: another start has it and has moved nothing for {d} s", .{ path, patient_lock.quiet_ms / 1000 });
    return error.Busy;
}

/// Whether there is no marker any more.
fn clearPending(allocator: Allocator, io: std.Io, home: Home) bool {
    const path = home.path(allocator, pending_name) catch return false;
    defer allocator.free(path);
    Dir.cwd().deleteFile(io, path) catch |err| return err == error.FileNotFound;
    return true;
}

/// Delete the `<Name>.old` a previous swap left behind. Called at every start,
/// before the swap: by now the old image is not running any more, so the delete
/// succeeds; if it does not, the next start tries again.
pub fn sweepIn(allocator: Allocator, io: std.Io, exe_dir: []const u8, exe_name: []const u8) void {
    const path = std.fmt.allocPrint(allocator, "{s}{c}{s}{s}", .{ exe_dir, std.fs.path.sep, exe_name, old_suffix }) catch return;
    defer allocator.free(path);
    Dir.cwd().deleteFile(io, path) catch return;
    log.info("removed {s}{s} from the last update", .{ exe_name, old_suffix });
}

// ─── Check and stage, as one best-effort call ────────────────────────────────

pub const RunOptions = struct {
    allocator: Allocator,
    io: std.Io,
    fetcher: Fetcher,
    home: Home,
    url: []const u8,
    public_key: ?[]const u8 = null,
    current_version: []const u8 = unknown_version,
};

/// The whole background job: check, and stage what is newer. Returns what it
/// concluded; it never fails, because nothing here may stop a game.
pub fn run(options: RunOptions) Outcome {
    var result = check(.{
        .allocator = options.allocator,
        .fetcher = options.fetcher,
        .url = options.url,
        .public_key = options.public_key,
        .current_version = options.current_version,
    });
    defer result.deinit();
    if (result.outcome != .available) {
        // `check` already said why it would not look (one line, not two).
        if (result.outcome != .no_public_key) log.info("update check: {s}", .{result.outcome.describe()});
        return result.outcome;
    }
    if (isStaged(options.allocator, options.io, options.home, result.version())) {
        log.info("update {s} was downloaded before; the next start tries to swap it in", .{result.version()});
        return .available;
    }

    var staged = stage(.{
        .allocator = options.allocator,
        .io = options.io,
        .fetcher = options.fetcher,
        .home = options.home,
        .version = result.version(),
        .target = result.target.?,
    }) catch |err| {
        if (err == StageError.Busy) {
            log.info("update {s}: {s}", .{ result.version(), Outcome.busy.describe() });
            return .busy;
        }
        log.warn("update {s}: not staged ({s}); the installed version is untouched", .{ result.version(), @errorName(err) });
        return .not_staged;
    };
    defer staged.deinit();
    log.info("update {s} is ready; it is swapped in the next time the game starts", .{result.version()});
    return .available;
}

/// Whether this version lies ready. A start that cannot swap it in leaves it,
/// and the next one tries again (`applyPendingIn`, which also drops one that is
/// not whole any more): without this each of them would download it again.
fn isStaged(allocator: Allocator, io: std.Io, home: Home, version: []const u8) bool {
    var pending = (readPending(allocator, io, home) catch return false) orelse return false;
    defer pending.deinit();
    return std.mem.eql(u8, pending.value.version, version);
}

/// What a launched game calls: the whole job for one bundle, decided from its
/// launch file. **A launch file with no `update` block returns `.disabled`
/// without ever touching the fetcher** — the no-network rule, at the one seam
/// the CLI uses (there is a test that counts the fetcher's calls). A launched
/// game reaches it from its own thread through `LaunchCheck`.
pub fn runForLaunch(
    allocator: Allocator,
    io: std.Io,
    fetcher: Fetcher,
    home: Home,
    config: *const launch_mod.Config,
) Outcome {
    const block = config.update orelse return .disabled;
    if (block.url.len == 0) return .disabled;
    // An empty `public_key` is "this bundle has no updater", never "check
    // without verifying": with no key, `checkSignature` answers `.unchecked`
    // and any manifest that reaches the game is believed, which is precisely
    // the downgrade the signature exists to stop. `zigame build --update`
    // refuses to publish without a key, so an empty one here is either a
    // hand-edited launch file or a bundle from before that rule.
    if (block.public_key.len == 0) {
        log.warn("update: {s}", .{Outcome.no_public_key.describe()});
        return .no_public_key;
    }
    return run(.{
        .allocator = allocator,
        .io = io,
        .fetcher = fetcher,
        .home = home,
        .url = block.url,
        .public_key = block.public_key,
        .current_version = config.version,
    });
}

/// A launched game's background check (`commands.zig`'s `startUpdateCheck`,
/// the "2. play" step): what the thread needs from the launch file, copied,
/// because the launch file does not outlive the call that starts the thread.
///
/// It is `runForLaunch` and nothing else. The worker once called `run` with
/// the key turned into null when empty, and `run` then checked NOTHING — an
/// unsigned manifest was believed and its download staged
/// (`update_tests.zig`). `init` answers null wherever `runForLaunch` would not
/// fetch, so no thread is even started for a game with no updater.
pub const LaunchCheck = struct {
    exe_dir: []u8,
    one_file: []u8,
    url: []u8,
    public_key: []u8,
    version: []u8,

    /// The copies, or null when there is nothing to check: no `update` block
    /// or an empty URL (silently, the no-network default), or an empty public
    /// key (one log line saying why — `Outcome.no_public_key`).
    pub fn init(allocator: Allocator, home: Home, config: *const launch_mod.Config) error{OutOfMemory}!?LaunchCheck {
        const block = config.update orelse return null;
        if (block.url.len == 0) return null;
        if (block.public_key.len == 0) {
            log.warn("update: {s}", .{Outcome.no_public_key.describe()});
            return null;
        }
        const exe_dir_copy = try allocator.dupe(u8, home.exe_dir);
        errdefer allocator.free(exe_dir_copy);
        const one_file_copy = try allocator.dupe(u8, home.one_file);
        errdefer allocator.free(one_file_copy);
        const url_copy = try allocator.dupe(u8, block.url);
        errdefer allocator.free(url_copy);
        const key_copy = try allocator.dupe(u8, block.public_key);
        errdefer allocator.free(key_copy);
        const version_copy = try allocator.dupe(u8, config.version);
        return .{ .exe_dir = exe_dir_copy, .one_file = one_file_copy, .url = url_copy, .public_key = key_copy, .version = version_copy };
    }

    /// Check and stage, through `runForLaunch` — the same verified path as
    /// `zigame update-check`. `fetcher` is the network (`HttpFetcher` in a
    /// game, a fake in the tests).
    pub fn run(self: *const LaunchCheck, allocator: Allocator, io: std.Io, fetcher: Fetcher) Outcome {
        const config = launch_mod.Config{
            .zigame_launch = launch_mod.format_version,
            .version = self.version,
            .update = .{ .url = self.url, .public_key = self.public_key },
        };
        return runForLaunch(allocator, io, fetcher, .{ .exe_dir = self.exe_dir, .one_file = self.one_file }, &config);
    }

    pub fn deinit(self: *LaunchCheck, allocator: Allocator) void {
        allocator.free(self.exe_dir);
        allocator.free(self.one_file);
        allocator.free(self.url);
        allocator.free(self.public_key);
        allocator.free(self.version);
        self.* = undefined;
    }
};

// ─── Publishing (the `zigame build --update` side) ───────────────────────────

pub const EmitOptions = struct {
    allocator: Allocator,
    io: std.Io,
    /// The folder to write into (created): `<out>/<Name>-update`.
    out_dir: []const u8,
    /// The game's sanitised name.
    name: []const u8,
    version: []const u8,
    notes: []const u8 = "",
    /// Where the folder will be served from, e.g. `https://x.dev/mygame`.
    base_url: []const u8,
    /// The artefact to publish (the single-file exe or the bundle tarball).
    artefact_path: []const u8,
    kind: Kind,
    /// The project's signing key, when it has one.
    key: ?sign.Ed25519.KeyPair = null,
    /// Which target key the artefact is published under; the host's by default.
    target_key: ?[]const u8 = null,
};

/// The update folder that was written.
pub const Emitted = struct {
    allocator: Allocator,
    /// Absolute path of `latest.json`.
    manifest_path: []u8,
    /// Absolute path of the published artefact.
    artefact_path: []u8,
    /// The URL a launched game fetches.
    manifest_url: []u8,
    /// The URL the manifest names for the artefact.
    artefact_url: []u8,
    size: u64,
    sha256: [Sha256.digest_length * 2]u8,
    /// False when there was no signing key: the manifest is published unsigned
    /// and a game with a key configured will ignore it.
    signed: bool,
    public_key: ?sign.PublicText,
    target_key: []const u8,
    /// What else lies in the folder: the artefacts of versions before this one, which a
    /// build leaves where they are. An older zigame packed `.env` files into them.
    other_files: u32 = 0,

    /// Which files are the update, when the folder holds others too. For `print`.
    pub fn others(self: *const Emitted, buffer: []u8) ?[]const u8 {
        if (self.other_files == 0) return null;
        const one = self.other_files == 1;
        return std.fmt.bufPrint(buffer, "{d} other file{s} there {s} from before: upload the two above and not the whole folder, for a build of an older zigame may hold a .env", .{
            self.other_files, if (one) "" else "s", if (one) "is" else "are",
        }) catch null;
    }

    /// What somebody whose players have the game as one file should read before they publish
    /// a folder. A copy made with zigame 1.0.0 or 1.0.1 takes it and never looks whose files
    /// it replaces, and nothing in the version can tell it to.
    pub fn warning(self: *const Emitted) ?[]const u8 {
        if (kindFromUrl(self.artefact_url) != .bundle) return null;
        return "this version is a folder. If your players have the game as one file, as /publish makes it for Windows, build with --single-file: " ++
            "beside a copy made with zigame 1.0.0 or 1.0.1, this version's game/ would replace anything else called \"game\"";
    }

    pub fn deinit(self: *Emitted) void {
        self.allocator.free(self.manifest_path);
        self.allocator.free(self.artefact_path);
        self.allocator.free(self.manifest_url);
        self.allocator.free(self.artefact_url);
        self.* = undefined;
    }
};

/// Write `<out>/<Name>-update/`: the artefact under a published name, and
/// `latest.json` naming it with its size, its SHA-256 and (when a key is
/// configured) an Ed25519 signature over the canonical manifest.
pub const EmitError = error{
    /// `--update <base-url>` is not `https://` (see `isSecureUrl`).
    InsecureUpdateUrl,
};

pub fn emit(options: EmitOptions) !Emitted {
    const allocator = options.allocator;
    const io = options.io;
    if (!isSecureUrl(options.base_url)) return EmitError.InsecureUpdateUrl;
    try Dir.cwd().createDirPath(io, options.out_dir);

    const target_key = options.target_key orelse hostTargetKey();
    const published = try publishedName(allocator, options.name, options.version, target_key, options.kind);
    defer allocator.free(published);
    const artefact_path = try std.fs.path.join(allocator, &.{ options.out_dir, published });
    errdefer allocator.free(artefact_path);
    try copy_file.copyFile(Dir.cwd(), options.artefact_path, Dir.cwd(), artefact_path, io, .{});

    const stat = try Dir.cwd().statFile(io, artefact_path, .{});
    const digest = try hashFile(allocator, io, artefact_path);

    const base = std.mem.trimEnd(u8, options.base_url, "/");
    const manifest_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, manifest_name });
    errdefer allocator.free(manifest_url);
    const artefact_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, published });
    errdefer allocator.free(artefact_url);

    const body = try renderManifest(allocator, .{
        .version = options.version,
        .notes = options.notes,
        .target_key = target_key,
        .url = artefact_url,
        .size = stat.size,
        .sha256 = &digest,
        .key = options.key,
    });
    defer allocator.free(body);
    const manifest_path = try std.fs.path.join(allocator, &.{ options.out_dir, manifest_name });
    errdefer allocator.free(manifest_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = body });

    return .{
        .allocator = allocator,
        .manifest_path = manifest_path,
        .artefact_path = artefact_path,
        .manifest_url = manifest_url,
        .artefact_url = artefact_url,
        .size = stat.size,
        .sha256 = digest,
        .signed = options.key != null,
        .public_key = if (options.key) |pair| sign.publicText(pair) else null,
        .target_key = target_key,
        // The last: a folder's archive before it had its published name (`bundle.zig`).
        .other_files = othersIn(io, options.out_dir, &.{ manifest_name, published, std.fs.path.basename(options.artefact_path) }),
    };
}

/// How many entries `path` has besides `known`.
fn othersIn(io: std.Io, path: []const u8, known: []const []const u8) u32 {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var count: u32 = 0;
    var entries = dir.iterate();
    next: while (entries.next(io) catch null) |entry| {
        for (known) |name| if (std.mem.eql(u8, entry.name, name)) continue :next;
        count += 1;
    }
    return count;
}

/// `<Name>-<version>-<target><ext>`, with spaces turned into `_` so the URL
/// needs no escaping. Caller frees.
pub fn publishedName(allocator: Allocator, name: []const u8, version: []const u8, target_key: []const u8, kind: Kind) ![]u8 {
    const joined = try std.fmt.allocPrint(allocator, "{s}-{s}-{s}{s}", .{ name, version, target_key, kind.extension() });
    for (joined) |*byte| {
        if (byte.* == ' ') byte.* = '_';
    }
    return joined;
}

/// What `renderManifest` needs: exactly one target, which is all one machine
/// can build (`zigame build` copies the running binary). A cross-platform
/// manifest is the three files merged by hand or by CI.
pub const RenderOptions = struct {
    version: []const u8,
    notes: []const u8 = "",
    target_key: []const u8,
    url: []const u8,
    size: u64,
    sha256: []const u8,
    key: ?sign.Ed25519.KeyPair = null,
};

/// The manifest as it is published: indented for a human, with `signature` last
/// (it covers the canonical form of everything else). Caller frees.
pub fn renderManifest(allocator: Allocator, options: RenderOptions) ![]u8 {
    const Entry = struct {
        url: []const u8,
        size: u64,
        sha256: []const u8,
    };
    const Targets = std.json.ArrayHashMap(Entry);
    const Body = struct {
        zigame_update: u32,
        version: []const u8,
        notes: []const u8,
        targets: Targets,
    };
    var targets: Targets = .{};
    defer targets.map.deinit(allocator);
    try targets.map.put(allocator, options.target_key, .{
        .url = options.url,
        .size = options.size,
        .sha256 = options.sha256,
    });
    const body = Body{
        .zigame_update = format_version,
        .version = options.version,
        .notes = options.notes,
        .targets = targets,
    };

    // Sign the canonical form of exactly what will be written.
    const unsigned = try std.json.Stringify.valueAlloc(allocator, body, .{});
    defer allocator.free(unsigned);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, unsigned, .{});
    defer parsed.deinit();
    const canonical = try canonicalize(allocator, parsed.value);
    defer allocator.free(canonical);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    if (options.key) |pair| {
        const signature = try sign.sign(pair, canonical);
        const Signed = struct {
            zigame_update: u32,
            version: []const u8,
            notes: []const u8,
            targets: Targets,
            signature: []const u8,
        };
        try std.json.Stringify.value(Signed{
            .zigame_update = body.zigame_update,
            .version = body.version,
            .notes = body.notes,
            .targets = body.targets,
            .signature = &signature,
        }, .{ .whitespace = .indent_2 }, &out.writer);
    } else {
        try std.json.Stringify.value(body, .{ .whitespace = .indent_2 }, &out.writer);
    }
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

/// SHA-256 of a file, hex, streamed.
pub fn hashFile(allocator: Allocator, io: std.Io, path: []const u8) ![Sha256.digest_length * 2]u8 {
    const buffer = try allocator.alloc(u8, buffer_len);
    defer allocator.free(buffer);
    var file = try Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, buffer);
    var hasher = Sha256.init(.{});
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        hasher.update(chunk);
        reader.interface.toss(chunk.len);
    }
    var digest: [Sha256.digest_length * 2]u8 = undefined;
    _ = std.fmt.bufPrint(&digest, "{x}", .{hasher.finalResult()}) catch unreachable;
    return digest;
}
