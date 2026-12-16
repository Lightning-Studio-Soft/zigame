// JoltC for the browser (D28, docs/WEB.md -> "Jolt on the web"): the vendored
// vendor/zphysics/libs/JoltC/JoltPhysicsC.cpp, compiled unchanged, with its one
// thread pool swapped for Jolt's own single-threaded job system. A wasm32-wasi
// module has one thread; `JPC_JobSystem_Create` builds a `JobSystemThreadPool`
// (zigame asks for 0 worker threads natively, so every job already runs on the
// caller), which here holds a `JobSystemSingleThreaded` with the same job limit.
// Jolt's results do not depend on the job system or the thread count
// (`JPH_CROSS_PLATFORM_DETERMINISTIC`), which the web digest check measures.
#include <Jolt/Jolt.h>
#include <Jolt/Core/JobSystemSingleThreaded.h>
#include <Jolt/Core/JobSystemThreadPool.h>

JPH_NAMESPACE_BEGIN

/// What `JPC_JobSystem_Create` builds on the web: `JobSystemThreadPool`'s
/// constructor over the single-threaded job system (which is `final`, so it is
/// held, not derived from). It is the only member, so this object's address IS the
/// job system's, which is what JoltC's casts to `JobSystem *` need; and deleting it
/// through this type (`JPC_JobSystem_Destroy`) destroys the member properly.
class JobSystemWebPool
{
public:
	JPH_OVERRIDE_NEW_DELETE

	JobSystemWebPool(uint inMaxJobs, uint /* inMaxBarriers */, int /* inNumThreads */) : mJobSystem(inMaxJobs) {}
	JobSystemWebPool(const JobSystemWebPool &) = delete;
	JobSystemWebPool &operator=(const JobSystemWebPool &) = delete;

	JobSystemSingleThreaded mJobSystem;
};

JPH_NAMESPACE_END

// JobSystemThreadPool.h is `#pragma once` and already in, so JoltPhysicsC.cpp's own
// include of it is skipped and both of its uses (the `new` and the `delete`) name
// the web pool.
#define JobSystemThreadPool JobSystemWebPool
#include "JoltPhysicsC.cpp"
