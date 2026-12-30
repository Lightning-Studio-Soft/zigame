# What zigame can do

<!-- generated: zigame docs features --out docs/FEATURES.md -->

zigame makes games: you say what you want in the chat, a coding agent builds it, and you play
it beside the chat while it grows. This page is everything it can do, then what people ask
before they begin.

**Looking for one thing?** Ask your agent in your own words, or type `/help` and a word in the
chat (`/help trailer`): the answer says where to click, what it needs, and whether your
computer has it. In a terminal it is `zigame features trailer`.

Asking is how most of it is done, and that needs a coding agent: Claude Code, Codex or
Antigravity CLI on your own account, or Gemini CLI with a paid API key. On a Mac, read Ctrl as Cmd.

[Make a game](#make-a-game) ·
[Look and sound](#look-and-sound) ·
[Play and test](#play-and-test) ·
[Players and network](#players-and-network) ·
[Working with the agent](#working-with-the-agent) ·
[Going back](#going-back) ·
[Sharing the game](#sharing-the-game) ·
[zigame itself](#zigame-itself) ·
[What people ask first](#what-people-ask-first)

## Make a game

From the first idea to levels, rules and worlds.

### Make a game from your idea

Say what game you want, a rough idea will do. The agent makes a first version you can play, asks which way to go, then builds the whole game: the look, the levels, the sound, the menus. How long that takes depends on the game and on your agent. [Read more](GAME_QUALITY.md#how-to-get-there)

- **Where:** Write it in the chat and press Enter. One or two sentences are enough to begin.
- **Say:** “Make a top-down game where I'm a fox collecting mushrooms in a forest.”

### Templates and finished example games

Begin with an empty scene, a small game to grow, or a copy of one of six finished games: a fighter, a planet to dig, a wall held against thousands, a forest, a climb and a truck to load. [Read more](TEMPLATES.md#examples--finished-small-games-to-open-as-a-copy)

- **Where:** On the first screen (start zigame without a project), New project picks a template and Examples opens a copy of a finished game.
- **Say:** “Which of zigame's example games is closest to my idea?”

### Levels and saved games

A game of many scenes: levels in an order, doors from one to the next, a level select, progress that is kept, and saved games a player can load again. [Read more](PROJECT_FORMAT.md#levels-and-progression)

- **Where:** `/scenes` lists every scene: open, make, copy or rename one, and choose the one the game starts on.
- **Say:** “Add a second level that opens when the first is finished, and keep the player's progress.”

### Coins, doors, enemies and traps, ready-made

Pickups, doors and switches, timers, moving platforms, damage, checkpoints and score are parts you put on an object; a row on it says what happens when. Their numbers, as how much a trap hurts or how fast it moves, make the game easier or harder. [Read more](PROJECT_FORMAT.md#reactions)

- **Where:** Click an object, press I for the drawer, then Add component, Behaviour.
- **Say:** “Make the red key open the door at the end of the corridor.”

### Menus, health bars and other screens

Title screens, pause menus, health bars, options and credits, in one theme of colours and fonts for the whole game. [Read more](UI.md#screens)

- **Where:** `/screens` opens one to edit: click a part of it and drag it. `/theme` changes the colours and the font of all of them, `/screen_check` names what is cut off or overlaps.
- **Say:** “Give the game a title screen, a pause menu and a health bar.”

### Bags, shops and long lists

Lists and grids of thousands of things that scroll, sort and filter, things to drag from slot to slot, a field to type in, tabs, sliders, tips and questions. A bag or a map goes where the player puts it, and stays there. *New in 1.1.* [Read more](UI.md#lists)

- **Where:** Ask for one. It is made of ready parts in the game's own look, and works with a mouse, a finger, the keyboard and a controller. Its rows come from a script's table or from a data file. `/screens` opens it to edit.
- **Say:** “Make a bag with twenty slots, and let me drag the sword into my hand.”

### Cutscenes with cameras, actors and sound

Cameras that cut and glide from shot to shot, characters that act, sounds, subtitles and fades, all on one time line. The player can skip it, and in a match everybody sees it together. *New in 1.1.* [Read more](STORY.md#time-lines)

- **Where:** Say it shot by shot, as you would tell a film: the agent writes the time line and looks at its pictures. `/play_timeline` and its name plays one, `/timeline_strip` shows its moments side by side. A scene, a trigger or a script starts it. The editor has no sheet to move a shot by hand.
- **Say:** “Begin the level with a film: the gate opens, and the guard turns to me.”

### Conversations with choices, and quests

Somebody to talk to, with a picture of whoever speaks and answers that change the game; and quests that count their own steps and show the next one in a corner. *New in 1.1.* [Read more](STORY.md#talk)

- **Where:** Ask for one: the agent writes a small file that says who speaks and where each answer leads. It comes up in the game's own look, and the keys, the mouse or a controller pick an answer. zigame check names an answer that leads nowhere.
- **Say:** “Let me talk to the guard, and give me a quest to find the lost key.”

### A game in several languages

The words of a game stand in one file, and each more language in a file beside it. The game begins in the language of the player's computer, if it speaks that one, and its options can have a choice. *New in 1.1.* [Read more](UI.md#in-more-than-one-language)

- **Where:** Ask for a translation: the agent writes strings.json, and strings.de.json for German. zigame check names the lines one lacks. The editor and `/help` are in English; to the agent you can write in your own language.
- **Say:** “Translate the game into Spanish, and let the player choose the language.”

### Add, move and change objects by hand

Click something in the picture and drag its handles to move it, turn it or make it bigger, or type its numbers. A list shows every object of the scene. [Read more](EDITOR.md#the-preview)

- **Where:** Click it: W, E and R give handles to move, turn and scale, Ctrl held while you drag snaps to steps, Delete removes it. I opens the drawer with the list of objects and every value of the one you picked. `/spawn` and a name adds one.
- **Say:** “Put ten trees around the pond, each a little different.”

### One object, used in many places

Turn an object into a prefab and use it as often as you like. Change the prefab and every one of them changes with it. [Read more](PROJECT_FORMAT.md#prefabs)

- **Where:** `/prefabs` lists them: drag one onto the picture, or make one from what you selected.
- **Say:** “Make the crate a prefab and put twenty of them in the warehouse.”

### Hundreds of copies from one object

A spawner fills a box, a grid, a ring or a line with five or five hundred copies, each with its own size and colour if you like, and the scene still holds one object. *New in 1.1.* [Read more](PROJECT_FORMAT.md#spawners-one-entity-many-copies)

- **Where:** Click an object, press I, then Add component, Behaviour, Spawner. Its card picks the layout, how many, and what varies.
- **Say:** “Drop 500 coloured balls into the arena.”

### Thousands of one model, each where you put it

One object in the scene holds up to a million copies of a model, each at its own place, turned and sized as you like. You can walk on them, and characters who find their own way go around them. *New in 1.1.* [Read more](RENDERING.md#many-copies-of-a-model)

- **Where:** Select an object, then Add component, Rendering, Model Scatter, and name a model. Place by hand on its card: a click puts one down, and with Shift it takes one away. For a wood or a field, ask.
- **Say:** “Set forty gravestones in crooked rows behind the chapel, and let nobody walk through them.”

### Your own rules, in code

Lua scripts for what the ready-made parts don't do; a script you save counts in the running game at once. A heavy loop can move to Zig, once its compiler is on this computer, and a project can give the agent tools of its own. [Read more](SCRIPTING.md#attaching-a-script)

- **Where:** Scripts are text files in the project's scripts folder. The agent writes them; you can too, in any text editor.
- **Say:** “Write a script that makes the lantern flicker when a ghost is near.”

### Things that fall, roll and collide

Physics in 3D (Jolt) or 2D (Box2D): gravity, bouncing, hinges and springs, and characters that climb steps and ride moving platforms. [Read more](PHYSICS.md#components)

- **Where:** An object takes part with a RigidBody and a Collider (Add component, Physics). Settings → Physics sets the gravity and what collides with what.
- **Say:** “Stack some crates on the ramp so that they tumble down when I press Play.”

### A hero who walks and jumps

A character you steer: seen from the side, from above, over the shoulder or through their eyes. They climb steps and slopes and ride moving platforms, and a jump pressed a moment too early or too late still counts. [Read more](PHYSICS.md#characterbody)

- **Where:** Ask for one, or begin with the platformer or the top_down_2d template. By hand: Add component, Physics, CharacterBody, then Behaviour, PlayerController; its numbers set the speed, the jump and the feel.
- **Say:** “Make a hero who runs and jumps, and let me try how high is right.”

### Cars, motorbikes, tanks and boats

Vehicles to drive, with suspension, tyres and an engine, and water that things float in; a boat's engine is a small script, and so is anything that flies. [Read more](PHYSICS.md#vehicle)

- **Where:** Ask for one. By hand: Add component, Physics, then Vehicle, or Buoyancy for the water.
- **Say:** “Make a small car I can drive around the island.”

### Ragdolls, ropes, cloth and things that break

Characters that go limp, hands that grab, ropes, clothes that move with the body, and walls that fall into pieces. [Read more](PHYSICS.md#the-physics-kit)

- **Where:** Ask for one. `/make_ragdoll` puts a ragdoll in the scene, and Play drops it.
- **Say:** “Let the guard go limp when a barrel hits.”

### Characters that fall, lie there and get up

A character with a skeleton goes limp where it is hit, falls over what is in its way, lies there and gets up again. A push that does not knock it down rocks the part it meets. *New in 1.1.* [Read more](PHYSICS.md#a-character-that-falls)

- **Where:** Ask for it. By hand: Add component, Animation, then Ragdoll, on a character whose model has a skeleton.
- **Say:** “Let the guard fall down the stairs when an arrow hits, and get up again.”

### Enemies that find you, and crowds of thousands

Enemies, guards and animals that find their own way to the player or along a patrol: around walls, up ladders, through doors and over gaps. And crowds of thousands that march on a target in waves. [Read more](NAVIGATION.md#agents)

- **Where:** Ask for them. By hand: Add component, Behaviour, NavAgent. `/nav_report` says why one stands still. The example game swarmfall shows a crowd of thousands.
- **Say:** “Add wolves that chase me around the trees.”

### Fighting games

Two fighters, rounds, combos and special moves, each move a line in a file, against a friend or somebody online; an opponent the computer plays is a script the agent adds. [Read more](FIGHTING.md#the-moveset-file)

- **Where:** Open the example game afterimage to play one, and ask the agent for your own.
- **Say:** “Make a fighting game for two with a swordfighter and a wrestler.”

### Mountains and valleys from a height map

Ground up to 8 × 8 km from a grey height picture or from noise, with rock on the steep parts, and grass, stones and trees that grow by rule. Trees and stones can stand in the way of whoever runs there. *New in 1.1.* [Read more](RENDERING.md#height-maps)

- **Where:** Ask for it. A height map of your own is a 16-bit PNG or raw file in the project.
- **Say:** “Make a valley with a river bed, grass on the flat ground and rock on the steep.”

### Planets and worlds from a seed

A round planet, or a piece of ground, grown from a number: walk all around it, dig into it, and find what the seed hid there; a script can heap ground up as well. A piece of it can be set into a landscape, for a cave in a hill. Large, but not endless. [Read more](PROCGEN.md#the-components)

- **Where:** Open the example game seedworld to walk on one, and ask the agent for your own.
- **Say:** “Make a small planet with a ruin to find on it.”

### 2D games

Sprites that move, tile maps, 2D physics, and lamps that light flat pictures. zigame has no paint tool: draw the pictures in another program and drop them in. [Read more](RENDERING.md#sprites-and-tilemaps)

- **Where:** Say that the game is 2D. By hand: Add component, Rendering, then Sprite or Tilemap.
- **Say:** “Build the first level from this tile sheet.”

### Parts shared between projects

Enemies, scripts and prefabs of another project, or somebody else's, added by their git address and copied into yours. There is no store. [Read more](PROJECT_FORMAT.md#packages)

- **Where:** `/add_package` and the address adds one, or one that comes with zigame: zigame:coins. `/packages` lists the ones you have.
- **Needs:** Git, a free program (git-scm.com).
- **Say:** “Make the enemies of this game a package I can use in my next one.”

## Look and sound

Models, materials, light, animation, sound and music.

### 3D models made for your game, in Blender

The agent builds, colours and animates 3D models in Blender, shows you pictures of them on the way, and puts them in the game. [Read more](ASSETS.md#the-art-pipeline)

- **Where:** `/blender` finds Blender on this computer, or installs it (on a Mac, install it from blender.org first). Then ask for the model.
- **Needs:** Blender, a free program.
- **Say:** “Make a little robot for the hero, in the style of the game.”

### Models from your pictures

A photo or a drawing becomes a 3D model with its colours, made by Tripo, an outside service. It is good at people, animals and other shapes that are hard to build. [Read more](ASSETS.md#tripo-on-the-persons-own-account)

- **Where:** Settings → Art tools takes your Tripo key. Then attach the picture and ask for the model: each one says first what it should cost, and waits for your yes, unless you told zigame not to ask. With Blender here (free) the agent also cleans it up.
- **Needs:** a Tripo account of your own: every model costs credits of its developer platform (a plan on Tripo's website has others), and Tripo sets the price.
- **Say:** “Make a 3D model from the picture I attached, with Tripo.”

### Sound effects and music made for the game

zigame makes its own sounds for jumps, coins, hits and explosions, and music by mood. Sounds come from where they happen, and each kind has its volume. [Read more](AUDIO.md#the-sound-designer--sounds)

- **Where:** `/sounds`: pick a sound or a mood, move the sliders, Play to hear it, Save to keep it. Settings → Audio has the volumes.
- **Say:** “Make calm music for the menu, and a sound for every jump and every coin.”

### An art style for your game

Realistic, low poly, toon, anime, comic, pixel art, painted or retro: one click gives the whole game that look, and Undo takes it off again. [Read more](RENDERING.md#art-styles)

- **Where:** `/style` shows them all: click one.
- **Say:** “Show me the game in a few art styles and let me pick one.”

### Free 3D models, textures and sounds from the web

The agent finds free kits (Kenney, Quaternius, Poly Haven and others), brings in the parts you need and writes down who made them. What these three give away is free in a game you sell, too. [Read more](ASSETS.md#importing-a-kit)

- **Where:** Ask for what you need: each download is shown first and waits for your yes. A kit you have comes in as a folder or a .zip.
- **Say:** “Find a free kit of trees and rocks that fits, and dress the forest with it.”

### Your own 3D models, pictures, sounds and fonts

Drop a file on the picture and it is in the game: GLB, glTF, FBX and OBJ models, PNG and JPEG pictures (not PSD: save it as PNG), WAV and OGG sounds (not MP3), fonts and HDR skies. [Read more](ASSETS.md#dropping-a-file-on-the-picture)

- **Where:** Drag the file from its folder onto the picture. `/assets` shows every file of the project and where it is used. A model comes in too big or too small? Its Import settings, in the drawer, have a scale.
- **Say:** “Import the model I attached and put it on the table.”

### Textures, glass, metal and other surfaces

What a thing is made of: its colour, its shine, a picture on it, glass, car paint, velvet, brushed metal, or a shader of your own, which is text: there is no shader graph. [Read more](RENDERING.md#materials)

- **Where:** Click the object, press I and change its Material (Add component, Rendering, Material). Its picture looks blurry? Set Filter to nearest under Import settings there.
- **Say:** “Make the bottle green glass and its lid brushed steel.”

### Bricks and stones that stand out

A flat wall or street gets real depth from a height map or a normal map: bricks stand out, joints sink in, and they shade each other. Up close it has grain, from afar nobody sees its pattern repeat, and its size can be given in metres. *New in 1.1.* [Read more](RENDERING.md#depth-in-a-surface)

- **Where:** Ask for it. By hand: click the object, press I and raise Depth in its Material, to 0.03 for cobbles. Close and far, below it, has the grain, the pattern and the metres.
- **Say:** “Make the cobbles of the street stand out, and hide that their pattern repeats.”

### Check a model

Is my creature ready? Find holes, loose skin, sharp creases, bald spots and steps in the coat. See the faults in red from four sides and get questions for a fresh reviewer. *New in 1.1.* [Read more](ASSETS.md#check-a-creature)

- **Where:** Ask for `/check_creature` assets/fox.glb or use check_creature with an entity to read its Fur maps. A .creature.json beside the model includes it in check.
- **Say:** “Check my creature before I show it.”

### Fur on an animal

A coat follows a mesh as it moves. Pictures set the length, direction, colour, wetness and dirt of the hair. *New in 1.1.* [Read more](RENDERING.md#fur)

- **Where:** On a MeshRenderer, choose Add component, Rendering, Fur. Set Length in metres and Layers for detail. In Lua use zigame.fur.raycast, then cut, brush, dye, wet, dirt or grow.
- **Say:** “Give this creature a fluffy coat with short fur around the eyes.”

### Dirt, rust, moss, snow and puddles on things

One object or a whole street gets dirty, rusty, mossy, dusty, wet or snowy, a little or all over. Snow lies on top, water stands in the low places, edges are rubbed bare, and nobody has to paint where. It can change while the game plays. *New in 1.1.* [Read more](RENDERING.md#wear)

- **Where:** Ask for it. By hand: Add component, Rendering, SurfaceWear, on one object or on the one that holds a whole place; its numbers are in the drawer.
- **Say:** “Let the street get wet in the rain, until puddles stand on the cobbles.”

### Clear water, with foam, rings and splashes

A lake or a sea that is clear at the shore and blue where it is deep, with foam, wet sand and light playing on its floor. Whoever wades or falls in makes rings and splashes, and a camera can go under. Boats ride its waves, a tide comes and goes, and it can have a look of its own. *New in 1.1.* [Read more](RENDERING.md#water-one-sees-into)

- **Where:** Ask for it. By hand: Add component, Rendering, Water, and raise its Clarity: 1 for a pond, 4 for a lake, 15 for a warm sea. Things float on it with Physics, Buoyancy, Follow Water beside it.
- **Say:** “Make the lake clear at its shore, and let the hero wade in up to the knees.”

### Posters, cracks and stains, lit like the rest

A sign, road paint, a bullet hole or oil lies across bricks, steps or two crates at once, with bumps and shine of its own. A number on a car goes where the car goes, and stays off the road. *New in 1.1.* [Read more](RENDERING.md#decals)

- **Where:** Ask for it. By hand: Add component, Rendering, Decal, choose its Texture and turn on Lit. It lies on what is below it: turn it to put it on a wall.
- **Say:** “Put a torn poster on the brick wall, and oil stains on the garage floor.”

### Sun, sky, fog, lamps and shadows

A sky of one colour, of several, from a real photo, or one that goes from dawn to a night with moon and stars by itself, with the light it throws, fog, lamps and shadows. [Read more](RENDERING.md#environment)

- **Where:** `/set_environment` noon, sunset or night changes the hour at once; ask for anything finer.
- **Say:** “Make it a foggy evening with warm light in the windows.”

### Light shafts, mist and haze

Fog that light shines through: sunbeams in a church window, a cone under a street lamp, haze that the wind carries, mist that lies over one pond. *New in 1.1.* [Read more](RENDERING.md#air-that-light-shines-through)

- **Where:** Turn on Air in the scene's Environment, or ask for it. An object with a FogVolume is mist in one place. How fine all of it is drawn: Settings → Rendering, Air quality.
- **Say:** “Let the sun fall through the church windows in shafts.”

### Clouds, rain, snow and storms

Clouds that drift and throw shadows, and weather that comes and goes: rain, snow, fog, a sandstorm, a storm with lightning and thunder. The ground gets wet and white, a roof keeps it dry, and you hear it. *New in 1.1.* [Read more](RENDERING.md#weather)

- **Where:** `/weather` rain brings it over some seconds, `/weather` ls says what it is now. Clouds alone: add Clouds to the scene's sky.
- **Say:** “Let a storm come up over the village, with lightning, and clear up again.”

### Wind in cloth, smoke and plants

The weather's wind blows through the whole scene: flags and capes flutter, smoke drifts, and grass and trees that grow by rule lean and sway in the gusts. *New in 1.1.* [Read more](RENDERING.md#weather)

- **Where:** Give the scene a Weather and set its wind. Weather Wind on a TerrainScatter rule says how much its plants give way.
- **Say:** “Make a strong wind blow over the meadow and the flags.”

### Lamps that come on at dusk

Street lamps and windows light up by themselves when the sun goes down, not all at the same moment, and in a dark storm too if you like. *New in 1.1.* [Read more](RENDERING.md#lamps-at-dusk)

- **Where:** Ask for it. By hand: add NightLight to an object that has a Light or a glowing material.
- **Say:** “Let the street lamps and windows come on at dusk.”

### Shadows from many lamps, and under small things

Up to 64 lamps and spots throw a shadow at once, the ones that matter most in the picture first. A fine shadow where a cup or a foot touches the ground keeps things from looking as if they float. *New in 1.1.* [Read more](RENDERING.md#more-lights-with-shadows)

- **Where:** Ask for it. By hand: Shadow Lights and Contact Shadows in the scene's Environment. A scene starts with eight lamps and eight spots that throw one, and with Bounced Light on one that has more gets up to sixteen.
- **Say:** “Give every torch in the crypt its own shadow.”

### Light that bounces off walls and floors

Light goes on from what it falls on: a window lights the whole room, a red wall tints the white one beside it, a cave is dark deep inside. It follows doors that open and lamps that go out. Nothing to place, nothing to bake, and no ray tracing card needed. *New in 1.1.* [Read more](RENDERING.md#bounced-light)

- **Where:** Ask for it. By hand: Bounced Light in the scene's Environment, medium to begin with. A new scene has it off. With it on, a room without a window or a lamp is dark, as a real one is. What glows and is smaller than about a computer screen, as a strip or a bulb, needs a Light beside it.
- **Say:** “Let the daylight from the window light the whole room.”

### Glow, colour and film effects over the picture

Bloom, colour grading, dark corners, film grain, smooth edges and more, for the whole game or for one camera. [Read more](RENDERING.md#post-processing)

- **Where:** Settings → Rendering has them for the whole game. A camera can have its own.
- **Say:** “Give the night scenes a soft glow and colder colours.”

### An effect of your own over the whole picture

Ink lines, mist, old film or anything else a short shader can draw over the finished picture. A script can change its numbers in every frame. *New in 1.1.* [Read more](RENDERING.md#screen-shaders)

- **Where:** Select the camera and name a WGSL file of your project in its Post Process, under Shader. Or ask for the look you want.
- **Say:** “Draw dark ink lines around everything, and let them fade out in the distance.”

### Explosions, fire, smoke and magic

Blasts, flames, smoke, spells, portals, hits, falling leaves and snow. Each is one file with its flames, its light, its sound and its shake. Forty are ready, and a sentence makes another. *New in 1.1.* [Read more](EFFECTS.md#making-one)

- **Where:** Ask for one, or type `/make_effect` and a sentence. By hand: + (Add an entity) in the drawer, then Effect: a fire that burns at once, until its Effect field names another.
- **Say:** “Put a campfire in the clearing, and sparks where the sword hits metal.”

### An effect, a sound and a move in one cue

One small file says what a hit, a jump or a spell is like: its effect, its sound and the move a character makes. The game starts all of it with one line. In an online match everybody who is near enough sees and hears it. *New in 1.1.* [Read more](SCRIPTING.md#cues)

- **Where:** Ask for one. `/play_cue` and its name shows it in the game that is running.
- **Say:** “When the sword hits, show sparks, play a clang and make the enemy flinch.”

### Characters that walk, run and fight

Plays a model's animations, blends one into the next, runs several at once (legs walk while arms swing a sword), and changes between them by rules you see as a graph. [Read more](RENDERING.md#animation)

- **Where:** `/graph` draws the rules of the character you selected as boxes and arrows, lit while the game plays.
- **Say:** “Make the hero walk, run and jump with the animations in the model.”

### Hands and feet that touch what they should

Feet stand on stairs and slopes, hands reach and hold a wall, a ledge or a rung, the body follows and the head looks. *New in 1.1.* [Read more](RENDERING.md#animation)

- **Where:** Ask for it. The character needs a model with a skeleton.
- **Say:** “Let the hero climb the rock wall, with hands and feet on the holds.”

### Poses you set bone by bone

Turn a head, an arm or a finger to where you want it, over what the character does or instead of it, and keep the pose under a name, to play like a walk or a jump. *New in 1.1.* [Read more](RENDERING.md#animation)

- **Where:** Ask for the pose you want. By hand: Add component, Animation, then PosedBones, with a row for each bone.
- **Say:** “Let the scarecrow point at the barn with its left arm.”

### Faces that smile, blink and speak

A character wears the blend shapes its model was made with, by name, up to 255 of them at once: a smile, a blink, a mouth that speaks. *New in 1.1.* [Read more](RENDERING.md#animation)

- **Where:** Ask for the look you want. By hand: Add component, Animation, then BlendShapes, with a row for each shape.
- **Say:** “Let the shopkeeper smile and blink when I come close.”

### Gestures borrowed from another character

A walk, a wave or a dance made for one character plays on another, whatever its size and whatever its bones are called, with its feet on the ground. *New in 1.1.* [Read more](RENDERING.md#animation)

- **Where:** Ask for it and name the two models. The answer says which bones found no match, and you can say which they are.
- **Say:** “Let the robot use the walk and the run of the knight model.”

### A camera that follows, frames and shakes

It follows the player smoothly, looks ahead, stays inside the level and fades what is in the way: from the side, from above, over the shoulder or through the player's eyes. [Read more](SCRIPTING.md#the-camera)

- **Where:** Ask for the view you want. By hand: the camera's FollowCamera (Add component, Behaviour).
- **Say:** “Put the camera behind the player, and shake it when something explodes.”

## Play and test

Play it as it grows, record it, find what is wrong with it.

### Play it while it is being made

The game runs beside the chat. Pause it, go one frame forward, slow it down, start from where you are looking, or keep a moment and come back to it. [Read more](EDITOR.md#play-and-test)

- **Where:** Ctrl+P or the play button starts and pauses, Ctrl+Shift+P stops and puts everything back. The Speed button in the tool bar has slow motion, the folder button the moments you kept (Ctrl+Shift+S keeps one). `zigame run <project>` plays it in a window of its own, without the chat.
- **Say:** “Start the game at the last room, so I can try the boss.”

### A video or trailer of your game

Record yourself playing and get a video with the game's sound (MP4 or AVI, not GIF). The recording can be drawn again later at any size, so a trailer needs no fast computer. [Read more](EDITOR.md#record-a-video)

- **Where:** The circle in the tool bar, or Ctrl+Shift+R, starts it and ends it; a card then opens the folder, `.zigame/videos`. For another size: `zigame capture <project> --replay <recording> --size 1920x1080 --out trailer.mp4`.
- **Needs:** nothing; with ffmpeg installed (free) the video is an MP4, without it an AVI.
- **Say:** “Tell me what a 30-second trailer of this game should show, shot by shot, so I can record it.”

### Screenshots and photo mode

The game alone, without the editor around it, in a picture of up to 4K. In a terminal, `zigame screenshot <project> --path-traced` makes one whose light follows its true paths, which takes longer. [Read more](RENDERING.md#capture)

- **Where:** In a desktop game, zigame.photo.take() asks to save a PNG under Pictures and zigame.photo.open_folder() asks to open the folder. In the editor F11 is photo mode, and Shift+F11 saves a 4K picture into `.zigame/captures`. `/screenshot` saves the picture as it is into `.zigame/screenshots`.
- **Say:** “Take three good pictures of the game for its page.”

### The agent plays the game to check its work

It presses the keys, looks at the pictures and reads the numbers, and it writes play tests that you can run again whenever you like. [Read more](TESTING.md#play-tests--testslua)

- **Where:** `/test` runs every play test of the project.
- **Say:** “Play the first level from start to end, and fix what goes wrong.”

### Recordings that play back exactly

A recording keeps what you pressed, and plays back frame for frame: a fault you saw once can be watched again, by you or by the agent, and sent along with a report. One from an older zigame is played by that version, when it is on this computer. [Read more](TESTING.md#replays--the-bug-report-format)

- **Where:** `/replays` lists your recordings, each with a button to play it again.
- **Say:** “Watch my last recording and find out why I fell through the floor.”

### Find out what is wrong

zigame reads the whole project and names the file and the line of what is wrong; the log has every error of this run; and the shapes that things collide with can be drawn over the picture. [Read more](PROJECT_FORMAT.md#validation-zigame-check)

- **Where:** Ctrl+\` opens the log. `/check` reads the project. The bug button in the tool bar opens the list of what can be drawn; Colliders is one.
- **Say:** “Something is wrong with the door. Find out what, and fix it.”

### Why the game is slow, and what to do

zigame finds what costs the most, down to the line of a script, and says what helps. It also shows how long each frame takes, every slow moment of the last ten minutes, what fills the memory, and where on the picture the cost is. *New in 1.1.* [Read more](TESTING.md#why-is-it-slow)

- **Where:** Press F3, then Why. Beside it: Frames, 10 min, Memory and Views. What the game may take of time, memory and download, with a warning when it takes more: Settings → Performance.
- **Say:** “The game stutters in the forest. Find out why, and make it faster.”

### More frames from fewer pixels

The scene is drawn with fewer pixels and rebuilt from the pictures before it to the screen's full size; text and buttons stay sharp. It can hold a frame rate you name by itself. *New in 1.1.* [Read more](RENDERING.md#render-scale)

- **Where:** Settings → Rendering: a smaller size, and a frame rate to hold. A Setting on the game's options screen lets each player choose for themselves.
- **Say:** “It runs at 40 frames a second. Draw it smaller, keep it sharp and hold 60.”

### Room for large textures

The textures of your models and materials are loaded as large as you see them: in full close by, smaller far off, and they sharpen as you come to them. Together they get 2 GB of the graphics card's memory at most, or what you say. *New in 1.1.* [Read more](ASSETS.md#streamed-textures)

- **Where:** It is on by itself; Settings → Rendering has the limit. Press F3, then Memory, to see how large each texture is, and why not larger.
- **Say:** “Which textures are the largest, and which are larger than they need to be?”

## Players and network

Controls, several players on one screen, and online.

### Keyboard, mouse and controllers

Every action of the game has its keys, mouse buttons and controller buttons. Change one and it counts at once. A controller can also rumble. [Read more](PROJECT_FORMAT.md#input-map)

- **Where:** `/input` shows every action and whether a key or a button arrived; pick one to give it another key. `/rumble` shakes your controller once.
- **Say:** “Let me play with a controller too, with jump on the bottom button.”

### Several players on one screen

Two or more players on one computer, sharing a keyboard or with a controller each, and a screen where each presses a button to join. They share one picture: there is no split screen. [Read more](UI.md#the-join-screen)

- **Where:** Ask for it. The join screen comes up by itself in a game for two or more.
- **Say:** “Make it a game for two on one keyboard.”

### Online multiplayer

Up to 8 players in a match, or 16 if you ask the agent for it. One of you hosts it, no server needed; over the internet the host's router has to let the others in. All need the same version; who joins with another is told who has to update. No accounts, lobbies, matchmaking, leaderboards or chat. [Read more](NETWORKING.md#playing-over-the-network-the-doors)

- **Where:** Ask the agent to make the game ready for it, and try it on one computer first. In a terminal, `zigame net host <project>` opens a match on your computer and `zigame net join <project> <address>:<port>` joins it; `zigame serve <project>` is for a server of your own.
- **Say:** “Make this a game for four players over the internet, and test it.”

### Online matches that are fair

Each player's computer is told only what that player may know: their team, their room, what they can see. A shot counts where the player saw its target, and a skill starts at once while the host checks it. *New in 1.1.* [Read more](NETWORKING.md#who-is-told)

- **Where:** Settings → Network: only what a player could see, how far they hear of things, and Fair hits. While the game runs, `/who_is_told` says which player knows of what, and `/judged_shots` how the last shots came out. In a terminal, `zigame net told <project>` says the first of the two.
- **Say:** “Make the match fair: nobody may know what is behind a wall.”

### Controls a player can change

Whoever plays gives the game's controls other keys and buttons, on a page in the game itself. A line of text can show the button that is on the device in hand. *New in 1.1.* [Read more](CONTROLS.md#the-controls-page)

- **Where:** The example games have it: Esc, then Controls. In a game of your own, ask for it in the menu. `/bind` Jump K changes a key without the page.
- **Say:** “Put a Controls page in the menu, and show the right button in every hint.”

### Subtitles, larger words, play with one hand

Every game has a page where a player turns on larger words, colours they can tell apart, less shaking, a slower game, play with one hand, or menus read aloud. A sound can have subtitles. *New in 1.1.* [Read more](CONTROLS.md#the-options)

- **Where:** The example games have it: Esc, then Accessibility. In a game of your own, ask for it in the menu. `/subtitles` gives a sound its words, and `/check_colorblind` finds the colours of a picture that look alike.
- **Say:** “Write subtitles for everything that is said, and check that nothing depends on red and green alone.”

## Working with the agent

Your own coding agent, and how much you let it do.

### Several agents at once

Each agent works on its own copy of the game. You watch the copies side by side, play in any of them, and take over the ones you like. [Read more](EDITOR.md#several-agents-at-once)

- **Where:** With Claude Code, ask for several things at the same time: each helper gets its own copy. `/lane_new` makes one by hand.
- **Needs:** Claude Code as the agent.
- **Needs:** Git, a free program (git-scm.com).
- **Say:** “Work on the level, the enemies and the music at the same time.”

### Change the agent, the model and how much it thinks

Claude Code, Codex or Antigravity CLI on your own account, or Gemini CLI with a paid API key. Change the agent, the model or its reasoning at any time: the conversation goes on. [Read more](EDITOR.md#choosing-the-agent-and-model)

- **Where:** The button under the message box names the model: click it, or press Ctrl+Shift+M. `/login` signs you in again. The Stop button in the message box, or Esc there, ends a turn. Rules for every turn go into the project's AGENTS.md and .claude/CLAUDE.md, below zigame's part.
- **Say:** “Which model are you, and when would a bigger one do better?”

### Sign in your way, with more than one account

Sign in with your plan, your company, a code on another device, a key, a gateway, Amazon Bedrock or Google Cloud. An agent can have several accounts, yours and your work's, each with its own folder and settings, and a project remembers its own. *New in 1.1.* [Read more](EDITOR.md#your-accounts)

- **Where:** `/accounts` opens Settings → Coding agents: Sign in, Sign out, Set up, Add account, Change, Remove. The button under the message box (Ctrl+Shift+M) changes this project's account. In a terminal it is zigame agent-setup accounts.
- **Say:** “Which of my accounts are you working on in this project?”

### Ask anything about zigame

Ask in the chat how something is done, or what zigame can and cannot do. A few words after `/help` answer the same without the agent, and a short tour shows the editor. [Read more](EDITOR.md#the-chat)

- **Where:** `/help` and your words (/help trailer), or `/tour`. The documentation is on the first screen, and in every project's `.zigame/docs` folder.
- **Say:** “What can zigame do that would suit my game?”

### See the plan before anything changes

The agent plans each message you send and shows the plan on a card. Nothing changes until you press Approve. *New in 1.1.* [Read more](EDITOR.md#choosing-the-agent-and-model)

- **Where:** Click the button under the message box (Ctrl+Shift+M) and switch on Plan first. Only Claude Code has it.
- **Needs:** Claude Code as the agent.
- **Say:** “Plan a boss fight for the last level.”

### Show the agent what you mean

Give it a picture, a sound or any other file, or point at an object of the game by its name. [Read more](EDITOR.md#the-chat)

- **Where:** The paperclip under the message box adds a file. @ and a name points at an object, a file or a copy of the game.
- **Say:** “Make the castle look like the picture I attached.”

### Do small things without the agent

A command does one thing at once: place, undo, test, publish. It costs nothing, and the whole editor works with no agent at all. [Read more](EDITOR.md#the-chat)

- **Where:** Type / in the chat, or press Ctrl+K, and pick from the list.
- **Say:** “Which / command copies what I selected?”

### You decide what the agent may do

What needs your yes asks on a card that shows the whole request. Always allow remembers your answer on this computer, and you can take it back. [Read more](PRIVACY.md#what-you-always-allow)

- **Where:** Settings → Permissions lists what is always allowed and what never is. Ask first or Skip prompts is behind the button under the message box (Ctrl+Shift+M).
- **Say:** “What are you allowed to do here without asking me?”

### Let it work while you are away

Turbo mode answers for you by rules you write once, as long as the editor stays open. What the rules don't name is refused, and publishing, signing and spending money never pass. [Read more](EDITOR.md#working-without-you)

- **Where:** Settings → Permissions, Turbo mode, or `/turbo`.
- **Say:** “I'm away for three hours: build the next two levels, and leave me a list of what you did.”

### From a terminal, or with another agent

Almost everything the editor does is also a zigame command, and an agent of your own that speaks MCP can work on a project without the editor. [Read more](COMMANDS.md#projects-the-editor-and-the-agent)

- **Where:** `zigame --help` lists the commands. `zigame mcp <project>` is the server your agent connects to.
- **Say:** “Which zigame commands would build this game from a script?”

## Going back

Nothing you or the agent do is final, once git (free) is on the computer.

### Undo anything, yours or the agent's

Every turn of the agent and every change of yours is one step, with all its files, that you can take back and put back: a deleted level, too. [Read more](HISTORY.md#undo-and-redo-is-a-stack)

- **Where:** Ctrl+Z takes the last step back and Ctrl+Y puts it back. Undo and Redo are over the chat, too.
- **Needs:** Git, a free program (git-scm.com).
- **Say:** “What did your last step change?”

### Every step kept, with a picture

A checkpoint after every change shows what the scene looked like: go back to any of them. What you leave behind is kept as well. [Read more](HISTORY.md#in-the-editor)

- **Where:** The history button over the chat, or `/history`: click a step to go back to it.
- **Needs:** Git, a free program (git-scm.com).
- **Say:** “What have we changed since this morning?”

### Try two ideas and keep the better one

Give a version a name, start a second line from it, change what you like there, and compare the two before you choose. [Read more](HISTORY.md#versions-and-forks)

- **Where:** `/versions` lists them. `/save_version` and a name keeps the game as it is; `/fork` and a name starts a second line.
- **Needs:** Git, a free program (git-scm.com).
- **Say:** “Keep this version as "before the boss", then try a darker look.”

## Sharing the game

A program people can download, or a page they open.

### Export a game people can download

Your game as a program for Windows, Linux and macOS, with its icon, a version number and a list of what changed. The first build for another system downloads a part once. A Windows game gets its icon when it is built on Windows. [Read more](PACKAGING.md#publishing-from-the-editor)

- **Where:** `/publish`: tick the systems and build. The files go into the project's dist folder; send them to a friend, or upload them. Publish from GitHub, on the same sheet, lets GitHub build for every system each time you push a version tag.
- **Say:** “Build the game for Windows, and tell me which file to send my friend.”

### Play it in a browser

The same game as a web page, for itch.io or a site of your own. The player's browser needs WebGPU. Chrome, Edge, Safari 26 and Firefox have it on Windows and on Macs; on Linux it depends on the graphics card. The first build for the web downloads a part once. [Read more](WEB.md#the-web-game)

- **Where:** `/publish` and tick Web, or `zigame build <project> --web`.
- **Say:** “Make a web version of the game and tell me how to put it online.”

### Upload to itch.io

Sends each build to your game's page on itch.io, from the editor. [Read more](PACKAGING.md#uploading-to-itchio)

- **Where:** Make the page on itch.io first. Then `/publish`: type its name, press Connect itch.io and sign in on the page that opens in your browser. On Linux and a Mac, do that once in a terminal instead, and the sheet notices: `zigame publish <project> connect`.
- **Needs:** an itch.io account (free).
- **Say:** “Get the game ready for itch.io, and tell me what is still missing.”

### Signed with your name

A game nobody signed gets a warning. On a Mac a certificate and Apple's check take it away. On Windows your name stands in it, and it goes once enough people have run the game. Windows games are signed on Windows, Mac games on a Mac. [Read more](PACKAGING.md#what-players-meet-and-what-signing-costs)

- **Where:** Settings → Code signing picks the certificate. Without one, players choose More info, Run anyway on Windows, and Open Anyway in System Settings on a Mac. A Windows 11 PC with Smart App Control on does not run a game nobody signed.
- **Needs:** a certificate of your own, paid by the year: for Windows from a certificate authority, for a Mac from Apple, who set the price.
- **Say:** “What will players see when they open the game on Windows, and what can I do about it?”

### Updates for people who have your game

The game looks for its own newer version at an address of yours, and checks that it really comes from you. [Read more](PACKAGING.md#updates)

- **Where:** `zigame build <project> --new-update-key`, once; then `--update https://…` with each release, on each system you ship for. Put the files it makes at that address.
- **Needs:** a place on the web that can hold two files.
- **Say:** “Explain how players of this game would get its new versions by themselves.”

### Old saves that still open

A save from an older version of your game still opens, without what the game has no place for any more. Keep a few with the project, and zigame says what each would lose before a player finds out. *New in 1.1.* [Read more](PROJECT_FORMAT.md#sample-saves)

- **Where:** `/keep_save` and the name of a slot keeps one: do it for each version you give to players. `/check_saves` tries them all.
- **Say:** “Do the saves of the last version still work? Repair what they would lose.”

### The game's name, icon and window

Its title, its size, full screen, its version, its author and its icon. [Read more](PACKAGING.md#project-identity-and-icons)

- **Where:** Settings → Game window for the title and the size, Settings → Project details for the version, the author and the icon.
- **Say:** “Make an icon for the game and set it.”

## zigame itself

The editor: its look, its settings, its updates.

### Every setting in one place

Yours for every project, and this project's own, with a search that knows the words people use. [Read more](EDITOR.md#settings)

- **Where:** The gear at the right end of the title bar, Ctrl+, or `/settings`.
- **Say:** “Where do I set how loud the music starts?”

### Larger text, high contrast, less motion

The editor's text and buttons from 80 to 200 %, a high-contrast theme, solid panels, and no movement. The editor is dark; it has no light theme and no colours to choose. [Read more](EDITOR.md#accessibility)

- **Where:** Settings → Appearance. A change counts at once. The tips over the chat box are turned off there, too.
- **Say:** “How do I make the editor's text bigger?”

### Every key on one sheet

The keys of the picture, of Play, of the camera and of the chat. The whole editor works from the keyboard. [Read more](EDITOR.md#the-preview)

- **Where:** F1, or the question mark under the picture.
- **Say:** “Which keys do I need most while I build a level?”

### A newer zigame: updates when you want them

zigame says when a newer version is out, once you allow it to look; it can install it, and go back to the one before, unless a package manager installed it. Betas are a switch. [Read more](EDITOR.md#a-newer-zigame)

- **Where:** Settings → Updates, Check for updates.
- **Say:** “Is there a newer zigame, and what does it bring?”

### Old projects keep working, and move up when you say

A project stays on the zigame it was made with until you move it. The move is tried on a copy first: both versions play it when both are on this computer, and you see what differs. Undo brings the old version back. *New in 1.1.* [Read more](EDITOR.md#a-project-on-an-older-zigame)

- **Where:** In a terminal: `zigame upgrade <project>`. In the editor: on the card that asks, open it in the newer zigame this time, then type `/upgrade`.
- **Say:** “Try this project on the newer zigame, and tell me what changes.”

### After an upgrade, a game plays as it did

Where a newer zigame does something in another way, a game you move to it keeps the old way, until you turn the change on. Any other difference, in how it looks or plays, is in the report of `/upgrade` before you take it. *New in 1.1.* [Read more](PROJECT_FORMAT.md#behaviour)

- **Where:** `/get_behaviour` lists the changes, with what each does now and did before. `/set_behaviour` and a name turns one on, and Undo turns it back.
- **Say:** “Which changes of the newer zigame does this game not use yet, and what would each one do to it?”

### Nothing runs before you trust it

A project somebody sent you can hold programs of its own. zigame lists them and asks before it runs any. [Read more](PRIVACY.md#trusting-a-project)

- **Where:** The card comes up the first time you open a project. Settings → Privacy lists the ones you trust, and takes one off.
- **Say:** “What code of its own could this project run?”

## What people ask first

### What zigame costs (it is free)

Nothing. zigame is free, made by Lightning Studio LLC: no price, no subscription, no share of what your game earns. You may read and change its code too, but not use it in other engines (its own licence). You can try it without paying anybody: Codex works with a free ChatGPT account, with small limits, and Antigravity CLI with a free Google one. What can cost money is what you connect, and its maker says how much: a coding agent (a plan, or an API key), Tripo's credits if you let it make models, and a certificate if you sign your downloads.

### Selling your game, its licence, and who owns it

Yes, you may sell it. The game is yours, and you owe zigame nothing: no royalties, no fee, no logo to show; once it is built, it runs without zigame, too. zigame's licence asks one thing of a game, that the licence files stay in the build, and zigame puts them there. What others made keeps its own terms: a kit, a font, a song, and whatever your agent's maker or Tripo say about what their services make. [Read more](PACKAGING.md#licences-and-notices)

### No programming: you say it in words

You don't need to know how, and it is not hard to begin: you say what you want in plain words; the agent writes the code, plays the game and shows you. You can also place, colour and tune things by hand. Whatever it wrote is yours to read and change. [Read more](EDITOR.md#the-chat)

### Games in 3D and in 2D

zigame makes both. A new game is 3D unless you say otherwise. For a flat one there are sprites, tile maps, lamps that light flat pictures, and 2D physics, which Settings → Physics switches on for the whole project. Between the two are 3D games seen from the side or from above: the templates platformer and top_down_2d begin like that. Say in your first message which one you want. [Read more](PHYSICS.md#the-2d-switch)

### What an agent is

An AI that does the work. You write in the chat what you want, as you would to a person; it writes the game's files, plays the game to check them, and shows you. It runs on your computer: Claude Code, Codex or Antigravity CLI on your own account, or Gemini CLI with a paid API key. zigame has no AI of its own. The editor works without an agent, too: you can place, colour and play by hand. [Read more](EDITOR.md#the-chat)

### Which coding agents (AI) work in zigame

You need to install one coding agent: Claude Code from Anthropic (a paid Claude plan or an API key), Codex from OpenAI (a ChatGPT account, a free one too, with small limits; or an API key), Antigravity CLI from Google (a Google account, a free one too, with weekly limits) or Gemini CLI, its older one (a paid API key or a company's licence). It runs on your computer and your own account; zigame has no AI itself. If you have none, the chat asks which account you have, installs its agent and signs you in. In a terminal: zigame agent-setup. Any agent that speaks MCP can work on a project through `zigame mcp <project>`. [Read more](EDITOR.md#choosing-the-agent-and-model)

### Gemini CLI and Antigravity, from Google

Both work in the chat. Antigravity CLI (agy) takes a personal Google account, a free one too, with a quota refilled every week; on such an account Google may read what you write and learn from it, unless you switch off Enable Telemetry in its settings. Gemini CLI needs a paid Gemini API key, or your company's Gemini Code Assist licence: Google closed it to personal accounts in June 2026. zigame tested its part of both without an account: no turn has run on a real one. [Read more](EDITOR.md#choosing-the-agent-and-model)

### Windows, Mac and Linux, the platforms it runs on

The editor runs on 64-bit Windows, on Macs with Apple silicon (not on Intel Macs), and on Linux on a 64-bit PC: Ubuntu 22.04, Linux Mint 21, Debian 12, Fedora 36, or newer. Your game runs on the same three, and in browsers with WebGPU. It draws with Direct3D 12, Vulkan or Metal, so the graphics driver has to be a current one. No smallest graphics card is named: a simple game asks little, a heavy one asks for a fast one. [Read more](PACKAGING.md#the-editors-downloads)

### Phones and tablets

No app for iPhone or Android: zigame makes none, and the editor needs a computer. What there is: the web build of your game opens in a phone's browser if that has WebGPU (Safari on iOS 26, Chrome on most phones from Android 12 on), and puts a stick and buttons on the screen by itself. It has not been tried on a real phone yet. [Read more](WEB.md#touch-controls)

### Nintendo Switch, PlayStation and Xbox

No: a game made with zigame runs on Windows, Linux and macOS and in browsers, not on a console. The makers of consoles give their tools only to studios they accept, and zigame has no build for any of them. Their controllers do work on a computer.

### VR and AR headsets

No: zigame does not draw for a headset (Quest, Index, Vision Pro and the like). A game through the player's eyes on a normal screen works today.

### How big a game is to download

Your own files, and zigame's part on top: about 3 MB in a browser, 22 to 25 MB on Windows and Linux, zipped. What weighs is mostly models, pictures and sounds: `/assets` shows the size of each and which of them nothing uses. Ask the agent for a limit in megabytes. From then on every build of a game that is past it names the three largest files and what to do first. [Read more](PROJECT_FORMAT.md#how-big-the-download-is)

### Steam, the App Store and Google Play

zigame uploads to itch.io by itself, and to no other store. Steam takes the folder that zigame builds, but you send it there yourself, with Steam's own tools and your own account, and Steam asks 100 US dollars once for each game; achievements, friends, cloud saves, ads and purchases inside a game are not in zigame. The App Store and Google Play want phone apps, which zigame does not make. [Read more](PACKAGING.md#how-to-ship-it)

### What goes over the internet

Nothing by itself: no telemetry, no account, no upload. Your agent talks to its own maker, who sees what you write and what the agent reads of the project; their terms say what they do with it. Everything else begins with you: a download or an upload you say yes to (the first build for another system, or for the web, fetches a part once), the check for updates (off until you turn it on), an online match. The editor and your game work offline; the agent does not. [Read more](PRIVACY.md#what-reaches-the-network-and-who-starts-it)

### Is it safe for children?

zigame has no accounts, no ads, no shop and no chat between players, and nobody joins a game over the internet without its address. It sells nothing: what can cost money is what you connect, an agent's plan or key, and Tripo, which asks before each model unless you turn that off. The agent is another company's and sees what is written to it: Claude is for adults, ChatGPT from 13 years on with a parent's yes. With a younger child, you write to it. The editor works without an agent too: a child can place, colour and play by hand. [Read more](PRIVACY.md#what-reaches-the-network-and-who-starts-it)

### In a class: handing in, and what changed when

zigame asks for no account and costs nothing on any number of computers. Building by hand and playing needs no agent. An agent needs an account or a key of its maker; Codex works with a free ChatGPT account, from 13 years on with a parent's yes. A project is an ordinary folder: a student hands in that folder, or the finished game from `/publish`, as a program or as a page for the school's website. With git, a free program, `/history` shows every step with a picture and when it was made. [Read more](HISTORY.md#in-the-editor)

### Where your projects and files are

The first screen lists the projects you opened last; a click opens one again. A project is an ordinary folder: zigame/\<its name> in your home folder, unless you chose another place. Scenes, scripts, models and sounds are files in it; copy the folder to move the game to another computer. To delete a game, delete its folder. Videos are in its `.zigame/videos`, screenshots in `.zigame/screenshots`, finished builds in dist. [Read more](PROJECT_FORMAT.md#layout)

### Saving your work

There is nothing to press: the editor saves by itself a moment after each change, and when you close it. Every change is also a step you can go back to, with Undo or `/history`, as long as git, a free program, is on the computer. Ctrl+S saves the scene at once, if you like to. Saved games for your players are a part of the game: ask the agent for them. [Read more](EDITOR.md#closing-the-editor)

### Uninstall zigame, and what stays

On a Windows computer, delete the folder you unpacked, or remove zigame in Settings → Apps if you used the installer. On a Mac, drag it from Applications to the Trash. On Linux, delete the AppImage or the unpacked folder. Your projects stay, and so do zigame's own folders, with your settings, a Tripo key, what it downloaded and the saved games of games made with it. Delete them for a clean end: %APPDATA%\zigame and %LOCALAPPDATA%\zigame on Windows; the zigame folders in ~/.config, ~/.local and ~/Library on a Mac; those in ~/.config, ~/.local and ~/.cache on Linux. [Read more](PACKAGING.md#removing-zigame)

### Programming languages

Lua, a small language that is easy to read, for a game's own rules; much of a game needs no code at all. Parts that have to be fast can be in Zig, once its compiler is on this computer. There is no C#, C++, Python, JavaScript or GDScript, and no visual scripting like Blueprints: you say in words what should happen, or pick it from the ready-made parts. [Read more](SCRIPTING.md#attaching-a-script)

### Coming from Unity, Unreal or Godot

A project of another engine does not open here. Its models, pictures, sounds and fonts come over as files (GLB, FBX, OBJ, PNG, JPEG, WAV, OGG); scenes and code are made anew, and the agent can read your old scripts and write the same rules in Lua. The names differ: a GameObject, an Actor or a Node is an entity here, the Inspector is the drawer (press I), and a prefab is a prefab. [Read more](ASSETS.md#what-an-import-does)

### Something is wrong with zigame itself

No window, or a black picture: often the graphics driver is too old, so install the newest one (on Linux, one with Vulkan). No sound: a game is silent until it plays, and Settings → Audio has its volumes. Windows warns about the download, as it is not signed: choose More info, then Run anyway; a PC with Smart App Control on refuses it. A Mac calls it damaged: download it again. Worse after an update: Settings → Updates goes back, and no update touches a project. Ctrl+\` opens the log; started in a terminal, zigame writes it there. The rest goes to https://github.com/Lightning-Studio-Soft/zigame/issues. [Read more](PACKAGING.md#the-editors-downloads)

### Report a fault, or ask a person

A fault goes to https://github.com/Lightning-Studio-Soft/zigame/issues: what you did, what happened, what you expected, your system and zigame's version, and a recording (Ctrl+Shift+R) if it happens while a game plays. Questions and wishes go to https://github.com/Lightning-Studio-Soft/zigame/discussions.

### What is new in 1.1

New in 1.1: Bags, shops and long lists; Cutscenes with cameras, actors and sound; Conversations with choices, and quests; A game in several languages; Hundreds of copies from one object; Thousands of one model, each where you put it; Characters that fall, lie there and get up; Mountains and valleys from a height map; Bricks and stones that stand out; Check a model; Fur on an animal; Dirt, rust, moss, snow and puddles on things; and 26 more. A project made with 1.0 stays on 1.0 until you move it. Every change: https://github.com/Lightning-Studio-Soft/zigame/blob/main/CHANGELOG.md.

### Two people on one project

Not in one editor at the same time. A project is plain files kept by git, a free program, so two people work the way programmers do: each has a copy, and a place like GitHub joins their changes. On one computer, several agents can work on a game at once. [Read more](HISTORY.md#checkpoint-history)
