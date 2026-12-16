---
name: graph
description: Read and search zigame's code with `tools/graph` instead of sed, grep and cat — `show` a fn's source, `outline` a file, `def`, `refs`, `callers`, `calls` and `examples` of any name, in our code and in dvui, dvui-ds, sdl3, wgpu, Box2D and Zig's std at the pinned versions; also a capability's doors, a file's tests and filter word, imports and layer, the doc for a folder. Use before opening a source file.
---

# Read code with `tools/graph`

| Instead of | Run |
|---|---|
| `sed -n 120,180p f.zig`, `grep -A 30 "fn advance"` | `tools/graph show advance Session.open f.zig:120` |
| `grep -n "^pub fn\|^const" f.zig`, `cat f.zig` | `tools/graph outline f.zig` |
| `grep -rn openFile zig-pkg …/lib/std` | `tools/graph show std.Io.Dir.openFile`, `def ds.tooltip`, `outline dvui_ds/src/ds.zig` |
| `grep -rn advance src` | `tools/graph refs advance --no-tests`, or by type: `callers Session.advance` |
| opening three files to see how a thing is used | `tools/graph examples ds.tooltip` |

Put several in one command: `tools/graph show a b -- refs c -- outline f.zig`. Answers are exact and
fit in one screen; `--all` gives the rest, `--limit N` caps a list. A list says `complete:` when
nothing is left out, so don't check it with grep.

| Ask | Answer |
|---|---|
| `show <name\|file:line\|file:A-B>…` | the source with its doc comment and lines. A long type is its fields and signatures, a long fn is cut (`--full`). Paste a compiler error's `file:line:column` |
| `outline <file>…` | what a file declares: lines, signature, doc line, tests by name |
| `def <name>…` | `file:line`, signature, doc line; an alias is followed |
| `refs <name>` | every mention as `file:line fn: code`, tests apart (`--no-tests`, `--tests`) |
| `refs Type.field`, `refs Type.method` | its uses by the receiver's type; "maybe" where the parse cannot tell |
| `callers <fn>` / `calls <fn>` | who calls it, by type / what it calls, one level, with signatures |
| `examples <fn\|type>` | the three smallest real uses, each with the statements around it |
| `cap set_theme` | a capability's op, CLI, MCP, `/` row, COMMANDS.md line and tests, and the one missing |
| `tests <file\|word>` | the tests that cover it, their tier, and a `-Dtest-filter` word with its count |
| `imports <file>` / `importers <file>` | the edges, and whether the core tier can reach it |
| `doc <path\|word>` | the doc for a folder; each doc section that says a word, then the code |

Names: `Session.advance`, `tick_ops.advance` (the file's name), `std.ArrayList.append`, or a bare
name. Of several with one name, the one the code uses most comes first and the rest are listed.

## Before a filtered run

The word `tests` prints selects exactly that file's named tests; the count is what it matches. The
run's "N passed" also counts the unnamed `test {}` blocks it compiles.

## What it does not know

- A bare name is a name, not a type: `refs init` is every `init`; ask `callers Session.init`.
- A name built as a string (`@field(x, "trusted")`, a tool name in JSON), and what a C macro makes.
- `cap` reads the tables (tools, usage lines, `/` rows) and their handlers; a door wired another
  way reads as missing. A tool in `forbidden_tool_names` has no MCP door by design.
