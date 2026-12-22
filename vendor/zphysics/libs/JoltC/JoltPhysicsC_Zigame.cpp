// zigame's additions to the JoltC wrapper (vendor/zphysics/PORTING.md, "The port:
// zigame's C glue"). JoltC v0.0.6 exposes one constraint (fixed) and no vehicle and
// no buoyancy; Jolt 5.3.1 has all three and they are already compiled into
// `joltc`. This file is the thin C surface zigame's `src/physics/jolt_world.zig`
// declares by hand, the way it already declares `JPC_CharacterVirtualSettings_*`.
//
// The rule every function here follows: **nothing crosses the ABI whose layout
// translate-c could get wrong.** Every struct is a flat run of `float` / `uint32_t`
// (no `alignas`, no C++ class, no pointer-sized member), so the C compiler and the
// hand-written Zig `extern struct` agree by construction; `JPC_ZG_LayoutSizes`
// hands the C sizes back so the Zig side can refuse to start if a field is ever
// added on one side only. Jolt objects travel as opaque pointers.
//
// Single-threaded like the rest of zigame's Jolt use (zero worker threads): every
// function runs on the thread that owns the PhysicsSystem, between steps.
#include "JoltPhysicsC.h"

#include <algorithm>
#include <cfloat>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>

#include <Jolt/Jolt.h>
#include <Jolt/Core/IssueReporting.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/Physics/StateRecorderImpl.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>
#include <Jolt/Physics/Body/Body.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Body/BodyFilter.h>
#include <Jolt/Physics/Body/BodyInterface.h>
#include <Jolt/Physics/Body/BodyLock.h>
#include <Jolt/Physics/Body/MotionProperties.h>
#include <Jolt/Physics/Collision/RayCast.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <Jolt/Physics/Collision/CollideShape.h>
#include <Jolt/Physics/Collision/CollisionDispatch.h>
#include <Jolt/Physics/Collision/InternalEdgeRemovingCollector.h>
#include <Jolt/Physics/Collision/PhysicsMaterial.h>
#include <Jolt/Physics/Collision/ShapeCast.h>
#include <Jolt/Physics/Collision/CollisionCollectorImpl.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/HeightFieldShape.h>
#include <Jolt/Physics/Collision/Shape/MeshShape.h>
#include <Jolt/Physics/Collision/Shape/ScaledShape.h>
#include <Jolt/Physics/Collision/Shape/StaticCompoundShape.h>
#include <Jolt/Physics/Constraints/FixedConstraint.h>
#include <Jolt/Physics/Constraints/PointConstraint.h>
#include <Jolt/Physics/Constraints/HingeConstraint.h>
#include <Jolt/Physics/Constraints/SliderConstraint.h>
#include <Jolt/Physics/Constraints/DistanceConstraint.h>
#include <Jolt/Physics/Constraints/SwingTwistConstraint.h>
#include <Jolt/Physics/Vehicle/VehicleConstraint.h>
#include <Jolt/Physics/Vehicle/VehicleCollisionTester.h>
#include <Jolt/Physics/Vehicle/WheeledVehicleController.h>
#include <Jolt/Physics/Vehicle/MotorcycleController.h>
#include <Jolt/Physics/Vehicle/TrackedVehicleController.h>

#ifdef JPH_ENABLE_ASSERTS
/// A Debug build stops at a failed Jolt assertion with a bare trap; this says
/// which one first.
static bool zgAssertFailed(const char *in_expression, const char *in_message, const char *in_file, JPH::uint in_line)
{
    std::fprintf(stderr, "Jolt assertion failed: %s%s%s (%s:%u)\n", in_expression, in_message ? ": " : "", in_message ? in_message : "", in_file, in_line);
    return true;
}
static const bool zg_assert_named = (JPH::AssertFailed = zgAssertFailed, true);
#endif

JPH_SUPPRESS_WARNINGS

// ─── Layouts (mirrored in src/physics/jolt_glue.zig) ───────────────────────────

/// One joint, in WORLD space: zigame computes the anchor and the axes from the two
/// entities' transforms when the constraint is built, so the rest pose is where
/// they stand when Play starts. Body 1 is the joint's TARGET (or the world) and
/// body 2 the entity carrying it, so Jolt's "body 2 relative to body 1" — a
/// hinge's angle, a slider's position — is the entity's own motion.
typedef struct JPC_ZG_JointDesc
{
    uint32_t kind;           // 0 fixed, 1 point, 2 hinge, 3 slider, 4 distance, 5 cone
    uint32_t limited;        // 1: limit_min / limit_max apply (hinge, slider, cone twist)
    uint32_t motor;          // 0 off, 1 velocity, 2 position (hinge, slider)
    uint32_t velocity_steps; // solver velocity iterations for this constraint; 0 = the system's
    uint32_t position_steps; // solver position iterations; 0 = the system's (a rope link asks for more)
    float point1[4];         // world space, on body 1 (distance: the target's end); w unused
    float point2[4];         // world space, on body 2 (the anchor); w unused
    float axis[4];           // world space, unit: hinge / slider / twist axis
    float normal[4];         // world space, unit, perpendicular to `axis`
    float limit_min;         // rad (hinge, cone twist) or m (slider, distance min)
    float limit_max;         // rad or m
    float cone_angle;        // rad, cone only: the swing half-angle
    float spring_frequency;  // Hz; 0 = rigid limits
    float spring_damping;    // 0..1
    float motor_target;      // rad/s, rad, m/s or m
    float motor_max_force;   // N or N m; 0 = unlimited
    float friction;          // N or N m of friction when the motor is off
} JPC_ZG_JointDesc;

/// One wheel of a vehicle, in the body's LOCAL space.
typedef struct JPC_ZG_WheelDesc
{
    float position[4];       // attachment point; w unused
    float radius;
    float width;
    float suspension_min;
    float suspension_max;
    float spring_frequency;
    float spring_damping;
    float max_steer;         // rad; 0 for a wheel that does not steer
    float max_brake_torque;
    float max_handbrake_torque;
    uint32_t track;          // tracked: 0 the left track, 1 the right
    uint32_t reserved[2];
} JPC_ZG_WheelDesc;

/// The wheels that share an axle.
typedef struct JPC_ZG_AxleDesc
{
    int32_t left;            // wheel index, or -1
    int32_t right;           // wheel index, or -1
    uint32_t driven;         // the engine turns it, through a differential
    uint32_t reserved;
} JPC_ZG_AxleDesc;

enum
{
    JPC_ZG_LAYOUT_CAR = 0,
    JPC_ZG_LAYOUT_MOTORCYCLE = 1,
    JPC_ZG_LAYOUT_TRACKED = 2,
    JPC_ZG_MAX_WHEELS = 8,
};

/// A vehicle: up to eight wheels on up to as many axles, one engine, an
/// automatic gearbox, and a differential per driven axle or a pair of tracks.
typedef struct JPC_ZG_VehicleDesc
{
    float up[4];             // body local space
    float forward[4];        // body local space
    float max_engine_torque; // N m
    float max_rpm;
    float max_pitch_roll;    // rad; pi turns the limit off
    float anti_roll;         // N/m of anti-roll-bar stiffness per axle; 0 = none
    uint32_t layout;         // JPC_ZG_LAYOUT_*
    uint32_t wheel_count;
    uint32_t axle_count;
    float max_lean;          // rad; a motorcycle's
    JPC_ZG_WheelDesc wheels[JPC_ZG_MAX_WHEELS];
    JPC_ZG_AxleDesc axles[JPC_ZG_MAX_WHEELS];
} JPC_ZG_VehicleDesc;

/// One hit from a multi-hit raycast or shape cast (32 bytes, flat ABI).
typedef struct JPC_ZG_QueryHit
{
    uint32_t body_id;
    float point[3];
    float normal[3];
    float distance;
} JPC_ZG_QueryHit;

extern "C" {

/// The C compiler's own sizes of the structs above, for the Zig side's
/// startup check.
JPC_API void JPC_ZG_LayoutSizes(uint32_t *out_joint, uint32_t *out_wheel, uint32_t *out_vehicle)
{
    *out_joint = (uint32_t)sizeof(JPC_ZG_JointDesc);
    *out_wheel = (uint32_t)sizeof(JPC_ZG_WheelDesc);
    *out_vehicle = (uint32_t)sizeof(JPC_ZG_VehicleDesc);
}

JPC_API uint32_t JPC_ZG_QueryHitSize(void)
{
    return (uint32_t)sizeof(JPC_ZG_QueryHit);
}

} // extern "C"

// ─── Joints ─────────────────────────────────────────────────────────────────────

static JPH::RVec3 zgPoint(const float in[4]) { return JPH::RVec3(in[0], in[1], in[2]); }
static JPH::Vec3 zgVec(const float in[4]) { return JPH::Vec3(in[0], in[1], in[2]); }

/// A motor's force (or torque) limit: 0 means "as strong as it needs to be".
static void zgMotorLimits(JPH::MotorSettings &ioMotor, float inMax)
{
    const float limit = inMax > 0.0f ? inMax : FLT_MAX;
    ioMotor.SetForceLimit(limit);
    ioMotor.SetTorqueLimit(limit);
}

static JPH::SpringSettings zgSpring(const JPC_ZG_JointDesc &inDesc)
{
    JPH::SpringSettings spring;
    spring.mMode = JPH::ESpringMode::FrequencyAndDamping;
    spring.mFrequency = inDesc.spring_frequency > 0.0f ? inDesc.spring_frequency : 0.0f;
    spring.mDamping = inDesc.spring_damping;
    return spring;
}

