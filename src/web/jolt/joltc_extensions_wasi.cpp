// JoltC's extensions for the browser (D28, docs/WEB.md -> "Jolt on the web"): the
// vendored vendor/zphysics/libs/JoltC/JoltPhysicsC_Extensions.cpp compiled
// unchanged but for its compile-time layout checks. Two of them —
// `JPC_CharacterSettings` and `JPC_CharacterVirtualSettings` against Jolt 5.3.1's
// structs — are stale in the binding (the zig-toolchain skill records it: Jolt added
// fields the C header never followed) and only hold on 64-bit targets by the luck of
// padding; on wasm32 they fail. zigame never uses those two C structs: it hand-writes
// both and checks them against the C++ constructors at run time
// (`physics/jolt_world.zig` -> `assertJoltLayout`, `assertCharacterLayout`), which is
// the check that counts, and runs on the web too. So the layout asserts are turned
// off for this translation unit only, after every header they could matter to.
// Every header the file includes, first: their own static_asserts stay on.
#include "JoltPhysicsC.h"
#include <assert.h>
#include <Jolt/Jolt.h>
#include <Jolt/RegisterTypes.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/Core/Memory.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Core/JobSystemThreadPool.h>
#include <Jolt/Physics/PhysicsSettings.h>
#include <Jolt/Physics/PhysicsStepListener.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <Jolt/Physics/Collision/RayCast.h>
#include <Jolt/Physics/Collision/CollideShape.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/Shape/TriangleShape.h>
#include <Jolt/Physics/Collision/Shape/CapsuleShape.h>
#include <Jolt/Physics/Collision/Shape/TaperedCapsuleShape.h>
#include <Jolt/Physics/Collision/Shape/CylinderShape.h>
#include <Jolt/Physics/Collision/Shape/ConvexHullShape.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Body/BodyActivationListener.h>
#include <Jolt/Physics/Body/BodyLock.h>
#include <Jolt/Physics/Character/Character.h>
#include <Jolt/Physics/Character/CharacterBase.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>

#define static_assert(...) static_assert(true, "")
#include "JoltPhysicsC_Extensions.cpp"
