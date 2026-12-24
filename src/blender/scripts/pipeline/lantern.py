# Stage: lantern. A paper lantern (docs/ASSETS.md -> "Made to a bar"): a
# ribbed, glowing paper body turned on a lathe, a lacquered cap and foot, a
# ring to hang it by -- or, "standing", a post and a foot to set it on the
# ground. Every part its own closed, smooth piece; exactly symmetric; mapped,
# no rig.
#
# params:
#   name: string = "Lantern" -- the object's name in the file
#   height: number(>0) = 0.6 -- the whole lantern (m)
#   radius: number(>0) -- the paper body's radius (m); default 37 % of the height
#   style: "hanging" | "standing" = "hanging" -- hung by a ring, or on a post and foot
#   ribs: integer(0..256) = 8 -- paper ribs (rounded up to even)
#   glow: number(0..) = 2.0 -- emission strength (0 for none)
#   post: number(0..) = 1.2 -- a standing lantern's post (m)
#   palette: object{paper, lacquer, metal} of colour = {"paper": "#ffcf7a", "lacquer": "#9b3a2e", "metal": "#3b3440"} -- colours
#       (#rrggbb) laid over these, region by region
#   triangle_budget: integer(0..) = 3000 -- the most triangles it should have
#
import math

import bpy
from mathutils import Vector

lib = zigame.lib
p = zigame.params

name = p.get("name", "Lantern")
height = float(p.get("height", 0.6))
radius = float(p.get("radius", height * 0.37))
style = p.get("style", "hanging")
ribs = int(p.get("ribs", 8))
ribs += ribs % 2  # an odd count would break the mirror
glow = float(p.get("glow", 2.0))
post = float(p.get("post", 1.2)) if style == "standing" else 0.0
budget = int(p.get("triangle_budget", 3000))
palette = lib.palette_of({"paper": "#ffcf7a", "lacquer": "#9b3a2e", "metal": "#3b3440"}, p.get("palette"))

class Ring:
    """A torus about the X axis (it stands in the YZ plane): `major` from its
    centre to the tube's, `minor` the tube's radius."""

    kind = "ring"

    def __init__(self, name, centre, major, minor, around=16, sides=8):
        self.name = name
        self.centre = Vector(centre)
        self.major = float(major)
        self.minor = float(minor)
        self.around = int(around)
        self.sides = int(sides)

    def build(self, bm):
        rings = []
        for step in range(self.around):
            angle = 2.0 * math.pi * step / self.around
            spoke = Vector((0.0, math.cos(angle), math.sin(angle)))
            ring = []
            for side in range(self.sides):
                turn = 2.0 * math.pi * side / self.sides
                offset = spoke * (self.major + math.cos(turn) * self.minor) + Vector((math.sin(turn) * self.minor, 0.0, 0.0))
                ring.append(bm.verts.new(self.centre + offset))
            rings.append(ring)
        for step in range(self.around):
            first, second = rings[step], rings[(step + 1) % self.around]
            for side in range(self.sides):
                after = (side + 1) % self.sides
                bm.faces.new((first[side], first[after], second[after], second[side]))


lib.ensure_object_mode()
lib.clear_scene()
mesh = bpy.data.meshes.new(name + "Mesh")
body = bpy.data.objects.new(name, mesh)
bpy.context.scene.collection.objects.link(body)

floor = post
paper_bottom = floor + height * 0.12
paper_top = floor + height * 0.86
middle = (paper_bottom + paper_top) * 0.5
half = (paper_top - paper_bottom) * 0.5
profile = []
for step in range(13):
    angle = -math.pi * 0.5 + math.pi * step / 12.0
    profile.append((max(math.cos(angle), 0.0) * radius * 0.78 + radius * 0.22, middle + math.sin(angle) * half))
# The paper: open ends closed by the lathe on the axis.
paper = lib.Lathe("paper", [(0.0, paper_bottom)] + profile + [(0.0, paper_top)], sides=32, ribs=(ribs, 0.045))
cap = lib.Lathe("cap", [(0.0, paper_top - height * 0.02), (radius * 0.34, paper_top - height * 0.02), (radius * 0.38, paper_top + height * 0.03),
                        (radius * 0.26, paper_top + height * 0.08), (0.0, paper_top + height * 0.09)], sides=24)
foot = lib.Lathe("foot", [(0.0, paper_bottom - height * 0.1), (radius * 0.3, paper_bottom - height * 0.1),
                          (radius * 0.4, paper_bottom - height * 0.04), (radius * 0.34, paper_bottom + height * 0.02),
                          (0.0, paper_bottom + height * 0.02)], sides=24)
tassel = lib.Lathe("tassel", [(0.0, paper_bottom - height * 0.28), (radius * 0.07, paper_bottom - height * 0.26),
                              (radius * 0.1, paper_bottom - height * 0.14), (radius * 0.05, paper_bottom - height * 0.09),
                              (0.0, paper_bottom - height * 0.09)], sides=12)
paper_material = lib.material_for(name + "_paper", palette["paper"], palette["paper"] if glow > 0.0 else None, glow, roughness=0.9)
lacquer = lib.material_for(name + "_lacquer", palette["lacquer"], roughness=0.35)
metal = lib.material_for(name + "_metal", palette["metal"], roughness=0.5, metallic=0.6)
pieces = [paper, cap, foot]
materials = [paper_material, lacquer, lacquer]
if style == "standing":
    pieces.append(lib.Lathe("post", [(0.0, 0.0), (radius * 0.55, 0.0), (radius * 0.55, height * 0.05), (radius * 0.18, height * 0.1),
                                     (radius * 0.12, paper_bottom - height * 0.09), (0.0, paper_bottom - height * 0.09)], sides=16))
    materials.append(metal)
else:
    pieces.append(tassel)
    materials.append(lacquer)
    # The ring it hangs by: a torus standing on the cap, in the mirror plane.
    pieces.append(Ring("ring", (0.0, 0.0, paper_top + height * 0.09 + radius * 0.15), radius * 0.15, radius * 0.035))
    materials.append(metal)
lib.flat_pieces(body, pieces, materials, smooth=True)
body["zigame_parts"] = len(pieces)
lib.write_colors(body)
uvs = zigame.stage("uvs", {"object": body.name})
lib.static_prop(body, symmetric=True)
zigame.result(lib.prop_result(body, zigame.job, {"kind": "lantern", "style": style, "pieces": [piece.name for piece in pieces],
                                                 "glow": glow}, budget=budget))
