#include <glib.h>

#include <fcntl.h>
#include <signal.h>
#include <poll.h>
#include <sys/stat.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <string>

static bool regular_owned_file(const char* path, struct stat* info) {
  return lstat(path, info) == 0 && S_ISREG(info->st_mode) &&
         info->st_uid == getuid();
}

static bool matches_hash(const char* path, const char* expected) {
  int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) return false;
  GChecksum* checksum = g_checksum_new(G_CHECKSUM_SHA256);
  unsigned char buffer[64 * 1024];
  ssize_t size;
  do {
    size = read(fd, buffer, sizeof(buffer));
    if (size > 0) g_checksum_update(checksum, buffer, size);
  } while (size > 0 || (size < 0 && errno == EINTR));
  bool valid = size == 0 && strcmp(g_checksum_get_string(checksum), expected) == 0;
  g_checksum_free(checksum);
  close(fd);
  return valid;
}

static void sync_directory(const char* path) {
  gchar* parent = g_path_get_dirname(path);
  int fd = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (fd >= 0) {
    fsync(fd);
    close(fd);
  }
  g_free(parent);
}

static void clean_environment() {
  // AppImage's inherited mount paths belong to the old application.
  for (const char* key : {"APPIMAGE", "APPDIR", "ARGV0", "LD_LIBRARY_PATH"}) {
    unsetenv(key);
  }
  unsetenv("VELA_UPDATE_READY_SOCKET");
  unsetenv("VELA_UPDATE_ROLLED_BACK");
}

static pid_t launch(const char* path, const char* ready_socket = nullptr,
                    bool rolled_back = false) {
  int errors[2];
  if (pipe2(errors, O_CLOEXEC) != 0) return -1;
  pid_t child = fork();
  if (child == 0) {
    close(errors[0]);
    clean_environment();
    if (ready_socket) {
      if (setpgid(0, 0) != 0 || setenv("VELA_UPDATE_READY_SOCKET", ready_socket, 1) != 0) {
        _exit(127);
      }
    }
    if (rolled_back) setenv("VELA_UPDATE_ROLLED_BACK", "1", 1);
    execl(path, path, static_cast<char*>(nullptr));
    int error = errno;
    ssize_t ignored = write(errors[1], &error, sizeof(error));
    (void)ignored;
    _exit(127);
  }
  close(errors[1]);
  if (child < 0) {
    close(errors[0]);
    return -1;
  }
  int error = 0;
  ssize_t count;
  do {
    count = read(errors[0], &error, sizeof(error));
  } while (count < 0 && errno == EINTR);
  close(errors[0]);
  if (count == 0) return child;
  waitpid(child, nullptr, 0);
  return -1;
}

struct StartupReceipt {
  int fd = -1;
  std::string directory;
  std::string path;

  ~StartupReceipt() {
    if (fd >= 0) close(fd);
    if (!path.empty()) unlink(path.c_str());
    if (!directory.empty()) rmdir(directory.c_str());
  }

  bool open() {
    g_autofree gchar* temp = g_dir_make_tmp("vela-update-XXXXXX", nullptr);
    if (!temp) return false;
    directory = temp;
    path = directory + "/ready";
    struct sockaddr_un address{};
    if (path.size() >= sizeof(address.sun_path)) return false;
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path.c_str(), path.size() + 1);
    fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    return fd >= 0 &&
           bind(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0;
  }

  bool await(pid_t child, int timeout_ms) {
    const gint64 deadline = g_get_monotonic_time() + timeout_ms * 1000LL;
    while (g_get_monotonic_time() < deadline) {
      siginfo_t status{};
      if (waitid(P_PID, child, &status, WEXITED | WNOHANG | WNOWAIT) != 0 ||
          status.si_pid != 0) return false;
      const gint64 remaining = (deadline - g_get_monotonic_time()) / 1000;
      struct pollfd event{fd, POLLIN, 0};
      const int polled = poll(&event, 1, static_cast<int>(remaining > 100 ? 100 : remaining > 0 ? remaining : 0));
      if (polled < 0 && errno != EINTR) return false;
      if (polled > 0 && (event.revents & POLLIN)) {
        char ready = 0;
        if (recv(fd, &ready, 1, MSG_TRUNC) == 1 && ready == '1') {
          return waitid(P_PID, child, &status, WEXITED | WNOHANG | WNOWAIT) == 0 &&
                 status.si_pid == 0;
        }
      }
    }
    return false;
  }
};

static void stop_candidate(pid_t child) {
  if (child <= 0) return;
  // Only the candidate and its AppImage descendants belong to this group.
  kill(-child, SIGKILL);
  kill(child, SIGKILL);
  while (waitpid(child, nullptr, 0) < 0 && errno == EINTR) {}
}

static bool same_file(const char* path, const struct stat& expected) {
  struct stat current;
  return regular_owned_file(path, &current) && current.st_dev == expected.st_dev &&
         current.st_ino == expected.st_ino;
}

int main(int argc, char** argv) {
  if (argc != 9) return 2;
  const char* target = argv[1];
  const char* staged = argv[2];
  const char* backup = argv[3];
  const char* checksum = argv[4];
  const pid_t parent = static_cast<pid_t>(g_ascii_strtoll(argv[5], nullptr, 10));
  const guint64 device = g_ascii_strtoull(argv[6], nullptr, 10);
  const guint64 inode = g_ascii_strtoull(argv[7], nullptr, 10);
  const gint64 timeout_ms = g_ascii_strtoll(argv[8], nullptr, 10);
  if (parent <= 1 || strlen(checksum) != 64 || timeout_ms < 1 || timeout_ms > 60000) return 2;

  unlink(argv[0]);
  // Wait for the application to exit deliberately; never terminate it here.
  bool exited = false;
  for (int attempt = 0; attempt < 1200; ++attempt) {
    if (kill(parent, 0) < 0 && errno == ESRCH) {
      exited = true;
      break;
    }
    g_usleep(50 * 1000);
  }
  if (!exited) {
    unlink(staged);
    return 3;
  }

  struct stat current;
  struct stat replacement;
  if (!regular_owned_file(target, &current) ||
      !regular_owned_file(staged, &replacement) ||
      static_cast<guint64>(current.st_dev) != device ||
      static_cast<guint64>(current.st_ino) != inode ||
      !matches_hash(staged, checksum)) {
    unlink(staged);
    launch(target);
    return 4;
  }

  StartupReceipt receipt;
  if (!receipt.open()) {
    unlink(staged);
    launch(target);
    return 8;
  }
  // A hard link retains the old executable without a gap in the target path.
  if (link(target, backup) != 0) {
    unlink(staged);
    launch(target);
    return 5;
  }
  if (rename(staged, target) != 0) {
    unlink(staged);
    unlink(backup);
    launch(target);
    return 6;
  }
  sync_directory(target);
  const pid_t candidate = launch(target, receipt.path.c_str());
  if (candidate <= 0 || !receipt.await(candidate, static_cast<int>(timeout_ms))) {
    stop_candidate(candidate);
    if (same_file(target, replacement) && same_file(backup, current) &&
        rename(backup, target) == 0) {
      sync_directory(target);
      launch(target, nullptr, true);
    }
    // If the installation path changed or rollback failed, keep the backup.
    return 7;
  }
  if (!same_file(target, replacement)) return 9;
  if (same_file(backup, current)) unlink(backup);
  sync_directory(target);
  return 0;
}
