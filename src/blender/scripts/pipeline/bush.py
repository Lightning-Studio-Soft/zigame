# Stage: bush. A stylised bush (docs/ASSETS.md -> "Made to a bar"): a low
# cluster of soft leaf puffs fused into one cushion, lit on the crowns and
# darker beneath and at the ground, with berries (or flowers) dotted on its
# surface as their own small pieces. One smooth piece plus the berries,
# mapped, no rig.
#
# params:
#   name: string = "Bush" -- the object's name in the file
#   radius: number(>0) = 0.6 -- the half-width (m)
#   height: number(>0) -- the bush's height (m); default 1.15 times the radius
#   puffs: integer(0..200) = 6 -- leaf puffs in the cushion
#   seed: integer = 4 -- another seed, another bush
#   berries: integer(0..1000) = 7 -- berries on the surface (0 for a plain bush)
#   berry_size: number(>0) -- a berry's radius (m); default 8.5 % of the radius
#   palette: object{leaves, leaves_light, leaves_dark, berry} of colour = {"leaves": "#4f9e4a", "leaves_light": "#84cc62", "leaves_dark": "#2f6b40", "berry": "#e0455a"} -- colours
#       (#rrggbb) laid over these, region by region
#   triangle_budget: integer(0..) = 3000 -- the most triangles to keep; 0 keeps every one
#   voxel: number(>0) -- the remesh voxel size (m); default 1/28 of the radius
#
import math

import numpy as np
from mathutils import Vector

lib = zigame.lib
p = zigame.params

name = p.get("name", "Bush")
radius = float(p.get("radius", 0.6))
height = float(p.get("height", radius * 1.15))
puffs = int(p.get("puffs", 6))
seed = int(p.get("seed", 4))
berries = int(p.get("berries", 7))
berry_size = float(p.get("berry_size", radius * 0.085))
budget = int(p.get("triangle_budget", 3000))
voxel = float(p.get("voxel", radius / 28.0))
palette = lib.palette_of({"leaves": "#4f9e4a", "leaves_light": "#84cc62", "leaves_dark": "#2f6b40", "berry": "#e0455a"},
                         p.get("palette"))

lib.ensure_object_mode()
lib.clear_scene()
rng = np.random.RandomState(seed & 0x7FFFFFFF)

parts = [lib.Ellipsoid("core", (0.0, 0.0, height * 0.4), (radius * 0.56, radius * 0.52, height * 0.36))]
# Distinct puffs round the core and one on the crown: a cushion of lobes,
# never one lump.
for index in range(puffs):
    around = 2.0 * math.pi * index / max(puffs, 1) + rng.uniform(-0.35, 0.35)
    reach = radius * rng.uniform(0.56, 0.66)
    size = radius * rng.uniform(0.36, 0.45)
    spot = (math.cos(around) * reach, math.sin(around) * reach, height * rng.uniform(0.34, 0.5))
    parts.append(lib.Ellipsoid("puff%d" % index, spot, (size, size, size * 0.88)))
crown = radius * rng.uniform(0.4, 0.46)
parts.append(lib.Ellipsoid("crown", (rng.uniform(-0.1, 0.1) * radius, rng.uniform(-0.1, 0.1) * radius, height - crown * 0.95),
                           (crown, crown, crown * 0.9)))
# Flat on the ground: a plane cuts the cushion's underside.
ground = lib.Cut("base", (0.0, 0.0, height * 0.3), (radius * 0.85, radius * 0.8, height * 0.32), [((0.0, 0.0, -1.0), height * 0.3)], bevel=voxel * 2.0)
parts.append(ground)
parts = [lib.Noisy(part, radius * 0.012, radius * 0.4, 2, seed) for part in parts]
body, field = lib.fuse(name, parts, voxel, budget=lib.share_of(budget, 0.62), symmetric=False, blend=voxel * 2.0,
                       reach=radius * 0.03 + voxel * 3.0)
regions = lib.Regions(parts, surface=field)
rules = [
    {"color": "leaves_dark", "facing": (0.0, 0.0, -1.0), "min": 0.3, "wobble": radius * 0.015, "scale": radius * 0.3},
    {"color": "leaves_dark", "below": height * 0.12, "wobble": radius * 0.03, "scale": radius * 0.25},
    {"color": "leaves_light", "facing": (0.0, 0.0, 1.0), "min": 0.6, "wobble": radius * 0.02, "scale": radius * 0.3},
]
counts = lib.paint(body, regions, rules, palette, "leaves")
lib.write_colors(body)
body_vertices = len(body.data.vertices)

# Berries: small closed pieces sat on the surface where a ray from outside
# lands, on the upper two thirds, never two touching.
placed = []
pieces = []
tries = 0
while len(placed) < berries and tries < berries * 30:
    tries += 1
    around = rng.uniform(0.0, 2.0 * math.pi)
    up = rng.uniform(0.15, 0.85)
    direction = Vector((math.cos(around) * math.sqrt(1.0 - up * up), math.sin(around) * math.sqrt(1.0 - up * up), up))
    origin = Vector((0.0, 0.0, height * 0.45)) + direction * (radius + height) * 2.0
    location, normal = lib.surface_hit(body, origin, -direction)
    if location is None or location.z < height * 0.3:
        continue
    if any((location - other).length < berry_size * 3.0 for other in placed):
        continue
    placed.append(location)
    centre = location + normal * berry_size * 0.45
    pieces.append(lib.Ellipsoid("berry%d" % len(pieces), tuple(centre), (berry_size, berry_size, berry_size), segments=10, rings=6))
if pieces:
    berry = lib.material_for(name + "_berry", palette["berry"], roughness=0.4)
    lib.join_pieces(body, pieces, [berry] * len(pieces))
    body["zigame_parts"] = 1 + len(pieces)
lib.field_normals(body, field, vertices=range(body_vertices))
uvs = zigame.stage("uvs", {"object": body.name})
lib.static_prop(body)
zigame.result(lib.prop_result(body, zigame.job, {"regions": counts, "kind": "bush", "seed": seed, "berries": len(pieces)},
                              budget=budget))