static JPH::TwoBodyConstraintSettings *zgJointSettings(const JPC_ZG_JointDesc &inDesc)
{
    switch (inDesc.kind)
    {
    case 0:
    {
        JPH::FixedConstraintSettings *settings = new JPH::FixedConstraintSettings;
        settings->mSpace = JPH::EConstraintSpace::WorldSpace;
        // The two bodies stay exactly as they stand now, relative to each other.
        settings->mAutoDetectPoint = true;
        return settings;
    }
    case 1:
    {
        JPH::PointConstraintSettings *settings = new JPH::PointConstraintSettings;
        settings->mSpace = JPH::EConstraintSpace::WorldSpace;
        settings->mPoint1 = zgPoint(inDesc.point2);
        settings->mPoint2 = zgPoint(inDesc.point2);
        return settings;
    }
    case 2:
    {
        JPH::HingeConstraintSettings *settings = new JPH::HingeConstraintSettings;
        settings->mSpace = JPH::EConstraintSpace::WorldSpace;
        settings->mPoint1 = settings->mPoint2 = zgPoint(inDesc.point2);
        settings->mHingeAxis1 = settings->mHingeAxis2 = zgVec(inDesc.axis);
        settings->mNormalAxis1 = settings->mNormalAxis2 = zgVec(inDesc.normal);
        if (inDesc.limited)
        {
            settings->mLimitsMin = inDesc.limit_min;
            settings->mLimitsMax = inDesc.limit_max;
            settings->mLimitsSpringSettings = zgSpring(inDesc);
        }
        settings->mMaxFrictionTorque = inDesc.friction;
        zgMotorLimits(settings->mMotorSettings, inDesc.motor_max_force);
        return settings;
    }
    case 3:
    {
        JPH::SliderConstraintSettings *settings = new JPH::SliderConstraintSettings;
        settings->mSpace = JPH::EConstraintSpace::WorldSpace;
        settings->mPoint1 = settings->mPoint2 = zgPoint(inDesc.point2);
        settings->mSliderAxis1 = settings->mSliderAxis2 = zgVec(inDesc.axis);
        settings->mNormalAxis1 = settings->mNormalAxis2 = zgVec(inDesc.normal);
        if (inDesc.limited)
        {
            settings->mLimitsMin = inDesc.limit_min;
            settings->mLimitsMax = inDesc.limit_max;
            settings->mLimitsSpringSettings = zgSpring(inDesc);
        }
        settings->mMaxFrictionForce = inDesc.friction;
        zgMotorLimits(settings->mMotorSettings, inDesc.motor_max_force);
        return settings;
    }
    case 4:
    {
        JPH::DistanceConstraintSettings *settings = new JPH::DistanceConstraintSettings;
        settings->mSpace = JPH::EConstraintSpace::WorldSpace;
        settings->mPoint1 = zgPoint(inDesc.point1);
        settings->mPoint2 = zgPoint(inDesc.point2);
        // Both zero: a rod as long as the two points are apart right now
        // (Jolt's -1 means exactly that).
        if (inDesc.limit_min == 0.0f && inDesc.limit_max == 0.0f)
        {
            settings->mMinDistance = -1.0f;
            settings->mMaxDistance = -1.0f;
        }
        else
        {
            settings->mMinDistance = inDesc.limit_min;
            settings->mMaxDistance = inDesc.limit_max;
        }
        settings->mLimitsSpringSettings = zgSpring(inDesc);
        return settings;
    }
    case 5:
    {
        JPH::SwingTwistConstraintSettings *settings = new JPH::SwingTwistConstraintSettings;
        settings->mSpace = JPH::EConstraintSpace::WorldSpace;
        settings->mPosition1 = settings->mPosition2 = zgPoint(inDesc.point2);
        settings->mTwistAxis1 = settings->mTwistAxis2 = zgVec(inDesc.axis);
        settings->mPlaneAxis1 = settings->mPlaneAxis2 = zgVec(inDesc.normal);
        settings->mNormalHalfConeAngle = inDesc.cone_angle;
        settings->mPlaneHalfConeAngle = inDesc.cone_angle;
        if (inDesc.limited)
        {
            settings->mTwistMinAngle = inDesc.limit_min;
            settings->mTwistMaxAngle = inDesc.limit_max;
        }
        else
        {
            settings->mTwistMinAngle = -JPH::JPH_PI;
            settings->mTwistMaxAngle = JPH::JPH_PI;
        }
        settings->mMaxFrictionTorque = inDesc.friction;
        return settings;
    }
    default:
        return nullptr;
    }
}

/// Wake whichever of the joint's two bodies can move.
static void zgWake(JPH::PhysicsSystem *inSystem, JPH::TwoBodyConstraint *inConstraint)
{
    JPH::BodyInterface &bodies = inSystem->GetBodyInterfaceNoLock();
    const JPH::Body *first = inConstraint->GetBody1();
    const JPH::Body *second = inConstraint->GetBody2();
    if (first != &JPH::Body::sFixedToWorld && !first->IsStatic() && first->IsInBroadPhase()) bodies.ActivateBody(first->GetID());
    if (second != &JPH::Body::sFixedToWorld && !second->IsStatic() && second->IsInBroadPhase()) bodies.ActivateBody(second->GetID());
}

static void zgApplyMotor(JPH::Constraint *inConstraint, uint32_t inMotor, float inTarget)
{
    const JPH::EMotorState state = inMotor == 1 ? JPH::EMotorState::Velocity
        : inMotor == 2 ? JPH::EMotorState::Position
                       : JPH::EMotorState::Off;
    switch (inConstraint->GetSubType())
    {
    case JPH::EConstraintSubType::Hinge:
    {
        JPH::HingeConstraint *hinge = static_cast<JPH::HingeConstraint *>(inConstraint);
        hinge->SetMotorState(state);
        if (state == JPH::EMotorState::Velocity) hinge->SetTargetAngularVelocity(inTarget);
        if (state == JPH::EMotorState::Position) hinge->SetTargetAngle(inTarget);
        break;
    }
    case JPH::EConstraintSubType::Slider:
    {
        JPH::SliderConstraint *slider = static_cast<JPH::SliderConstraint *>(inConstraint);
        slider->SetMotorState(state);
        if (state == JPH::EMotorState::Velocity) slider->SetTargetVelocity(inTarget);
        if (state == JPH::EMotorState::Position) slider->SetTargetPosition(inTarget);
        break;
    }
    default:
        break;
    }
}

extern "C" {

/// Build one joint between `in_body1` (the target; null: the world) and
/// `in_body2` (the entity carrying it) and add it to the system. The caller owns
/// one reference and gives it back with `JPC_ZG_Joint_Destroy`. Null when the
/// kind is unknown.
JPC_API JPC_Constraint *JPC_ZG_Joint_Create(
    JPC_PhysicsSystem *in_system,
    JPC_Body *in_body1,
    JPC_Body *in_body2,
    const JPC_ZG_JointDesc *in_desc)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    JPH::Body *body1 = in_body1 != nullptr ? reinterpret_cast<JPH::Body *>(in_body1) : &JPH::Body::sFixedToWorld;
    JPH::Body *body2 = reinterpret_cast<JPH::Body *>(in_body2);
    JPH::Ref<JPH::TwoBodyConstraintSettings> settings = zgJointSettings(*in_desc);
    if (settings == nullptr) return nullptr;
    // A chain of light links under a heavy load needs more iterations than
    // the system's default to converge (Jolt's own advice for ropes).
    settings->mNumVelocityStepsOverride = in_desc->velocity_steps;
    settings->mNumPositionStepsOverride = in_desc->position_steps;
    JPH::TwoBodyConstraint *constraint = settings->Create(*body1, *body2);
    if (constraint == nullptr) return nullptr;
    constraint->AddRef();
    zgApplyMotor(constraint, in_desc->motor, in_desc->motor_target);
    system->AddConstraint(constraint);
    return reinterpret_cast<JPC_Constraint *>(constraint);
}

/// Take the joint out of the system and drop the caller's reference. Must run
/// BEFORE either body is destroyed. Wakes both bodies: a pendulum that came to
/// rest on its rope has fallen asleep, and letting go of it must drop it.
JPC_API void JPC_ZG_Joint_Destroy(JPC_PhysicsSystem *in_system, JPC_Constraint *in_constraint)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    JPH::TwoBodyConstraint *constraint = reinterpret_cast<JPH::TwoBodyConstraint *>(in_constraint);
    zgWake(system, constraint);
    system->RemoveConstraint(constraint);
    constraint->Release();
}

/// Change a hinge's or a slider's motor without rebuilding the joint (a script
/// driving a door motor every frame). Wakes both bodies, or a sleeping door
/// would never hear it.
JPC_API void JPC_ZG_Joint_SetMotor(JPC_PhysicsSystem *in_system, JPC_Constraint *in_constraint, uint32_t in_motor, float in_target)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    JPH::TwoBodyConstraint *constraint = reinterpret_cast<JPH::TwoBodyConstraint *>(in_constraint);
    zgApplyMotor(constraint, in_motor, in_target);
    zgWake(system, constraint);
}

JPC_API float JPC_ZG_Joint_GetValue(const JPC_Constraint *in_constraint);

/// Change a distance joint's length range without rebuilding it (a winch
/// paying rope in every frame keeps the constraint's warm start). Both zero:
/// a rod as long as the two ends are apart right now, as at creation.
JPC_API void JPC_ZG_Joint_SetDistance(JPC_PhysicsSystem *in_system, JPC_Constraint *in_constraint, float in_min, float in_max)
{
    JPH::TwoBodyConstraint *constraint = reinterpret_cast<JPH::TwoBodyConstraint *>(in_constraint);
    if (constraint->GetSubType() != JPH::EConstraintSubType::Distance) return;
    JPH::DistanceConstraint *distance = static_cast<JPH::DistanceConstraint *>(constraint);
    if (in_min == 0.0f && in_max == 0.0f)
    {
        const float now = JPC_ZG_Joint_GetValue(in_constraint);
        distance->SetDistance(now, now);
    }
    else
    {
        distance->SetDistance(in_min, in_max < in_min ? in_min : in_max);
    }
    zgWake(reinterpret_cast<JPH::PhysicsSystem *>(in_system), constraint);
}

/// Switch a joint on or off without destroying it (and wake what it holds).
JPC_API void JPC_ZG_Joint_SetEnabled(JPC_PhysicsSystem *in_system, JPC_Constraint *in_constraint, bool in_enabled)
{
    JPH::TwoBodyConstraint *constraint = reinterpret_cast<JPH::TwoBodyConstraint *>(in_constraint);
    constraint->SetEnabled(in_enabled);
    zgWake(reinterpret_cast<JPH::PhysicsSystem *>(in_system), constraint);
}

/// **Drive a joint toward a pose** (an active ragdoll, docs/PHYSICS.md ->
/// "Active ragdolls"): a hinge to `in_angle` (rad, clamped to its limits by
/// Jolt), a swing-twist (cone) to the body-space orientation `in_orientation`
/// (x, y, z, w — body 2 relative to body 1, so the identity is the rest pose),
/// both with a position motor whose torque is limited to `in_max_torque` N m
/// and whose spring is `in_frequency` Hz / `in_damping`. Other kinds do
/// nothing. Wakes both bodies, or a doll that fell asleep would never move.
JPC_API void JPC_ZG_Joint_DriveToPose(
    JPC_PhysicsSystem *in_system,
    JPC_Constraint *in_constraint,
    float in_angle,
    const float in_orientation[4],
    float in_max_torque,
    float in_frequency,
    float in_damping)
{
    JPH::TwoBodyConstraint *constraint = reinterpret_cast<JPH::TwoBodyConstraint *>(in_constraint);
    const float torque = in_max_torque > 0.0f ? in_max_torque : FLT_MAX;
    switch (constraint->GetSubType())
    {
    case JPH::EConstraintSubType::Hinge:
    {
        JPH::HingeConstraint *hinge = static_cast<JPH::HingeConstraint *>(constraint);
        JPH::MotorSettings &motor = hinge->GetMotorSettings();
        motor.mSpringSettings.mMode = JPH::ESpringMode::FrequencyAndDamping;
        motor.mSpringSettings.mFrequency = in_frequency;
        motor.mSpringSettings.mDamping = in_damping;
        motor.SetForceLimit(torque);
        motor.SetTorqueLimit(torque);
        hinge->SetMotorState(JPH::EMotorState::Position);
        hinge->SetTargetAngle(in_angle);
        break;
    }
    case JPH::EConstraintSubType::SwingTwist:
    {
        JPH::SwingTwistConstraint *cone = static_cast<JPH::SwingTwistConstraint *>(constraint);
        JPH::MotorSettings *both[2] = { &cone->GetSwingMotorSettings(), &cone->GetTwistMotorSettings() };
        for (JPH::MotorSettings *motor : both)
        {
            motor->mSpringSettings.mMode = JPH::ESpringMode::FrequencyAndDamping;
            motor->mSpringSettings.mFrequency = in_frequency;
            motor->mSpringSettings.mDamping = in_damping;
            motor->SetForceLimit(torque);
            motor->SetTorqueLimit(torque);
        }
        cone->SetSwingMotorState(JPH::EMotorState::Position);
        cone->SetTwistMotorState(JPH::EMotorState::Position);
        cone->SetTargetOrientationBS(JPH::Quat(in_orientation[0], in_orientation[1], in_orientation[2], in_orientation[3]).Normalized());
        break;
    }
    default:
        return;
    }
    zgWake(reinterpret_cast<JPH::PhysicsSystem *>(in_system), constraint);
}

