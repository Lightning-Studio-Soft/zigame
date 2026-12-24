# What makes a finished game

A prototype shows that an idea works. This is the bar for a game you would give to someone else.
zigame's agent reads this page, and it is as useful for judging a game yourself.

## The bar

Compare screenshots and footage with released games of the same kind.

- **It looks made, not generated.** One art direction: style, palette and scale. Textured materials,
  a dressed environment with props and depth, light that sets a mood, animated characters, and
  effects where things happen.
- **It sounds made.** Music, and a sound for every action and impact.
- **It is a whole game.** A title screen, a goal that is clear in seconds, a full loop (start, play,
  win or lose, play again), and menus that work with a keyboard and a gamepad.
- **It feels good.** Controls that respond at once, a camera that frames the action, and feedback on
  every hit, pickup and failure.
- **It holds attention** for as long as it lasts. Three to five minutes is plenty for a first game.
- **Everyone can play it.** A player gives the keys and buttons they like, makes the words larger, turns the
  shake and the flashes down, reads what is said, and tells what matters apart without its colour. The pages
  for it are ready ([controls](CONTROLS.md)), and `zigame check` names what a game still lacks.
- **It runs.** 60 frames a second on the machine it is meant for (`zigame perf` names what is in the
  way), and a packaged build that starts on a computer that has never seen it.

## How to get there

1. **A first look.** Describe the game in a sentence or two and get something playable in minutes, from
   simple shapes. Decide whether the idea is fun.
2. **The look.** Agree on one picture of the main character and one of the world before building levels.
3. **Grey boxes.** Every level, playable from start to end, before any of it is dressed.
4. **Dress and light it.** Models, materials, props, sky and light.
5. **Sound and music.**
6. **Feel.** Camera, particles, shake, rumble, and the timing of every hit.
7. **The loop around it.** Title, pause, options, win, lose, credits.
8. **Play it.** Run the play tests, then play it yourself on a packaged build and fix what bothers you.

## Assets

Use whatever makes the game good, as long as its licence allows it. CC0 libraries such as Kenney,
Quaternius, KayKit and Poly Haven are a good start; zigame keeps the credits ([assets](ASSETS.md)).
The agent can also model in Blender and design sounds and music with the engine's own tools.

## Let the agent check its own work

Ask it to play the game and look at the result, not only to run `zigame check`. A test says whether
something works; only a picture says whether it looks right. `zigame screen . check` goes through
every menu in every window size and language, with a pad, and says what to write where one of them
is broken ([screens](UI.md)).
