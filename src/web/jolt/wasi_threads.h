// One thread (wasm32-wasi): what Jolt names from <mutex>, <shared_mutex>, <thread> and
// <condition_variable>, for a libc++ built without threads. Force-included into every
// Jolt translation unit of the web build. A lock is free (there is no other thread to
// exclude), a thread can never start (hardware_concurrency() is 1 and constructing one
// aborts), a wait that would block for ever aborts instead of hanging the tab.
#pragma once
#include <__config>
#include <chrono>
#include <cstdlib>
#include <mutex>
#include <shared_mutex>
#include <thread>
#include <condition_variable>

#if !_LIBCPP_HAS_THREADS
_LIBCPP_BEGIN_NAMESPACE_STD

class mutex {
public:
	constexpr mutex() noexcept = default;
	mutex(const mutex &) = delete;
	mutex &operator=(const mutex &) = delete;
	void lock() {}
	bool try_lock() { return true; }
	void unlock() {}
};

class shared_mutex {
public:
	shared_mutex() = default;
	shared_mutex(const shared_mutex &) = delete;
	shared_mutex &operator=(const shared_mutex &) = delete;
	void lock() {}
	bool try_lock() { return true; }
	void unlock() {}
	void lock_shared() {}
	bool try_lock_shared() { return true; }
	void unlock_shared() {}
};

template <class Mutex>
class shared_lock {
public:
	using mutex_type = Mutex;
	shared_lock() noexcept = default;
	explicit shared_lock(mutex_type &m) : m_(&m), owns_(true) { m.lock_shared(); }
	~shared_lock() { if (owns_) m_->unlock_shared(); }
	shared_lock(const shared_lock &) = delete;
	shared_lock &operator=(const shared_lock &) = delete;
	void lock() { m_->lock_shared(); owns_ = true; }
	void unlock() { m_->unlock_shared(); owns_ = false; }
	bool owns_lock() const noexcept { return owns_; }
	mutex_type *mutex() const noexcept { return m_; }
private:
	mutex_type *m_ = nullptr;
	bool owns_ = false;
};

class condition_variable {
public:
	void notify_one() noexcept {}
	void notify_all() noexcept {}
	// Nothing else could ever notify: a wait is a deadlock, said out loud.
	template <class Lock> void wait(Lock &) { abort(); }
	template <class Lock, class Predicate> void wait(Lock &, Predicate predicate) { if (!predicate()) abort(); }
};

class thread {
public:
	class id {
	public:
		id() noexcept = default;
		friend bool operator==(id, id) noexcept { return true; }
		friend bool operator!=(id, id) noexcept { return false; }
	};
	thread() noexcept = default;
	template <class Function, class... Arguments>
	explicit thread(Function &&, Arguments &&...) { abort(); }
	thread(thread &&) noexcept = default;
	thread &operator=(thread &&) noexcept = default;
	bool joinable() const noexcept { return false; }
	void join() {}
	void detach() {}
	id get_id() const noexcept { return id(); }
	static unsigned hardware_concurrency() noexcept { return 1; }
};

namespace this_thread {
inline thread::id get_id() noexcept { return thread::id(); }
inline void yield() noexcept {}
template <class Rep, class Period>
void sleep_for(const chrono::duration<Rep, Period> &) {}
} // namespace this_thread

_LIBCPP_END_NAMESPACE_STD
#endif
