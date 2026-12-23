# Stage: island. A floating island chunk (docs/ASSETS.md -> "Made to a bar"):
# a pillowy grass top with a soft lip over a faceted cliff band, the rock
# beneath an inverted mountain -- a stack of chunky faceted pieces, the band
# tapering fast into the main spike with smaller spikes hanging off its sides,
# so the profile narrows quickly and then runs long (A Short Hike's or Mario's
# floating ground, never a cone under a disc nor a drum on teeth). The grass
# drips over the lip with an organic border, a dirt band under it, the rock
# darker towards the tips. One smooth piece, mapped, no rig; its origin is the
# middle of the grass top's rim, so a thing placed at the island's position
# stands on it.
#
# params:
#   name: string = "Island" -- the object's name in the file
#   radius: number(>0) = 2.0 -- the grass top's half-width (m)
#   depth: number(>0) = 0.85 -- the top's depth, as a share of the radius
#   height: number(>0) = 3.2 -- grass top to the lowest tip (m)
#   seed: integer = 3 -- another seed, another island
#   facets: integer(0..1000) = 14 -- facets of the cliff band
#   lobes: integer(0..100) = 3 -- spikes hanging off the main one
#   lip: number(0..) = 0.18 -- how far the grass drips over the lip (m)
#   hummocks: number = 0.03 -- the top's roll, as a share of the radius
#   noise: number = 0.004 -- surface noise, as a share of the radius
#   bevel: number(0..) -- the edge rounding (m); default 3.5 % of the radius
#   palette: object{grass, dirt, rock, rock_dark} of colour = {"grass": "#86c95b", "dirt": "#9a7457", "rock": "#b39b84", "rock_dark": "#7b6a72"} -- colours
#       (#rrggbb) laid over these, region by region
#   triangle_budget: integer(0..) = 4000 -- the most triangles to keep; 0 keeps every one
#   voxel: number(>0) -- the remesh voxel size (m); default 1/48 of the radius
#
import math

import numpy as np

lib = zigame.lib
p = zigame.params

name = p.get("name", "Island")
radius = float(p.get("radius", 2.0))
depth_share = float(p.get("depth", 0.85))
height = float(p.get("height", 3.2))
seed = int(p.get("seed", 3))
facets = int(p.get("facets", 14))
lobes = int(p.get("lobes", 3))
lip = float(p.get("lip", 0.18))
noise = float(p.get("noise", 0.004)) * radius
budget = int(p.get("triangle_budget", 4000))
voxel = float(p.get("voxel", radius / 48.0))
# A facet's soft edge is never under a voxel and a half: a thinner one shades
# as ripples along the edge.
bevel = max(float(p.get("bevel", radius * 0.035)), voxel * 1.5)
palette = lib.palette_of({"grass": "#86c95b", "dirt": "#9a7457", "rock": "#b39b84", "rock_dark": "#7b6a72"},
                         p.get("palette"))

lib.ensure_object_mode()
lib.clear_scene()
rng = np.random.RandomState(seed & 0x7FFFFFFF)
golden = math.pi * (3.0 - math.sqrt(5.0))


def reach_of(radii, normal):
    return math.sqrt((radii[0] * normal[0]) ** 2 + (radii[1] * normal[1]) ** 2 + (radii[2] * normal[2]) ** 2)


def unit(vector):
    length = math.sqrt(sum(value * value for value in vector))
    return tuple(value / length for value in vector)


def side_planes(radii, count, tilt, depth):
    """Planes round the Z axis: a cliff's facets, each leaning by `tilt`."""
    planes = []
    for index in range(count):
        around = 2.0 * math.pi * index / count + rng.uniform(-0.35, 0.35)
        normal = unit((math.cos(around), math.sin(around), rng.uniform(tilt[0], tilt[1])))
        planes.append((normal, reach_of(radii, normal) * rng.uniform(depth[0], depth[1])))
    return planes


def plane_through(centre, tip, direction, rim_radius, rim_height):
    """The plane through `tip` and the rim point `rim_radius` out along
    `direction` at `rim_height`: one face of the pyramid under the cliff."""
    drop = rim_height - tip[2]
    normal = unit((direction[0] * drop, direction[1] * drop, -rim_radius))
    offset = sum(normal[axis] * (tip[axis] - centre[axis]) for axis in range(3))
    return (normal, offset)


def pyramid(centre, tip, radii, count, rim_height, rim_share, tip_jitter, phase):
    """`count` faces leaning in from a rim to (near) one tip, each face its own
    tip a little off the others' so the point is a ridge, never a pin."""
    planes = []
    for index in range(count):
        around = phase + 2.0 * math.pi * index / count + rng.uniform(-0.3, 0.3)
        direction = (math.cos(around), math.sin(around))
        rim = math.hypot(radii[0] * direction[0], radii[1] * direction[1]) * rng.uniform(rim_share[0], rim_share[1])
        own_tip = (tip[0] + rng.uniform(-tip_jitter, tip_jitter), tip[1] + rng.uniform(-tip_jitter, tip_jitter),
                   tip[2] + rng.uniform(-0.5, 0.5) * tip_jitter)
        planes.append(plane_through(centre, own_tip, direction, rim, rim_height + rng.uniform(-0.06, 0.06) * height))
    return planes


