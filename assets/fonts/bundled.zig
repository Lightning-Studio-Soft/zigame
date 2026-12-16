//! **The display fonts zigame ships** (docs/ASSETS.md → "Bundled fonts"): ten
//! open-licence faces for distinct game looks, embedded in the executable so a
//! theme or a style can name one with no network. The engine reads this table
//! through `src/project/bundled_fonts.zig`; a project that names one gets a copy
//! of the file and its licence under `assets/fonts/<folder>/`, so the project
//! stays plain files and a packaged or browser game carries only what it uses.
//!
//! Every face is under the SIL Open Font License 1.1 and every file here is the
//! one its source published, byte for byte (`sha256`, held by a test): never
//! subset, converted or renamed inside. Five of them (Monoton, Creepster,
//! Orbitron, Press Start 2P, Lilita) carry a Reserved Font Name, which a
//! modified copy could not keep. Downloaded from the Google Fonts repository at
//! one commit (`commit`); each `OFL.txt` is that folder's own, and
//! THIRD_PARTY_NOTICES.md carries every copyright line and the licence.
//!
//! The root of a module of its own (`build.zig`'s `bundled_fonts` import)
//! because a module can embed only files under its own folder.
const builtin = @import("builtin");

/// The browser build carries none: a web game gets the copy in its project.
pub const carried = !builtin.target.cpu.arch.isWasm();

/// The google/fonts commit every file was downloaded at.
pub const commit = "1179807583d55291a13604e30b6affd988d08bb4";

pub const Font = struct {
    /// The family name a theme, a style, a `Text` or a `Label` names.
    name: []const u8,
    /// Its folder here and under a project's `assets/fonts/`.
    folder: []const u8,
    /// The font file in that folder.
    file: []const u8,
    /// What it looks like and what it suits, in a line.
    look: []const u8,
    designer: []const u8,
    /// The version its name table states.
    version: []const u8,
    /// The first line of its `OFL.txt`: the copyright notice.
    copyright: []const u8,
    /// Where it was downloaded from.
    source: []const u8,
    /// SHA-256 of `file`, lower-case hex.
    sha256: []const u8,
    /// The file's bytes; empty in the browser build.
    ttf: []const u8,
    /// Its `OFL.txt`; empty in the browser build.
    license: []const u8,
};

fn face(
    comptime name: []const u8,
    comptime folder: []const u8,
    comptime file: []const u8,
    comptime google_dir: []const u8,
    comptime look: []const u8,
    comptime designer: []const u8,
    comptime version: []const u8,
    comptime copyright: []const u8,
    comptime sha256: []const u8,
) Font {
    return .{
        .name = name,
        .folder = folder,
        .file = file,
        .look = look,
        .designer = designer,
        .version = version,
        .copyright = copyright,
        .source = "https://github.com/google/fonts/tree/" ++ commit ++ "/ofl/" ++ google_dir,
        .sha256 = sha256,
        .ttf = if (carried) @embedFile(folder ++ "/" ++ file) else "",
        .license = if (carried) @embedFile(folder ++ "/OFL.txt") else "",
    };
}

/// Every bundled face, in the order `list_fonts` answers.
pub const all = [_]Font{
    face("Monoton", "Monoton", "Monoton-Regular.ttf", "monoton", "neon tubes, capitals only: lit signs, synthwave and arcade titles; big sizes", "Vernon Adams", "1.000", "Copyright (c) 2011 by vernon adams (vern@newtypography.co.uk), with Reserved Font Names \"Monoton\"", "951c4cea65ffede784a7c9672feec5d329a7e1e12216c42d53ecf36c90d04dea"),
    face("Press Start 2P", "PressStart2P", "PressStart2P-Regular.ttf", "pressstart2p", "8-bit pixel capitals: retro arcade menus and scores; crisp at multiples of 8 px", "CodeMan38", "3.000", "Copyright 2012 The Press Start 2P Project Authors (cody@zone38.net), with Reserved Font Name \"Press Start 2P\".", "034c77f1f05ec89421e4a63f0e3a4ca1ecf852cc6d2bf611f126f275728e017d"),
    face("Bungee", "Bungee", "Bungee-Regular.ttf", "bungee", "heavy block capitals from street signs: action, sports and bold titles", "David Jonathan Ross", "2.000", "Copyright 2023 The Bungee Project Authors (https://github.com/djrrb/Bungee)", "c4f5361ce120af3e6b9156d0bf379fa19cda2ea0cd18ac01fd99596c6bf66e3f"),
    face("Bebas Neue", "BebasNeue", "BebasNeue-Regular.ttf", "bebasneue", "tall condensed capitals: scoreboards, timers and HUD numbers", "Ryoichi Tsunekawa", "2.000", "Copyright © 2010 by Dharma Type.", "08e4623805102d819f58601e46e345648846075e363b2ceb23313c2d1c83ec73"),
    face("Lilita One", "LilitaOne", "LilitaOne-Regular.ttf", "lilitaone", "chunky and friendly: casual, puzzle and party games", "Juan Montoreano", "1.002", "Copyright (c) 2011 Juan Montoreano (juan@remolacha.biz), with Reserved Font Name Lilita", "f5b641c45c69d772ee4eda687bc9fda411d5cad6b0b45371491da4580cbc8d59"),
    face("Orbitron", "Orbitron", "Orbitron-VariableFont_wght.ttf", "orbitron", "wide geometric sci-fi: space, racing and tech HUDs", "Matt McInerney", "2.001", "Copyright 2018 The Orbitron Project Authors (https://github.com/theleagueof/orbitron), with Reserved Font Name: \"Orbitron\"", "f42db2dd16e642258e35782916eceb1dcdbea06fb958d77ad71dc5963587e8fd"),
    face("Patrick Hand", "PatrickHand", "PatrickHand-Regular.ttf", "patrickhand", "neat handwriting: cozy games, notes, journals and dialogue", "Patrick Wagesreiter", "1.003", "Copyright (c) 2010-2012 Patrick Wagesreiter (mail@patrickwagesreiter.at)", "0f173b3e6cb6d1af25babf7f0057c5ac4ee11f9992b0469bb817e967ef4ad0fc"),
    face("Cinzel", "Cinzel", "Cinzel-VariableFont_wght.ttf", "cinzel", "Roman inscription capitals: fantasy, RPG and epic titles", "Natanael Gama", "2.000", "Copyright 2020 The Cinzel Project Authors (https://github.com/NDISCOVER/Cinzel)", "f4d83d34d1f6c741193e4acf4b3dff9531e5a67b6aa65228d00a7db72a4e0f34"),
    face("Creepster", "Creepster", "Creepster-Regular.ttf", "creepster", "dripping horror letters: Halloween, zombies, spooky titles", "Sideshow (Font Diner)", "1.002", "Copyright (c) 2011, Font Diner, Inc (diner@fontdiner.com), with Reserved Font Names \"Creepster\"", "402aeb734586c74aecd3dbdc454589b1fb12e2e1c71f782fd019ae68066d9f44"),
    face("Black Ops One", "BlackOpsOne", "BlackOpsOne-Regular.ttf", "blackopsone", "military stencil: shooters, tactics and war games", "James Grieshaber, Eben Sorkin", "1.004", "Copyright 2022 The Black-Ops Project Authors (https://github.com/googlefonts/googlefonts-project-template)", "282a825b5f294377387e3969f765408157dbea8da0f5d0aae68c6bc704b145b3"),
};
