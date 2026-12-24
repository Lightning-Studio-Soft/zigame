# Stage: crystal. A cluster of glowing gems (docs/ASSETS.md -> "Made to a
# bar"): faceted prisms with pointed tips -- flat-shaded on purpose, a gem's
# facets ARE its look -- fanning up out of a small chunky rock, one tall in
# the middle and smaller ones leaning out round it, each its own closed
# piece in an emissive colour. Mapped, no rig.
#
# params:
#   name: string = "Crystal" -- the object's name in the file
#   height: number(>0) = 1.0 -- the tallest gem (m)
#   count: integer(0..200) = 5 -- how many gems
#   seed: integer = 6 -- another seed, another cluster
#   sides: integer(3..128) = 6 -- facets round each gem
#   spread: number(0..180) = 32 -- how far the outer gems lean out (degrees)
#   glow: number(0..) = 1.2 -- emission strength (0 for none)
#   palette: object{crystal, rock, rock_top} of colour = {"crystal": "#7fe3ff", "rock": "#6d6a80", "rock_top": "#8d8aa3"} -- colours
#       (#rrggbb) laid over these, region by region
#   triangle_budget: integer(0..) = 2000 -- the most triangles to keep; 0 keeps every one
#
import math

import numpy as np
from mathutils import Matrix, Vector

lib = zigame.lib
p = zigame.params

name = p.get("name", "Crystal")
height = float(p.get("height", 1.0))
count = max(int(p.get("count", 5)), 1)
seed = int(p.get("seed", 6))
sides = int(p.get("sides", 6))
spread = math.radians(float(p.get("spread", 32.0)))
glow = float(p.get("glow", 1.2))
budget = int(p.get("triangle_budget", 2000))
palette = lib.palette_of({"crystal": "#7fe3ff", "rock": "#6d6a80", "rock_top": "#8d8aa3"}, p.get("palette"))

lib.ensure_object_mode()
lib.clear_scene()
rng = np.random.RandomState(seed & 0x7FFFFFFF)

# The rock the gems grow from.
base_size = (height * 0.62, height * 0.55, height * 0.26)
largest = max(base_size)
voxel = largest / 40.0
radii = (base_size[0] * 0.5, base_size[1] * 0.5, base_size[2] * 0.62)
centre = (0.0, 0.0, base_size[2] * 0.38)
planes = lib.stone_planes(radii, 12, seed, depth=(0.45, 0.7), floor=base_size[2] * 0.38)
stone = lib.Cut("rock", centre, radii, planes, bevel=max(largest * 0.02, voxel * 1.5))
body, field = lib.fuse(name, [stone], voxel, budget=lib.share_of(budget, 0.3), symmetric=False, blend=voxel * 2.0)
regions = lib.Regions([stone], surface=field)
counts = lib.paint(body, regions, [{"color": "rock_top", "facing": (0.0, 0.0, 1.0), "min": 0.7}], palette, "rock")
rock_vertices = len(body.data.vertices)

# The gems: the first upright and tallest, the rest leaning out round it.
pieces = []
root = Vector((0.0, 0.0, base_size[2] * 0.35))
golden = math.pi * (3.0 - math.sqrt(5.0))
for index in range(count):
    if index == 0:
        axis = Vector((rng.uniform(-0.08, 0.08), rng.uniform(-0.08, 0.08), 1.0)).normalized()
        length = height * 0.72
        thickness = height * 0.13
        start = root.copy()
    else:
        around = golden * index * 1.7 + rng.uniform(-0.4, 0.4)
        lean = spread * rng.uniform(0.7, 1.3)
        axis = Vector((math.cos(around) * math.sin(lean), math.sin(around) * math.sin(lean), math.cos(lean)))
        length = height * rng.uniform(0.28, 0.5)
        thickness = height * rng.uniform(0.06, 0.1)
        start = root + Vector((math.cos(around), math.sin(around), 0.0)) * height * rng.uniform(0.06, 0.14)
    pieces.append(lib.Prism("gem%d" % index, tuple(start), tuple(axis), length, thickness, thickness * 1.6,
                            sides=sides, twist=rng.uniform(0.0, math.pi)))
emission = palette["crystal"] if glow > 0.0 else None
gem = lib.material_for(name + "_crystal", palette["crystal"], emission, glow, roughness=0.15)
lib.flat_pieces(body, pieces, [gem] * len(pieces))
body["zigame_parts"] = 1 + len(pieces)
counts["crystal"] = len(pieces)
lib.write_colors(body)
lib.field_normals(body, field, vertices=range(rock_vertices))
uvs = zigame.stage("uvs", {"object": body.name})
lib.static_prop(body)
zigame.result(lib.prop_result(body, zigame.job, {"regions": counts, "kind": "crystal", "seed": seed, "gems": len(pieces),
                                                 "glow": glow}, budget=budget))
