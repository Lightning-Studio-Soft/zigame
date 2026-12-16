# Stage: the whole character. Every stage in order with one parameter set —
# base mesh, retopology, UVs, colour-ID materials, the rig, the idle and walk
# clips — answering each stage's numbers. Export is its own call
# (`blender_export`, or the `export` stage), so the checks can run first.
#
# params: from base_mesh, retopo, uvs, materials, rig, poses
stages = ["base_mesh", "retopo", "uvs", "materials", "rig", "poses"]
answers = {}
for name in stages:
    answers[name] = zigame.stage(name)
ok = all(isinstance(answer, dict) and answer.get("ok", False) for answer in answers.values())
zigame.result({"ok": ok, "stages": stages, "results": answers})
