# Checkpoint history

> Git is the undo stack. This is the plumbing behind the
> checkpoint strip, `/history`, rollback, named versions, forks and compare.
> Code: `src/history/` (`history.zig` the API,
> `git.zig` the process runner, `slug.zig` the ref names, `scene_diff.zig` the
> entity-level diff, `change_summary.zig` that diff in words for the checkpoint
> cards), tests in `history_tests.zig` against real throwaway repositories.
>
> `src/history/` has **no UI, no ops and no MCP in it**. Every call answers with
> a structured result a card can render, and every destructive call refuses
> until a human has chosen. The `ops` layer, the CLI and the editor are thin
> adapters over it — see "How it is wired" at the end: the eighteen `ops`
> functions, the six CLI commands and the eleven MCP tools all landed.

## The model

| Thing | Is | Made by |
| --- | --- | --- |
| Checkpoint | a commit | `ops.Session.checkpoint`, the editor, this module |
| Rollback | a **new** commit restoring an older tree | `History.rollback` |
| Undo | a `git revert` commit | `ops.Session.undoLastCheckpoint` |
| Redo | a `git revert` of that revert (`Reapply "…"`) | `ops.Session.redoLastUndo` |
| Version | an annotated tag `v/<slug>` | `History.saveVersion` |
| Fork | a branch `fork/<slug>` | `History.fork` |
| Kept-aside files | `.zigame/aside/<id>/` + a manifest | `rollback` / `switchTo`, and every write of the history over what no checkpoint holds |

Nothing rewrites history. There is no `reset --hard`, no rebase, no amend and no
force-push anywhere in this module: a rollback is a commit, a switch moves a
branch pointer, and files that would be deleted can be copied out first. That is
what makes "roll back to turn two, then change your mind" safe. What no checkpoint
holds is copied out without a question ("What is in no checkpoint").

### Subject prefixes

The kind of a checkpoint is read from its commit subject. **The editor and the
ops layer must write exactly these** (`history.prefix`):

| Prefix | Kind | Written by |
| --- | --- | --- |
| `agent: ` | `agent_turn` | `ops.Session.checkpoint` with `kind = .agent_turn` (one completed agent turn) |
| `edit: ` | `direct_edit` | `ops.Session.checkpoint` with `kind = .direct_edit` — the editor's gizmo drag, inspector change or drop, the person's own changes saved before a turn ("Your changes before a turn") — and `history`'s own "save first" |
| `rollback: ` | `rollback` | `History.rollback`, `returnToLatest` |
| `restore: ` | `restore` | `History.restoreAside` |
| `merge: ` | `merge`, a checkpoint (direction `applies`): Undo takes it back; `history.mergeOf` reads its lane back out, under any `Revert "` wrapper | `merge.apply`, i.e. `merge_lane` ("Merging" below) |
| `upgrade: ` | `upgrade`, a checkpoint (direction `applies`): `upgrade: 1.0.0 → 1.2.0` holds every file an upgrade changed, `engine` in `project.json` with them, so Undo brings the old version back | `upgrade_project`'s take (docs/PACKAGING.md → "Upgrading a project") |
| `Revert "` | `undo` | `git revert --no-edit`, i.e. `undoLastCheckpoint` |
| `Reapply "` | `undo` (direction `applies`) | `git revert` of a revert on **git ≥ 2.36**, i.e. `redoLastUndo` |

A commit with none of them is `other` (the engine's first commit, a hand-made
one, a git merge commit) — never a parse failure. When it has no prefix but a `v/` tag
points at it, it lists as `version`; a `fork/` branch tip makes it `fork_point`.
Tags and forks are also on every checkpoint as `versions` / `forks` badges, so a
tagged agent turn still lists as `agent_turn` **and** shows its version.

`caption` is the subject with the prefix removed — what a row writes. An undo
captions with what it undid: `Revert "agent: add a script"` reads `add a script`,
and so does `Reapply "agent: add a script"`, the redo of it.

