#ifndef VELA_SHARED_DESKTOP_SHUTDOWN_REQUEST_H_
#define VELA_SHARED_DESKTOP_SHUTDOWN_REQUEST_H_

namespace vela {

// One asynchronous Flutter shutdown request at a time. A system shutdown can
// shorten an existing request, but cannot let a failed reply reopen the app.
class ShutdownRequest {
 public:
  enum class Begin { kIgnore, kStart, kEscalate };
  enum class Resolution { kIgnore, kQuit, kReopen };

  constexpr Begin Start(bool system) {
    if (finished_) return Begin::kIgnore;
    if (pending_) {
      if (!system || system_) return Begin::kIgnore;
      system_ = true;
      return Begin::kEscalate;
    }
    pending_ = true;
    system_ = system;
    ++generation_;
    return Begin::kStart;
  }

  constexpr Resolution Reply(unsigned generation, bool success) {
    if (!pending_ || generation != generation_) return Resolution::kIgnore;
    pending_ = false;
    if (success || system_) {
      finished_ = true;
      return Resolution::kQuit;
    }
    return Resolution::kReopen;
  }

  constexpr Resolution Timeout() { return Reply(generation_, true); }
  constexpr bool pending() const { return pending_; }
  constexpr bool finished() const { return finished_; }
  constexpr unsigned generation() const { return generation_; }
  constexpr unsigned deadline_ms() const { return system_ ? 2000 : 10000; }

 private:
  unsigned generation_ = 0;
  bool pending_ = false;
  bool system_ = false;
  bool finished_ = false;
};

}  // namespace vela

#endif  // VELA_SHARED_DESKTOP_SHUTDOWN_REQUEST_H_