/// Take a pose motor off again (the doll goes limp): the joint is free, with
/// only its limits and friction.
JPC_API void JPC_ZG_Joint_ReleasePose(JPC_PhysicsSystem *in_system, JPC_Constraint *in_constraint)
{
    JPH::TwoBodyConstraint *constraint = reinterpret_cast<JPH::TwoBodyConstraint *>(in_constraint);
    switch (constraint->GetSubType())
    {
    case JPH::EConstraintSubType::Hinge:
        static_cast<JPH::HingeConstraint *>(constraint)->SetMotorState(JPH::EMotorState::Off);
        break;
    case JPH::EConstraintSubType::SwingTwist:
    {
        JPH::SwingTwistConstraint *cone = static_cast<JPH::SwingTwistConstraint *>(constraint);
        cone->SetSwingMotorState(JPH::EMotorState::Off);
        cone->SetTwistMotorState(JPH::EMotorState::Off);
        break;
    }
    default:
        return;
    }
    zgWake(reinterpret_cast<JPH::PhysicsSystem *>(in_system), constraint);
}

/// Where the joint is along its free axis: a hinge's angle (rad), a slider's
/// position (m), a distance joint's current length (m); 0 for the rest.
JPC_API float JPC_ZG_Joint_GetValue(const JPC_Constraint *in_constraint)
{
    const JPH::TwoBodyConstraint *constraint = reinterpret_cast<const JPH::TwoBodyConstraint *>(in_constraint);
    switch (constraint->GetSubType())
    {
    case JPH::EConstraintSubType::Hinge:
        return static_cast<const JPH::HingeConstraint *>(constraint)->GetCurrentAngle();
    case JPH::EConstraintSubType::Slider:
        return static_cast<const JPH::SliderConstraint *>(constraint)->GetCurrentPosition();
    case JPH::EConstraintSubType::Distance:
    {
        const JPH::DistanceConstraint *distance = static_cast<const JPH::DistanceConstraint *>(constraint);
        const JPH::RVec3 first = constraint->GetBody1()->GetCenterOfMassTransform() * distance->GetConstraintToBody1Matrix().GetTranslation();
        const JPH::RVec3 second = constraint->GetBody2()->GetCenterOfMassTransform() * distance->GetConstraintToBody2Matrix().GetTranslation();
        return float((second - first).Length());
    }
    default:
        return 0.0f;
    }
}

/// The impulse the joint's positional part applied over the last step (N s):
/// divided by the step, the force holding the two bodies together, which is
/// what `Joint.break_force` is compared with.
JPC_API float JPC_ZG_Joint_GetPositionImpulse(const JPC_Constraint *in_constraint)
{
    const JPH::Constraint *constraint = reinterpret_cast<const JPH::Constraint *>(in_constraint);
    switch (constraint->GetSubType())
    {
    case JPH::EConstraintSubType::Fixed:
        return static_cast<const JPH::FixedConstraint *>(constraint)->GetTotalLambdaPosition().Length();
    case JPH::EConstraintSubType::Point:
        return static_cast<const JPH::PointConstraint *>(constraint)->GetTotalLambdaPosition().Length();
    case JPH::EConstraintSubType::Hinge:
        return static_cast<const JPH::HingeConstraint *>(constraint)->GetTotalLambdaPosition().Length();
    case JPH::EConstraintSubType::Slider:
    {
        const JPH::Vector<2> lambda = static_cast<const JPH::SliderConstraint *>(constraint)->GetTotalLambdaPosition();
        return std::sqrt(lambda[0] * lambda[0] + lambda[1] * lambda[1]);
    }
    case JPH::EConstraintSubType::Distance:
        return JPH::abs(static_cast<const JPH::DistanceConstraint *>(constraint)->GetTotalLambdaPosition());
    case JPH::EConstraintSubType::SwingTwist:
        return static_cast<const JPH::SwingTwistConstraint *>(constraint)->GetTotalLambdaPosition().Length();
    default:
        return 0.0f;
    }
}

// ─── State (Phase 26: rollback and state sync) ───────────────────────────────────
// Jolt's `PhysicsSystem::SaveState` / `RestoreState` over a `StateRecorderImpl`
// (a string stream). `EStateRecorderState::All`: the global step state (the
// warm-start ratio), every body, the contact cache and every constraint's
// accumulated impulses — the whole of what makes the next step come out the
// same. Jolt's own determinism test is this round trip, and so is zigame's
// (`src/physics/gate26a_tests.zig`). A `CharacterVirtual` is not part of the
// system's state (Jolt's docs say so), so it has a pair of its own.

extern "C" {

/// The simulation's state as bytes. Answers the size; copies into `out_data`
/// only when `in_capacity` holds it all, so a caller asks once for the size
/// and once for the bytes.
JPC_API uint32_t JPC_ZG_System_SaveState(const JPC_PhysicsSystem *in_system, uint8_t *out_data, uint32_t in_capacity)
{
    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    JPH::StateRecorderImpl recorder;
    system->SaveState(recorder, JPH::EStateRecorderState::All);
    const std::string data = recorder.GetData();
    if (out_data != nullptr && !data.empty() && in_capacity >= data.size())
        memcpy(out_data, data.data(), data.size());
    return (uint32_t)data.size();
}

/// Put the simulation back to a saved state. False when the bytes do not
/// describe THIS body set (a body was added or removed since the save).
JPC_API bool JPC_ZG_System_RestoreState(JPC_PhysicsSystem *in_system, const uint8_t *in_data, uint32_t in_size)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    JPH::StateRecorderImpl recorder;
    recorder.WriteBytes(in_data, in_size);
    recorder.Rewind();
    return system->RestoreState(recorder);
}

/// A character's own state (position, velocity, ground), the same two-call way.
JPC_API uint32_t JPC_ZG_Character_SaveState(const JPC_CharacterVirtual *in_character, uint8_t *out_data, uint32_t in_capacity)
{
    const JPH::CharacterVirtual *character = reinterpret_cast<const JPH::CharacterVirtual *>(in_character);
    JPH::StateRecorderImpl recorder;
    character->SaveState(recorder);
    const std::string data = recorder.GetData();
    if (out_data != nullptr && !data.empty() && in_capacity >= data.size())
        memcpy(out_data, data.data(), data.size());
    return (uint32_t)data.size();
}

JPC_API bool JPC_ZG_Character_RestoreState(JPC_CharacterVirtual *in_character, const uint8_t *in_data, uint32_t in_size)
{
    JPH::CharacterVirtual *character = reinterpret_cast<JPH::CharacterVirtual *>(in_character);
    JPH::StateRecorderImpl recorder;
    recorder.WriteBytes(in_data, in_size);
    recorder.Rewind();
    character->RestoreState(recorder);
    return !recorder.IsFailed();
}

} // extern "C"

// ─── Buoyancy ───────────────────────────────────────────────────────────────────

/// Buoyancy and drag for one body against a water surface, wakes the body;
/// false when it is not in the water. The submerged volume and its centre come
/// from the SHAPE (`Body::GetSubmergedVolume`), so a boat that tips rights
/// itself, and the impulse is `Body::ApplyBuoyancyImpulse`'s term for term with
/// ONE change: Jolt 5.3.1 clamps the drag against the body's own velocity,
/// which is zero for a body at rest — so a crate floating still in a current
/// was never carried off. Here the clamp is against the velocity RELATIVE TO
/// THE WATER, which is what "never overshoot" means (the 2D engine's formula in
/// `src/physics/water.zig` is the same).
JPC_API bool JPC_ZG_Body_ApplyBuoyancy(
    JPC_PhysicsSystem *in_system,
    uint32_t in_body_id,
    const float in_surface[3],
    const float in_normal[3],
    float in_buoyancy,
    float in_linear_drag,
    float in_angular_drag,
    const float in_flow[3],
    const float in_gravity[3],
    float in_delta_time)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    const JPH::BodyID id(in_body_id);
    {
        JPH::BodyLockWrite lock(system->GetBodyLockInterfaceNoLock(), id);
        if (!lock.Succeeded()) return false;
        JPH::Body &body = lock.GetBody();
        if (!body.IsDynamic()) return false;

        float total = 0.0f;
        float submerged = 0.0f;
        JPH::Vec3 relative_centre = JPH::Vec3::sZero();
        body.GetSubmergedVolume(
            JPH::RVec3(in_surface[0], in_surface[1], in_surface[2]),
            JPH::Vec3(in_normal[0], in_normal[1], in_normal[2]),
            total,
            submerged,
            relative_centre);
        if (!(submerged > 0.0f) || !(total > 0.0f)) return false;

        JPH::MotionProperties *motion = body.GetMotionProperties();
        const float inverse_mass = motion->GetInverseMass();
        const float fluid_density = in_buoyancy / (total * inverse_mass);
        const JPH::Vec3 gravity(in_gravity[0], in_gravity[1], in_gravity[2]);
        const JPH::Vec3 lift = -fluid_density * submerged * motion->GetGravityFactor() * gravity * in_delta_time;

        const JPH::Vec3 linear_velocity = motion->GetLinearVelocity();
        const JPH::Vec3 angular_velocity = motion->GetAngularVelocity();
        const JPH::Vec3 flow(in_flow[0], in_flow[1], in_flow[2]);
        const JPH::Vec3 relative = flow - (linear_velocity + angular_velocity.Cross(relative_centre));
        const JPH::Vec3 size = body.GetShape()->GetLocalBounds().GetSize();
        const float relative_sq = relative.LengthSq();
        float area = 0.0f;
        if (relative_sq > 1.0e-12f)
        {
            const JPH::Vec3 local = body.GetRotation().Conjugated() * relative;
            area = local.Abs().Dot(size.Swizzle<JPH::SWIZZLE_Y, JPH::SWIZZLE_Z, JPH::SWIZZLE_X>() * size.Swizzle<JPH::SWIZZLE_Z, JPH::SWIZZLE_X, JPH::SWIZZLE_Y>()) / std::sqrt(relative_sq);
        }
        JPH::Vec3 drag = (0.5f * fluid_density * in_linear_drag * area * in_delta_time) * relative * relative.Length();
        // ZIGAME: against the velocity relative to the water (see above).
        const float change_sq = (drag * inverse_mass).LengthSq();
        if (change_sq > relative_sq) drag *= std::sqrt(relative_sq / change_sq);
        motion->AddLinearVelocityStep((drag + lift) * inverse_mass);

        const float width = (size.GetX() + size.GetY() + size.GetZ()) / 3.0f;
        JPH::Vec3 spin_drag = (-in_angular_drag * submerged / total * in_delta_time * width * width / inverse_mass) * angular_velocity;
        const JPH::Mat44 inverse_inertia = body.GetInverseInertia();
        JPH::Vec3 spin_change = inverse_inertia.Multiply3x3(spin_drag);
        const float spin_sq = angular_velocity.LengthSq();
        const float spin_change_sq = spin_change.LengthSq();
        if (spin_change_sq > spin_sq) spin_change *= std::sqrt(spin_sq / spin_change_sq);
        motion->AddAngularVelocityStep(spin_change + inverse_inertia.Multiply3x3(relative_centre.Cross(lift + drag)));
    }
    system->GetBodyInterfaceNoLock().ActivateBody(id);
    return true;
}

} // extern "C"

