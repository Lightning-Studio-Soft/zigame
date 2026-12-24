//! **What a person asks about zigame that is no feature**: what it costs, whether
//! they may sell their game, what it runs on, where their files are, and what it
//! cannot do. Beside `features.zig`, and read by the same doors: the agent's
//! `how_to`, `/help <words>`, `zigame features` and `docs/FEATURES.md`.
//!
//! **Honest before anything else.** A "no" says so in its first words, then what
//! is possible instead. What others charge is never a number, which goes stale: the
//! text says who sets the price (but Steam's fee, one sum for everybody, in `stores`).
//! A sentence here changes in the commit that makes it false; `facts_tests.zig` holds
//! what a test can (the doc sections, the agents, the systems, the file types).
//!
//! What it says of somebody else's product no test can hold. Above each such
//! sentence, here and elsewhere, stands the page that says so and the day it was
//! read: `Outside: <address>, checked <date>`. Before a release go through them:
//! `grep -rn "// Outside:" src web`.
//!
//! A new one: a key, the heading a person would look for, the answer in two to
//! five sentences, and two or three questions in `knowhow/asked.zig`.
const std = @import("std");
const builtin = @import("builtin");
const features = @import("features.zig");

/// An answer is read in one go: more letters than this are too many.
pub const most_letters = 620;

/// One answer.
pub const Fact = struct {
    /// Its name in code: stable, never shown.
    key: []const u8,
    /// Its heading, as a person would look for it.
    name: []const u8,
    /// The answer, in plain sentences.
    answer: []const u8,
    /// Where more of it is; null when this is all there is.
    doc: ?features.Section = null,
    /// The words people use for it that the answer lacks. Never shown.
    also: []const u8 = "",
    /// What it is searched by in place of the answer, when that names things with rows
    /// of their own: a question about one of them is not a question for this. Never shown.
    found_by: ?[]const u8 = null,
};

/// Where a fault is reported, and where a question to a person goes.
pub const issues_url = "https://github.com/Lightning-Studio-Soft/zigame/issues";
pub const discussions_url = "https://github.com/Lightning-Studio-Soft/zigame/discussions";
/// Every change of every version.
pub const changelog_url = "https://github.com/Lightning-Studio-Soft/zigame/blob/main/CHANGELOG.md";

/// The version the answer to "what is new" is about.
pub const newest = "1.1";

/// A browser game answers no questions about zigame (`features.all`).
const web = builtin.cpu.arch.isWasm();

/// Every fact, with this computer's key names.
pub const all: []const Fact = if (web) &.{} else rows(.here);

/// The same with the key names of Windows and Linux, for a document.
pub const documented: []const Fact = if (web) &.{} else rows(.others);

/// The fact called `key`, or null.
pub fn find(key: []const u8) ?*const Fact {
    for (all) |*fact| {
        if (std.mem.eql(u8, fact.key, key)) return fact;
    }
    return null;
}

/// What came with `newest`: the features whose row says `since`, by their names in the
/// list's order, as many as the answer has room for, and how many more there are.
fn whatIsNew() []const u8 {
    comptime {
        const before = "New in " ++ newest ++ ": ";
        const after = ". A project made with 1.0 stays on 1.0 until you move it. Every change: " ++ changelog_url ++ ".";
        const room = most_letters - before.len - after.len - "; and 99 more".len;
        var names: []const u8 = "";
        var more: usize = 0;
        for (features.documented) |feature| {
            if (!std.mem.eql(u8, feature.since, newest)) continue;
            const longer = names ++ (if (names.len == 0) "" else "; ") ++ feature.name;
            if (more == 0 and longer.len <= room) names = longer else more += 1;
        }
        if (more > 0) names = names ++ std.fmt.comptimePrint("; and {d} more", .{more});
        return before ++ names ++ after;
    }
}