**An undo and a redo are the same KIND of commit** — a revert — pointing in
opposite directions, and the subject alone does not say which: git ≥ 2.36 writes
`Reapply "X"` where older gits write `Revert "Revert "X""`. So `Checkpoint`
carries a **`direction`** beside its `kind`: `applies` (a checkpoint, or a redo
putting one back), `reverts` (an undo), `not_a_checkpoint` (a rollback, a
restore, the first commit, a person's own commit). One reader produces it —
`history.read`, which peels the wrappers, flips on each `Revert "` and does not
flip on `Reapply "` — and every door uses that one reader (`Session.commitDirection`
**is** it).

Wherever a kind is **spelled for a person** — `zigame history`, the history JSON
the CLI and the MCP tool share — it goes through `history.kindWord(kind, direction)`,
which says `redo` for a revert that puts a checkpoint back. The `Kind` enum still
has one tag for both, so a `switch` over it did not have to change.

### A project without a history

A new project gets its repository and its first commit from `Project.create`,
when Git is installed. One made without Git, or whose `.git` was deleted, has no
history: every call here answers `error.NotARepository`, and nothing can be undone
or rolled back. **Nothing begins one by itself**, not even once Git is there: a
repository in somebody's folder is their decision. They have four doors to one op
(`startHistory`):

- **Start one**, in the editor's history sheet and in the list under the history
  button. Both say "This project has no history yet" there, in place of checkpoints.
  On a computer without a Git that works they have **Set up Git** instead;
- the card behind that button (`editor/git_card.zig`), which says before it brings Git
  that a game without a history gets one then. That is the open game alone. If it
  cannot begin, the card stays, says why and has **Try again**;
- `zigame start-history [dir]`. It works on a project of an older zigame too,
  which needs a history before an upgrade can be taken;
- `start_history`, for the agent. It asks the person first.

In such a project `/undo` in the chat says so, and where a history begins.

The project becomes a Git repository, and everything in its folder as it is now is
the first checkpoint, `zigame: the project as it was when its history began`. The
open scene is saved before. That commit is an `other`, as a new project's first
one is, and **Undo stops at the first commit of any history**, whatever made it:
taking that one back would take every file away.

**In the editor it begins off the frame** (`ops/history_background.zig`): Git reads
and packs every file, more than a minute for some gigabytes. The sheet says so in the
button's place. Until it is done there are no checkpoints: a turn that ends says that
it has none, Undo finds nothing, and an agent's `checkpoint` and `remove_file` wait
(Stop lets go of them, and they do nothing). What changes meanwhile is in the first
checkpoint or in the next one; when a file that Git was about to read is deleted, Git is
asked again, three times at most.

**A start that fails, or that closing the editor stops, leaves the project as it
was** (`history/beginning.zig`), also while the commit waits for a program that signs it
and for your password. The repository is made in `.zigame/beginning/` and
becomes `.git` once its commit is there. One that was cut off is deleted by the next
start, and `.zigame/beginning.lock` keeps two zigames from beginning one together.

**A checkpoint in the editor waits two minutes for its commit**, and the window stands still meanwhile:
with `commit.gpgsign`, git waits for the program that signs, and that one perhaps for your password. Then
git is ended, the chat says that there is no checkpoint, and the next one holds the files. When it was a
`post-commit` hook that had no end, the commit is there by then, and counts. An `index.lock`
that is there then may be another git's: zigame deletes none, and the log names it. A command in a terminal
waits as long as it takes.

**What it leaves out**, and every checkpoint after it: the lines of a new project's
`.gitignore` that this one's hasn't, and `/dist/`, where `zigame build` puts the
game. They go into `.git/info/exclude`, and the project's `.gitignore` stays as it
is (`history/left_out.zig`'s `ensureAll`). `.zigame/` is one of them: it holds
caches, logs and the key that signs the game's updates. A `.gitignore` that lists what
is wanted (`!*.*`) would bring that key back in, so every checkpoint sees to it that
`.zigame/.gitignore` is there and leaves out the whole folder: that one outranks the
project's. What somebody staged of it by hand (`git add -A`) goes into no checkpoint, and
into none that a rollback saves first: it is unstaged and stays on the disk. Where a history
holds the key already, `zigame check` says so, and no Undo, Redo, rollback, switch, merge or set that
was kept aside takes it from the disk or puts an older one there.

**Nor does it take in what an agent CLI has set for the folder**: `.codex/`, `.gemini/`,
Antigravity's `.agents/` (`.agent/`, `_agents/`, `_agent/`, `.antigravity/`) and
`.claude/settings.local.json`, at the top of the project and, for all that begin with a dot, in any
folder of it. A server's key may stand there, and a history that is
pushed would send it. **They stay out whole**, with the skills and rules that a team shares
in them: a lane and a clone don't have those, and no rollback brings one back. You read it
where the history begins: "Kept out: a .env file, .codex (they can hold keys)". The files stay
where they are, and `git add -f .agents/skills` takes some in. A folder of your own called
`_agents/` or `_agent/` stays out too, and `zigame check` says so. What is shared goes in as
in any new project: `AGENTS.md`, `.mcp.json` and the rest of `.claude/`. **A `.gitignore` that
lists what is wanted (`!*.*`) outranks all this** but for `.zigame/`, and takes these settings
in: give it a line for each, such as `/.codex/`, at its end.

**Nor a `.env`**, in any folder, nor any other name that begins or ends with `.env`, such as
`.env.local`, `.envrc` and `prod.env`, nor a copy that lies beside one (`prod.env.bak`): tools look for their keys in one. `.env.example`,
`example.env` and their like, which say which keys there are, go in (all of them: docs/PACKAGING.md →
"What is copied, and what is not"). A file of the game's that is called so, such as `data/forest.env`,
goes in with `git add -f`, and `zigame checkpoint` names it when there is nothing else to save.
A `.gitignore` that lists what is
wanted outranks this too. That is so for every checkpoint, in a project that had a history before as
well: zigame tells the project's own repository (`.git/info/exclude`, `history/left_out.zig`).
`zigame check` names a `.env` that the history holds: `git rm --cached` keeps it out of the next
checkpoints, but the older ones have it still, so a key that was in it needs a new one before anybody
else gets the history.

**What is at `.git` already is never written over:**

| In the project's folder | `startHistory` |
| --- | --- |
| no `.git` | makes the repository and the first checkpoint |
| a repository without a commit (`git init` by hand) | makes the first checkpoint, on its branch and with its settings |
| a repository with commits, a damaged one too | does nothing, and answers an empty `commit` |
| a `.git` that Git can't read | does nothing: `error.GitFailed`, with Git's own words in the log |

A repository in a folder above the project doesn't count (docs/PROJECT_FORMAT.md →
"Checkpoints and undo"). It isn't touched, and the project gets one of its own
inside it. **If the bigger one doesn't track the game's files yet, its next `git add
-A` takes the folder as a repository of its own, without the files in it**; files it
tracks already stay tracked. Without Git nothing begins: `error.GitFailed`, and the
log says that the history needs Git, a free program ([git-scm.com](https://git-scm.com)).

### Your changes before a turn

A turn's checkpoint commits everything that changed (`git add -A`), so it holds
only the turn's work when the tree was clean as the turn began. **The editor
makes it so** (`chat_fold.noteTurnStart`, called before the message goes to the
CLI): changes no checkpoint holds yet, such as a script edited in another editor,
a file dropped into the folder or an agent guide brought up to date for a newer
engine on launch (docs/PROJECT_FORMAT.md → "The MCP port"), are committed first
as the person's own
checkpoint, `edit: Your changes, saved before the agent's turn` (kind
`direct_edit`; the strip says "Your edit"). The turn's checkpoint then holds only
what changed while the turn ran, its "What changed" summary starts from the
person's checkpoint, and Undo of the turn reverts the turn alone; the person's
checkpoint is the next one down the stack. A clean tree makes no commit. 
(`chat_turn_tests.zig`, "a hand edit made before a turn…").

No checkpoint takes `*.replay.perf.json`, which is a measurement of one computer (docs/PRIVACY.md → "What a
recording holds"; `history/left_out.zig`), nor a new `.env`, `.env.local` or `prod.env`, which may hold somebody's keys:
it stays on the disk as it is, whatever is undone, rolled back or merged, unless `.gitignore` has `!.env`.
A lane is made from a checkpoint, so a game that is played in one doesn't find that file: put one there by hand.
Whatever takes a folder away asks for such a file first, and says which one to move out: a lane that is removed
(`lane_rm`), a package that is updated or removed, and the copy of an upgrade that is taken.

**A hand edit made during a turn belongs to the turn.** Git sees one working
tree and cannot tell who wrote a file, so a file saved in another editor while
the agent works is in the turn's checkpoint, and Undo of the turn takes it out
again. Save it before sending, or after the turn ends, to keep it apart. The
same holds the other way: an editor edit made during a turn (a drag, a field) is
its own `edit:` checkpoint and commits what the agent had written by then, so the
turn's own checkpoint holds the rest.

### The edit trail

A checkpoint says what changed, not who changed it or what the agent already knows. **The
edit trail** is how the agent learns what the person did while it was not looking
(`src/ops/edit_trail.zig`). Each copy of the project, that is
each `Session`, keeps one, so a lane's copy has its own.

**What goes on it.** Every edit the person makes in the editor: the direct-edit funnel
(`preview_commands.recordDirectEditKeyed`, the caption every editor verb ends in), an undo or
redo (`recordHistoryAction`), a mutating `/` command, and, with the entity, component, field
and old → new value, a field typed into the drawer (`drawer_field_rows.commit`) and a single
entity moved or scaled with the gizmo (`preview_gizmo.finishGizmoDrag`). A field write and the
caption that follows under the same key are one entry, and a slider dragged for a second
folds into it, keeping the first old value. Every file the watcher sees change outside
zigame's own writes (`hot_reload_ops.onFileChanged`) is on it too, as `by: disk`. Each entry
has a number (`seq`), a time, and whether the game was playing.

**What does not.** The agent's own work. Its MCP calls never record anything, and a file that
changes on disk while the agent is acting is taken as its own: from each MCP call's start to
its end (`tools.call`), and from each of the CLI's own tools' `tool_use` to its `tool_result`
(`chat_fold`), with `window_slack_ms` (500 ms) either side, judged by the file's modification
time. A tool that writes only the file it names (Write, Edit, MultiEdit, NotebookEdit) covers
that file alone (`EditTrail.agentBeginFile`), so the person's save of another file while it waits
for its answer (a busy machine, an approval card) is still told. The CLI's own tools are timed
when the editor reads their lines, which can come in the same frame as the file they wrote, or
after it. So a change waits until half a second after it was written, and is judged as a frame
begins (`EditTrail.settle`, before the watcher's new changes): a call read by then still covers
it, and a Write's call takes its own file's change that is still waiting, however late it is
read. ⚠ A file the person saves while one of the agent's other tools runs (Bash, an MCP call,
Codex's `apply_patch`, whose start can name fewer files than it writes), or within half a second
of one, counts as the agent's and is not told.

**How the agent hears it.** The answer to its next MCP call carries one more text block
(`tools.withTrailNote`, beside the checkpoint reminder): `zigame edit trail: since your last
call the person changed this copy: moved Crate to (3, 0.5, 0) (was (1.5, 0.5, 0)); created
scripts/notes.lua on disk. Work from the project as it is now: …`. It names at most six
changes and stays under 900 characters; past six it says how many more and that `edit_trail`
with `since` lists them. Each change is told once. Reading `edit_trail` counts as told, and a
person's own `/` call neither hears the note nor uses it up. The cursor is one per trail: one
agent per copy. In a lane's view the person's edits go on that lane's trail, through its worker's
person's door (`lanes/person_door.zig`). The door runs between MCP calls, so an edit made during
the agent's call lands after it, wins, and is told.

**Where it is kept.** `.zigame/edit-trail.jsonl`, outside the game's files: a header line
(`compacted`, `next_seq`) and one JSON line per entry. It holds the newest 200 entries, and the
older ones are dropped and counted in `compacted`. It is written at most once a second from
`Session.pump` and when the session closes, and never for a read-only project. Read back by the
next session of the copy, it counts as told, because it was the last agent's to hear. A
stranger's file is read line by line, at most 1 MiB, and bad or out-of-order lines are skipped.

**The doors.** The op `editTrail` (`edit_trail_ops.opEditTrail`), the MCP tool
`edit_trail {since}` (the rows after `since`, oldest first, within the lean answer's 3,000 characters, with
`more` and a hint naming the next page's `since` when it stopped short), `zigame trail <dir> [--since N] [--json]`,
and `/edit_trail [since]`.

**Where the person sees it apart.** The history strip already tells the two apart: the
person's own edits are `edit:` checkpoints labelled "Your edit" (`history_cards.kindLabel`),
and the agent's are its turn's `agent:` checkpoints. The trail is what the agent reads.

`zigame mcp` passes no trail to its server: it cannot see a terminal agent's own Write and Bash
calls, so it would tell the agent its own files as the person's. Tests:
`src/ops/edit_trail_tests.zig` (the trail alone), `edit_trail_ops_tests.zig` (on a Session,
the file), `src/mcp/edit_trail_note_tests.zig` (the note through `tools.call`, the budget), and
`src/editor/edit_trail_tests.zig` (headless, the gate 16 stand-in Claude Code: the person moves
the agent's crate and saves a file mid-turn, and the next answer says so; the stand-in's Write
parks, so the person works only once the editor has seen the agent's acts end, however late
its lines arrive; and, frame by frame with no CLI, a Write's call read in the same long frame as
its file, and the person's save while a Write waits for its answer).

### Rollback is a commit, with trailers

```
rollback: to ffa9c72 - add an enemy sphere

Rollback-Of: ffa9c728291535c33ac76665a1ef1da7cf659589
Was-Head: d0228f2fdbbced57b25089e1f70b881a3aff0744
```

`Rollback-Of:` is the checkpoint whose tree was restored; `Was-Head:` is where
the line was before. They are how the UI knows two things it cannot otherwise
know:

- **Where the tree actually is.** `Log.effective_head` is HEAD, or — when HEAD
  is a rollback — that rollback's `Rollback-Of`. Every checkpoint between the two
  gets `newer_than_current = true`: the strip greys those rows and offers
  **Return to latest**.
- **What "latest" means.** `returnToLatest` walks back over the run of rollback
  commits at HEAD and takes the **oldest** one's `Was-Head`, so rolling back
  twice and then returning lands on the newest checkpoint, not on the first
  rollback. It refuses with `AlreadyAtLatest` when HEAD is not a rollback.

Mechanically a rollback is: (optionally commit the dirty tree as `edit: …`),
copy or delete the files the target does not have, `git checkout <target> -- .`,
commit. It coexists with undo by construction — a rollback of a revert, or a
revert of a rollback, is just another commit — with one rule: **a rollback ends
the undo run**. The walk described in "Undo and redo is a stack" stops at it,
because a rollback replaced the tree wholesale and the reverse patch of a
checkpoint below it would not apply. Undo becomes available again on the next
turn or direct edit; to reach anything older, roll back — it reaches any
checkpoint.

## Undo and redo is a stack

Nothing is ever rewritten, so an undo is a **new commit** (`git revert
--no-edit`). That is what makes it safe, and it is also the whole difficulty:
after one Ctrl+Z, HEAD is a `Revert "…"`, so **reading HEAD alone answers
"nothing to undo"** and the second Ctrl+Z does nothing. (It shipped that way
until the gate run found it: only alternating undo/redo worked.)

The stack is therefore read off the **run of subjects**, newest first
(`history.undoTarget` / `history.redoTarget`, pure functions over `[]const []const u8`,
and `history.stackOf` for both at once):

- **Undo** — walk back from HEAD letting every undo cancel the next checkpoint
  below it, and revert the first checkpoint left standing. Repeatable down to
  the project's first checkpoint.
- **Redo** — the mirror, restricted to the **unbroken run of undo/redo commits at
  HEAD**: reapply the most recently undone checkpoint that has not been put back.
- **A new checkpoint ends the redo run.** It has no `Revert "`/`Reapply "`
  wrapper, so the redo walk stops at it — making an edit after undoing throws the
  redo stack away, exactly as any editor does. Undo then follows the new line.
- **A rollback, a restore, a hand-made commit or the project's first commit ends
  both runs** (they are `not_a_checkpoint`).
- **A copy kept by `remove_file` is no step of its own.** `Kept <path> before removing
  it` (docs/PROJECT_FORMAT.md → "Removing a file") belongs to the checkpoint that holds the
  removal, and both walks pass over it. Its prefix says what Undo of that checkpoint does:
  `agent: Kept …` is the turn's own work and goes back in the same commit
  (`history.keptUnder`), so one Undo gives back the project before the turn; `edit: Kept …`
  is what somebody else wrote, so the file is back and stays. Only when an older checkpoint
  wrote the same file and cannot be reverted under it does that one take the copy along
  (`history.keptOver`). Where somebody wrote a file again that the agent had made and removed,
  their copy stands over the agent's and `git revert` refuses the one below: then the agent's
  copies go back file by file, and no file further than somebody else left it last
  (`checkpoint_ops.agentsFiles`). A turn that changed nothing in the end is undone by an empty
  commit.

Both keep the rules the plumbing already had: the working tree must be clean for
a redo (a revert over local edits stops in a conflict, and a half-applied redo is
the one state a person cannot reason about), neither runs while Play is on, and
each reloads the open scene from disk afterwards with the watcher's own report
suppressed.

`UndoResult.caption()` / `RedoResult.caption()` answer **what moved**, prefix
removed — `zigame undo` prints `undid: Rotated Cube by 45° (677ee01, 1 file(s))`
and the editor's status strip says `Undid: Rotated Cube by 45°`. The full subject
is still on the result for anything that wants it.

> ⚠ **The strip's buttons must read the run too.** `Session.commitDirection` reads
> ONE subject, which was enough when undo only touched HEAD and is not enough now:
> a strip that enables Undo from `commitDirection(head_subject) == .applies` greys
> the button out after the first undo while `Ctrl+Z` still works. Use
> `api.historyStack(subjects)` or `HistoryLog.stack(scratch)` — the same reading the
> keys use, over the log the strip already has.

### The confirmation card

`planRollback` and `planSwitch` return the same `Plan`, computed from
`git diff --name-status HEAD <target>` plus `git status --porcelain`. They touch
nothing. The card must show all six lists and collect both choices:

| Plan field | The card says | Choice it must collect |
| --- | --- | --- |
| `modified` | "3 files change" | — |
| `restored` | "1 file comes back" | — |
| `deleted` | "**2 files will be deleted**", named | **Delete 2 files · Keep them aside · Cancel** |
| `dirty` | "unsaved edits to 1 file" | **Save first · Discard · Cancel** |
| `untracked` | "2 new files (kept)" | — (they stay as they are) |
| `written_over` | "Yours, in no checkpoint: kept aside, 1.4 GB", named | — ("What is in no checkpoint") |

What `dirty` and `written_over` take on the disk is on the card too (`dirty_bytes`,
`written_over_bytes`), and each list says how many files it has, however few it names.
A new file that no line of `.gitignore` names goes into the checkpoint when **Save first**
is chosen, and is not kept aside: the card then says so (`saved_first`).

`plan.needsDeletedChoice()` / `needsDirtyChoice()` are the predicates. Without a
choice, `rollback` and `switchTo` refuse with `error.DeletedChoiceRequired` /
`error.DirtyChoiceRequired` and change nothing. They recompute the plan
themselves, so a tree that changed while the card was open is refused again
rather than acted on.

- `deleted = .keep_aside` writes `manifest.json` and moves each file to
  `.zigame/aside/<id>/files/<path>` beside it. `.zigame/` is
  git-ignored, so an aside set is never committed.
- `dirty = .save_first` commits the working tree as `edit: saved before rolling
  back to <id>` first — the work becomes a checkpoint like any other. It changes
  what the rollback then has to do (an untracked file becomes tracked, and may
  now be in `deleted`), so the plan is recomputed and the choices re-checked.
- `dirty = .discard` takes the tracked changes off the disk. They are kept aside, with
  the reason `discarded`. Untracked files stay either way, or are kept aside where a file
  of the target goes.

### Aside sets

```
.zigame/aside/ffa9c72/
├── manifest.json          {"zigame_aside":1,"id","reason","target","from","created","created_ns","files":[{path,size}]}
├── unfinished             only until Git is through: the commit the project is at
└── files/scripts/spin.lua
```

The id is the target's short sha (`ffa9c72`, `ffa9c72-2` if that folder exists);
for a fork switch it is the tip's. `listAside` reads every set, the latest first, `restoreAside`
moves the files back, commits `restore: N file(s) kept aside from <id>` and
removes the set. What was in
no checkpoint goes back into none (the `reason` is `written over`): `.gitignore` may
name it, so nothing is committed and `commit` is "".

**A set stays until somebody restores or deletes it**: none goes by itself, or by its age.
So `/history` says what each one takes and what all of them do, and deletes one after its
card has asked (`deleteAside`, `zigame aside delete <id>`, `/delete_aside <id>`). An agent
may ask for it too (`delete_aside`), and then the person is asked like for any other call
that nothing approves by itself. Nothing brings a deleted set back. What a link leads to is
not in the set and is not deleted.

### What is in no checkpoint

A rollback, a switch, an Undo, a Redo, a merge and a restored set write files. Where
one of them goes there may be something that no checkpoint holds: a file made anew under
an old name, one that `.gitignore` names, a folder of such files where the history has a
file, or a file where it has a folder. Git writes over most of these, or deletes
them, without a word. So `history/written_over.zig` looks first, and then:

- **it is moved into a set** with the reason `written over`, before Git writes anything.
  Moved, not copied: that is as quick for a cache of gigabytes as for a note, and takes no
  more room. Only where `.zigame/` is on another disk it is a copy. A link is kept as a
  link. If it can't be moved, the operation does not begin;
- **it is named**: in the plan (`written_over`), in the result (`kept`, or
  `UndoResult.aside`), in the answer of the command, in the chat and in the log;
- **it goes back by itself** once the project is at the checkpoint it was taken from: after
  a return to the latest, a Redo, a switch back or the Undo of a merge. Never over
  something that is there by then: the set stays;
- if Git gives up, it is back where it was at once. So is all else when a hook refuses the
  commit of a rollback: the last checkpoint's files are there again.

A repository inside the project (a folder with a `.git` of its own) stays where it is: Git
leaves that folder alone too.

A set is a folder of plain files, and a stranger's project can come with one. So nothing of a
set goes into the project's `.git`, and nothing goes out of or into the project by a link:
such a set stays where it is, and Restore refuses it.

What an old history holds of `.zigame/`, such as an older chat, is treated like any other
file. A history with a *file* called `.zigame` is refused: Git would delete the folder for it.

`.zigame/aside/.gitignore` keeps the sets out of a commit by hand, whatever the project's own
`.gitignore` says. Where `.zigame/` itself is a link, no set is made and the operation does not
begin.

**When zigame or the computer stops between the move and Git's write**, the files are in the set
alone. So a set is `unfinished` until Git is through, and the editor and every command that opens
the project put such a set back first, where HEAD is still the same commit (`history/cut_off.zig`).
Never over something that is there: that one stays kept aside. Where HEAD is another commit Git was
through, so the sets stay and the line names them. One line says it, in the chat and on
stderr. A window that is moving files holds `.zigame/aside/.lock` meanwhile, and nobody puts back,
restores or deletes what it moves. The mark and the list are flushed to the disk before the first
file leaves, and so is a copy before the file it was made from goes: they are there after a power
cut too. A Git that such a zigame had started goes on by itself: it is waited for, ten seconds at
most, and while its `index.lock` is there nothing goes back and the line says so. On a disk without
file locks nothing goes back by itself. `project.json` is copied, so that a project is never without
one. What Git itself had written by then stays as it is.

An Undo and a Redo ask nothing first. So where Git itself stops, at a new file that
`.gitignore` does not name, they stop too (`error.FileInTheWay`): nothing changes, the log
names the file, and whoever pressed it reads what to do. Move it away, and both go on. Before
an Undo a checkpoint does as well; after one there is nothing to redo.

What Discard throws away is kept the same way, with the reason `discarded`, and comes back
only when somebody asks for the set. A file that Git leaves as it was is in no set.

**A package's update or removal** takes its whole folder away. What somebody has in there
and in no checkpoint is moved into a set first, with the reason `written over`, and the
answer names it. An Undo of the update brings the new files back; a changed file of the
package stays in the set, for Undo has written that one. A repository that somebody made in
that folder, and a link there, are kept like a new file, also when the package itself is as it
was fetched: its hash leaves both out. A repository that comes back has its empty `refs/` and
`objects/` again, without which Git does not know it.

A change that Git was told not to look at (`git update-index --assume-unchanged`, or
`--skip-worktree`) is in none of its lists, and a rollback, Discard, a merge and a restored set
write over it. It is looked for (`written_over.unseen`) and kept the same way. It stays in its
set until somebody restores that, for the history has the file too.

A `.env` is not among them: no write of the history touches one that no checkpoint holds
(`left_out.onlyHere`; `EnvInTheWay` below), nor the key that signs updates. What another
program writes into the same file while Git is at work is not seen.

### Versions and forks

- **Version** = annotated tag `v/<slug>`, message = the name as typed.
  `listVersions` reads the name from the tag and the caption from the commit in
  one `for-each-ref`. A duplicate is `error.AlreadyExists`.
- **Fork** = branch `fork/<slug>`, created without switching. The name as typed
  is kept in `branch.fork/<slug>.description` (git's own place for it) and the
  moment of the fork in `branch.fork/<slug>.zigame-created`; neither is
  load-bearing — `listForks` falls back to the slug and to the fork point's
  commit time. `ahead`/`behind` come from `rev-list --left-right --count`.
- **Slugs** (`history.slug`) are lowercase ASCII letters, digits and single
  dashes, at most 48 characters. That alphabet cannot produce anything git
  rejects in a ref (`..`, `@{`, a leading `.` or `-`, a trailing `.lock`, control
  characters, `~^:?*[`). A name with nothing sluggable in it is
  `error.InvalidName`. Any function taking a name accepts the slug, the full ref
  (`fork/try-it`) or the human name.

### The main line

Read, never assumed (`History.mainLineBranch`), in this order: `zigame.mainline`
in git config if it names an existing branch; the current branch when it is not
a `fork/`; `main`; `master`; `init.defaultBranch`. First existing wins.

**Switching back.** `planSwitch` / `switchTo` also take the main line, named by its own
branch name (`master`, `main`, …): a person who switched to a fork comes back through the
same plan and the same choices (`History.switchBranch`). A fork wins a name both could
mean — `fork/<name>` is looked up first — so the main line is only ever reachable by its
branch name. The Forks tab's first row is the main line, with **Switch** once the tree is
on a fork. Found by the end-to-end test, whose "switch between
the two" had a door one way only (`no fork named fork/master`).

`makeMainLine` promotes the fork that is **currently checked out**
(`error.NotOnFork` otherwise — promoting must never rewrite the working tree
behind the user's back, and the flow is "switch to it, look at it, keep it"):

1. the old main line is kept as a new `fork/<slug of its tip's caption>`, with
   the description `previous main line: <caption>`;
2. the main-line branch is moved to the fork's tip and checked out (same tree,
   no file changes);
3. the fork's own branch is deleted — it *is* the main line now.

`keepBoth` deliberately does nothing: it returns the two branches and their tips
so the UI has one place to read what "both" means, and so nobody writes a merge
dialog.

### Compare

`compare(a, b)` gives a file-level diff (`added` / `removed` / `modified` with
both sizes, from `git ls-tree -r -l`) and, for every changed file under
`scenes/`, an entity-level diff: entities added, entities removed, and per
entity the component fields that differ, with old and new values encoded exactly
as the scene file spells them. Both sides are parsed with the real scene
serializer (`src/scene/serialization.zig`) into throwaway worlds and diffed by
entity id, so the answer is semantic rather than textual — a file whose entities
are merely listed in another order shows no changes. The scene tree's **sibling
order** is content, though (the file's `"children"` / `"roots"`): an entity that
MOVED among its siblings gets an `order` change, its 1-based position on each side
(`~ Crate_3..order: 3 -> 1`), and only the ones that moved — one row dragged past
five is one change, and an addition, a removal or a reparent shifts no one
(`scene_diff.siblingMoves`). A side that does not parse becomes `SceneDiff.note`
and the file-level diff still stands.

```
scenes/main.json: +0 entities, -0, 2 changed
  ~ Camera.Transform.position: [0, 2.6, 6.5] -> [0, 4, 9]
  ~ Enemy.Script.: - -> {"path":"scripts/spin.lua","enabled":true}
```

(A component that only one side has is one row with an empty field name and a
null on that side.)

**`summary_only`** (`CompareOptions.summary_only`, `api.CompareRequest.summary_only`)
is the same answer without what a checkpoint card does not show: no file sizes
(both 0), no captions (""), and a side given as a full sha is taken as given
instead of `rev-parse`d. What is left is the `diff --name-status` and one `show`
per side of each changed scene — **3 processes** for a one-scene checkpoint where
the full compare is 9 (`history_tests.zig` → "a summary-only compare answers the
same changes in half the git processes" counts both). The editor's "what changed"
line on every checkpoint card is this compare of a commit with the one before it,
turned into words by `change_summary.zig`. The
MCP tool and the CLI keep the full answer.

### Merging

`merge_lane <lane>` (`history/merge.zig`, `ops/merge_lane_ops.zig`) puts what a lane's
checkpoints changed onto the main line as **one** commit, `merge: <lane>: <the lane's last caption>`, with the
trailers `Lane: <lane>` and `Lane-Tip: <sha>`. The commit has one parent, so history stays linear (no git merge
commit), and `merge: ` is one of `history.prefix`'s kinds: Undo reverts it like any checkpoint and Redo puts it
back. The lane stays until it is removed.

Against the merge base (`git merge-base HEAD lane/<name>`), path by path:

- **Only the lane changed it**: the lane's file, added, changed or removed. When the main line has not moved since
  the lane began, that is every path, and the main copy's tree becomes the lane's.
- **Both changed it the same way**: left alone. **Only the main copy changed it**: stays.
- **A scene both changed** (`scenes/*.json`) merges **by entity id** (`history/scene_merge.zig`): base, lane and
  main each load into a throwaway world, as compare does. An entity only one side added, removed or changed comes
  from that side, field by field; a field both changed to different values is a conflict. An id both sides added
  is renumbered on the lane's side, above every id either file uses, unless both added the
  same entity (same name, parent and components), which is kept once. When both reordered the same children, the
  main copy's order stays (a note says so). A scene with prefab instances merges the same way, entry by entry
  (`history/instance_merge.zig`): an instance's members keep one id each too, and an instance whose prefab differs
  between the sides is taken whole. A scene a side cannot load merges as text.
- **Other text both changed**: `git merge-file`, through `git.Runner`, on scratch copies in `.zigame/merge/`
  (removed before the answer). Where both changed the same lines it is a conflict, and a choice keeps that side's
  lines there and both sides' changes everywhere else.
- **A binary file both changed** (a NUL in its first 8000 bytes, git's own test), or a file one side removed
  while the other changed it: a conflict, taken whole.

**A conflict writes nothing, and never markers in a file.** The answer names each: its item
(`scenes/main.json#4.Transform.position`, `scenes/main.json#4` or a file's path), the entity's name, the component
and field, and the base, lane and main values. The caller asks again with `take lane|main` for every conflict, or
`choices` per item; a choice on an entity or a file covers every conflict inside it, and the closest one wins.
`plan` gives the same answer (each file, how it merges, and for a scene each entity it takes: its id in the lane's
file, its name and whether it is added, removed or changed; the conflicts, the renumbered ids) and writes nothing,
not even git's index, so an agent's `plan` runs without a card (docs/PRIVACY.md → "What you always allow"). The text
merges it works out go through `.zigame/merge/`, made new and removed again; a link there is refused.

**Parts** (L4): `files` takes only those files, `entities` only those entities of a scene (`scenes/main.json#4` or
`#Name`); what is left out is counted. Several lanes merge one after another, each against the main line as it is
then.

**Unsaved work.** Before writing, the open scene is saved. If the main copy has unsaved changes to a file the merge
writes, they are first committed as their own checkpoint, `edit: saved before merging <lane>` (as `switchTo`'s save
first does), so undoing the merge keeps them. A file that `.gitignore` names goes into no
checkpoint: where the lane has one there, it is kept aside, and a note says so ("What is in no checkpoint"). Only the lane's checkpoints are merged: files in the lane's folder
that are not in one are counted (`lane_unsaved`) and left. A merge waits while the game plays (a plan does not);
after it every merged file is in the open session, once, before the call is answered (below), and the history list
refreshes.

**What the merge brings in.** When git is done the session applies the merged files itself, in one go
(`hot_reload_ops.applyWritten`): `project.json` first, so its settings and fonts are there for the rest, then
`strings.json`, then the models, pictures, sounds, scripts and screens, and the open scene loads again over them.
The watcher takes the files as known (`Watcher.settleFiles`) and is not read while git writes, so nothing loads
twice and half a merge is never loaded. A `.blend` that came with its model is not exported again; one that came
without it is, off the frame (docs/ASSETS.md, "`art/` sources and the watcher").

**Off the frame.** In the editor, `merge_lane` from the agent or from the merge sheet runs on a thread of its
own (`ops/merge_background.zig`), as `lane_new` does: the frame keeps drawing and answering while git works,
and the call is answered once the merge is committed. The plan and the scene merges run there with a registry
of their own (the built-in components, the scripts' declared fields and the project's native components,
as `zigame build` reads them). Saving the open scene before and reloading it after run on the frame; the chat lists
the checkpoints again (a `git log`) on the frame after that one. While
git writes, other calls to the main copy wait and then run in the order they came; a call to a lane goes to
its worker as before. One merge runs at a time per project; the next waits its turn. An edit the person makes
while git writes is kept on top of the merge, unsaved: the reload merges the world as it is now with the merged
file by entity id. Closing the editor
while a merge writes waits for its commit; a merge still waiting fails. The status strip says which lane is
merging, with a spinner, and so does that lane's view; the person merges through the merge sheet ("With lanes"). A CLI or test session merges in line.

**Merging the same lane again** uses the merge base again, so a field the lane changes again after a merge can show
as a conflict with the value that merge brought; choose `lane`.

### Safety

Every public call starts with `checkHealth` — read from the git dir, with no
`git` process when HEAD names a branch ("What a refresh costs"): **detached HEAD** →
`error.DetachedHead`, a half-finished merge / rebase / revert / cherry-pick /
bisect (`MERGE_HEAD`, `REVERT_HEAD`, `CHERRY_PICK_HEAD`, `rebase-merge`,
`rebase-apply`, `BISECT_LOG` in the git dir) → `error.OperationInProgress`. That
includes the read-only calls: a UI that wants to draw the strip in those states
should call `checkHealth` itself and show the named error.

`History.open` refuses anything that is not **the root of a git repository
holding a `project.json`** (`assertProjectRepo` is the same check without
keeping anything open). Both halves matter: a folder with no manifest is
`error.NotAProject`, and a project without a `.git` of its own is
`error.NotARepository`, inside somebody else's repository too — that root is not
its own, and a rollback there would rewrite the wrong tree. This is what makes it
impossible to point history at the engine's own checkout. A `.git` that Git cannot
read is `error.GitFailed`: there may be a history in it, so nothing says it has none.

After every write the tree is checked clean (`git status --porcelain
--untracked-files=no`); anything left over is `error.TreeNotClean` rather than a
silent half-move.

**Found by the 2026-09-26 review**, each with a test in
`history_tests.zig`: a plan's `git diff --name-status` runs with `--no-renames` — a
rename detected as one parsed as "modified" under its new name, the old name was
never deleted, and a rollback over a rename kept both files; `restoreAside` takes
only a single folder name under `.zigame/aside/` — the id chose the folder deleted
afterwards, and `aside restore ../..` with a `manifest.json` at the root deleted the whole
project, `.git` included; a fork's description is
stored with its control characters as spaces — `listForks` reads the config line by
line and a newline forged another fork's name; and a git call may print up to
`git_process.max_output_bytes` (256 MiB) — at the old 1 MiB cap a bigger answer (a
2 MiB scene through `git show`) did not fail, it **hung**: git blocked on a full pipe
while the engine waited for it to exit. Commits use the same identity fallback as the rest of the
engine — `zigame <zigame@localhost>` when the machine configured none — so a
fresh machine or a CI runner never sees "Please tell me who you are".

## The API

`History.open(allocator, io, dir)` once, then call methods; results carry their
own arena and are freed with `result.deinit()`. A caller that opens one per call
keeps the `Location` (`Location.find`, `History.openAt`, `Location.stillThere`)
so it asks git where the repository is only once.

```zig
const history = @import("zigame").history;

var subject = try history.History.open(allocator, io, project_root);
defer subject.deinit();
```

### List

```zig
const listed = try subject.list(allocator, .{ .limit = 200 });
defer listed.deinit();
for (listed.checkpoints) |checkpoint| {
    // .id .kind .caption .timestamp .files .added .modified .deleted
    // .is_head .newer_than_current .versions .forks
    std.debug.print("{s} {t} {s}\n", .{ checkpoint.shortId(), checkpoint.kind, checkpoint.caption });
}
// listed.head, listed.effective_head, listed.branch, listed.main_line
```

One `git log --root --name-status` call, parsed defensively; HEAD is its first
record. `.main_line = false` skips working out `listed.main_line` (a `git config`
process) and leaves it empty — the editor's strip does, since it never draws it.

### Plan, then roll back

```zig
const plan = try subject.planRollback(allocator, id);
defer plan.deinit();
if (plan.needsDeletedChoice() or plan.needsDirtyChoice()) {
    // show the card; it decides
}
const result = try subject.rollback(allocator, id, .{
    .deleted = .keep_aside,   // or .delete
    .dirty = .save_first,     // or .discard
});
defer result.deinit();
// result.commit (empty when nothing moved), .target, .files_changed,
// .deleted, .restored, .aside (the set id), .saved_commit,
// .kept (.over and .discarded: the .id and the .files of what no checkpoint holds)
```

`try subject.returnToLatest(allocator, choices)` is the same result: it rolls
forward to the checkpoint the first rollback left.

### Versions

```zig
const version_slug = try subject.saveVersion(allocator, "Before the boss fight", null); // null = HEAD
defer allocator.free(version_slug);                                   // "before-the-boss-fight"
const versions = try subject.listVersions(allocator);                 // .slug .name .commit .caption .created
defer versions.deinit();
try subject.deleteVersion(allocator, "before-the-boss-fight");
```

### Forks

```zig
const fork_slug = try subject.fork(allocator, "Boss fight", from_id);  // from_id null = HEAD; does not switch
defer allocator.free(fork_slug);
const forks = try subject.listForks(allocator);   // .slug .name .branch .tip .tip_caption .ahead .behind .created .is_current
defer forks.deinit();

const plan = try subject.planSwitch(allocator, "boss-fight");          // same Plan shape
defer plan.deinit();
const switched = try subject.switchTo(allocator, "boss-fight", .{ .dirty = .discard });
defer switched.deinit();

const promoted = try subject.makeMainLine(allocator, "boss-fight");    // must be checked out
defer promoted.deinit();                                               // .main_line .tip .promoted .kept_as .kept_tip
const both = try subject.keepBoth(allocator, "boss-fight");            // a no-op that reports the state
defer both.deinit();
```

### Compare

```zig
const comparison = try subject.compare(allocator, "HEAD~3", "HEAD", .{});
defer comparison.deinit();
for (comparison.files) |file| // .path .change .size_a .size_b
for (comparison.scenes) |scene| // .path .added .removed .changed .note
```

Pass `.{ .registry = &your_registry }` to reuse a live one; the default builds
one with the built-ins. `.scene_prefix` defaults to `"scenes/"`.

### Aside

```zig
const sets = try subject.listAside(allocator);        // .id .reason .target .from .created .files .bytes()
defer sets.deinit();                                   // .bytes() of them all
const restored = try subject.restoreAside(allocator, sets.items[0].id);
defer restored.deinit();                               // .commit ("" for what was in no checkpoint) .restored .overwritten .kept
const gone = try subject.deleteAside(allocator, sets.items[1].id); // .files .bytes; nothing brings it back
```

### Errors

`NotAProject`, `NotARepository`, `DetachedHead`, `OperationInProgress`,
`NotFound`, `DeletedChoiceRequired`, `DirtyChoiceRequired`, `AlreadyExists`,
`InvalidName`, `AlreadyAtLatest`, `NotOnFork`, `UncommittedChanges`,
`EnvInTheWay`, `TreeNotClean`, `GitFailed`, `IoFailed`, `OutOfMemory`.

`EnvInTheWay`: a fork, or a set that was kept aside, holds a `.env`, and the project
has one of that name that no checkpoint holds. Git would write over it, so
`switchTo` and `restoreAside` change no file until the person has moved it away. A
switch that saves first looks again after that: a `.env` that `git rm --cached` let go
of is in no checkpoint from then on. The checkpoint it saved stays. **Discard** (of a switch, a
`rollback` or a `returnToLatest`) is refused the same way while such a `.env` is on the disk, for
it would write the last checkpoint's over it: save first, which leaves it alone, or move it away. `updatePackage`
and `removePackage` answer the same for one in the package's folder.

`NotARepository` is no fault: the project has no history yet, and can begin one
("A project without a history").

### A silent refusal is an answer, not a fault

Half of what this module asks git is a **probe** whose "no" is the answer it
wants — and git says that "no" by exiting non-zero with **nothing on stderr**
(`config --get`, `config --get-regexp`, `rev-parse --verify --quiet`,
`symbolic-ref --quiet`, `show-ref --verify --quiet`). Routed through the strict
reader those became `error.GitFailed` **and** a log line with nothing in it:
`error(history): git config:` — a red status light at editor startup naming
neither the setting nor the reason.

Two rules close it, both in `git.zig`:

- **Every config READ goes through `Runner.configValue` (null = unset) or
  `Runner.configMatching` ("" = nothing matched).** A config WRITE stays a
  `succeeds` call, where a failure really is one. `Runner.output` is only for
  commands whose failure is a fault, and its doc comment says so.
- **A failure line names the command and how it ended, and is never empty**:
  `git rev-parse HEAD exited 128: fatal: ambiguous argument 'HEAD'…`, or
  `git … exited 1 without a message` when git said nothing at all.

A fresh `zigame new` project logs **zero** error lines through the four calls
the editor makes at startup (`history`, `list_versions`, `list_forks`,
`list_aside`) — including on a machine with no git identity, where the identity
probe's own exit 1 means "unset" and is reported as an `info` line.

## How it is wired

This module is plumbing; the doors are somebody else's file (one `ops`
function, one CLI subcommand, one MCP tool — where the tool is allowed).
All three are in place.

**Which capabilities may be agent tools.** `rollback` and `switch` are **human
actions and are not MCP tools** — like Undo, they are the person's answer to
what the agent did, and an agent that can roll itself back can erase the
evidence. `fork`, `save_version` and `compare` **are** tools ("try it on a
branch"); `history`, `list_versions`, `list_forks`, the two `plan` calls and
`list_aside` are read-only and safe. `start_history` and `delete_aside` are the two that ask:
whether their folder becomes a repository, and whether what was kept for them goes, is the
person's to say, so they aren't among the tools that run without a card
(`agent/allowlist_tests.zig`). `restore_aside`, `make_main_line`,
`keep_both` and `delete_version` are human actions too.
`api.forbidden_tool_names` lists every one that must stay out, and a test in
`src/ops/api.zig` fails the build if any of them appears in `api.tools`.

### One table: op → tool → command

| `ops` function | MCP tool | CLI |
| --- | --- | --- |
| `checkpoint(allocator, .{ summary, picture })` | `checkpoint` | `zigame checkpoint <dir> <summary> [--picture <p.png>\|game\|editor\|<view>]` |
| `history(allocator, .{ .limit })` | `history` | `zigame history [dir] [--limit N] [--json]` |
| `startHistory(allocator)` | `start_history` | `zigame start-history [dir] [--json]` |
| `planRollback(allocator, id)` | `plan_rollback` | (printed by `zigame rollback`) |
| `rollback(allocator, .{ id, choices })` | — **human** | `zigame rollback <dir> <id> …` |
| `returnToLatest(allocator, choices)` | — **human** | `zigame rollback <dir> --latest …` |
| `saveVersion(allocator, .{ name, at })` | `save_version` | `zigame version [dir] save <name> [--at <id>]` |
| `listVersions(allocator)` | `list_versions` | `zigame version [dir] list` |
| `deleteVersion(allocator, name)` | — **human** | `zigame version [dir] delete <name>` |
| `fork(allocator, .{ name, from })` | `fork` | `zigame fork [dir] new <name> [--from <id>]` |
| `listForks(allocator)` | `list_forks` | `zigame fork [dir] list` |
| `planSwitch(allocator, fork)` | `plan_switch` | (printed by `zigame fork … switch`) |
| `switchTo(allocator, .{ fork, choices })` | — **human** | `zigame fork [dir] switch <name> …` (a fork, or the main line by its branch name) |
| `makeMainLine(allocator, fork)` | — **human** | `zigame fork [dir] main <name>` |
| `keepBoth(allocator, fork)` | — **human** | (the editor's "Keep both") |
| `compare(allocator, .{ a, b })` | `compare` | `zigame fork [dir] compare <a> <b>` |
| `listAside(allocator)` | `list_aside` | `zigame aside [dir] list` |
| `restoreAside(allocator, id)` | — **human** | `zigame aside [dir] restore <id>` |
| `deleteAside(allocator, id)` | `delete_aside`, asks | `zigame aside [dir] delete <id>` |

Plus the resource **`zigame://history`**: the checkpoint list as JSON, so a
client can pull "what has happened to this project" in without a tool call.

`[dir]` is optional everywhere but `rollback`: without an action keyword,
`zigame rollback ffa9c72` could not be told from `zigame rollback ./mygame`,
and this is the one command that must never guess. Bare `zigame version` still
prints the engine version; `zigame version` **with any argument** is the
named-versions command.

### The types are the model's own

`src/ops/api.zig` re-exports `Checkpoint`, `HistoryLog`, `RollbackPlan`,
`RollbackResult`, `VersionList`, `ForkList`, `SwitchResult`,
`MakeMainLineResult`, `KeepBothResult`, `AsideList`, `RestoreResult`, `DeletedAside`,
`Comparison` and the choice enums rather than re-typing them: two spellings of
one contract is how they stop agreeing. `History` itself is **not** exported —
only the ops layer may open one, which is what keeps a UI or a tool from
pointing git at a directory of its choosing. Results still own their arena and
are freed with `result.deinit()`; `saveVersion` and `fork` answer a plain slug
the caller frees.

`api.HistoryError` is `api.Error` plus this module's typed refusals plus one the
ops layer adds: **`PlayInProgress`**.

### The three rules the ops layer owns

1. **A `History` is opened per call** against the session's project root and
   closed again: holding one open across frames would pin a repository the
   person may be moving. What the first open FOUND — the root and the git dir,
   two strings, no handle — is kept (`Session.history_location`) and checked
   with two file accesses before each later open, so opening costs no `git`
   process once the session has found the repository ("What a refresh costs").
2. **Nothing that rewrites the working tree runs while Play is on**
   (`error.PlayInProgress`): a rollback replaces files under the running game
   and would swap the live world out mid-frame. The person presses Stop and asks
   again — the engine never stops their game for them. Ref-only writes
   (`save_version`, `fork`) are allowed while playing; they touch no file, which
   is what lets the agent branch before an experiment without interrupting
   anything.
3. **After a write the world is reloaded from disk**, exactly as
   `ops.Session.undoLastCheckpoint` does it: the scene file is the truth again,
   so the open scene is re-read with the watcher's own report suppressed
   (`expectWrite` / `confirmWrite`, so it does not reload a second time), and
   every touched path under `assets/` is dropped from the renderer's cache.
   Scripts need nothing — play is stopped, and Play loads them fresh. Anything
   else that moved reaches the session through the watcher on the next `pump`.
   `dirty = .save_first` writes the **live world** to its scene file first, or
   the person's unsaved edits would not be in the commit they just asked for.

**What the editor polls.** `ops.Session.historyRevision()` is a counter that
moves on every change to what `history` would answer — a checkpoint, an undo, a
redo, a rollback, a version, a fork, a switch, a restore — including one made
through the mailbox from another thread **and one made by another process**.
The checkpoint strip re-lists when the number differs from the one it drew.
There is no push and no subscription.

- **This session's own ops** bump it through `Session.noteHistoryChanged()` —
  ⚠ never `history_changed +%= 1` directly — which also calls
  `Watcher.settleGit()`: the refs as they are now are known,
  so the watcher's next scan does not see the op's own commit and bump it a
  second time (a second strip re-list for every checkpoint —
  `history_ops_tests.zig` "moves the revision once" pins it, and fails as
  `expected 7, found 8` without the settle).
- **Another process** — `zigame checkpoint`/`version save`/`fork` from a
  terminal, a terminal agent, plain `git commit` — is seen by the project
  watcher, which reads the git refs as well as the four folders
  (`Watcher.Options.git`, on in every `Session`): `HEAD`, every loose ref
  under `refs/` by path and content, and `packed-refs` by size and time,
  folded into one fingerprint per scan (`watcher.gitFingerprint`; a linked
  worktree's `gitdir:` file is followed, `HEAD` in its own folder and the refs
  in the common one). A fingerprint that moved and held still for one interval
  is reported as one change at `.git`, and the next `pump` bumps the revision.
  No `git` process runs — the scan reads a handful of 41-byte files every
  250 ms. Until 2026-09-26 the revision counted only this session's ops, so a
  checkpoint made by the CLI stayed invisible to the strip until the editor
  happened to make a history op of its own (the live run of 2026-09-04).

### Required flags, not guesses

`zigame rollback` and `zigame fork … switch` print the plan and **refuse**
(exit code 2) unless the command line answers what the plan asks:

```
$ zigame rollback mygame ffa9c72
roll back to ffa9c72 "add an enemy sphere"
  2 file(s) change
  DELETED: scripts/spin.lua
zigame: 1 file(s) would be deleted; run it again with --delete or --keep-aside

$ zigame rollback mygame ffa9c72 --keep-aside
rolled back to ffa9c72 "add an enemy sphere" in commit 4b1c0de (3 files)
  1 file(s) kept aside as ffa9c72 (`zigame aside mygame restore ffa9c72`)
```

A terminal has nobody to show a confirmation card to, so **the second run is the
confirmation**. `--save-first` / `--discard` work the same way for uncommitted
edits, and each is only needed when the plan says so. With `--json` the refusal
prints the plan as JSON and still exits 2.

`--json` is available on every one of these commands, and it is **the same bytes
the MCP tool returns** (`src/ops/history_json.zig` writes both, and the CLI and
the tool share it so an agent that learned one door can read the other).

### Checkpoint prefixes, from one place

`ops.Session.checkpoint` takes a `kind`: `.agent_turn` writes
`history.prefix.agent_turn`, `.direct_edit` writes `history.prefix.direct_edit`
— the gizmo stream's drags, inspector edits and drops commit with the second.
`Session.checkpoint_prefix` and `Session.direct_edit_prefix` **are** those
constants, not copies of them, and `Session.commitDirection` accepts both, so
Ctrl+Z undoes a direct edit exactly as it undoes a turn. Tests in
`history_tests.zig` and `history_ops_tests.zig` pin the strings.

## Pictures

A checkpoint's picture is how a person finds the one they want. It is
`.zigame/thumbs/<short sha>.png`, 352×198, and `ops/checkpoint_pictures.zig` takes
it: the Session looks at HEAD once a frame, so a checkpoint has a picture whether a
person, the agent's `checkpoint`, an edit's own `edit:` commit, an undo or another
process made it; the ones closing the editor makes get theirs before it ends. `zigame
mcp` takes them too on a machine with a GPU, and `zigame checkpoint` when it is given
one or told which camera. Without a GPU there are none, and nothing says so; a lane's
worker takes none either.

**What it shows.** While the game plays, the moment on screen. Stopped, the view of
the game's own camera; the whole scene when it has none. An edit out of that view is
framed on what changed: the session keeps a hash of how each entity looks at the
last picture (`digest.entityLook`), and when only a few differ and none of them is in
view, the camera goes to them.

**When it is taken.** In the next frame, with the light that the editor's window shows. `bounced_light` that somebody just
switched on or changed may still be on its way, which takes a slow graphics driver a quarter of a minute the first time: that
picture doesn't have it yet, the next one does (docs/RENDERING.md → "Coming in behind the frames").

**What it costs.** One picture a frame at most, whatever number of checkpoints
arrived, and all that wait share it; the same pixels write the same bytes again
without encoding them. The folder keeps the newest 200, and the picture of a named
version for as long as the version.

**Choosing it.** `checkpoint` takes an optional `picture` (`zigame checkpoint
<dir> <summary> --picture …`): the path of a screenshot already taken, `game`,
`editor`, or a saved camera view's name or slot. The agent is told to name the
screenshot that shows the change best. A picture that cannot be used never stops the
checkpoint: the answer's `picture` says why, and the automatic one is taken. With
nothing left to commit, the picture named becomes the last checkpoint's.

## In the editor

The chat column is the whole door (`src/editor/history_cards.zig` is the pure
model, `history_thumbs.zig` reads the pictures, `chat_pane.zig` draws it;
docs/EDITOR.md has the
reference). What it adds to this module:

1. **The strip** under the session line: Undo and Redo, the last few
   checkpoints as chips oldest-first with the current one accent-ringed and
   everything `newer_than_current` faded (a **redo** chip wears its own icon:
   `Revert "X"` and `Reapply "X"` are the same `.undo` KIND and only the
   direction tells them apart, so `history_cards.rowKind` computes what the row
   is instead of copying the kind), **Return to latest** whenever one is,
   and the button that opens `/history`. Undo and Redo are enabled by
   `api.historyStack` over the run of subjects in the log the strip already
   holds (`HistoryLog.stack`) — the very reading `Ctrl+Z` and `Ctrl+Y` use — so
   a disabled button and a refused key cannot disagree. ⚠ Reading HEAD's own
   subject (`Session.commitDirection`) is **not** enough and has not been since
   undo became a stack: it greys Undo out after the first undo while the key
   still works. **Return to latest** aims at `Model.returnTarget`, which walks the
   run of rollback commits at HEAD and takes the oldest one's `Was-Head:`
   exactly as `returnToLatest` does: the card plans against that checkpoint and
   the op then walks to it by its own rule, and a test holds the two together.
2. **`/history`** (and `/versions`): a transient sheet with the full `Log`, a
   filter over caption / short id / kind / file path / badges, the version and
   fork pickers, the kept-aside sets, and the per-row actions — Roll back here,
   Save version, Fork from here, Compare with current. In a project without a
   history it says so and has one button, **Start one**
   (`chat_history_sheet.drawNoHistory`, which the list under the history button
   draws too). ⚠ It is a dvui
   **subwindow**: drawn as a sibling over the message list its row buttons were
   clicked BELOW it, because every chat message claims `.press` for its text
   selection.
3. **The confirmation card**, which renders `Plan` and collects the two choices
   exactly as "The confirmation card" above says. `Confirm.ready()` is false
   until every demanded choice has been made and the action button is disabled
   until it is true; `Confirm.choices()` is the only place the editor spells an
   `api.RollbackChoices`. **`rollback`, `returnToLatest`, `switchTo` and
   `restoreAside` have exactly one call site in the editor, and it is that
   card's button.** So has `deleteAside`. `PlayInProgress` is shown on the card with a Stop button
   rather than logged; a refused call leaves the card up with the reason on it.
   When files were kept aside, the card and the note after it point at the
   editor's own door — "/history lists them, and its Restore puts them back" —
   never at `zigame aside restore <id>`, which stays the CLI's form (below): the
   clean-account live gate sent a person who had never opened a
   terminal to one (`history_sheet_tests.zig` rolls back through the card and
   reads both).
4. **Pictures.** Every checkpoint made while the editor is open has one, whoever
   made it ("Pictures", above). A checkpoint without (made on another machine, or
   with no GPU) shows the icon of its kind on a plate.
5. **When the strip is told.** Nothing is pushed: the pane compares
   `Session.historyRevision()` once per frame. A rollback rewrites the working
   tree and reloads the scene on the owner thread, so the strip catches up on
   the frame after — about a second, live — rather than in the same one. A
   capture taken immediately after confirming a rollback shows the OLD current
   chip; it is not stale state, it is the next poll. A checkpoint another
   process made arrives within two watcher intervals (~0.5 s) and one pump
   (`history_sheet_tests.zig` → "a checkpoint made by another process reaches
   the strip").
6. **What changed.** Every checkpoint row the chat draws, and every `/history`
   row that is opened, says in words what changed — a `summary_only` compare
   of the commit with the one before it (a turn's: with the checkpoint the turn
   started from), put into words by `history/change_summary.zig` (core tier,
   pure) and drawn by `editor/checkpoint_summary.zig`. It is computed once, when
   the row is made, never per frame.
7. **The cost of a checkpoint is the editor's problem, not this module's.**
   131 ms at its fastest, so the editor never commits on the frame that made
   the edit and coalesces a burst into one.

Scenes, scripts and assets are reloaded after any of these calls — a rollback
rewrites files on disk, which is precisely what hot reload is for — and the
agent's turn context carries one line naming the checkpoint the tree is in, and
that it was rolled back to it when it was.