// ─── Vehicles ───────────────────────────────────────────────────────────────────

/// The constraint and what zigame asks of it, in one allocation the Zig side
/// holds as an opaque pointer.
struct ZgVehicle
{
    JPH_OVERRIDE_NEW_DELETE

    JPH::Ref<JPH::VehicleConstraint> constraint;
    JPH::BodyID body;
    uint32_t layout;
};

/// The gearbox's shift points at `max_rpm`, the same shares of it as Jolt's own
/// samples use.
static void zgGearbox(JPH::VehicleTransmissionSettings &transmission, float max_rpm, float down, float up)
{
    const float top = max_rpm > 10.0f ? max_rpm : 10.0f;
    transmission.mShiftDownRPM = top * down;
    transmission.mShiftUpRPM = top * up;
}

static void zgEngine(JPH::VehicleEngineSettings &engine, const JPC_ZG_VehicleDesc &desc)
{
    engine.mMaxTorque = desc.max_engine_torque;
    engine.mMaxRPM = desc.max_rpm > 10.0f ? desc.max_rpm : 10.0f;
    engine.mMinRPM = std::min(engine.mMinRPM, engine.mMaxRPM);
}

/// How hard a motorcycle holds its lean, as an acceleration (so a light bike
/// and a heavy one right themselves alike). Jolt's sample bike has 480 and 96.
/// At 60 steps a second the solver's iterations only settle on a damping below
/// 60 / s (77 throws the bike in the air); three times the spring makes up for
/// it, and leans a bike at 8 m/s 24 degrees in the first second of a turn
/// instead of 11.
static constexpr float zg_lean_stiffness = 1500.0f;
static constexpr float zg_lean_damping = 40.0f;

/// How a track grips across its direction, against 4 along it. It has to
/// scrub sideways to turn at all: with Jolt's 2 a 4 t vehicle on rough ground
/// only strains against it, and at 0.4 one turning on the move slides away.
static constexpr float zg_track_lateral_friction = 1.0f;

static void zgTuneLean(JPH::VehicleConstraint &constraint)
{
    JPH::MotorcycleController *controller = static_cast<JPH::MotorcycleController *>(constraint.GetController());
    const JPH::Body &body = *constraint.GetVehicleBody();
    const JPH::Vec3 forward = constraint.GetLocalForward();
    const float inverse = body.GetMotionProperties()->GetLocalSpaceInverseInertia().Multiply3x3(forward).Dot(forward);
    // A body that may not roll has nothing to hold up.
    const float inertia = inverse > 1.0e-9f ? 1.0f / inverse : 0.0f;
    controller->SetLeanSpringConstant(zg_lean_stiffness * inertia);
    controller->SetLeanSpringDamping(zg_lean_damping * inertia);
}

extern "C" {

/// A vehicle on `in_body`, added to the system as a constraint AND a
/// step listener (Jolt updates the wheels before each step). Wheel rays use
/// `in_object_layer`'s collision rules, so a car on layer "player" sees what a
/// player body sees, and never its own body.
JPC_API void *JPC_ZG_Vehicle_Create(
    JPC_PhysicsSystem *in_system,
    JPC_Body *in_body,
    const JPC_ZG_VehicleDesc *in_desc,
    uint16_t in_object_layer)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    JPH::Body *body = reinterpret_cast<JPH::Body *>(in_body);
    const JPC_ZG_VehicleDesc &desc = *in_desc;
    const uint32_t wheel_count = std::min<uint32_t>(desc.wheel_count, JPC_ZG_MAX_WHEELS);
    const uint32_t axle_count = std::min<uint32_t>(desc.axle_count, JPC_ZG_MAX_WHEELS);
    const bool tracked = desc.layout == JPC_ZG_LAYOUT_TRACKED;

    JPH::VehicleConstraintSettings settings;
    settings.mUp = zgVec(desc.up);
    settings.mForward = zgVec(desc.forward);
    settings.mMaxPitchRollAngle = desc.max_pitch_roll;
    for (uint32_t index = 0; index < wheel_count; ++index)
    {
        const JPC_ZG_WheelDesc &source = desc.wheels[index];
        JPH::WheelSettingsWV *rolling = tracked ? nullptr : new JPH::WheelSettingsWV;
        JPH::WheelSettingsTV *track = tracked ? new JPH::WheelSettingsTV : nullptr;
        if (track != nullptr) track->mLateralFriction = zg_track_lateral_friction;
        JPH::WheelSettings *wheel = tracked ? static_cast<JPH::WheelSettings *>(track) : rolling;
        wheel->mPosition = zgVec(source.position);
        wheel->mSuspensionForcePoint = zgVec(source.position);
        wheel->mSuspensionDirection = -settings.mUp;
        wheel->mSteeringAxis = settings.mUp;
        wheel->mWheelUp = settings.mUp;
        wheel->mWheelForward = settings.mForward;
        wheel->mSuspensionMinLength = source.suspension_min;
        wheel->mSuspensionMaxLength = source.suspension_max;
        wheel->mSuspensionSpring.mMode = JPH::ESpringMode::FrequencyAndDamping;
        wheel->mSuspensionSpring.mFrequency = source.spring_frequency;
        wheel->mSuspensionSpring.mDamping = source.spring_damping;
        wheel->mRadius = source.radius;
        wheel->mWidth = source.width;
        if (rolling != nullptr)
        {
            rolling->mMaxSteerAngle = source.max_steer;
            rolling->mMaxBrakeTorque = source.max_brake_torque;
            rolling->mMaxHandBrakeTorque = source.max_handbrake_torque;
        }
        settings.mWheels.push_back(wheel);
    }

    if (tracked)
    {
        JPH::TrackedVehicleControllerSettings *controller = new JPH::TrackedVehicleControllerSettings;
        zgEngine(controller->mEngine, desc);
        zgGearbox(controller->mTransmission, desc.max_rpm, 0.25f, 0.875f);
        // One reverse, as every layout has: `gear` is -1 backing up.
        controller->mTransmission.mReverseGearRatios = { -4.0f };
        for (uint32_t side = 0; side < 2; ++side)
        {
            JPH::VehicleTrackSettings &track = controller->mTracks[side];
            track.mMaxBrakeTorque = 0.0f;
            float rearmost = FLT_MAX;
            for (uint32_t index = 0; index < wheel_count; ++index)
            {
                const JPC_ZG_WheelDesc &wheel = desc.wheels[index];
                if (wheel.track != side) continue;
                track.mWheels.push_back(index);
                track.mMaxBrakeTorque += wheel.max_brake_torque;
                // The sprocket is at the back.
                const float along = zgVec(wheel.position).Dot(settings.mForward);
                if (along < rearmost)
                {
                    rearmost = along;
                    track.mDrivenWheel = index;
                }
            }
        }
        settings.mController = controller;
    }
    else
    {
        JPH::WheeledVehicleControllerSettings *controller;
        if (desc.layout == JPC_ZG_LAYOUT_MOTORCYCLE)
        {
            // Six gears, a small sprocket on a big one, and a clutch a tyre
            // that narrow can hold: the numbers of Jolt's own motorcycle.
            JPH::MotorcycleControllerSettings *bike = new JPH::MotorcycleControllerSettings;
            bike->mMaxLeanAngle = desc.max_lean;
            zgEngine(bike->mEngine, desc);
            zgGearbox(bike->mTransmission, desc.max_rpm, 0.2f, 0.8f);
            bike->mTransmission.mGearRatios = { 2.27f, 1.63f, 1.3f, 1.09f, 0.96f, 0.88f };
            bike->mTransmission.mReverseGearRatios = { -4.0f };
            bike->mTransmission.mClutchStrength = 2.0f;
            controller = bike;
        }
        else
        {
            controller = new JPH::WheeledVehicleControllerSettings;
            zgEngine(controller->mEngine, desc);
            // Jolt's gearbox changes up at 4000 rpm; an engine that never gets
            // there would stay in first (and trap a Debug build).
            if (controller->mEngine.mMaxRPM <= controller->mTransmission.mShiftUpRPM)
                zgGearbox(controller->mTransmission, desc.max_rpm, 0.45f, 0.9f);
        }
        // A differential per driven axle, the torque split evenly between them.
        uint32_t driven = 0;
        for (uint32_t index = 0; index < axle_count; ++index)
            if (desc.axles[index].driven != 0) ++driven;
        for (uint32_t index = 0; index < axle_count; ++index)
        {
            const JPC_ZG_AxleDesc &axle = desc.axles[index];
            if (axle.driven == 0) continue;
            JPH::VehicleDifferentialSettings differential;
            differential.mLeftWheel = axle.left;
            differential.mRightWheel = axle.right;
            differential.mEngineTorqueRatio = 1.0f / float(driven);
            if (desc.layout == JPC_ZG_LAYOUT_MOTORCYCLE)
                differential.mDifferentialRatio = 1.93f * 40.0f / 16.0f;
            controller->mDifferentials.push_back(differential);
        }
        settings.mController = controller;
    }
    if (desc.anti_roll > 0.0f)
    {
        for (uint32_t index = 0; index < axle_count; ++index)
        {
            const JPC_ZG_AxleDesc &axle = desc.axles[index];
            if (axle.left < 0 || axle.right < 0) continue;
            JPH::VehicleAntiRollBar bar;
            bar.mLeftWheel = axle.left;
            bar.mRightWheel = axle.right;
            bar.mStiffness = desc.anti_roll;
            settings.mAntiRollBars.push_back(bar);
        }
    }

    ZgVehicle *vehicle = new ZgVehicle;
    vehicle->body = body->GetID();
    vehicle->layout = desc.layout;
    vehicle->constraint = new JPH::VehicleConstraint(*body, settings);
    vehicle->constraint->SetVehicleCollisionTester(new JPH::VehicleCollisionTesterRay(JPH::ObjectLayer(in_object_layer), settings.mUp));
    system->AddConstraint(vehicle->constraint);
    system->AddStepListener(vehicle->constraint);
    return vehicle;
}

/// Take the vehicle out of the system and free it. Must run BEFORE its body is
/// destroyed.
JPC_API void JPC_ZG_Vehicle_Destroy(JPC_PhysicsSystem *in_system, void *in_vehicle)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    ZgVehicle *vehicle = static_cast<ZgVehicle *>(in_vehicle);
    system->RemoveStepListener(vehicle->constraint);
    system->RemoveConstraint(vehicle->constraint);
    delete vehicle;
}