fn rows(comptime keys: features.Keys) []const Fact {
    const mod = keys.mod;
    return &[_]Fact{
        .{
            .key = "cost",
            .name = "What zigame costs (it is free)",
            // Outside: https://help.openai.com/en/articles/11369540, checked 2026-12-22
            // Outside: https://antigravity.google/docs/plans.md, checked 2026-12-23
            .answer = "Nothing. zigame is free and open source under the MIT licence, made by Lightning Studio LLC: no price, no subscription, no share of what your game earns. You can try it without paying anybody: Codex works with a free ChatGPT account, with small limits, and Antigravity CLI with a free Google one. What can cost money is what you connect, and its maker says how much: a coding agent (a plan, or an API key), Tripo's credits if you let it make models, and a certificate if you sign your downloads.",
            .also = "free price prices priced pay paid paying buy bought cost costs much cheap expensive subscription subscribe trial open source mit licence tokens credits card ads who made makes maker creator company behind",
        },
        .{
            .key = "sell",
            .name = "Selling your game, its licence, and who owns it",
            .answer = "Yes, you may sell it. The game is yours, and you owe zigame nothing: no royalties, no fee, no logo to show; once it is built, it runs without zigame, too. zigame's MIT licence asks one thing, that its licence files stay in the build, and zigame puts them there. What others made keeps its own terms: a kit, a font, a song, and whatever your agent's maker or Tripo say about what their services make.",
            .also = "sell selling sold sale commercial commercially money earn profit revenue royalty royalties fee own owns owner ownership rights copyright license licence licensed legal logo splash price happens exist existing",
            .doc = .{ .file = "PACKAGING.md", .heading = "Licences and notices" },
        },
        .{
            .key = "no_code",
            .name = "No programming: you say it in words",
            .answer = "You don't need to know how, and it is not hard to begin: you say what you want in plain words; the agent writes the code, plays the game and shows you. You can also place, colour and tune things by hand. Whatever it wrote is yours to read and change.",
            .also = "code coding coder program programs programming programmer beginner beginners kid kids child children easy hard difficult skill skills experience without artist artists",
            .doc = .{ .file = "EDITOR.md", .heading = "The chat" },
        },
        .{
            .key = "dimensions",
            .name = "Games in 3D and in 2D",
            .answer = "zigame makes both. A new game is 3D unless you say otherwise. For a flat one there are sprites, tile maps, lamps that light flat pictures, and 2D physics, which Settings → Physics switches on for the whole project. Between the two are 3D games seen from the side or from above: the templates platformer and top_down_2d begin like that. Say in your first message which one you want.",
            .also = "3d 2d dimension dimensions dimensional 2.5d",
            .doc = .{ .file = "PHYSICS.md", .heading = "The 2D switch" },
        },
        .{
            .key = "what_agent",
            .name = "What an agent is",
            .answer = "An AI that does the work. You write in the chat what you want, as you would to a person; it writes the game's files, plays the game to check them, and shows you. It runs on your computer: Claude Code, Codex or Antigravity CLI on your own account, or Gemini CLI with a paid API key. zigame has no AI of its own. The editor works without an agent, too: you can place, colour and play by hand.",
            .also = "agent agents ai bot robot assistant mean means",
            .doc = .{ .file = "EDITOR.md", .heading = "The chat" },
        },
        .{
            .key = "agents",
            .name = "Which coding agents (AI) work in zigame",
            // What each needs, as the setup card says it (`chat_setup.accountSentence`).
            // Outside: https://code.claude.com/docs/en/setup, checked 2026-12-22
            // Outside: https://help.openai.com/en/articles/11369540, checked 2026-12-22
            // Outside: https://antigravity.google/docs/plans.md, checked 2026-12-23
            .answer = "The coding agent you have: Claude Code from Anthropic (a paid Claude plan or an API key), Codex from OpenAI (a ChatGPT account, a free one too, with small limits; or an API key), Antigravity CLI from Google (a Google account, a free one too, with a weekly quota) or Gemini CLI, its older one (a paid API key or a company's licence). It runs on your computer and on your own account; zigame has no AI and no accounts of its own. If you have none, open or create a project: the chat offers to install one. Any other agent that speaks MCP can work on a project through zigame mcp <project>.",
            .also = "api key keys ai ais chatgpt gpt claude codex gemini openai anthropic google copilot grok deepseek llm local ollama model works supported supports support coding agent agents pay paying free without cheapest plan account accounts need install installing",
            .doc = .{ .file = "EDITOR.md", .heading = "Choosing the agent and model" },
        },
        .{
            .key = "gemini",
            .name = "Gemini CLI and Antigravity, from Google",
            // Outside: https://developers.google.com/gemini-code-assist/resources/faqs, checked 2026-12-22
            // Outside: https://antigravity.google/docs/plans.md, https://antigravity.google/terms, checked 2026-12-23
            .answer = "Both work in the chat. Antigravity CLI (agy) takes a personal Google account, a free one too, with a quota refilled every week; on such an account Google may read what you write and learn from it, unless you switch off Enable Telemetry in its settings. Gemini CLI needs a paid Gemini API key, or your company's Gemini Code Assist licence: Google closed it to personal accounts in June 2026. zigame tested its part of both without an account: no turn has run on a real one.",
            .also = "google gemini antigravity agy login key ai studio",
            .doc = .{ .file = "EDITOR.md", .heading = "Choosing the agent and model" },
        },
        .{
            .key = "systems",
            .name = "Windows, Mac and Linux, the platforms it runs on",
            // Which of them have glibc 2.35, that the Linux download asks for:
            // Outside: https://songdongsheng.github.io/2020/02/16/linux-kernel-and-gnu-c-library-version-of-common-linux-distributions, checked 2026-12-22
            .answer = "The editor runs on 64-bit Windows, on Macs with Apple silicon (not on Intel Macs), and on Linux on a 64-bit PC: Ubuntu 22.04, Linux Mint 21, Debian 12, Fedora 36, or newer. Your game runs on the same three, and in browsers with WebGPU. It draws with Direct3D 12, Vulkan or Metal, so the graphics driver has to be a current one. No smallest graphics card is named: a simple game asks little, a heavy one asks for a fast one.",
            .also = "mac macs macbook macos windows linux ubuntu steam deck laptop pc computer work works requirements specs spec minimum graphics card gpu ram apple silicon intel arm chromebook raspberry pi platform platforms supported supports support operating system old directx opengl 10 11 strong powerful install installing",
            .doc = .{ .file = "PACKAGING.md", .heading = "The editor's downloads" },
        },
        .{
            .key = "phones",
            .name = "Phones and tablets",
            // Outside: https://github.com/gpuweb/gpuweb/wiki/Implementation-Status, checked 2026-12-22
            .answer = "No app for iPhone or Android: zigame makes none, and the editor needs a computer. What there is: the web build of your game opens in a phone's browser if that has WebGPU (Safari on iOS 26, Chrome on most phones from Android 12 on), and puts a stick and buttons on the screen by itself. It has not been tried on a real phone yet.",
            .also = "export exporting build publish phone phones iphone ipad ios android mobile tablet tablets apk touch touchscreen app apps",
            .doc = .{ .file = "WEB.md", .heading = "Touch controls" },
        },
        .{
            .key = "consoles",
            .name = "Nintendo Switch, PlayStation and Xbox",
            .answer = "No: a game made with zigame runs on Windows, Linux and macOS and in browsers, not on a console. The makers of consoles give their tools only to studios they accept, and zigame has no build for any of them. Their controllers do work on a computer.",
            .also = "export exporting build publish console consoles nintendo switch playstation ps4 ps5 xbox port psp vita wii",
        },
        .{
            .key = "vr",
            .name = "VR and AR headsets",
            .answer = "No: zigame does not draw for a headset (Quest, Index, Vision Pro and the like). A game through the player's eyes on a normal screen works today.",
            .also = "vr ar xr virtual augmented mixed reality oculus quest meta headset headsets vive index vision pro",
        },
        .{
            .key = "size",
            .name = "How big a game is to download",
            .answer = "Your own files, and zigame's part on top: about 3 MB in a browser, 22 to 25 MB on Windows and Linux, zipped. What weighs is mostly models, pictures and sounds: /assets shows the size of each and which of them nothing uses. Ask the agent for a limit in megabytes. From then on every build of a game that is past it names the three largest files and what to do first.",
            .also = "size big huge large small smaller shrink reduce heavy weigh weight mb gb megabytes gigabytes download downloads file files exe zip limit budget",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "How big the download is" },
        },
        .{
            .key = "stores",
            .name = "Steam, the App Store and Google Play",
            // Outside: https://partner.steamgames.com/doc/gettingstarted/appfee, checked 2026-12-22
            .answer = "zigame uploads to itch.io by itself, and to no other store. Steam takes the folder that zigame builds, but you send it there yourself, with Steam's own tools and your own account, and Steam asks 100 US dollars once for each game; achievements, friends, cloud saves, ads and purchases inside a game are not in zigame. The App Store and Google Play want phone apps, which zigame does not make.",
            .also = "publish release upload steam store stores google play app apple epic gog greenlight achievement achievements ad ads purchase purchases monetize",
            .doc = .{ .file = "PACKAGING.md", .heading = "How to ship it" },
        },
        .{
            .key = "internet",
            .name = "What goes over the internet",
            .answer = "Nothing by itself: no telemetry, no account, no upload. Your agent talks to its own maker, who sees what you write and what the agent reads of the project; their terms say what they do with it. Everything else begins with you: a download or an upload you say yes to (the first build for another system, or for the web, fetches a part once), the check for updates (off until you turn it on), an online match. The editor and your game work offline; the agent does not.",
            .also = "internet data code sent anywhere anybody anyone leave leaves computer privacy private public secret telemetry tracking track analytics send sends sending offline online cloud collect spy ads wifi connection upload see sees type write learn train training steal steals stealing copied safe idea ideas airplane",
            .doc = .{ .file = "PRIVACY.md", .heading = "What reaches the network, and who starts it" },
        },
        .{
            .key = "children",
            .name = "Is it safe for children?",
            // Outside: https://support.claude.com/en/articles/15171100-age-assurance-on-claude, checked 2026-12-22
            // Outside: https://openai.com/policies/row-terms-of-use/, checked 2026-12-22
            .answer = "zigame has no accounts, no ads, no shop and no chat between players, and nobody joins a game over the internet without its address. It sells nothing: what can cost money is what you connect, an agent's plan or key, and Tripo, which asks before each model unless you turn that off. The agent is another company's and sees what is written to it: Claude is for adults, ChatGPT from 13 years on with a parent's yes. With a younger child, you write to it. The editor works without an agent too: a child can place, colour and play by hand.",
            .also = "child children kid kids son daughter teenager teenagers parent parents mother father safe safety age year years old young stranger strangers talk spend accident",
            .doc = .{ .file = "PRIVACY.md", .heading = "What reaches the network, and who starts it" },
        },
        .{
            .key = "school",
            .name = "In a class: handing in, and what changed when",
            // Outside: https://help.openai.com/en/articles/11369540, checked 2026-12-22
            // Outside: https://openai.com/policies/row-terms-of-use/, checked 2026-12-22
            .answer = "zigame asks for no account and costs nothing on any number of computers. Building by hand and playing needs no agent. An agent needs an account or a key of its maker; Codex works with a free ChatGPT account, from 13 years on with a parent's yes. A project is an ordinary folder: a student hands in that folder, or the finished game from /publish, as a program or as a page for the school's website. With git, a free program, /history shows every step with a picture and when it was made.",
            .also = "school schools class classes classroom student students pupil pupils teacher teachers education lesson lessons homework hand hands in turn submit without each see changed change mark grade university workshop",
            .doc = .{ .file = "HISTORY.md", .heading = "In the editor" },
        },
        .{
            .key = "files",
            .name = "Where your projects and files are",
            .answer = "The first screen lists the projects you opened last; a click opens one again. A project is an ordinary folder: zigame/<its name> in your home folder, unless you chose another place. Scenes, scripts, models and sounds are files in it; copy the folder to move the game to another computer. To delete a game, delete its folder. Videos are in its .zigame/videos, screenshots in .zigame/screenshots, finished builds in dist.",
            .also = "file files folder folders where saved stored store location directory disk path find open again reopen recent project projects backup move another computer two computers delete remove usb stick drive",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Layout" },
        },
        .{
            .key = "saving",
            .name = "Saving your work",
            .answer = "There is nothing to press: the editor saves by itself a moment after each change, and when you close it. Every change is also a step you can go back to, with Undo or /history, as long as git, a free program, is on the computer. " ++ mod ++ "+S saves the scene at once, if you like to. Saved games for your players are a part of the game: ask the agent for them.",
            .also = "save saves saving saved button autosave auto lose lost gone close closed quit work everything crash crashed ctrl s",
            .doc = .{ .file = "EDITOR.md", .heading = "Closing the editor" },
        },
        .{
            .key = "remove",
            .name = "Uninstall zigame, and what stays",
            .answer = "On a Windows computer, delete the folder you unpacked, or remove zigame in Settings → Apps if you used the installer. On a Mac, drag it from Applications to the Trash. On Linux, delete the AppImage or the unpacked folder. Your projects stay, and so do zigame's own folders, with your settings, a Tripo key, what it downloaded and the saved games of games made with it. Delete them for a clean end: %APPDATA%\\zigame and %LOCALAPPDATA%\\zigame on Windows; the zigame folders in ~/.config, ~/.local and ~/Library on a Mac; those in ~/.config, ~/.local and ~/.cache on Linux.",
            .also = "uninstall uninstalling uninstaller remove removing get rid erase completely clean leave left behind after computer app program zigame",
            .doc = .{ .file = "PACKAGING.md", .heading = "Removing zigame" },
        },
        .{
            .key = "languages",
            .name = "Programming languages",
            .answer = "Lua, a small language that is easy to read, for a game's own rules; much of a game needs no code at all. Parts that have to be fast can be in Zig, once its compiler is on this computer. There is no C#, C++, Python, JavaScript or GDScript, and no visual scripting like Blueprints: you say in words what should happen, or pick it from the ready-made parts.",
            .also = "programming language languages learn code c# csharp c++ cpp python javascript typescript java rust go lua gdscript blueprint blueprints visual scripting node nodes",
            .doc = .{ .file = "SCRIPTING.md", .heading = "Attaching a script" },
        },
        .{
            .key = "other_engines",
            .name = "Coming from Unity, Unreal or Godot",
            .answer = "A project of another engine does not open here. Its models, pictures, sounds and fonts come over as files (GLB, FBX, OBJ, PNG, JPEG, WAV, OGG); scenes and code are made anew, and the agent can read your old scripts and write the same rules in Lua. The names differ: a GameObject, an Actor or a Node is an entity here, the Inspector is the drawer (press I), and a prefab is a prefab.",
            .also = "unity unreal ue5 ue4 godot gamemaker roblox rpg maker construct scratch cryengine engine engines convert port import bring over open migrate compare comparison compared versus difference better like come from",
            .doc = .{ .file = "ASSETS.md", .heading = "What an import does" },
        },
        .{
            .key = "trouble",
            .name = "Something is wrong with zigame itself",
            // Outside: https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation, checked 2026-12-22
            // Outside: https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions, checked 2026-12-22
            // Outside: https://support.apple.com/en-us/102445, checked 2026-12-22
            .answer = "No window, or a black picture: often the graphics driver is too old, so install the newest one (on Linux, one with Vulkan). No sound: a game is silent until it plays, and Settings → Audio has its volumes. Windows warns about the download, as it is not signed: choose More info, then Run anyway; a PC with Smart App Control on refuses it. A Mac calls it damaged: download it again. Worse after an update: Settings → Updates goes back, and no update touches a project. Ctrl+` opens the log; started in a terminal, zigame writes it there. The rest goes to " ++ issues_url ++ ".",
            .also = "trouble problem problems wrong broken work working start starts open opens black blank empty screen window nothing shows no silent quiet mute hear sound driver drivers graphics adapter card dangerous unsafe virus malware blocked blocks protected freeze freezes frozen hangs closes deleted program says",
            .doc = .{ .file = "PACKAGING.md", .heading = "The editor's downloads" },
        },
        .{
            .key = "report",
            .name = "Report a fault, or ask a person",
            .answer = "A fault goes to " ++ issues_url ++ ": what you did, what happened, what you expected, your system and zigame's version, and a recording (" ++ mod ++ "+Shift+R) if it happens while a game plays. Questions and wishes go to " ++ discussions_url ++ ".",
            .also = "report bug bugs contact support help discord forum community chat email feedback feature request suggestion wish issue issues crash crashed problem found team who talk people users",
        },
        .{
            .key = "news",
            .name = "What is new in " ++ newest,
            .answer = whatIsNew(),
            .found_by = "What is new in the newest zigame, and what changed.",
            .also = "new whats changed change changes changelog release notes latest recent version 1.1",
        },
        .{
            .key = "together",
            .name = "Two people on one project",
            .answer = "Not in one editor at the same time. A project is plain files kept by git, a free program, so two people work the way programmers do: each has a copy, and a place like GitHub joins their changes. On one computer, several agents can work on a game at once.",
            .also = "together friend friends team teammate teammates collaborate collaboration collaborator partner work share sharing same project two people person multiuser merge changes",
            .doc = .{ .file = "HISTORY.md", .heading = "Checkpoint history" },
        },
        .{
            .key = "translate",
            .name = "A game in another language",
            .answer = "The words of a game can stand in one file, strings.json, that its menus and labels read, so a translation is the same file in other words: ask the agent to move the texts there and to translate them. A game shows one language: there is no switch between languages. The editor and /help are in English; to the agent you can write in your own language.",
            .also = "translate translated translation translations language languages localize localise localization localisation spanish french german italian portuguese japanese chinese russian polish korean english",
            .doc = .{ .file = "UI.md", .heading = "The strings table" },
        },
    };
}

test {
    _ = @import("facts_tests.zig");
}
