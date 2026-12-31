# The editor

The editor has two panes: a chat with your coding agent, and your game running live. Everything it can
do is on one page: [What zigame can do](FEATURES.md).

```bash
zigame editor my-game
```

The first time you open a project, a card lists the code of its own it could run, and asks whether
you trust it ([why](PRIVACY.md#trusting-a-project)).

## The first screen

`zigame` with no project shows the first screen. Its top line, at every window size, is the
version and **New project**, **Open folder…**, **Examples**,
[**What zigame can do**](#what-zigame-can-do) and **Documentation** (these docs, for your version, in
your browser).

- **Open folder…** asks your system's folder picker. A project opens. A folder inside a project
  offers to open that project, an empty folder offers to make a new project in it, and any other
  folder offers to make one inside it, never over what is there. Where the system has no folder
  picker, a path field takes the folder instead.
- **Recent projects** lists what you opened, newest first: the name, the folder (your home folder
  as `~`) and when. The list scrolls in a box of its own, so the buttons above it never move. Once
  it is long, a search keeps the rows that match every word you type, in the name or the folder;
  Enter opens the first.
- Projects whose folder is gone, or no longer holds a `project.json`, fold into one line under the
  list ("3 recent projects can't be found"). **Show** lists them; **Locate…** finds one again when
  you pick the folder it moved to; ✕ and **Remove all** take them off the list. Removing a project
  from the list never touches its folder.
- **New project** takes the game's name, where it goes (**Browse…**) and a template, and makes it
  with `git init` and a first commit. One line under the fields says the folder it will make; a
  path too long for that line loses its middle ("Creates /srv/…/games/Pong"), so the line stays
  one line and still ends in the new folder. **Examples** opens a copy of a finished example game
  in that same folder; the example itself never changes. Esc goes back to the recent list.
- With nothing opened yet there is one button instead of the list, **Make my first game**, and Enter
  is enough: an empty world opens in your projects folder, called "My First Game". The name can wait
  (**Settings → Window → Title** changes it).

A row that is removed or filtered out eases away, the rows below slide up, and the folded group
and each page ease open; under **Reduced motion** (see "Motion") each change shows on one frame.

## The tour

Six bubbles show the window in under a minute: where to say what you want, how to talk about a thing in
the picture, Play, how to take back a step, and your agent; the last leads to
[everything zigame can do](#what-zigame-can-do). At your first launch nothing else asks for attention
before you have an agent and a first answer from it. Then the tour comes by itself, without the bubble
about the chat box, and starts with the thing in your own picture; it comes too when you say **Later** to
the card that sets an agent up. The caret stays in the chat box, so you can type at once. `Enter` or `→`
goes on, `←` goes back and `Esc` closes. It comes once; `/tour` shows it again.

With no agent on the computer, the steps about it say that one comes first and point to the card in
the chat that installs one; they also say when yours has to be signed in to or started again. What you
have typed by then stays in the chat box. A card that waits for your answer is never covered, and in a
project you have not trusted yet the tour begins once you have answered the card about it.

There is more of it, about what zigame can do:

| Command | What it shows |
| --- | --- |
| `/tour making` | models from Blender and from your pictures, kits, sounds and music, art styles |
| `/tour playing` | slow motion, a video, tests the agent plays, keys and controllers, online matches |
| `/tour agent` | attachments, several agents at once, what it may do unasked, going back |
| `/tour sharing` | a download, a page in the browser, signing |
| `/tour split screen` | the one feature your words mean |

A step opens the real sheet or settings page and points at the control it is about. **Nothing starts
by itself:** a button may put words in the chat box, which you send, or leave you on the page where an
account is connected. When it ends, or you close it in the middle, the sheet that was up before comes
back with what you had typed there, and everything else is as it was. Open or close a sheet yourself,
and the tour steps aside.

While the game plays, a menu is open or an action waits for its new key, the keys are theirs. A press
on the bubble gives them back to the tour.

Undo and the history need Git, a free program. In a project that has no history yet, the steps about them
say what is missing; [Setting up Git](#setting-up-git) has the rest.

## What zigame can do

`/features` lists everything zigame can do, by area, with a search (`/features music` starts one).
Press a feature to read how it is done and what it needs, and whether that is there on this computer.
Then:

- **Show me** points at it in the real window, as the tour does, and brings the list back.
- **Try it** puts a sentence for it in the chat box. You send it.
- **Open** goes to its sheet or settings page, and **Connect** to the field for its key.

**Show me around**, over a page of the list, shows a few things of that page in the window.

What the newest version brought has an entry of its own at the top. After an update, a card in the
chat says so once.

**The agent can point there too.** A link in its answer, such as *Connect Tripo*, opens the place it
speaks of, with the control marked. It opens nothing else. **Show me** under an answer of `/help` does
the same.

**Tips.** Now and then one line over the chat box says what zigame could do about the thing you are
doing: that Tripo makes a model from a picture, when you ask for a model and have not connected it;
that you can make a video, once the game's tests pass. Each comes once, never while the agent works or
a card waits for your answer, and one at most from when you open a project until you close it. If your
message goes out before you could read it, it waits for the answer and comes back. Settings →
Appearance → **Tips** turns them off, in every window.

The **help button** at the right end of the status strip opens a short menu: this list, the tour, the
shortcuts (`F1`), these docs, and the page where you report a problem. The last two open in your
browser.

## The chat

Type what you want. Your own Claude Code, Codex, Gemini CLI or Antigravity CLI does the work. The
agent changes the project's files, plays the game, looks at screenshots and runs the tests through
zigame's tools.

- **You see the agent work.** Its reply appears as the model writes it (Codex in a project you have
  not trusted sends it whole). Every step it takes is a row you can open: a tool call, a command, a
  file change, a script, a search. Each helper agent it starts (a Claude Code subagent, a Codex
  sub-agent) is a folded card with its task, whether it is working, done or failed, and its last
  step; open the card for its log. A message the agent sends a helper, or a wait for one, goes on
  that helper's card. (In a project you have not trusted, Codex 0.166 can show a helper done while it
  still works on a message the agent sent it.)
- **Approval cards** ask before anything that needs your yes, and show the whole request. *Always
  allow* remembers your answer on this computer, and Settings → Permissions lists them.
- **`/`** opens every command zigame has, so a small change doesn't need the agent: `/place`, `/undo`,
  `/test`, `/publish`.
- **`/help` and a few words** look something up without the agent: `/help trailer`, `/help photo to 3d`.
  The answer says where to click, what it needs, and whether this computer has that (git, Blender, a
  Tripo key, a certificate). Something is wrong? `/help it does not work` says how to find out, and what
  to do when it is zigame itself. `/help` alone lists the commands. The agent answers such questions too,
  from the same list.
- **`@`** mentions a file, an entity or a copy of the project.
- **The paperclip** opens your system's file picker; the files you pick go into your message as paths.
  On Linux it needs the desktop portal (`xdg-desktop-portal`) or `zenity`.
- **Every turn is a checkpoint.** `Ctrl+Z` takes the last one back. The row over the chat has Undo,
  Redo and the history button, whose list shows the latest checkpoints with their pictures: click an
  older one to go back to it. `/history` shows the newest 50, with named versions and a comparison, and
  `zigame history --limit 500` prints more ([history](HISTORY.md)). A project made while Git was not
  installed has no history: once Git is there, the same list has a button that starts one.
- **Close the project and open it again**, and the chat is where you left it: the messages, the tool
  calls, the pictures and the checkpoints, with the agent going on with the same conversation. `/clear`
  empties the chat.
- **While the agent works**, a thin bar moves over the message box and one line at the end of the chat
  says what it is doing and for how long: *Thinking…*, *Writing…*, *Running run_tests…* or *Waiting
  for your answer*. Both go away when the turn ends. The Stop button in the message box, or `Esc` there,
  ends it early.
- **The chat moves, it never jumps.** New messages fade in, a reply appears a few words at a time
  (a whole reply within half a second), the chat glides to its end, and an answered card shrinks to
  its one line. Under reduced motion everything stops at its end at once and the bar stands still.
- **It follows the newest line only while you are at its end.** Scroll up by the wheel, the scroll
  bar, `Page Up` or `Home`, or `Tab` to a card, and the line you are reading stays where it is on the
  screen, whatever arrives, grows, folds or loads above and below it, and when you resize the window or
  drag the panes. A chat opens at its end, its question's buttons in view, wherever the keyboard is.
  While you hold the scroll bar, only your hand moves the chat. Go back to the end, press `End` or
  click *New messages*, and it follows again.
  A long answer that comes at once, from `/help` and a few words or another `/` command, opens at its
  beginning, what you asked over it, and waits there for you to read on. `/events` and `/replays` open
  at their end, where the newest is.
- **Many calls to one tool in a row are one card**, such as *set_component ×452 · 140 entities*: its
  status is the worst of the calls, and it shows a working sign while the newest one runs. Click
  it to see every call. The calls that play the game and look at it (`step`, `screenshot` and the like)
  share one card, *playtest ×30*.
- **Pictures stand side by side**: the screenshots of such a run, several pictures in one answer of a
  tool, and the ones a reply shows. They are equally tall, wrap when the chat is narrow, and each has a
  few words under it, such as the frame of the game it shows. Click one to enlarge it; the left and
  right arrow keys go to the next, and `Esc` closes it.

### Choosing the agent and model

The button under the message box names the model the next turn uses (*Opus 5.6 · High*). Click it, or
the agent in the title bar, or press `Ctrl+Shift+M`. Typing searches the models, and
`Tab` moves to everything else in it:

- **The agent**: Claude Code, Codex, Gemini CLI or Antigravity CLI. Pick one you haven't installed and
  [a card in the chat](#setting-up-an-agent) sets it up, while the one you have goes on working.
- **The model**: the ones your CLI offers. Type to search; *Show more* lists the ones it hides. Rest
  the pointer on one for its exact name, as `zigame agent-model` and the CLI's own `--model` take it.
- **Reasoning**: how hard the model thinks, for the models that let you choose.
- **Ask first** or **Skip prompts**: skipping asks you to confirm it first, in Settings. While every
  prompt is skipped the button under the message box is red with a crossed-out shield, and the picker
  says what runs without asking. *Ask first* turns it off.
- **Plan first**: the agent plans each message you send and shows the plan on a card. Nothing changes
  until you press *Approve*, with prompts skipped too. It stays on until you switch it off, and the
  button says *Plan first* while it is on. You can switch it during a turn, for the messages after it.
  Only Claude Code has a plan step, and in Turbo mode it waits: nobody is there to approve a plan.

A change of agent, model or reasoning applies from the next turn, on the same conversation. It is
saved for the project in `.zigame/agent.json`, and `zigame agent-model` sets it from a terminal
([commands](COMMANDS.md)).

Each agent works on an account of your own with its maker, who sets the price:

| The agent | What it needs |
| --- | --- |
| Claude Code | A paid Claude plan, or an Anthropic API key. |
| Codex | A ChatGPT account, a free one too, with small limits; or an OpenAI API key. |
| Gemini CLI | A paid Gemini API key, or your company's Gemini Code Assist licence. Google closed it to personal accounts in June 2026. |
| Antigravity CLI | A personal Google account, a free one too, with a quota refilled every week; a paid Google AI plan has more. |

Any other agent that speaks MCP is not in the chat; it can work on a project through
`zigame mcp <project>`.

### Setting up an agent

An agent that is on your computer and works is simply used: the chat says that it looks for one, and then
in the same place *Claude Code is ready*. The first time it also says that each request uses the account
you have for it: a part of its plan, or money if you pay by use. Where two work, zigame begins with the
one you used last, and a button beside that line changes to the other.

With none, a card in the chat asks which account you have: Claude, ChatGPT, Google or none of these. It
then recommends one agent, with what its maker charges and the day that was looked up. From there it is
one button a step:

1. **Install** runs the maker's own installer. The line above the button says from which address and how
   large the download is, and whether it joins your `PATH`. It goes into your home folder and needs no
   administrator. A bar shows how far it is, **Cancel** takes away what this install wrote by
   half. A whole program stays, and so does what another program puts there at that moment, such as an
   install in a terminal; the card names it. **Details** shows the installer's own words.
2. **Sign in** opens the maker's page in your browser. The card notices by itself when you are done. It
   has the page's address to open or copy, and a field for a code where the page gives you one. The
   same command for a terminal stands under it.

Under the button, **Other ways to sign in** lists what the version you have can do besides, and
**I have my own set-up** takes the path of your own program or folder ([your accounts](#your-accounts)).

You can go on talking to the agent you have while another one is set up. If it is at work when the new
one is ready, it finishes first, and **Use Codex** changes over when you want.

Codex can say that you are not signed in and still work, on a provider of your own in its `config.toml`.
zigame starts it all the same: the card says so, and the chat box is as always. Just write. Once Codex has
answered, the card goes and does not come back, unless a turn really fails to sign in. That counts for
this account alone: another account of Codex still gets its card.

When a step fails, the card says why in a sentence and what to press next. An agent that is too old has
**Update it**; one that came with npm, Homebrew or another package manager shows that one's command.
Whatever you put right outside zigame, **Look again** finds it without a restart. **Restart agent** looks
first too: where the agent was signed out meanwhile, it brings the card. A proxy that your
system's settings name is used by itself, and so are the addresses they let past it; where a script names
it, enter its address in those settings. Short names (`https://gateway`, without a dot) that you want to go
past it have to stand in `NO_PROXY`, unless one of your environment variables, or the account you work
with, holds that address. What you set yourself in `HTTPS_PROXY`, `ALL_PROXY` or `NO_PROXY` always counts
first, in an account's variables too.

**Later** folds the card away. The chat box then says what is missing, and its button brings the card
back. Everything but the chat works without an agent: play and change the example games, place things,
run scripts. `/setup_agent` opens the card at any time, `/login` signs in again, and `zigame agent-setup`
does the same in a terminal; `zigame doctor` says what is missing ([commands](COMMANDS.md)).

### Your accounts

**Settings → Coding agents** shows every agent on your computer and how it stands: signed in, signed
out, not installed or too old. `/accounts` opens it, and so does `/logout`. Each has **Sign in** or
**Sign out**; one that is not installed, too old or does not start has **Set up**, which brings the card
above into the chat. **Add account** makes another: your work's beside your own, say.

An account has a name and at least one of the first four of these, or it would be the same one again:

- **Config folder**: where the agent keeps this account's sign-in and conversations, such as
  `~/.claude-work`. Fill it in when your Claude or Codex folder is somewhere else, too. Two accounts of
  one agent need two folders, or they are one sign-in: the second has no **Sign in** and **Sign out**
  then, and says whose folder it has. Antigravity CLI and Gemini CLI have no folder to choose. A Claude
  or Codex account that has its own folder, key, gateway or cloud is paid for by that alone: what your
  computer's own variables say about paying (`ANTHROPIC_API_KEY`, say) does not reach it. A folder in a
  game's project is refused: its history would keep the sign-in.
- **Variables**: what the agent finds in its environment, on top of your computer's: a key, a
  gateway's address. **Secret** is ticked by itself where the name ends in key, token, secret or
  password: zigame then never shows the value again and puts stars in its place wherever the agent
  prints it. A secret shorter than six letters is not hidden.
- **Program**: the whole path of your own, when it is not the one zigame finds.
- **Launch arguments**: given to the agent when a conversation starts, not when it signs in or is asked
  for its models. The ones zigame sets itself are refused, with the reason.
- **More models**: names the model list shows besides the agent's own.

What is wrong is said under its field, before anything starts. **Remove** takes an account out of
zigame with its secrets, and leaves its folder and conversations as they are.

**Which account a project uses** is the button under the message box: where an agent has more than one
account, each has a button in the picker. With more than ten, the last button is **All accounts**: type
a name to find one, there as in Settings. A project remembers its own, and a new project begins with the
one you used last. Each account keeps its own conversations, so zigame asks before it changes to one
with another folder; two accounts with one folder go on with the same conversation. An account that was
removed is never replaced by another silently: the chat asks which one to use, and sends nothing before.
What you change in one window or at a terminal counts for the chat of every other window, from its
agent's next pause. A page of accounts that stands open there shows it when you open it again, and a form
that stands open there still saves the account it shows.

**The ways in**, each offered when the version you have knows it:

| The agent | Signing in | An account of its own |
| --- | --- | --- |
| Claude Code | Claude plan, pay by use (Anthropic Console), company sign-in | API key, gateway or router, Amazon Bedrock, Google Cloud |
| Codex | ChatGPT account, a code on another device, API key, access token | Gateway or router, Amazon Bedrock |
| Antigravity CLI | Google account, a browser on another device | Gemini API key, Google Cloud |
| Gemini CLI | In a terminal | Gemini API key |

Pick one on the right and the form opens with its variables. What you fill in:

- **Claude Code through a gateway or router**: `ANTHROPIC_BASE_URL` is its address, and
  `ANTHROPIC_AUTH_TOKEN` its token, a secret. With an Anthropic key alone, `ANTHROPIC_API_KEY`.
- **Claude Code on Amazon Bedrock**: `CLAUDE_CODE_USE_BEDROCK` is `1` and `AWS_REGION` your region.
  Sign in to AWS on this computer, or add `AWS_BEARER_TOKEN_BEDROCK` as a secret.
- **Claude Code on Google Cloud**: `CLAUDE_CODE_USE_VERTEX` is `1`, `CLOUD_ML_REGION` the region and
  `ANTHROPIC_VERTEX_PROJECT_ID` your project. Sign in with `gcloud auth application-default login`.
- **Codex through a gateway or router**: the launch arguments name it. Put its address in place of
  `https://gateway.example.com/v1`, and its key in the secret `GATEWAY_KEY`.
- **Codex on Amazon Bedrock**: the launch arguments are filled in; `AWS_REGION` is your region.
- **Antigravity CLI with a key**: the secret `GEMINI_API_KEY`. It also wants
  `"modelProvider": "gemini"` in its own `.gemini/antigravity-cli/settings.json` in your home folder,
  which zigame leaves to you.

An agent can see which account runs and how it stands, never a secret's value, and it can change none
of it: accounts are yours, in Settings and at a terminal
([`zigame agent-setup`](COMMANDS.md#projects-the-editor-and-the-agent)). Nothing in a project chooses
one for you, and nothing about them is written into a project but the id zigame gives each (`claude-2`).

### Gemini CLI

Gemini CLI has no installer of its own: it comes with npm, a part of Node.js. It can't be asked whether
it is signed in, so zigame begins with another agent where there is one. It signs in outside the
editor: run `gemini` once in a terminal, or put `GEMINI_API_KEY=<your key>` in the file `.gemini/.env`
in your home folder. Then press **Look again**.

### Setting up Git

zigame takes back what the agent did, and keeps a game's history, with Git, a free program. Without it
everything else works. If your computer has none, a card comes once, when your agent is ready, and
**Set up Git** in the history list brings it back:

- **Windows:** **Install** loads Git for Windows' own small build (about 50 MB from GitHub), checks it, sees
  that it starts, and only then puts it into zigame's folder. No administrator, and nothing else on the
  computer changes. An install that breaks off or finds the disk full says so and leaves nothing behind.
- **Mac:** **Install** opens Apple's own window for its developer tools, which have Git in them. The card
  notices when they are there.
- **Linux:** the card has your system's command to copy. Run it in a terminal, then press **Look again**.

A Git that does not start, or that is too old for what zigame asked of it, is named on the same card, with
where a newer one comes from. zigame uses all of what Git can do from version 2.26 (2020) on.

Once Git is there, the history of the open game begins, without a restart. When its first checkpoint cannot
be made, the card says why and has **Try again**. Any other game that was made without Git has **Start one**
in its history list. In a terminal, `zigame agent-setup git` brings Git and `zigame start-history` begins a
history.

## The preview

Click something in the picture to select it. Double-click to open its fields in the drawer.

| Key | Does |
| --- | --- |
| `W` `E` `R` `Q` | move, rotate or scale handles, or none |
| `Ctrl` while dragging | snap to steps |
| Right-drag | look around; `W A S D E Q` fly while you hold it |
| `Alt` + drag, middle-drag, wheel | orbit, pan, zoom |
| `F`, `Home` | frame the selection, the whole scene |
| `Ctrl+1…9`, `Ctrl+Shift+1…9` | go to a saved camera view, save one |
| `Ctrl+D`, `Delete` | duplicate, delete (on a Mac either delete key) |
| `End` | drop the selection onto what is below it |
| `I` | the drawer: the scene tree and the fields of what is selected |

On a Mac, `Ctrl` is `Cmd`, except in `` Ctrl+` ``, `Ctrl+F5` and `Ctrl+Shift+1…9`, which macOS keeps for
itself. `F1` shows every key.

The tool bar starts with the open scene: click its name to switch to another. When the bar is narrow,
the least-used buttons go into **⋯** before the name gets shorter.

Drop a picture, model, sound, font or `.hdr` sky on the preview to import it ([assets](ASSETS.md)).

### Spawners

A `Spawner` with a `burst` stands for all its copies ([Spawners](PROJECT_FORMAT.md#spawners-one-entity-many-copies)).
While the game is stopped, the preview draws each copy where Play will put it, in its own size and colour (for a
template with a built-in mesh such as `sphere` or `cube`; a model template shows its copies from Play on); the scene
tree shows the spawner as one row, **Balls ×500**, and the copies none. Clicking a copy, stopped or playing, selects
the spawner. Its card in the drawer picks the **Layout** (box, grid, ring, line) and lists the **Variations**: `+`
adds a row that changes nothing yet (the template's own scale); then name its field and type its **Min** and **Max**.
`/unpack_spawner` turns the copies into ordinary entities you can edit one by one.

### Copies of a model

A `ModelScatter` draws many copies of one model ([how](RENDERING.md#many-copies-of-a-model)). Its card in the
drawer has **Place by hand**: from then on a click in the picture puts a copy on the ground there, and `Shift` with a
click takes the one under the pointer away. `Esc` or **Done placing** ends it, and so does selecting something else.
Copies placed one after the other are one step of Undo.

### Animation state machines

A character with `AnimationStates` has a **State** line on its card in the drawer, under the machine's file:
where each layer's machine is, such as *Walk 1.2 s · Arms: Attack → Rest 40%* (a transition from Attack to
Rest, 40% of the way). It changes as the game plays and cannot be edited; stopped, it says where each layer
will start. Its words start where the file's do: beside the label when the file's path fits there, on a line
of their own under **State** when it does not. `/animation_states <entity>` gives the whole of it in the chat
([state machines](RENDERING.md)).

### The state graph

**Graph** on the State line, or `/graph` in the chat for the selected character, opens the machine as a
sheet over the picture. Each state is a box with its name and its clip (×2 for a speed, *once* for a clip
that does not loop); the dot and arrow at the left of a lane mark where it starts. Each transition is an
arrow with its `when` written short on a pill: `speed > 0.1`, `jump, grounded`, `!crouch`, *always*. A
transition from `"*"` comes from the dashed **Any state** box, on a dashed arrow. Each animation layer is a
lane of its own.

While the game plays, the state each layer is in is ringed in the accent and lit like a selected row, with
its seconds in it; a cross-fade is drawn as progress along its arrow, whose pill is lit too, and the state
being left keeps a fading ring. Under the graph are the parameters as the character has them (a grey value
is still the machine's default) and the last events the machine told, newest first. Stop puts it back to
where each layer starts.

The layout is worked out from the file and does not move while the game plays: states go left to right in
the order the machine reaches them, and a pill sits on its arrow, clear of every box. Esc closes the sheet.

The same picture is a PNG for the agent: the `animation_graph` tool, or
`zigame animation <dir> graph <entity|file> [--out g.png] [--frames N]` ([commands](COMMANDS.md)).

## Play and test

| Key | Does |
| --- | --- |
| `Ctrl+P`, `Ctrl+Shift+P` | play or pause, stop |
| `Ctrl+.` | one frame forward |
| `Ctrl+F5` | play from where the editor's camera is |
| `Ctrl+Shift+F5` | restart from the last checkpoint |
| `Ctrl+Shift+,`, `Ctrl+Shift+.` | slower, faster |
| `Ctrl+Shift+R` | record a video of play, and stop recording |
| `F3` | frame times, what costs the most, and the picture in the colours of what it costs |
| `F11`, `Shift+F11` | photo mode, a 4K picture |

Stop puts the world back as it was. A card offers to keep what you tuned while playing. `/test` runs
the project's play tests ([testing](TESTING.md)).

While the game plays it has the keyboard, the mouse buttons and the controllers, wherever the pointer
is. A click on the chat or in a text field gives the keys back to the editor, and a click on the picture
hands them to the game again. The keys in this table, `Ctrl+S` and `F1` work wherever the pointer is.

A game that captures the mouse gets it when you click the picture. `Esc` gives it back, and the game
doesn't see that press; switching to another window or stopping gives it back too.

The strip under the picture shows the frame rate averaged over the last second, the entities and this
run's errors. `` Ctrl+` `` opens the log drawer. It follows new lines while you are at the bottom;
scroll up or hold its scroll bar and it stays where you are, and **Jump to latest** follows again. The
drawer grows for the frame-time table and your watches, and leaves a panel or the inspect drawer the
room they need over it.

### Record a video

**Record** (the circle in the tool bar) starts the game from the scene as it is and records until you
stop it. While it runs the button is red, with the time: press it to stop recording and go on playing,
or press Stop to end both. A notice then comes up over the picture, and a card in the chat, with a still,
the length and how far the video is.

| | |
| --- | --- |
| **Watch** | plays it again in the preview. `Esc` or Stop ends it |
| **Show in folder** | opens the folder the video is in, `.zigame/videos/` |
| **Attach to chat** | puts the recording's name in your message, for the agent |

The video is made while you work, 720 tall, with the game's sound: an MP4 where
[ffmpeg](https://ffmpeg.org) is installed, else an AVI, which takes about 1 MB a second (an MP4 is
a tenth of that or less) and plays in a desktop's video player but not in a browser. Nothing is
downloaded for it. A recording shorter than a second is not kept.

A recording is two things. The **video** is for people. The **`.replay`** in `replays/` holds what you
pressed, a few kilobytes: it is what Watch and the agent play back, frame for frame, and what to send with
a report of a bug ([testing](TESTING.md)). Send the `.replay.perf.json` beside it too: it says where the game
stuttered, and on what processor and graphics card ([what it holds](PRIVACY.md#what-a-recording-holds)).
Git keeps `replays/` and not the videos: copy one out of `.zigame/videos/` to keep it. `/replays` lists the
recordings of earlier sessions, each with its video or a button that makes one. The button at the end of
the chat card's title runs the recording again without a window and says whether it still plays out the
same.

A recording from another zigame says on its card which one that was. Watch and the video play it on this
zigame, where it may play out differently. `zigame run <project> --replay <file> --watch` plays it on the
one that recorded it, in a window of its own ([who plays a recording](TESTING.md#who-plays-a-recording)).

## Several agents at once

A **lane** is a copy of your project in its own git branch, with its own agent and its own live view.
With Claude Code, each subagent the agent starts gets one by itself.

- Watch them side by side. Enlarge one, play it, or edit inside it.
- Write `@` and its name to steer one.
- **Merge into main…** brings its work back. Changes to different things join by themselves, and where
  both copies changed the same field you choose.
- A removed copy is kept as a branch.

`zigame lanes <project>` does the same from a terminal.

## Working without you

Turbo mode lets the agent work with no one at the keyboard, under rules you write once. What the
rules don't name is refused. Publishing, signing and spending money never pass. It's in Settings →
Permissions, or `/turbo`.

A run ends at the time, turns, tokens or money your rules set. Only Claude Code reports money: under
Codex and Antigravity CLI a money limit does nothing, and the chat says so with what ends the run
instead. Rules whose only limit is money don't turn on there until you add another.

## Closing the editor

The window goes the moment you close it, whatever is still running. What zigame has to finish goes on
for a moment without it:

- **Your last change is saved.** The editor saves what you change by itself a moment after you make it;
  closing sooner than that saves it on the spot, and it gets its checkpoint like any other.
- **What the agent built is saved too.** A turn under way is stopped, as the Stop button does it, and
  what it had changed is a checkpoint named "interrupted, the editor was closed", which Undo and
  History have.
- **The chat is written**, with what the agent said last, and so is the conversation it resumes the
  next time.
- **The agent, the lanes' workers and their agents are all asked to end at once**, and get a second and
  a half together. One that is still there is ended, with what it started. Nothing zigame started for
  the project stays behind, except what you opened yourself: a browser, a game's window. So it is on
  the first screen: an agent that its Settings still ask is ended with it, or as you pick a project.
- **A merge being written and a model order just being sent to Tripo finish.** A play-test run and
  every Blender step are ended, and so is another zigame that plays a recording or an upgrade's copy.
  The export of a `.blend` you had saved is made the next time the project opens.

**If the scene cannot be saved, the editor stays open and says why**: the disk is full, zigame may not
write there, the file was changed and no longer opens. **Try again** (Enter) saves and closes once that
is put right, **Close without saving** gives up what changed since the last save, and **Cancel** (Esc,
or a click beside the dialog) goes back to the editor with the change still there. The scene's file is
never left half written. You are not asked when nobody is there to answer: a log-out or a signal that
ends the editor, and an editor started with `--driver`, `--say` or `--demo`, save what they can and
close. On Windows a log-out ends the editor before it can save anything more.

A save by itself that fails while you work is said in the chat, once, with the reason, and so is the
first one that works again.

While a game plays, what is saved is the scene as it was when you pressed Play. A scene file that
something else changed at that very moment is left as it is.

You can open the project again at once: the new window waits up to five seconds for the one that is
still closing, and the chat says so when that took a moment. **Update and restart**, and handing a
project to its own version of zigame, close this one the same way first.

## A newer zigame

The editor never checks for a newer zigame until you say so. The first launch after the tour asks once,
in the chat: **Check once a day** or **No thanks**. Closing or ignoring the question counts as no, and
it is not asked again. Settings → Updates turns the daily check on or off later, and has
**Check for updates** (asks GitHub now, whatever the switch, and says "zigame 1.0.1 is out", "zigame
1.0.0 is the newest" or "Couldn't reach GitHub") and **Release notes** (the latest release's page).
`zigame update check` does the same from a terminal.

**Offer betas and release candidates**, in the same section and off by default, moves you to the
pre-release channel: the check, Update and restart and Install updates automatically then offer the
newest release, full or pre-release (`1.1.0-rc.1`, then `1.1.0-rc.2`, then `1.1.0`), and Release
notes opens that version's page. Only a version newer than the one running is ever offered, so
turning it off while you run a release candidate offers nothing until a newer full release, and a
pre-release already downloaded for the next start is dropped. Turning it on or off forgets what the
last check found, so the next one reads the new channel. `zigame update channel stable|pre-release`
does the same from a terminal, and the agent's `set_update_channel` asks you first.

With the daily check on, a newer version shows a line over the conversation: **Update and restart**
downloads it, checks it, closes the editor and opens the new version; **Download** opens its
release page in your browser; **Dismiss** hides that version. While it downloads, the line says how
much has arrived ("Downloading zigame 1.0.1: 12.3 MB of 48.0 MB") with a bar, and **Cancel** stops
it and deletes what arrived. Putting the new version in place shows in a small window of its own,
with its steps, a bar and **Release notes**; it stays until the new editor's window is up, and if
that never comes it says so, with **Go back to <version>**, **Open release page** and **Close**
(docs/PACKAGING.md → "The updater window"). Nothing downloads before you click,
unless you turned on **Install updates automatically** in Settings → Updates: then a
newer version downloads in the background and goes in the next time zigame starts. The version
it replaced is kept, and **Go back to <version>** in the same place returns to it; the automatic
download then leaves the version you went back from alone. If a new version (or one you went back
to) closes in its first seconds twice in a row, the next start goes back by itself and the line
says so. Update and restart opens the same project again, and nothing else of the command line
that started the editor (a `--say` turn is not sent twice). When an MSI install's update could
not go in because another zigame stayed open, the line says so. Your projects keep the engine
version they name. A copy zigame cannot update (one
from a package manager, a build from source, a folder you cannot write) says why and keeps
Download. How it works: docs/PACKAGING.md → "zigame updates itself".

The agent's `check_engine_update` reports the setting, the channel and the last result; its
`apply_engine_update`, `rollback_engine_update` and `set_update_channel` ask you on the approval
card every time: the card offers no Always allow for them, and skipping every prompt skips none.
`zigame update apply` and `zigame update rollback` do the same from a terminal. What is sent is
in docs/PRIVACY.md.

## A project on an older zigame

A project runs on the zigame version its `project.json` names. When you open one made with an older
version, from the command line or the first screen, the editor hands it to that version: this
window closes and that version's opens on the project. A version that isn't on your computer yet is
asked about first, on a card, before anything of the project is opened:

- **Get zigame 1.0.0 (219 MB)** downloads it from its release, with a bar and **Cancel**, checks it
  and then opens the project in it. The next time there is no card.
- **Open in zigame 1.1.0 this time** opens it in the version you started, once. `project.json` is
  not changed, and the next open asks again.
- **Back**, or Esc, goes to the first screen.

A copy that isn't the one its release published is never started: the card says so and offers it
again. A newer fix for the project's version is named on the card and never taken by itself, but for
one: on Linux the card offers 1.0.1 for a 1.0.0 project, and says why. A
version nobody released, and any older project in a development build, opens in the zigame you
started, with a line over the preview saying so. How versions are kept and checked: docs/PACKAGING.md
→ "Engines kept side by side".

**Moving it to this version.** Open it here this time, then type `/upgrade`. The card tries the
upgrade on a copy first, and the project stays as it was until you take it:

- **Try it on a copy** plays the copy on the project's version and on this one. The card says how far
  it is, then lists every difference, the worst first.
- **Take it** writes the upgrade into the project as one checkpoint, which Undo reverts.
- **Play it again** plays the copy again, after a fix made in it.
- **Try again** is there when a try could not go on. The card says what stopped it.
- **Leave it**, or **Stop** while it runs, deletes the copy.

When the project's version is not on this computer, nothing is downloaded, and the card says the
report is one-sided. What a try compares, and when taking it is refused: docs/PACKAGING.md →
"Upgrading a project".

## Sheets

| Command | What |
| --- | --- |
| `/assets`, `/prefabs`, `/scenes` | what is in the project |
| `/style`, `/sounds` | the art style, the sound designer |
| `/graph` | the selected character's animation state machine, lit as it plays |
| `/input` | the game's actions and keys, and whether a key arrived |
| `/publish` | build, sign and upload |
| `/upgrade` | try the project on this zigame on a copy, then take it or leave it |
| `/settings` | preferences, permissions and the project's settings |
| `/features` | [everything zigame can do](#what-zigame-can-do), and a button that shows it |

A sheet sits on a scrim over the picture: what it covers is blurred under a dim (the picture, or the
whole lane grid), fading in and out with the sheet. A click there still reaches the picture behind.
One sheet is up at a time: opening another, `F1` too, closes it. A sheet is as tall as what is in it,
and when that changes it grows or shrinks under its title; in a low window its list scrolls and its
buttons stay. A list without a row for everything says how many it leaves out, and `/scenes` then has a
search that finds them by name. The settings, input, assets, theme, publish and shortcuts sheets keep one
size, so nothing jumps while you filter or change the page.

## Finding an entry in a list

Every list, menu and dropdown with more than ten entries has a search at its top: the sheets,
*Add component* and the drawer's other long dropdowns, the add palette, the tree, the keys behind `F1`,
the snapshots, the debug layers, the checkpoints (the newest 50) and the files a rollback kept, the
versions and forks, the copies *Play* offers, a merge's changes.
A list that goes by what you have, such as a project's prefabs or your accounts, gets one with its
eleventh entry.

Type what you call the thing. Every word is looked for in the name, the group and the description, and
at the start of the other words people use for it: in *Add component*, "hit points" finds Health and
"collision" finds Collider. Capital and small letters are alike, and accents don't count, in Latin,
Greek and Cyrillic: "épée" and "epee" both find "Épée". A name that starts with what you typed comes first, and what only mentions it in its
description comes last.

A list opens with the keyboard in its search (the tree, the pages of Settings and a card in the chat
wait for a click). `Up` and `Down` go through what is left, `Enter` takes the entry they are on, and
`Esc` clears the words, then closes the list. `Tab` goes on to the entries. When nothing is found one
line says so. The words are forgotten when the list closes.

`Enter` changes nothing where an entry has only a button that removes, reverts or restores it: the
remembered permissions, the trusted projects, the physics layers, a prefab's overrides and the files a
rollback kept.

## Settings

The gear at the right end of the title bar opens Settings, and so do `Ctrl+,` (`Cmd+,` on a Mac) and
`/settings`. It is there on the welcome screen too, before any project is open. The same press closes
it, and so does `Esc`.

The list on the left has two groups. **This computer** is yours, for every project (`editor.json`):
Appearance, Coding agents, Permissions, Privacy, Updates, Lanes, Art tools and Code signing. **This project**
is in the project's own files, so it travels with the game: Game window, Project details, Rendering,
Performance, Physics, Audio, Network, Input and Snapping. The welcome screen shows only the pages that need no
project.

**Search** at the top of the list finds a setting on any page by its name, by what its line says or by
a word you might call it ("zoom" finds the interface size). A result opens its page with the setting
outlined. `Esc` clears the search first, then closes the sheet. `Tab` walks the controls, and the arrow
keys walk the list.

A change applies at once. Where several values are written together (Game window, Project details,
Rendering, Performance, Physics, the volumes a game starts with, Network, Snapping and Code signing), **Apply**
writes them, and the page says when they count. In `project.json` it touches only what you changed: what
somebody else wrote there while the page was open stays.

**Rendering** begins with how large the scene is drawn against the window, how a smaller one fills it,
and a frame rate that the game's own window holds by changing the size (docs/RENDERING.md → "Render
scale"). The preview shows an applied size on its next picture. Under **More** are the sizes a player
may choose between and the sharpness. A value from the file that the page has no button for gets one of
its own. These are the project's values: what a player chose in the game's options is not among them.
At its end is how much of the graphics card's memory textures may take (docs/ASSETS.md → "Streamed
textures").

**Performance** says how long a picture may take, how much of that its effects may, how much memory the
game may hold and what its download may weigh. A game that is over one of them is warned about; effects
are drawn with fewer particles instead (docs/EFFECTS.md → "Budgets"). Memory and download may be left
empty, which is no limit; empty for effects is a quarter of the picture's time. **Why is it slow?**
opens the panel of `F3` on what costs the most.

**Network** says how an online match behaves: how often input is sent, how much one player is sent and
told of, and whether hits count where a player saw them (docs/PROJECT_FORMAT.md → "Network").
Everybody in a match plays by the file they started with, so while one is live Apply says so and writes
nothing.

**A game made with an older zigame** has one more group on Project details: "Kept from an older
zigame". Where zigame does something else since then, the game goes on as it was, and each of these
has a switch that says what it does on and what it did before. A press turns that one at once, as one
edit that Undo takes back. While the game plays nothing is turned. A game of this zigame's own has no
such group (docs/PROJECT_FORMAT.md → "Behaviour").

## Accessibility

The whole editor works from the keyboard: `Tab` moves between controls and `F6` between panels.
Settings has an interface size from 80 to 200 % and a high-contrast theme. **Reduced transparency**
(Appearance) makes the glass panels solid and the scrim under a sheet a plain dim.

## Motion

Panels that come and go move instead of jumping. A sheet rises 8 px into place and fades in over
200 ms, and sinks and fades on its way out; a menu, a pill or a notice fades over 100 ms; a tour step
fades in and the inspect drawer slides over 200 ms, on the same eased curve. A panel turned around
half way goes back from where it is. A closing panel takes no clicks, so a click behind it lands on
the frame it happens. Nothing asks for a frame once everything is still. The log drawer, the lane grid
and photo mode change on one frame: they re-lay out the live picture, which would otherwise resize
the game's render target every frame. The chat's own motion (its glide, fades, reveal and bar) is
under "The chat" above.

**Reduced motion** (Settings → Appearance, `reduced_motion` in `editor.json`) makes every
animation still: each change shows its last state on the frame it is asked for. It is the design
system's `ds.motion.reduced()`, which dvui's own widgets read too. A pane test runs still unless it
sets `harness.motion` (`src/editor/motion.zig`, `motion_tests.zig`).
