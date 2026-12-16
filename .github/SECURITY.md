# Security

## Report a problem

Please don't open a public issue. [Report it privately](https://github.com/Lightning-Studio-Soft/zigame/security/advisories/new)
on GitHub, or write to hello@lightningstudiosoft.com. Say which version and system you used and how to
repeat it; a small project that shows it helps most. We answer you there, and the fix ships in a new
release.

Fixes go into the latest release only.

## What counts

zigame opens projects made by other people, so these matter most:

- a project that runs code or starts its own agent settings **before you trust it**;
- a Lua script that gets out of the sandbox, or reads or writes outside the project;
- a scene, model, picture, sound, replay or save file that corrupts memory;
- another computer, or a web page, reaching the editor's local servers;
- a match, a game's update or a downloaded runtime that does more than it should;
- a key, token or file path ending up somewhere it shouldn't.

## What is meant to be so

- **A project you trusted can run its own native code and agent settings.** The card that asks says
  what it would run.
- **Any program on your own computer can call the MCP server.** It listens on `127.0.0.1` only.

[docs/PRIVACY.md](../docs/PRIVACY.md) lists everything that listens, everything that reaches the
network, and what trusting a project allows.
