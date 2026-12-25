# zphysics — vendored fork

Upstream: [zig-gamedev/zphysics](https://github.com/zig-gamedev/zphysics) at
**`9797d7b`** ("Merge pull request #24 from krist7599555/patch-1"), which bundles
**Jolt Physics 5.3.1** plus the `JoltC` C wrapper. MIT, `LICENSE` kept as shipped.

Vendored as a `.path` dependency (like `vendor/zmath`) rather than pinned by URL,
because upstream targets **Zig 0.15** and does not build on the pin in `.zigversion`
(`0.17.0-dev.1963`). The port below is ours to carry until upstream moves.

Everything under `libs/Jolt/` is stock Jolt 5.3.1 but for **one hook in one file**
(row 25, every line of it marked `zigame:`). Do not edit anything else there; a Jolt
bump is a re-import and that one patch again.

## The port: 8 Zig-master edits

| # | File:line | Edit | Why |
| --- | --- | --- | --- |
| 1 | `build.zig:14` (new `makeCModule`), `:88`, `:303` | `translate-c` step producing a `c` module, imported by name | `@cImport` was removed in 0.17; C deps now come from a package's own `addTranslateC` |
| 2 | `src/zphysics.zig:5` | `const c = @cImport({…})` → `const c = @import("c")` | same removal, consumer side |
| 3 | `build.zig:47` | `optimize == .Debug` → `.debug` | `std.builtin.OptimizeMode` → `Optimize`; the old names are deprecated *decls*, so they do not work as enum literals |
| 4 | `build.zig:78` | `std.meta.fields(T)` → `@typeInfo(T).@"struct"` + `field_names`/`field_types` | `std.builtin.Type` reshaped into parallel arrays |
| 5 | `src/zphysics.zig:126` | `vtable_info.@"struct".fields` → zip of `field_names`/`field_types`/`field_attrs` | same reshape, in `initInterface` |
| 6 | `src/zphysics.zig:145` | `fn_info.calling_convention` → `fn_info.attrs.@"callconv"` | same reshape, `Fn` type info |
| 7 | `src/zphysics.zig` (`BlockHeader`, `allocBlock` and the `zphysicsAlloc`/`Realloc`/`AlignedAlloc`/`Free` hooks) | the hooks' table of block sizes and its `std.Thread.Mutex` → a 16-byte header in front of every block, no table and no lock | `std.Thread.Mutex` is gone on master and no `std.Io` is in scope on Jolt's C side; a spin lock in its place cost threads that make shapes side by side (streamed ground) 30% of their time waiting for each other. The allocator given to `init` must serve several threads by itself |
| 8 | `src/zphysics.zig:3825` | `refAllDeclsRecursive` → `refAllDecls` | recursive reference walking now reaches decls that do not compile standalone |

## The port: 2 correctness fixes

| # | File:line | Fix |
| --- | --- | --- |
| 9 | `src/zphysics.zig:3863` | The `BodyCreationSettings` test allocated a **`c.JPC_BodyCreationSettings`** and let the C side write into it. translate-c drops `alignas`, so the translated twin is smaller than the real C struct and `JPC_BodyCreationSettings_SetDefault` wrote past the end of the stack slot (stack-smash). Now the buffer is the hand-written Zig `BodyCreationSettings` and the C pointer is a `@ptrCast` of it. |
| 10 | `src/zphysics.zig:1611`, `:2329` | Added `@alignCast` when turning a translated pointer back into a Zig type (`BodyInterface.createBody`, `Body.getMotionProperties`). The translated types are under-aligned for the same reason, so the cast is now explicit instead of relying on the old pointer rules. |

Two upstream C bugs also had to be fixed to build the bundled test:
`JPC_IDToShapeMap_Destroy` / `JPC_IDToMaterialMap_Destroy` were declared and defined
taking a `JPC_ShapeToIDMap*` (`libs/JoltC/JoltPhysicsC.h:1892`,
`libs/JoltC/JoltPhysicsC.cpp:2120` and `:2143`), and `JoltPhysicsC_Tests.c:1132` called
the *other* map's destructor.

## The port: 1 additive API

| # | File:line | Addition | Why |
| --- | --- | --- | --- |
| 11 | `src/zphysics.zig:1300` (`memAllocator`) | reads back the allocator `init` installed for Jolt's process-wide allocation hooks (null before `init`) | the hooks are read on **every** Jolt allocation for as long as any physics system lives, so the allocator behind them has to be process-lifetime. Nothing upstream can see it: `state` is a private `var` and the only accessor, `preReload`, *takes the state away*. `src/physics/jolt_world.zig` asserts the invariant on every `globalAcquire` (`globalHeapIs`) and `src/physics/physics_tests.zig` pins it with a two-world use-after-free test. |

Purely additive — no existing declaration changed, so a re-import only needs the
function pasted back in.

## The port: 2 edits for the web build (2026-09-25)

| # | File:line | Edit | Why |
| --- | --- | --- | --- |
| 12 | `build.zig:120` (`c_flags`) | `-ffp-contract=off` | Jolt's own CMake passes it with `CROSS_PLATFORM_DETERMINISTIC`; this build did not, so clang fused `a * b + c` on any CPU with FMA (the native build targets the host's). The same scene then stepped to different floats than the browser build, which has no FMA: the top-down template's digests parted at frame 151 of 601 (`tools/web/digest_check.mjs`). With the flag they agree on all 601, and every native test still passes |
| 13 | `src/zphysics.zig:3820` (`zphysicsFree`) | `[0..info.size]` → `[0..@intCast(info.size)]` | the size is a `u48`; a slice length is a `usize`, 32 bits on wasm32 ("unsigned 32-bit int cannot represent all possible unsigned 48-bit values") |

