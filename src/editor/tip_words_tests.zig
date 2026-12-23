//! Who asks the agent for a 3D model, and who only speaks of one. The offer that
//! hangs on it comes once in a person's life with zigame, so both lists count.
const std = @import("std");
const asksForModel = @import("tip_words.zig").asksForModel;

fn expectAll(wanted: bool, sentences: []const []const u8) !void {
    var wrong: usize = 0;
    for (sentences) |sentence| {
        if (asksForModel(sentence) == wanted) continue;
        std.debug.print("read as {s}: \"{s}\"\n", .{ if (wanted) "no question for a model" else "a question for one", sentence });
        wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "tip_words: whoever asks for a model, a character, a statue or something in 3D" {
    try expectAll(true, &.{
        "make me a 3D model of a fox",
        "I need a character for my game",
        "put a statue in the middle of the square",
        "can you make a dragon in 3D?",
        "Create a new enemy character that throws stones.",
        "add a low-poly model of a castle on the hill",
        "I'd like a statue of a lion at the gate",
        "the square needs some statues along the road",
        "new character: a fox with a red scarf",
        "3D model of a rocket, please",
        "sculpt a bust of the old king",
        "model a chair for the kitchen",
        "add a lamp, a bench and a statue",
        "make a row of statues",
        "make the camera slower.\nThen make a figurine for the shelf",
        "how do I make a 3D model?",
        "I want my logo in 3D",
        "I want a 3D dragon at the end of the cave",
        "turn this drawing into a 3D character",
    });
}

test "tip_words: whoever has a picture and wants what is on it as a model" {
    try expectAll(true, &.{
        "@assets/fox.png make a 3D model of it",
        "Turn /home/me/Hero.JPG into a MODEL",
        "a statue of this: ref/king.webp",
        "make hero.png 3D",
        "use @ref/knight.jpg as a character",
        "model this for me: ref/chair.png",
        "@ref/house.png in 3D please",
        "make a 3D version of @ref/hero.jpeg",
        "I want a statue @ref/king.png",
        "make this into a figurine: ref/cat.png",
        "make this 3D: dog.jpg",
        "here is my dog dog.jpg, I want it in my game as a model",
    });
}

test "tip_words: whoever speaks of one that is there, or of something else" {
    try expectAll(false, &.{
        "",
        "make the character jump higher",
        "the table model is too dark",
        "figure out why the jump feels slow",
        "configure the gamepad",
        "change the model to Opus",
        "I need a cheaper model for this",
        "add a character select screen",
        "add a character controller",
        "add a data model for the inventory",
        "add a nav mesh",
        "make a racing game in 3D",
        "make a 3D racing game",
        "make a 3D platformer with coins",
        "make the buttons look more 3D",
        "make the light flicker when a character walks by",
        "add a door that opens for a character",
        "a character falls through the floor",
        "why did it make a statue of the king?",
        "don't add a character yet",
        "put a hat on a character",
        "how do I make a character move left and right",
        "make the statue a bit taller",
        "turn the statue to the left",
        "delete a statue",
    });
}

test "tip_words: whoever shows a picture for another reason" {
    try expectAll(false, &.{
        "look at screenshots/bug.png and figure out why the door is blue",
        "put @textures/wood.png on the table model",
        "use assets/logo.png as the title",
        "use logo.png as the icon of my 3D game",
        "the 3D view is black, see shot.png",
        "make the sky look like @ref/sky.jpg",
        "add @ui/heart.png next to the character",
        "the character in walk.png looks wrong",
        "make a new level like @ref/level.png",
        "why is fox.png blurry?",
    });
}

test "tip_words: whoever has a model, or wants a flat one, is not sent to a paid service" {
    try expectAll(false, &.{
        "import a model of a car",
        "add a character from the nature kit",
        "put a model from Sketchfab in the scene",
        "add a statue, it is in assets/statue.glb",
        "make a statue in Blender",
        "I downloaded a character, add it to the game",
        "make a 2D character",
        "make a character sprite from hero.png",
        "make a pixel art statue",
        "use my own 3D model",
    });
}