/// The driver of a car or a motorcycle: `forward` -1..1 (the gearbox reverses on its own), `right` -1..1,
/// `brake` and `handbrake` 0..1. Any input wakes the body, or a parked car would
/// never pull away.
JPC_API void JPC_ZG_Vehicle_SetInput(JPC_PhysicsSystem *in_system, void *in_vehicle, float in_forward, float in_right, float in_brake, float in_handbrake)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    ZgVehicle *vehicle = static_cast<ZgVehicle *>(in_vehicle);
    JPH::WheeledVehicleController *controller = static_cast<JPH::WheeledVehicleController *>(vehicle->constraint->GetController());
    controller->SetDriverInput(in_forward, in_right, in_brake, in_handbrake);
    // The body's mass can have been changed since.
    if (vehicle->layout == JPC_ZG_LAYOUT_MOTORCYCLE) zgTuneLean(*vehicle->constraint);
    if (in_forward != 0.0f || in_right != 0.0f || in_brake != 0.0f || in_handbrake != 0.0f)
        system->GetBodyInterfaceNoLock().ActivateBody(vehicle->body);
}

/// The driver of a tracked vehicle: `forward` -1..1, how fast each track turns
/// for it (never 0; the two against each other turn it on the spot) and `brake`.
JPC_API void JPC_ZG_Vehicle_SetTrackInput(JPC_PhysicsSystem *in_system, void *in_vehicle, float in_forward, float in_left_ratio, float in_right_ratio, float in_brake)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    ZgVehicle *vehicle = static_cast<ZgVehicle *>(in_vehicle);
    JPH::TrackedVehicleController *controller = static_cast<JPH::TrackedVehicleController *>(vehicle->constraint->GetController());
    controller->SetDriverInput(in_forward, in_left_ratio, in_right_ratio, in_brake);
    if (in_forward != 0.0f || in_brake != 0.0f)
        system->GetBodyInterfaceNoLock().ActivateBody(vehicle->body);
}

/// One wheel's world transform, for the entity that draws it: the wheel model's
/// +Y is its axle, so a `cylinder` mesh turns into a wheel. `out_position` is
/// x, y, z; `out_rotation` is a quaternion x, y, z, w.
JPC_API void JPC_ZG_Vehicle_GetWheel(const void *in_vehicle, uint32_t in_index, float out_position[3], float out_rotation[4])
{
    const ZgVehicle *vehicle = static_cast<const ZgVehicle *>(in_vehicle);
    const JPH::RMat44 transform = vehicle->constraint->GetWheelWorldTransform(in_index, JPH::Vec3::sAxisY(), JPH::Vec3::sAxisX());
    const JPH::RVec3 position = transform.GetTranslation();
    const JPH::Quat rotation = transform.GetQuaternion();
    out_position[0] = float(position.GetX());
    out_position[1] = float(position.GetY());
    out_position[2] = float(position.GetZ());
    out_rotation[0] = rotation.GetX();
    out_rotation[1] = rotation.GetY();
    out_rotation[2] = rotation.GetZ();
    out_rotation[3] = rotation.GetW();
}

/// How many wheels are touching something after the last step.
JPC_API uint32_t JPC_ZG_Vehicle_WheelsInContact(const void *in_vehicle)
{
    const ZgVehicle *vehicle = static_cast<const ZgVehicle *>(in_vehicle);
    uint32_t count = 0;
    for (const JPH::Wheel *wheel : vehicle->constraint->GetWheels())
        if (wheel->HasContact()) ++count;
    return count;
}

/// The engine's speed, revolutions per minute.
JPC_API float JPC_ZG_Vehicle_GetEngineRPM(const void *in_vehicle)
{
    const ZgVehicle *vehicle = static_cast<const ZgVehicle *>(in_vehicle);
    const JPH::VehicleController *controller = vehicle->constraint->GetController();
    return vehicle->layout == JPC_ZG_LAYOUT_TRACKED
        ? static_cast<const JPH::TrackedVehicleController *>(controller)->GetEngine().GetCurrentRPM()
        : static_cast<const JPH::WheeledVehicleController *>(controller)->GetEngine().GetCurrentRPM();
}

/// The gear the automatic gearbox is in: negative is reverse, 0 neutral.
JPC_API int32_t JPC_ZG_Vehicle_GetGear(const void *in_vehicle)
{
    const ZgVehicle *vehicle = static_cast<const ZgVehicle *>(in_vehicle);
    const JPH::VehicleController *controller = vehicle->constraint->GetController();
    return vehicle->layout == JPC_ZG_LAYOUT_TRACKED
        ? static_cast<const JPH::TrackedVehicleController *>(controller)->GetTransmission().GetCurrentGear()
        : static_cast<const JPH::WheeledVehicleController *>(controller)->GetTransmission().GetCurrentGear();
}

// ─── Body retuning, Character hooks, and Spatial Queries ───────────────────────

/// Recompute mass + inertia for a dynamic body after `RigidBody.mass` changes.
JPC_API void JPC_ZG_Body_SetMass(JPC_PhysicsSystem *in_system, uint32_t in_body_id, float in_mass)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    JPH::BodyLockWrite lock(system->GetBodyLockInterfaceNoLock(), JPH::BodyID(in_body_id));
    if (!lock.Succeeded()) return;
    JPH::Body &body = lock.GetBody();
    if (!body.IsDynamic()) return;
    JPH::MotionProperties *motion = body.GetMotionProperties();
    if (!motion) return;
    JPH::MassProperties props = body.GetShape()->GetMassProperties();
    props.ScaleToMass(in_mass > 0.001f ? in_mass : 0.001f);
    motion->SetMassProperties(motion->GetAllowedDOFs(), props);
}

/// Toggle continuous collision detection (`LinearCast` vs `Discrete`) on a dynamic body.
JPC_API void JPC_ZG_Body_SetMotionQuality(JPC_PhysicsSystem *in_system, uint32_t in_body_id, bool in_linear_cast)
{
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    system->GetBodyInterfaceNoLock().SetMotionQuality(
        JPH::BodyID(in_body_id),
        in_linear_cast ? JPH::EMotionQuality::LinearCast : JPH::EMotionQuality::Discrete);
}

} // extern "C"

typedef bool (*JPC_ZG_CharValidateFn)(void *ctx, uint32_t body_id, const float char_pos[3], const float char_vel[3]);

class ZgCharacterListener final : public JPH::CharacterContactListener
{
public:
    ZgCharacterListener(JPC_ZG_CharValidateFn in_cb, void *in_ctx) : mCb(in_cb), mCtx(in_ctx) {}

    bool OnContactValidate(const JPH::CharacterVirtual *inCharacter, const JPH::BodyID &inBodyID2, const JPH::SubShapeID &) override
    {
        if (!mCb) return true;
        const JPH::RVec3 pos = inCharacter->GetPosition();
        const JPH::Vec3 vel = inCharacter->GetLinearVelocity();
        const float p[3] = { float(pos.GetX()), float(pos.GetY()), float(pos.GetZ()) };
        const float v[3] = { vel.GetX(), vel.GetY(), vel.GetZ() };
        return mCb(mCtx, inBodyID2.GetIndexAndSequenceNumber(), p, v);
    }

private:
    JPC_ZG_CharValidateFn mCb;
    void *mCtx;
};

typedef bool (*JPC_ZG_BodyAcceptFn)(void *ctx, uint32_t body_id, uint16_t object_layer, bool is_sensor);

class ZgQueryBodyFilter final : public JPH::BodyFilter
{
public:
    ZgQueryBodyFilter(JPC_ZG_BodyAcceptFn in_cb, void *in_ctx) : mCb(in_cb), mCtx(in_ctx) {}

    bool ShouldCollide(const JPH::BodyID &) const override { return true; }

    bool ShouldCollideLocked(const JPH::Body &inBody) const override
    {
        if (!mCb) return true;
        return mCb(mCtx, inBody.GetID().GetIndexAndSequenceNumber(), uint16_t(inBody.GetObjectLayer()), inBody.IsSensor());
    }

private:
    JPC_ZG_BodyAcceptFn mCb;
    void *mCtx;
};

