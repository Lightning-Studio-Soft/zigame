# Stage: rock. A stylised stone (docs/ASSETS.md -> "Made to a bar"): an
# ellipsoid sliced by planes into chunky facets with soft, rounded edges and a
# little noise on its faces -- the stone of a cel-shaded world, never an
# icosphere -- standing flat on the ground, its top a lighter colour (or moss)
# with an organic border. One smooth piece, mapped, no rig.
#
# params:
#   name: string = "Rock" -- the object's name in the file
#   size: number[3](>0) = [1.2, 1.0, 0.8] -- width, depth, height (m)
#   seed: integer = 1 -- another seed, another rock of the family
#   facets: integer(0..1000) = 16 -- how many planes cut the stone
#   bevel: number(0..) -- the edge rounding (m); default 1.6 % of the largest size
#   depth: number[2](>0) = [0.4, 0.66] -- cut depth, as a share of the reach (low, high)
#   noise: number = 0.003 -- noise on the faces, as a share of the largest size
#   moss: boolean -- true colours the top with moss instead of the lighter stone
#   palette: object{rock, top, moss} of colour = {"rock": "#8e93a4", "top": "#b7bccb", "moss": "#7cbf5a"} -- colours
#       (#rrggbb) laid over these, region by region
#   triangle_budget: integer(0..) = 1500 -- the most triangles to keep; 0 keeps every one
#   voxel: number(>0) -- the remesh voxel size (m); default 1/80 of the largest size
#
import bpy
from mathutils import Vector

lib = zigame.lib
p = zigame.params

name = p.get("name", "Rock")
size = [float(value) for value in p.get("size", [1.2, 1.0, 0.8])]
seed = int(p.get("seed", 1))
facets = int(p.get("facets", 16))
largest = max(size)
bevel = float(p.get("bevel", largest * 0.016))
noise = float(p.get("noise", 0.003)) * largest
budget = int(p.get("triangle_budget", 1500))
voxel = float(p.get("voxel", largest / 80.0))
palette = lib.palette_of({"rock": "#8e93a4", "top": "#b7bccb", "moss": "#7cbf5a"}, p.get("palette"))

lib.ensure_object_mode()
lib.clear_scene()

radii = (size[0] * 0.5, size[1] * 0.5, size[2] * 0.58)
centre = (0.0, 0.0, size[2] * 0.42)
planes = lib.stone_planes(radii, facets, seed, depth=tuple(p.get("depth", [0.4, 0.66])), floor=size[2] * 0.42)
stone = lib.Noisy(lib.Cut("stone", centre, radii, planes, bevel=bevel), noise, largest * 0.45, 3, seed)
body, field = lib.fuse(name, [stone], voxel, budget=lib.share_of(budget, 0.9), symmetric=False, blend=voxel * 2.0, reach=noise * 2.5 + voxel * 3.0)
regions = lib.Regions([stone], surface=field)
top = "moss" if p.get("moss") else "top"
rules = [{"color": top, "facing": (0.0, 0.0, 1.0), "min": 0.72 if top == "top" else 0.55,
          "above": size[2] * 0.35, "wobble": largest * 0.03, "scale": largest * 0.25}]
counts = lib.paint(body, regions, rules, palette, "rock")
lib.write_colors(body)
lib.field_normals(body, field)
uvs = zigame.stage("uvs", {"object": body.name})
lib.static_prop(body)
zigame.result(lib.prop_result(body, zigame.job, {"regions": counts, "kind": "rock", "seed": seed}, budget=budget))
