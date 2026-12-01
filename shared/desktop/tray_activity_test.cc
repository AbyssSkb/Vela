#include "tray_activity.h"
#include "shutdown_request.h"

using vela::TrayActivity;
using Status = TrayActivity::Status;

constexpr bool RequestTakesPriorityAndRestoresTransfer() {
  TrayActivity tray;
  tray.SetTransferring(true);
  if (!tray.SetIncoming(true) || tray.status() != Status::kIncoming) return false;
  if (tray.SetIncoming(true)) return false;
  return tray.SetIncoming(false) && tray.status() == Status::kTransferring;
}

constexpr bool CompletionLastsUntilFocusOrAnotherTransfer() {
  TrayActivity tray;
  tray.SetTransferring(true);
  tray.FinishTransfer(false);
  if (tray.status() != Status::kNode) return false;
  tray.FinishTransfer(true);
  if (tray.status() != Status::kCompleted) return false;
  tray.SetIncoming(true);
  if (tray.status() != Status::kIncoming) return false;
  tray.SetIncoming(false);
  if (tray.status() != Status::kCompleted || !tray.ClearCompletion() ||
      tray.ClearCompletion() || tray.status() != Status::kNode) return false;
  tray.FinishTransfer(true);
  tray.SetTransferring(true);
  tray.SetTransferring(false);
  return tray.status() == Status::kNode;
}

static_assert(RequestTakesPriorityAndRestoresTransfer(), "Incoming request priority");
static_assert(CompletionLastsUntilFocusOrAnotherTransfer(), "Completion lifecycle");

constexpr bool ShutdownFailureAllowsRetryAndRejectsStaleReplies() {
  using Request = vela::ShutdownRequest;
  Request shutdown;
  if (shutdown.Start(false) != Request::Begin::kStart) return false;
  const auto old = shutdown.generation();
  if (shutdown.Start(false) != Request::Begin::kIgnore ||
      shutdown.Reply(old, false) != Request::Resolution::kReopen) return false;
  if (shutdown.Start(false) != Request::Begin::kStart ||
      shutdown.Reply(old, true) != Request::Resolution::kIgnore) return false;
  return shutdown.Timeout() == Request::Resolution::kQuit &&
      shutdown.finished() &&
      shutdown.Reply(shutdown.generation(), false) == Request::Resolution::kIgnore;
}

constexpr bool SystemShutdownEscalatesAnExistingRequest() {
  using Request = vela::ShutdownRequest;
  Request shutdown;
  if (shutdown.Start(false) != Request::Begin::kStart ||
      shutdown.deadline_ms() != 10000) return false;
  const auto generation = shutdown.generation();
  return shutdown.Start(true) == Request::Begin::kEscalate &&
      shutdown.deadline_ms() == 2000 && shutdown.generation() == generation &&
      shutdown.Reply(generation, false) == Request::Resolution::kQuit &&
      shutdown.Start(false) == Request::Begin::kIgnore;
}

static_assert(ShutdownFailureAllowsRetryAndRejectsStaleReplies(), "Shutdown retry and timeout");
static_assert(SystemShutdownEscalatesAnExistingRequest(), "System shutdown escalation");