extern "C" {

/// Attach a C++ contact validation listener to a CharacterVirtual (e.g. one-way platforms).
JPC_API void *JPC_ZG_Character_SetValidateCallback(JPC_CharacterVirtual *in_character, JPC_ZG_CharValidateFn in_cb, void *in_ctx)
{
    JPH::CharacterVirtual *character = reinterpret_cast<JPH::CharacterVirtual *>(in_character);
    ZgCharacterListener *listener = new ZgCharacterListener(in_cb, in_ctx);
    character->SetListener(listener);
    return listener;
}

/// Detach and free a listener created by `JPC_ZG_Character_SetValidateCallback`.
JPC_API void JPC_ZG_Character_DestroyListener(JPC_CharacterVirtual *in_character, void *in_listener)
{
    if (in_character)
        reinterpret_cast<JPH::CharacterVirtual *>(in_character)->SetListener(nullptr);
    delete static_cast<ZgCharacterListener *>(in_listener);
}

/// Triangles against triangles: Jolt has no such test, so a moving mesh passes
/// through another one. Its own stand-in says so with a failed assertion,
/// which would stop a Debug build at a collider somebody's scene can ask for;
/// the engine says it as a warning instead. Call once the types are registered.
JPC_API void JPC_ZG_AllowMeshPairs(void)
{
    const JPH::EShapeSubType triangles[] = { JPH::EShapeSubType::Mesh, JPH::EShapeSubType::HeightField, JPH::EShapeSubType::Plane };
    for (JPH::EShapeSubType first : triangles)
        for (JPH::EShapeSubType second : triangles)
        {
            JPH::CollisionDispatch::sRegisterCollideShape(first, second, [](const JPH::Shape *, const JPH::Shape *, JPH::Vec3Arg, JPH::Vec3Arg, JPH::Mat44Arg, JPH::Mat44Arg, const JPH::SubShapeIDCreator &, const JPH::SubShapeIDCreator &, const JPH::CollideShapeSettings &, JPH::CollideShapeCollector &, const JPH::ShapeFilter &) {});
            JPH::CollisionDispatch::sRegisterCastShape(first, second, [](const JPH::ShapeCast &, const JPH::ShapeCastSettings &, const JPH::Shape *, JPH::Vec3Arg, const JPH::ShapeFilter &, JPH::Mat44Arg, const JPH::SubShapeIDCreator &, const JPH::SubShapeIDCreator &, JPH::CastShapeCollector &) {});
        }
}

/// The settings of a character Jolt otherwise reads once, when it is made.
JPC_API void JPC_ZG_Character_SetTuning(JPC_CharacterVirtual *in_character, float in_max_slope, float in_mass)
{
    JPH::CharacterVirtual *character = reinterpret_cast<JPH::CharacterVirtual *>(in_character);
    character->SetMaxSlopeAngle(in_max_slope);
    character->SetMass(in_mass);
}

/// Give a character another capsule where it stands (crouching and standing up
/// again). With `in_max_penetration` the new shape is tried against the world
/// first, through the same two filters its own step uses, and refused (false,
/// nothing changed) when it would be deeper than that inside something solid;
/// a negative one swaps without looking. The character takes its own reference.
JPC_API bool JPC_ZG_Character_SetShape(
    JPC_CharacterVirtual *in_character,
    const JPC_Shape *in_shape,
    float in_max_penetration,
    const void *in_object_layer_filter,
    const void *in_body_filter)
{
    JPH::CharacterVirtual *character = reinterpret_cast<JPH::CharacterVirtual *>(in_character);
    const JPH::BroadPhaseLayerFilter broad_phase_layer_filter{};
    const JPH::ObjectLayerFilter object_layer_filter{};
    const JPH::BodyFilter body_filter{};
    const JPH::ShapeFilter shape_filter{};
    JPH::TempAllocatorMalloc allocator;
    return character->SetShape(
        reinterpret_cast<const JPH::Shape *>(in_shape),
        in_max_penetration < 0.0f ? FLT_MAX : in_max_penetration,
        broad_phase_layer_filter,
        in_object_layer_filter != nullptr ? *static_cast<const JPH::ObjectLayerFilter *>(in_object_layer_filter) : object_layer_filter,
        in_body_filter != nullptr ? *static_cast<const JPH::BodyFilter *>(in_body_filter) : body_filter,
        shape_filter,
        allocator);
}

/// Read the solver's own ground body id and surface normal when grounded.
JPC_API bool JPC_ZG_Character_GetGround(const JPC_CharacterVirtual *in_character, uint32_t *out_body_id, float out_normal[3])
{
    const JPH::CharacterVirtual *character = reinterpret_cast<const JPH::CharacterVirtual *>(in_character);
    const JPH::BodyID id = character->GetGroundBodyID();
    if (id.IsInvalid()) return false;
    const JPH::Vec3 normal = character->GetGroundNormal();
    *out_body_id = id.GetIndexAndSequenceNumber();
    out_normal[0] = normal.GetX();
    out_normal[1] = normal.GetY();
    out_normal[2] = normal.GetZ();
    return true;
}

/// Find the strongest non-floor, non-ceiling solid wall contact on a CharacterVirtual.
JPC_API bool JPC_ZG_Character_GetWall(const JPC_CharacterVirtual *in_character, float in_max_slope_cos, uint32_t *out_body_id, float out_normal[3])
{
    const JPH::CharacterVirtual *character = reinterpret_cast<const JPH::CharacterVirtual *>(in_character);
    bool found = false;
    uint32_t best_id = 0;
    JPH::Vec3 best_normal = JPH::Vec3::sZero();
    float best_horiz = -1.0f;
    for (const JPH::CharacterVirtual::Contact &contact : character->GetActiveContacts())
    {
        if (contact.mIsSensorB || contact.mBodyB.IsInvalid()) continue;
        const JPH::Vec3 n = contact.mContactNormal;
        if (n.GetY() >= in_max_slope_cos || n.GetY() <= -0.7f) continue;
        const float horiz = std::sqrt(n.GetX() * n.GetX() + n.GetZ() * n.GetZ());
        const uint32_t raw_id = contact.mBodyB.GetIndexAndSequenceNumber();
        if (!found || horiz > best_horiz + 1e-4f || (std::abs(horiz - best_horiz) <= 1e-4f && raw_id < best_id))
        {
            found = true;
            best_horiz = horiz;
            best_id = raw_id;
            best_normal = n;
        }
    }
    if (!found) return false;
    *out_body_id = best_id;
    out_normal[0] = best_normal.GetX();
    out_normal[1] = best_normal.GetY();
    out_normal[2] = best_normal.GetZ();
    return true;
}

// ─── What a query will build a shape from ────────────────────────────────────
// The Zig door (`physics/world.zig` -> `door`) already refuses or clamps what a
// script hands it; these are the same rules again for any other caller, because
// Jolt's own checks are asserts (`SphereShape`'s `inRadius > 0`, `Mat44::sRotation`'s
// normalized quaternion) that abort in a Debug build and are gone in a release one.

/// The longest radius, half extent or distance a query takes (`world.zig` `query_limit`).
static constexpr float zg_query_limit = 1.0e6f;

static bool zgFinite3(const float in_v[3])
{
    return std::isfinite(in_v[0]) && std::isfinite(in_v[1]) && std::isfinite(in_v[2]);
}

/// A radius or distance: false for NaN, infinity, zero or less (NaN fails `> 0`);
/// otherwise clamped to `zg_query_limit`.
static bool zgQueryLength(float in_value, float &out_value)
{
    if (!(in_value > 0.0f) || !std::isfinite(in_value)) return false;
    out_value = std::min(in_value, zg_query_limit);
    return true;
}

/// A cast's direction scaled to `in_max_distance`: false when it has no length
/// or is not finite.
static bool zgCastTranslation(const float in_direction[3], float in_max_distance, JPH::Vec3 &out_translation)
{
    if (!zgFinite3(in_direction)) return false;
    const float len = std::sqrt(in_direction[0] * in_direction[0] + in_direction[1] * in_direction[1] + in_direction[2] * in_direction[2]);
    if (!(len >= 1e-6f) || !std::isfinite(len)) return false;
    const float scale = in_max_distance / len;
    out_translation = JPH::Vec3(in_direction[0] * scale, in_direction[1] * scale, in_direction[2] * scale);
    return true;
}

/// `in_rotation` (xyzw) at unit length, measured in double so lanes of 1e30
/// do not overflow to an infinite length; identity when it is not finite or
/// has no length.
static JPH::Quat zgUnitQuat(const float in_rotation[4])
{
    const double x = in_rotation[0], y = in_rotation[1], z = in_rotation[2], w = in_rotation[3];
    const double length_sq = x * x + y * y + z * z + w * w;
    if (!std::isfinite(length_sq) || length_sq < 1e-6) return JPH::Quat::sIdentity();
    const double inverse = 1.0 / std::sqrt(length_sq);
    return JPH::Quat(float(x * inverse), float(y * inverse), float(z * inverse), float(w * inverse));
}

/// A box half extent: NaN and infinity refused by the caller (`zgFinite3`),
/// then at least 1 mm and at most `zg_query_limit`.
static float zgHalfExtent(float in_value)
{
    return std::clamp(in_value, 0.001f, zg_query_limit);
}

/// Cast a ray collecting all hits along it, sorted closest first.
JPC_API uint32_t JPC_ZG_Query_RaycastAll(
    const JPC_PhysicsSystem *in_system,
    const float in_origin[3],
    const float in_direction[3],
    float in_max_distance,
    JPC_ZG_BodyAcceptFn in_accept,
    void *in_ctx,
    JPC_ZG_QueryHit *out_hits,
    uint32_t in_max_hits)
{
    float max_distance;
    JPH::Vec3 translation;
    if (in_max_hits == 0 || !zgQueryLength(in_max_distance, max_distance)) return 0;
    if (!zgFinite3(in_origin) || !zgCastTranslation(in_direction, max_distance, translation)) return 0;
    const JPH::RRayCast ray(JPH::RVec3(in_origin[0], in_origin[1], in_origin[2]), translation);
    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    JPH::RayCastSettings settings;
    settings.mTreatConvexAsSolid = true;
    JPH::AllHitCollisionCollector<JPH::CastRayCollector> collector;
    ZgQueryBodyFilter body_filter(in_accept, in_ctx);
    system->GetNarrowPhaseQueryNoLock().CastRay(ray, settings, collector, {}, {}, body_filter);
    std::sort(collector.mHits.begin(), collector.mHits.end(), [](const JPH::RayCastResult &a, const JPH::RayCastResult &b) {
        if (a.mFraction != b.mFraction) return a.mFraction < b.mFraction;
        return a.mBodyID.GetIndexAndSequenceNumber() < b.mBodyID.GetIndexAndSequenceNumber();
    });

    uint32_t written = 0;
    const JPH::BodyLockInterfaceNoLock &lock_iface = system->GetBodyLockInterfaceNoLock();
    for (const JPH::RayCastResult &hit : collector.mHits)
    {
        if (written >= in_max_hits) break;
        const JPH::RVec3 pt = ray.GetPointOnRay(hit.mFraction);
        JPH::Vec3 normal = JPH::Vec3::sAxisY();
        {
            JPH::BodyLockRead lock(lock_iface, hit.mBodyID);
            if (lock.Succeeded())
                normal = lock.GetBody().GetWorldSpaceSurfaceNormal(hit.mSubShapeID2, pt);
        }
        out_hits[written].body_id = hit.mBodyID.GetIndexAndSequenceNumber();
        out_hits[written].point[0] = float(pt.GetX());
        out_hits[written].point[1] = float(pt.GetY());
        out_hits[written].point[2] = float(pt.GetZ());
        out_hits[written].normal[0] = normal.GetX();
        out_hits[written].normal[1] = normal.GetY();
        out_hits[written].normal[2] = normal.GetZ();
        out_hits[written].distance = hit.mFraction * max_distance;
        ++written;
    }
    return written;
}

/// Sweep a sphere along a line and return the closest hit.
JPC_API bool JPC_ZG_Query_SphereCast(
    const JPC_PhysicsSystem *in_system,
    const float in_origin[3],
    float in_radius,
    const float in_direction[3],
    float in_max_distance,
    JPC_ZG_BodyAcceptFn in_accept,
    void *in_ctx,
    JPC_ZG_QueryHit *out_hit)
{
    float radius;
    float max_distance;
    JPH::Vec3 translation;
    if (!zgQueryLength(in_radius, radius) || !zgQueryLength(in_max_distance, max_distance)) return false;
    if (!zgFinite3(in_origin) || !zgCastTranslation(in_direction, max_distance, translation)) return false;
    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    JPH::RefConst<JPH::Shape> sphere = new JPH::SphereShape(radius);
    const JPH::RVec3 start(in_origin[0], in_origin[1], in_origin[2]);
    const JPH::RShapeCast cast = JPH::RShapeCast::sFromWorldTransform(
        sphere,
        JPH::Vec3::sReplicate(1.0f),
        JPH::RMat44::sTranslation(start),
        translation);
    JPH::ShapeCastSettings settings;
    JPH::ClosestHitCollisionCollector<JPH::CastShapeCollector> collector;
    ZgQueryBodyFilter body_filter(in_accept, in_ctx);
    system->GetNarrowPhaseQueryNoLock().CastShape(cast, settings, start, collector, {}, {}, body_filter);
    if (!collector.HadHit()) return false;
    const JPH::ShapeCastResult &hit = collector.mHit;
    const JPH::RVec3 pt = start + JPH::RVec3(hit.mContactPointOn2);
    const JPH::Vec3 normal = (-hit.mPenetrationAxis).NormalizedOr(JPH::Vec3::sAxisY());
    out_hit->body_id = hit.mBodyID2.GetIndexAndSequenceNumber();
    out_hit->point[0] = float(pt.GetX());
    out_hit->point[1] = float(pt.GetY());
    out_hit->point[2] = float(pt.GetZ());
    out_hit->normal[0] = normal.GetX();
    out_hit->normal[1] = normal.GetY();
    out_hit->normal[2] = normal.GetZ();
    out_hit->distance = hit.mFraction * max_distance;
    return true;
}

/// The unique body ids in `in_collector`, lowest first, at most `in_max_bodies`
/// of them. Sorted before the cap, so which bodies a full answer keeps does not
/// depend on the order the broad phase's tree visited them in.
static uint32_t zgCollectUniqueBodies(
    const JPH::AllHitCollisionCollector<JPH::CollideShapeCollector> &in_collector,
    uint32_t *out_body_ids,
    uint32_t in_max_bodies)
{
    JPH::Array<uint32_t> ids;
    ids.reserve(in_collector.mHits.size());
    for (const JPH::CollideShapeResult &hit : in_collector.mHits)
        ids.push_back(hit.mBodyID2.GetIndexAndSequenceNumber());
    std::sort(ids.begin(), ids.end());
    ids.erase(std::unique(ids.begin(), ids.end()), ids.end());
    const uint32_t written = std::min<uint32_t>(uint32_t(ids.size()), in_max_bodies);
    std::copy(ids.begin(), ids.begin() + written, out_body_ids);
    return written;
}

/// Collect all body ids overlapping a sphere at `in_center` with `in_radius`.
JPC_API uint32_t JPC_ZG_Query_OverlapSphere(
    const JPC_PhysicsSystem *in_system,
    const float in_center[3],
    float in_radius,
    JPC_ZG_BodyAcceptFn in_accept,
    void *in_ctx,
    uint32_t *out_body_ids,
    uint32_t in_max_bodies)
{
    float radius;
    if (in_max_bodies == 0 || !zgQueryLength(in_radius, radius) || !zgFinite3(in_center)) return 0;
    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    JPH::RefConst<JPH::Shape> sphere = new JPH::SphereShape(radius);
    const JPH::RVec3 center(in_center[0], in_center[1], in_center[2]);
    JPH::CollideShapeSettings settings;
    JPH::AllHitCollisionCollector<JPH::CollideShapeCollector> collector;
    ZgQueryBodyFilter body_filter(in_accept, in_ctx);
    system->GetNarrowPhaseQueryNoLock().CollideShape(
        sphere, JPH::Vec3::sReplicate(1.0f), JPH::RMat44::sTranslation(center), settings, center, collector, {}, {}, body_filter);
    return zgCollectUniqueBodies(collector, out_body_ids, in_max_bodies);
}

/// Collect all body ids overlapping an oriented box at `in_center`, `in_half_extents`, `in_rotation` (xyzw).
JPC_API uint32_t JPC_ZG_Query_OverlapBox(
    const JPC_PhysicsSystem *in_system,
    const float in_center[3],
    const float in_half_extents[3],
    const float in_rotation[4],
    JPC_ZG_BodyAcceptFn in_accept,
    void *in_ctx,
    uint32_t *out_body_ids,
    uint32_t in_max_bodies)
{
    if (in_max_bodies == 0 || !zgFinite3(in_center) || !zgFinite3(in_half_extents)) return 0;
    const float hx = zgHalfExtent(in_half_extents[0]);
    const float hy = zgHalfExtent(in_half_extents[1]);
    const float hz = zgHalfExtent(in_half_extents[2]);
    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    JPH::RefConst<JPH::Shape> box = new JPH::BoxShape(JPH::Vec3(hx, hy, hz), 0.0f);
    const JPH::RVec3 center(in_center[0], in_center[1], in_center[2]);
    const JPH::Quat rot = zgUnitQuat(in_rotation);
    JPH::CollideShapeSettings settings;
    JPH::AllHitCollisionCollector<JPH::CollideShapeCollector> collector;
    ZgQueryBodyFilter body_filter(in_accept, in_ctx);
    system->GetNarrowPhaseQueryNoLock().CollideShape(
        box, JPH::Vec3::sReplicate(1.0f), JPH::RMat44::sRotationTranslation(rot, center), settings, center, collector, {}, {}, body_filter);
    return zgCollectUniqueBodies(collector, out_body_ids, in_max_bodies);
}

/// A height field from 16-bit samples (zigame's `physics/jolt_height_field.zig`):
/// Jolt's settings are filled from them here, so the largest map is never held
/// as floats twice. `in_side` samples a side, row after row from -Z, each from
/// -X; `in_square` (a power of two of `in_block_size` blocks) is the square Jolt
/// is given, with no ground past the map. A sample's place is `in_offset` plus
/// its column and row times `in_scale`, its height the sample times `in_scale[1]`.
/// `in_openings` are squares with no ground, `in_opening_count` times the first
/// column, the first row and the quads a side; along the inside of each edge one
/// quad of ground stays, sinking to `in_sunk` samples under the map.
/// Null when Jolt refuses it. The caller owns the one reference.
JPC_API JPC_Shape *JPC_ZG_HeightField_Create(
    const uint16_t *in_samples,
    uint32_t in_side,
    uint32_t in_square,
    uint32_t in_block_size,
    uint32_t in_bits_per_sample,
    const float in_offset[3],
    const float in_scale[3],
    const uint32_t *in_openings,
    uint32_t in_opening_count,
    float in_sunk)
{
    if (in_samples == nullptr || in_side < 2 || in_square < in_side) return nullptr;
    JPH::Ref<JPH::HeightFieldShapeSettings> settings = new JPH::HeightFieldShapeSettings();
    settings->mOffset = JPH::Vec3(in_offset[0], in_offset[1], in_offset[2]);
    settings->mScale = JPH::Vec3(in_scale[0], in_scale[1], in_scale[2]);
    settings->mSampleCount = in_square;
    settings->mBlockSize = in_block_size;
    settings->mBitsPerSample = in_bits_per_sample;
    settings->mHeightSamples.resize(size_t(in_square) * in_square, JPH::HeightFieldShapeConstants::cNoCollisionValue);
    for (uint32_t row = 0; row < in_side; ++row)
    {
        const uint16_t *from = in_samples + size_t(row) * in_side;
        float *to = settings->mHeightSamples.data() + size_t(row) * in_square;
        for (uint32_t column = 0; column < in_side; ++column)
            to[column] = float(from[column]);
    }
    for (uint32_t opening = 0; opening < in_opening_count; ++opening)
    {
        const uint32_t *square = in_openings + size_t(opening) * 3;
        const uint32_t quads = square[2];
        if (quads < 2 || square[0] + quads >= in_side || square[1] + quads >= in_side) continue;
        for (uint32_t down = 1; down < quads; ++down)
        {
            float *line = settings->mHeightSamples.data() + size_t(square[1] + down) * in_square + square[0];
            for (uint32_t across = 1; across < quads; ++across)
            {
                const bool edge = down == 1 || across == 1 || down == quads - 1 || across == quads - 1;
                line[across] = edge ? line[across] - in_sunk : JPH::HeightFieldShapeConstants::cNoCollisionValue;
            }
        }
    }
    JPH::ShapeSettings::ShapeResult result = settings->Create();
    if (result.HasError()) return nullptr;
    JPH::Shape *shape = const_cast<JPH::Shape *>(result.Get().GetPtr());
    shape->AddRef();
    return reinterpret_cast<JPC_Shape *>(shape);
}

/// What a mesh `JPC_ZG_GroundMesh_Create` made with marks carries as its shape's
/// own number.
static constexpr JPH::uint64 ground_mark = 0x7A67'4772'6F75'6E64ull;

/// Whether a hit on an edge or a corner that ground has on its border counts
/// (`InternalEdgeRemovingCollector::sKeepsHit`). The other mesh's own triangles
/// hold what is over them, so this one is left with the hits between the slant of
/// its triangle and the ground's at the border. Those have to count: where the
/// ground bends down there, no triangle of either mesh faces them.
static bool groundKeepsHit(const JPH::Shape *in_shape, const JPH::CollideShapeResult &in_hit, JPH::uint in_from, JPH::uint in_to)
{
    if (in_shape->GetUserData() != ground_mark || in_hit.mShape2Face.size() != 3) return true;
    const uint32_t mark = static_cast<const JPH::MeshShape *>(in_shape)->GetMaterialIndex(in_hit.mSubShapeID2);
    const uint32_t corners = (1u << in_from) | (1u << in_to);
    if ((mark & corners) != corners) return true;
    // The cosine of the widest angle between the triangle and a hit that counts,
    // by how far the ground bends (`physics/ground_border.zig`): none, 4 and 10.5
    // degrees, any.
    static constexpr float least[4] = { 1.0f, 0.99756405f, 0.98325491f, -2.0f };
    const JPH::Vec3 slant = (in_hit.mShape2Face[1] - in_hit.mShape2Face[0]).Cross(in_hit.mShape2Face[2] - in_hit.mShape2Face[0]);
    return -slant.Dot(in_hit.mPenetrationAxis) >= least[mark >> 3] * slant.Length() * in_hit.mPenetrationAxis.Length();
}

/// Have the marks of ground meshes read. Once Jolt is up, before anything moves.
JPC_API void JPC_ZG_GroundMesh_Init(void)
{
    JPH::InternalEdgeRemovingCollector::sKeepsHit = groundKeepsHit;
}

/// A mesh of ground that other meshes may go on from. `in_marks` has a byte a
/// triangle (`physics/ground_border.zig`): bits 0 to 2 for its corners on the
/// border, bits 3 and 4 for how far the ground bends down there. A body that has
/// `mEnhancedInternalEdgeRemoval` then feels no edge between the two. Null: the
/// edges of the mesh are its own. One reference, the caller's.
JPC_API JPC_Shape *JPC_ZG_GroundMesh_Create(
    const void *in_vertices,
    uint32_t in_vertex_count,
    uint32_t in_vertex_size,
    const uint32_t *in_indices,
    uint32_t in_index_count,
    const uint8_t *in_marks)
{
    if (in_vertices == nullptr || in_indices == nullptr || in_vertex_count < 3 || in_index_count < 3) return nullptr;
    JPH::VertexList vertices;
    vertices.reserve(in_vertex_count);
    for (uint32_t index = 0; index < in_vertex_count; ++index)
    {
        const float *place = reinterpret_cast<const float *>(static_cast<const uint8_t *>(in_vertices) + size_t(index) * in_vertex_size);
        vertices.push_back(JPH::Float3(place[0], place[1], place[2]));
    }
    const uint32_t count = in_index_count / 3;
    JPH::IndexedTriangleList triangles;
    triangles.reserve(count);
    for (uint32_t index = 0; index < count; ++index)
    {
        const uint32_t *corners = in_indices + size_t(index) * 3;
        triangles.push_back(JPH::IndexedTriangle(corners[0], corners[1], corners[2], in_marks != nullptr ? in_marks[index] & 31u : 0u));
    }
    // A mark is the number of a material, of which a mesh has at most 32. They are
    // all the one every mesh has.
    JPH::PhysicsMaterialList materials;
    if (in_marks != nullptr) materials.resize(32, JPH::PhysicsMaterial::sDefault);
    JPH::Ref<JPH::MeshShapeSettings> settings = new JPH::MeshShapeSettings(std::move(vertices), std::move(triangles), std::move(materials));
    if (in_marks != nullptr) settings->mUserData = ground_mark;
    // Slivers go by the size of the whole mesh, which is another one once some
    // of them went.
    for (size_t before = 0; before != settings->mIndexedTriangles.size();)
    {
        before = settings->mIndexedTriangles.size();
        settings->Sanitize();
    }
    JPH::ShapeSettings::ShapeResult result = settings->Create();
    if (result.HasError()) return nullptr;
    JPH::Shape *shape = const_cast<JPH::Shape *>(result.Get().GetPtr());
    shape->AddRef();
    return reinterpret_cast<JPC_Shape *>(shape);
}

/// Whether a body of one broad phase layer touches a box within the next
/// `in_dt` seconds: its bounds, carried along by the velocity it has, against
/// the box grown by `in_margin` (`JoltWorld.movingNear`). The broad phase only
/// says which bodies to look at, so its tree, which grows looser until the next
/// rebuild, never changes the answer.
JPC_API bool JPC_ZG_System_MovingInBox(
    const JPC_PhysicsSystem *in_system,
    uint8_t in_broad_phase_layer,
    const float in_min[3],
    const float in_max[3],
    float in_dt,
    float in_margin)
{
    class Collector final : public JPH::CollideShapeBodyCollector
    {
    public:
        Collector(const JPH::BodyLockInterface &in_bodies, const JPH::AABox &in_box, float in_dt)
            : mBodies(in_bodies), mBox(in_box), mDt(in_dt) {}

        void AddHit(const JPH::BodyID &inBodyID) override
        {
            const JPH::Body *body = mBodies.TryGetBody(inBodyID);
            if (body == nullptr || body->IsStatic()) return;
            JPH::AABox bounds = body->GetWorldSpaceBounds();
            JPH::AABox after = bounds;
            after.Translate(body->GetLinearVelocity() * mDt);
            bounds.Encapsulate(after);
            if (!bounds.Overlaps(mBox)) return;
            mFound = true;
            ForceEarlyOut();
        }

        bool mFound = false;

    private:
        const JPH::BodyLockInterface &mBodies;
        JPH::AABox mBox;
        float mDt;
    };

    if (!zgFinite3(in_min) || !zgFinite3(in_max)) return false;
    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    JPH::AABox box(JPH::Vec3(in_min[0], in_min[1], in_min[2]), JPH::Vec3(in_max[0], in_max[1], in_max[2]));
    box.ExpandBy(JPH::Vec3::sReplicate(in_margin));
    Collector collector(system->GetBodyLockInterfaceNoLock(), box, in_dt);
    // As far as the fastest body Jolt allows goes in that time.
    JPH::AABox around = box;
    around.ExpandBy(JPH::Vec3::sReplicate(JPH::BodyCreationSettings().mMaxLinearVelocity * in_dt));
    const JPH::SpecifiedBroadPhaseLayerFilter layer{ JPH::BroadPhaseLayer(in_broad_phase_layer) };
    system->GetBroadPhaseQuery().CollideAABox(around, collector, layer, JPH::ObjectLayerFilter());
    return collector.mFound;
}

/// The bytes a shape holds, by Jolt's own count (`Shape::GetStats`).
JPC_API uint64_t JPC_ZG_Shape_SizeBytes(const JPC_Shape *in_shape)
{
    if (in_shape == nullptr) return 0;
    return uint64_t(reinterpret_cast<const JPH::Shape *>(in_shape)->GetStats().mSizeBytes);
}

} // extern "C"