The rest of what `wasm32-wasi` needs is not a patch here: zigame's `build.zig` →
`webJolt` compiles `libs/` itself for the browser, with a thread shim force-included
(`src/web/jolt/wasi_threads.h`: Zig's libc++ for WASI has no `std::mutex`,
`std::thread`, …), `JoltPhysicsC.cpp` built through a wrapper that makes
`JobSystemThreadPool` Jolt's `JobSystemSingleThreaded`, and the extensions through one
without their compile-time layout asserts (two are stale for 5.3.1 and fail at 32-bit
pointers; zigame's run-time checks cover those structs). docs/WEB.md → "Jolt on the web".

## The port: zigame's C glue (2026-09-26, Phase 17)

| # | File | Addition | Why |
| --- | --- | --- | --- |
| 14 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` (new), `build.zig:137` (listed after the extensions) | `JPC_ZG_*`: joints (fixed, point, hinge, slider, distance, swing-twist — create, destroy, motor, enable, current value, position impulse), buoyancy (`Body::GetSubmergedVolume` + `ApplyBuoyancyImpulse`'s formula, its drag clamped against the velocity relative to the water instead of the body's own — Jolt's clamp leaves a body at rest in a current where it is) and a four-wheeled `VehicleConstraint` with a `WheeledVehicleController` (create, destroy, driver input, wheel transforms, wheels in contact, rpm, gear), plus `JPC_ZG_LayoutSizes` | JoltC v0.0.6 exposes one constraint and no vehicle or buoyancy; Jolt 5.3.1 has all of them already compiled into `joltc`. Every struct in the file is a flat run of `float`/`uint32_t` (no `alignas`, nothing pointer-sized), declared by hand on the Zig side (`src/physics/jolt_glue.zig`) — no translate-c — and `JPC_ZG_LayoutSizes` lets `JoltWorld.create` compare the C sizes with Zig's |
| 15 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` (Phase 26, 2026-09-29) | `JPC_ZG_System_SaveState` / `RestoreState` and `JPC_ZG_Character_SaveState` / `RestoreState` over a `StateRecorderImpl` (the whole system, `EStateRecorderState::All`; a `CharacterVirtual` is not part of the system's state); `JPC_ZG_Joint_DriveToPose` / `ReleasePose` (a hinge's or swing-twist's position motor with a torque limit, `SetTargetOrientationBS` for the cone); `JPC_ZG_Joint_SetDistance` (a distance constraint's range in place); two `uint32_t` solver-iteration overrides added to `JPC_ZG_JointDesc` (now 116 bytes, checked by `JPC_ZG_LayoutSizes`) | rollback and state sync (docs/PHYSICS.md → "Saving and restoring the simulation"), active ragdolls, a winch that must not rebuild its joint every frame, and a rope's chain that needs more iterations than the system's default |
| 16 | `src/zphysics.zig` `Body.getMotionProperties` | an `@alignCast` the mut twin already had | the translated `JPC_MotionProperties` is 8-aligned and the hand-written struct 16-aligned; nothing had called the const version before the impact estimate did, and this pin refuses the cast |
| 17 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` (2026-12-13) | `JPC_ZG_Character_SetShape` over `CharacterVirtual::SetShape`, with the two filters its own step uses: a `CharacterBody` that crouches | JoltC has no way to change a character's shape; the swap is refused when it would be inside something |
| 18 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` (2026-12-13) | `JPC_ZG_VehicleDesc` grew to eight wheels and eight axles with a `layout`: `MotorcycleController` and `TrackedVehicleController` beside the wheeled one, a differential per driven axle, `JPC_ZG_Vehicle_SetTrackInput`. The motorcycle's lean spring is set from the body's own roll inertia every step (`zgTuneLean`) | Jolt's lean spring is an absolute torque tuned for its sample's bike, and its default damping overshoots in the solver's iterations at 60 steps a second on a lighter one |
| 19 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` (2026-12-13) | `JPC_ZG_Character_SetTuning` (slope limit and mass of a live character), `JPC_ZG_AllowMeshPairs` (mesh against mesh collides with nothing instead of reaching Jolt's "Unsupported shape pair" assertion), and a Debug build prints the Jolt assertion that failed before it stops | a character's `max_slope_deg` and `mass` were read only when it was built; a dynamic `mesh` body touching another mesh stopped a Debug build, with no word of why |
| 20 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | `JPC_ZG_HeightField_Create`: a `HeightFieldShape` from 16-bit samples, filling Jolt's settings from them directly, left open in the squares a volume is set into; `JPC_ZG_Shape_SizeBytes` over `Shape::GetStats` | the largest height map is 105 million floats as Jolt's settings; made from floats of the caller's it would be held twice. The size is what the large-landscape test reports (`src/physics/jolt_height_field.zig`) |
| 21 | `src/zphysics.zig` (`MemoryBlock`, `memory_block`, and a few lines at the head of `zphysicsAlloc`, `Realloc`, `AlignedAlloc` and `Free`) | while a thread has set `memory_block`, what Jolt allocates on it stands in that block and is given back to it; unset, the four hooks do what they did | a physics world a rollback match can put back: the whole of it is one block, copied and copied back (`src/util/state_block.zig`; docs/PHYSICS.md → "Going back a few ticks"). It works because Jolt runs with no worker threads here: a job on another thread would allocate outside the block |
| 22 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | `JPC_ZG_Shape_SetRefCount`, `JPC_ZG_DefaultMaterial_SetRefCount`; `ZgCharacterListener` allocates through Jolt (`JPH_OVERRIDE_NEW_DELETE`) | a shape read from a file and the one default material stand outside that block, and the bodies and characters that count themselves on them come back without counting: the number is put right by hand (`src/physics/jolt_hold.zig`). The listener is part of a character, so it has to stand where the character does |
| 23 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | `JPC_ZG_Body_Unmake`: destroys a body and turns its slot's sequence number back by one (255 IDs out of the slot and back, `AssignBodyID` / `UnassignBodyID`) | a `break_now` that is taken back (`ops/lua_take_back.zig`) must leave the next body the ID it would have had, for the solver sorts by ID; Jolt keeps the count private |
| 24 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | `JPC_ZG_GroundMesh_Create`: a `MeshShape` from 32-bit indices with a number of ours kept for every triangle, and `JPC_ZG_GroundMesh_Init`, which gives row 25's hook the function that reads them (`groundKeepsHit`) | a chunk of streamed ground has to say which of its edges go on in the next chunk (`src/physics/ground_border.zig`); JoltC's mesh settings have no user data |
| 25 | `libs/Jolt/Physics/Collision/InternalEdgeRemovingCollector.h` | a static function pointer `sKeepsHit`, asked about a hit on an edge or a corner no other face of the same body makes an internal one; null, the default, keeps every such hit, as Jolt does. The class remembers the second body's shape for it | enhanced internal edge removal sees one body at a time, so the border between two bodies that are one surface sent up whatever rolled or walked across it, and nothing outside this class is told of the hit before it becomes a contact |
| 26 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | what grows (`src/physics/growth.zig`): `JPC_ZG_Growth_Create`, a `StaticCompoundShape` of the shared forms, each scaled and marked with its own width in its user data; `JPC_ZG_System_MovingBoxes`, the box every dynamic body is in over a step; `JPC_ZG_System_WakeInBox` over `BodyInterface::ActivateBodiesInAABox` | a square of growth is hundreds of placed shapes, one call each through JoltC; a list of every moving body, asleep ones too, is not in it; and Jolt wakes nothing when a static body goes |
| 27 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | ground that stands only under what moves (`src/physics/ground_question.zig`): `JPC_ZG_System_Movers`, every dynamic body that is awake with the box it may be in over a step, its spin included, what it is like before it, and whether it would sleep if what it touches let it (100 bytes each, `JPC_ZG_MoverSize`); `JPC_ZG_Body_Hold` and `JPC_ZG_Body_PutBack`, a body that stays as it is through a step, and one that is after it what it was before (one that was at rest goes on being so); `JPC_ZG_Body_Note`, where one body is, for what wakes within a step (without its speeds: Jolt lets nobody read them where a joint wakes what it ties); `JPC_ZG_Shape_CastRay`, `CastRayAll`, `CastSphere` and `Touches`, the engine's own queries asked of one shape where a body of it would be (`TransformedShape`), a ray also only of the leaves at least so wide; `out_left` of `JPC_ZG_Query_SphereCast`, how near its hit is by Jolt's own order | JoltC asks the bodies of a system, never a shape somewhere, and has no list of what moves. A ball that begins inside something has its nearest hit at less than nothing of the way, which the share of the way does not tell |
| 28 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | `JPC_ZG_Pull_*`: a `SixDOFConstraint` that ties one body to nothing and pulls it to a place and a turn in the world; `JPC_ZG_Limb_*` (create, friction, range, a motor given by its stiffness): a `SwingTwistConstraint` whose two frames are given apart, so a range that is not the same both ways is one cone and a joint made in any pose starts without an error, and whose motor's goal may lie past the limits (Jolt cuts it off there); `JPC_ZG_PartGroup_*` over a `GroupFilterTable` whose pairs can be told to collide again; `JPC_ZG_Shape_Cast`: a ray or a sphere against one shape that has no body | a body made from a skeleton (`src/physics/jolt_skeletons.zig`) and rays that meet a character's parts while its clips play (`jolt_part_queries.zig`) |
| 29 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | `JPC_ZG_System_IdleRoom`: what nothing stands in of the two tables of `ContactConstraintManager` (the entries past the write offset, the buckets past the ones in use), read from Jolt's private members, which `-fno-access-control` allows | a world that goes back is copied every tick, and those tables are 8 MB made for the most contacts there may be; a Jolt that fills them another way has to change this function with it (`rewind_tests.zig` writes rubbish over them) |
| 30 | `libs/JoltC/JoltPhysicsC_Zigame.cpp` | `JPC_ZG_PartGroup_Create` takes a `JPC_ZG_Crowd` and makes a filter of our own around Jolt's `GroupFilterTable`, which counts the pairs of parts of two different bodies a step still looks at; `JPC_ZG_System_ContactCount`: the contacts of the step that runs, for the listener | Jolt leaves out whatever comes when its room for contacts is used up, the ground under somebody as soon as another one's elbow; so the parts of two people, and two bodies that move, stop short of the end of it (`JoltWorld.ground_contacts`, `max_crowd_pairs`; `ragdoll_crowd_tests.zig`) |

Additive: no upstream file changed except the one line in `build.zig`'s source list and
row 25's, so a re-import keeps the file, re-adds the line and applies that patch again.
The web build compiles the same file unchanged (zigame's `build.zig` →
`web_jolt_sources`). Two rules the file keeps: a constraint's body 1 is the joint's target
(or `Body::sFixedToWorld`) and body 2 the entity, so Jolt's relative angle/position is the
entity's; and destroying a joint wakes both bodies (a sleeping pendulum must fall when its
joint goes).

## The 103 neutralised layout asserts

`src/zphysics.zig` carried 103 `comptime` asserts of the form
`assert(@sizeOf(Zig) == @sizeOf(c.JPC_…))` / `@offsetOf(...) == @offsetOf(...)`.
**Every one of them now fails**, and they are right to: **translate-c silently drops
`_Alignas`/`alignas` on struct fields**, so the translated `c.JPC_*` twin of any
over-aligned struct has the wrong size and offsets (`JPC_MassProperties`: C++ 80/16,
translated 72/8). The asserts compare a correct hand-written Zig struct against a
broken translated one, so they are the canary, not the contract.

They are replaced by `// PORT: layout assert disabled (translate-c drops _Alignas)`
and by a **runtime check at init** in the consumer — `src/physics/jolt_world.zig`
`assertJoltLayout()` — which asks the C side for the real sizes through
`JPC_BodyCreationSettings_SetDefault` on an over-sized, poisoned buffer and compares
against `@sizeOf` of our Zig struct. That is the check D12 asks for: a Jolt bump that
changes a layout fails loudly at `PhysicsWorld.init` instead of corrupting memory.

**Rule for anyone touching this package:** never let translate-c own the layout of a
struct that crosses the ABI. Hand-write it in Zig with the right `align(…)` and use
the translated type only as a *pointer*.

## Re-importing a newer zphysics

1. Clone upstream at the new tag next to the repo, copy `build.zig`, `build.zig.zon`,
   `libs/`, `src/`, `LICENSE`, `README.md` over this directory (keep this file).
2. Re-apply the tables above; most edits are mechanical, and `memAllocator` is a
   straight paste after `deinit`.
3. Delete the layout asserts again (they cannot pass while translate-c drops `alignas`).
4. `tools/zig build test` — `assertJoltLayout` fails first if a struct moved.

⚠ **Never run `zig fmt` on this file.** It is not in the repo's format gate
(`build.zig src/ game/`) and it does not survive one: on the pinned master `zig fmt`
rewrites every `@intFromEnum`/`@enumFromInt` to `@backingInt`/`@fromBackingInt(@intCast(…))`,
which turned a 12-line addition into 30 unrelated hunks. Edit it by hand and keep the
diff to what the table says.