ry = depth_share
outline = (radius, radius * ry)
parts = []
# The rock is a stack of faceted pieces, each near-upright columns or big flat
# faces leaning in to a tip: a wide cliff band that tapers fast, the main spike
# below it, and smaller spikes hanging off its sides -- an inverted mountain
# whose profile narrows quickly and then runs long, never a cone or a drum.
band_centre = (0.0, 0.0, -height * 0.2)
band_radii = (radius * 1.05, radius * ry * 1.05, height * 0.5)
cliff_planes = side_planes((radius, radius * ry, height * 0.3), facets, (-0.14, -0.02), (0.88, 0.97))
band_planes = [((0.0, 0.0, 1.0), height * 0.2)] + cliff_planes
band_tip = (0.0, 0.0, -height * 0.62)
band_planes += pyramid(band_centre, band_tip, outline, 9, -height * 0.22, (0.9, 0.99), radius * 0.15,
                       rng.uniform(0, math.pi))
# Two chunks broken off the band, so no two sides are alike.
for index in range(2):
    around = rng.uniform(0.0, 2.0 * math.pi)
    normal = unit((math.cos(around), math.sin(around), -rng.uniform(0.3, 0.55)))
    band_planes.append((normal, reach_of(band_radii, normal) * rng.uniform(0.6, 0.7)))
parts.append(lib.Cut("band", band_centre, band_radii, band_planes, bevel=bevel))
# The main spike.
tip = (rng.uniform(-0.08, 0.08) * radius, rng.uniform(-0.08, 0.08) * radius, -height)
spike_centre = (tip[0] * 0.5, tip[1] * 0.5, -height * 0.55)
spike_radii = (radius * 0.8, radius * ry * 0.8, height * 0.6)
spike_planes = [((0.0, 0.0, 1.0), height * 0.45)]
spike_planes += pyramid(spike_centre, tip, (radius * 0.6, radius * ry * 0.6),
                        7, -height * 0.25, (0.9, 1.0), radius * 0.08, rng.uniform(0, math.pi))
parts.append(lib.Cut("spike", spike_centre, spike_radii, spike_planes, bevel=bevel))
# Smaller spikes hanging off the sides, each its own tip.
around = rng.uniform(0.0, 2.0 * math.pi)
for index in range(lobes):
    if index:
        around += 2.0 * math.pi / lobes + rng.uniform(-0.6, 0.6)
    spot = (math.cos(around) * radius * 0.58, math.sin(around) * radius * ry * 0.58)
    lobe_tip = (spot[0] * 1.15, spot[1] * 1.15, -height * rng.uniform(0.6, 0.72))
    lobe_centre = (spot[0], spot[1], -height * 0.4)
    lobe_radii = (radius * 0.45, radius * 0.42, height * 0.45)
    lobe_planes = [((0.0, 0.0, 1.0), height * 0.28)]
    lobe_planes += pyramid(lobe_centre, lobe_tip, (radius * 0.3, radius * 0.27), 5, -height * 0.24, (0.85, 1.0),
                           radius * 0.04, rng.uniform(0, math.pi))
    parts.append(lib.Cut("lobe%d" % index, lobe_centre, lobe_radii, lobe_planes, bevel=bevel))
# The turf: a soft cushion following the cliff's columns a lip further out,
# its rounded edge the lip the grass rolls over.
turf_centre = (0.0, 0.0, -radius * 0.042)
turf_radii = (radius * 1.05, radius * ry * 1.05, radius * 0.114)
push = radius * 0.06
turf_planes = []
for normal, offset in cliff_planes:
    flat = unit((normal[0], normal[1], 0.0))
    world = offset + sum(normal[axis] * band_centre[axis] for axis in range(3))
    turf_planes.append((flat, world - sum(flat[axis] * turf_centre[axis] for axis in range(3)) + push))
turf = lib.Cut("turf", turf_centre, turf_radii, turf_planes, bevel=max(bevel * 2.5, voxel * 3.0))

parts = [lib.Noisy(part, noise, radius * 0.5, 3, seed) for part in parts]
# The grass rolls in gentle hummocks, never a table top.
parts.append(lib.Noisy(turf, float(p.get("hummocks", 0.03)) * radius, radius * 0.45, 2, seed + 7))
# The colour borders' cuts add about a tenth.
body, field = lib.fuse(name, parts, voxel, budget=lib.share_of(budget, 0.82), symmetric=False, blend=voxel * 2.0,
                       reach=noise * 2.5 + voxel * 3.0)
regions = lib.Regions(parts, surface=field)
rules = [
    {"color": "rock_dark", "below": -height * 0.6, "wobble": height * 0.07, "scale": radius * 0.22},
    {"color": "dirt", "above": -lip - radius * 0.084, "wobble": radius * 0.048, "scale": radius * 0.12},
    {"color": "grass", "above": -lip, "facing": (0.0, 0.0, 1.0), "min": -0.45, "wobble": lip * 0.7, "scale": radius * 0.16},
]
counts = lib.paint(body, regions, rules, palette, "rock")
lib.write_colors(body)
lib.field_normals(body, field)
uvs = zigame.stage("uvs", {"object": body.name})
lib.static_prop(body)
zigame.result(lib.prop_result(body, zigame.job, {"regions": counts, "kind": "island", "seed": seed,
                                                 "lobes": lobes, "top": 0.0}, budget=budget))