// ─── What grows (src/physics/growth.zig) ────────────────────────────────────────

/// One thing that grows, in the space of the body it is part of (48 bytes, flat
/// ABI): a form a metre each way, scaled, turned and put there. `width` is how
/// far across it is.
typedef struct JPC_ZG_Grown
{
    float position[3];
    float rotation[4];
    float scale[3];
    uint32_t form;
    float width;
} JPC_ZG_Grown;
static_assert(sizeof(JPC_ZG_Grown) == 48, "flat ABI");

/// The high half of the user data of a shape of grown things. The low half is the
/// bits of how far across it is: a thing's `width`, and for all of them together
/// more than anybody asks for.
static constexpr uint32_t grown_mark = 0x7A67'6772u;

static JPH::uint64 zgGrownData(float in_width)
{
    uint32_t bits;
    std::memcpy(&bits, &in_width, sizeof(bits));
    return (JPH::uint64(grown_mark) << 32) | bits;
}

static float zgGrownWidth(const JPH::Shape *in_shape)
{
    const uint32_t bits = uint32_t(in_shape->GetUserData());
    float width;
    std::memcpy(&width, &bits, sizeof(width));
    return width;
}

/// Whether a shape is one of grown things: asked of a body's own.
static bool zgIsGrown(const JPH::Shape *in_shape)
{
    return uint32_t(in_shape->GetUserData() >> 32) == grown_mark;
}

extern "C" {

JPC_API uint32_t JPC_ZG_GrownSize(void)
{
    return uint32_t(sizeof(JPC_ZG_Grown));
}

/// Things that grow as one shape for one static body. `in_forms` are the shapes
/// they are made from, shared by every such shape. Any thread. Null when Jolt
/// refuses one of them; one reference, the caller's.
JPC_API JPC_Shape *JPC_ZG_Growth_Create(
    const JPC_Shape *const *in_forms,
    uint32_t in_form_count,
    const JPC_ZG_Grown *in_things,
    uint32_t in_count)
{
    if (in_forms == nullptr || in_things == nullptr || in_count == 0) return nullptr;
    JPH::Ref<JPH::StaticCompoundShapeSettings> settings = new JPH::StaticCompoundShapeSettings();
    settings->mSubShapes.reserve(in_count);
    for (uint32_t index = 0; index < in_count; ++index)
    {
        const JPC_ZG_Grown &thing = in_things[index];
        if (thing.form >= in_form_count || in_forms[thing.form] == nullptr) return nullptr;
        const JPH::Shape *form = reinterpret_cast<const JPH::Shape *>(in_forms[thing.form]);
        const JPH::Vec3 scale(thing.scale[0], thing.scale[1], thing.scale[2]);
        if (!form->IsValidScale(scale)) return nullptr;
        // Wrapped even at a scale of 1: its width is its own.
        JPH::Ref<JPH::Shape> scaled = new JPH::ScaledShape(form, scale);
        scaled->SetUserData(zgGrownData(thing.width));
        const JPH::Quat rotation(thing.rotation[0], thing.rotation[1], thing.rotation[2], thing.rotation[3]);
        settings->AddShape(JPH::Vec3(thing.position[0], thing.position[1], thing.position[2]), rotation.Normalized(), scaled);
    }
    JPH::ShapeSettings::ShapeResult result = settings->Create();
    if (result.HasError()) return nullptr;
    JPH::Shape *shape = const_cast<JPH::Shape *>(result.Get().GetPtr());
    // One thing alone, straight and in the middle, is the whole.
    if (!zgIsGrown(shape)) shape->SetUserData(zgGrownData(FLT_MAX));
    shape->AddRef();
    return reinterpret_cast<JPC_Shape *>(shape);
}

JPC_API bool JPC_ZG_Shape_IsGrown(const JPC_Shape *in_shape)
{
    return in_shape != nullptr && zgIsGrown(reinterpret_cast<const JPH::Shape *>(in_shape));
}

/// The nearest grown thing at least `in_min_width` across on the line from
/// `in_from`, `in_along` long, as the share of the way. Things of the bodies
/// `in_accept` refuses are not looked at.
JPC_API bool JPC_ZG_Query_CastGrown(
    const JPC_PhysicsSystem *in_system,
    const float in_from[3],
    const float in_along[3],
    float in_min_width,
    JPC_ZG_BodyAcceptFn in_accept,
    void *in_ctx,
    float *out_share)
{
    if (!zgFinite3(in_from) || !zgFinite3(in_along)) return false;

    class Bodies final : public JPH::BodyFilter
    {
    public:
        Bodies(JPC_ZG_BodyAcceptFn in_accept, void *in_ctx) : mAccept(in_accept), mCtx(in_ctx) {}

        bool ShouldCollideLocked(const JPH::Body &inBody) const override
        {
            return inBody.IsStatic() && zgIsGrown(inBody.GetShape())
                && (mAccept == nullptr || mAccept(mCtx, inBody.GetID().GetIndexAndSequenceNumber(), uint16_t(inBody.GetObjectLayer()), inBody.IsSensor()));
        }

    private:
        JPC_ZG_BodyAcceptFn mAccept;
        void *mCtx;
    };

    class Wide final : public JPH::ShapeFilter
    {
    public:
        explicit Wide(float in_least) : mLeast(in_least) {}

        bool ShouldCollide(const JPH::Shape *inShape, const JPH::SubShapeID &) const override
        {
            // A form itself has no mark: what is asked is the one around it.
            return !zgIsGrown(inShape) || zgGrownWidth(inShape) >= mLeast;
        }

    private:
        float mLeast;
    };

    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    const JPH::RRayCast ray(JPH::RVec3(in_from[0], in_from[1], in_from[2]), JPH::Vec3(in_along[0], in_along[1], in_along[2]));
    const Bodies bodies(in_accept, in_ctx);
    const Wide wide(in_min_width);
    JPH::ClosestHitCollisionCollector<JPH::CastRayCollector> nearest;
    system->GetNarrowPhaseQueryNoLock().CastRay(ray, JPH::RayCastSettings(), nearest, {}, {}, bodies, wide);
    if (!nearest.HadHit()) return false;
    *out_share = nearest.mHit.mFraction;
    return true;
}

/// The box every body that moves by itself is in over the next `in_dt` seconds at
/// the speed it has, asleep or not, in the order of the bodies' numbers: how many
/// there are, `in_most` of them written, low corner first.
JPC_API uint32_t JPC_ZG_System_MovingBoxes(const JPC_PhysicsSystem *in_system, float in_dt, float (*out_boxes)[6], uint32_t in_most)
{
    const JPH::PhysicsSystem *system = reinterpret_cast<const JPH::PhysicsSystem *>(in_system);
    const JPH::BodyLockInterface &bodies = system->GetBodyLockInterfaceNoLock();
    JPH::BodyIDVector ids;
    system->GetBodies(ids);
    uint32_t count = 0;
    for (const JPH::BodyID &id : ids)
    {
        const JPH::Body *body = bodies.TryGetBody(id);
        if (body == nullptr || !body->IsDynamic() || !body->IsInBroadPhase()) continue;
        JPH::AABox bounds = body->GetWorldSpaceBounds();
        JPH::AABox after = bounds;
        after.Translate(body->GetLinearVelocity() * in_dt);
        bounds.Encapsulate(after);
        if (count < in_most)
        {
            float *out = out_boxes[count];
            for (int axis = 0; axis < 3; ++axis)
            {
                out[axis] = bounds.mMin[axis];
                out[axis + 3] = bounds.mMax[axis];
            }
        }
        ++count;
    }
    return count;
}

/// Wake what sleeps in a box: something it may have leant on went, and Jolt wakes
/// nothing for a static body.
JPC_API void JPC_ZG_System_WakeInBox(JPC_PhysicsSystem *in_system, uint8_t in_broad_phase_layer, const float in_min[3], const float in_max[3])
{
    if (!zgFinite3(in_min) || !zgFinite3(in_max)) return;
    JPH::PhysicsSystem *system = reinterpret_cast<JPH::PhysicsSystem *>(in_system);
    const JPH::AABox box(JPH::Vec3(in_min[0], in_min[1], in_min[2]), JPH::Vec3(in_max[0], in_max[1], in_max[2]));
    const JPH::SpecifiedBroadPhaseLayerFilter layer{ JPH::BroadPhaseLayer(in_broad_phase_layer) };
    system->GetBodyInterfaceNoLock().ActivateBodiesInAABox(box, layer, JPH::ObjectLayerFilter());
}

} // extern "C"
