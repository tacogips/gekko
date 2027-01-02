// Test-only LaunchServices entry point. All smoke evidence leaves via loopback.
#define _DARWIN_C_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// How long the smoke may run. Only the supervisor test compiles a shorter limit.
#ifndef CHILD_LIMIT_SECONDS
#define CHILD_LIMIT_SECONDS 45
#endif

enum { TOKEN = 32, CHUNK = 65536, OUTPUT_CAP = 8 * 1024 * 1024 };
enum { COMPLETED, TIMED_OUT, FAILED };
static const unsigned char magic[] = "GEKKO-SMOKE\x01";

static double now(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return INFINITY;
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void put_be(unsigned char *out, uint64_t value, size_t length) {
    while (length) {
        out[--length] = value & 255;
        value >>= 8;
    }
}

static bool transfer(int fd, unsigned char *bytes, size_t length, bool writing,
                     double deadline) {
    while (length) {
        double remaining = deadline - now();
        if (remaining <= 0) return false;
        struct pollfd ready = {fd, writing ? POLLOUT : POLLIN, 0};
        int rc = poll(&ready, 1, (int)ceil(remaining * 1000));
        if (rc < 0 && errno == EINTR) continue;
        if (rc <= 0 || now() >= deadline || ready.revents & (POLLERR | POLLNVAL))
            return false;
        ssize_t n = writing ? send(fd, bytes, length, 0) : recv(fd, bytes, length, 0);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) return false;
        bytes += n;
        length -= (size_t)n;
    }
    return now() < deadline;
}

// Once ACK is consumed, any input (including EOF) cancels the invocation.
static bool connected(int fd) {
    struct pollfd state = {fd, POLLIN, 0};
    int rc;
    do { rc = poll(&state, 1, 0); } while (rc < 0 && errno == EINTR);
    if (rc < 0 || (state.revents & (POLLHUP | POLLERR | POLLNVAL))) return false;
    unsigned char extra;
    ssize_t n;
    do { n = recv(fd, &extra, 1, MSG_PEEK); } while (n < 0 && errno == EINTR);
    return n < 0 && errno == EAGAIN;
}

static bool authenticate(int fd, const unsigned char *hello, const unsigned char *ack,
                         double deadline) {
    unsigned char message[sizeof(magic) - 1 + TOKEN];
    memcpy(message, magic, sizeof(magic) - 1);
    memcpy(message + sizeof(magic) - 1, hello, TOKEN);
    return transfer(fd, message, sizeof(message), true, deadline)
        && transfer(fd, message, sizeof(message), false, deadline)
        && memcmp(message, magic, sizeof(magic) - 1) == 0
        && timingsafe_bcmp(message + sizeof(magic) - 1, ack, TOKEN) == 0
        && connected(fd) && now() < deadline;
}

static bool spawn_smoke(char *path, int pipes[2][2], pid_t *child) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    if (posix_spawn_file_actions_init(&actions) != 0) return false;
    int err = posix_spawnattr_init(&attributes);
    if (err == 0) {
        // Use Darwin's chdir action so no checkout directory is inherited.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        err = posix_spawn_file_actions_addchdir_np(&actions, "/");
#pragma clang diagnostic pop
        if (!err) err = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
        for (int i = 0; i < 2 && !err; ++i)
            err = posix_spawn_file_actions_adddup2(&actions, pipes[i][1], i + 1);
        sigset_t defaults, mask;
        sigfillset(&defaults);
        sigemptyset(&mask);
        if (!err) err = posix_spawnattr_setsigdefault(&attributes, &defaults);
        if (!err) err = posix_spawnattr_setsigmask(&attributes, &mask);
        if (!err) err = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT |
                                                  POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
        char *argv[] = {path, NULL};
        char *env[] = {"PATH=/usr/bin:/bin", "LANG=C", "MTL_DEBUG_LAYER=1",
                       "ODIN_TEST_FAIL_ON_BAD_MEMORY=true", NULL};
        if (!err) err = posix_spawn(child, path, &actions, &attributes, argv, env);
        posix_spawnattr_destroy(&attributes);
    }
    posix_spawn_file_actions_destroy(&actions);
    return err == 0;
}

static int supervise(int fd, char *path, const unsigned char *hello, double cutoff) {
    int pipes[2][2] = {{-1, -1}, {-1, -1}};
    pid_t child = 0;
    unsigned char reason = FAILED, wait_kind = 0, value = 0, complete = 0;
    uint64_t counts[2] = {0, 0};
    unsigned char frame[5 + CHUNK];
    size_t offset = 0, length = 0;
    int pending_stream = 0;
    double deadline = now() + CHILD_LIMIT_SECONDS;
    bool cleaning = false, transport = true;
    for (int i = 0; i < 2; ++i) {
        if (pipe(pipes[i]) != 0 || fcntl(pipes[i][0], F_SETFL, O_NONBLOCK) != 0)
            goto finish;
        if (pipes[i][1] < 3) {
            int duplicate = fcntl(pipes[i][1], F_DUPFD_CLOEXEC, 3);
            if (duplicate < 0) goto finish;
            close(pipes[i][1]);
            pipes[i][1] = duplicate;
        }
    }
    if (!connected(fd) || now() >= cutoff || !spawn_smoke(path, pipes, &child))
        goto finish;
    deadline = now() + CHILD_LIMIT_SECONDS;
    for (int i = 0; i < 2; ++i) {
        close(pipes[i][1]);
        pipes[i][1] = -1;
    }

    for (;;) {
        bool failed = false;
        if (child) {
            int status;
            pid_t got = waitpid(child, &status, WNOHANG);
            if (got == child) {
                child = 0;
                if (WIFEXITED(status)) { wait_kind = 1; value = WEXITSTATUS(status); }
                else if (WIFSIGNALED(status)) { wait_kind = 2; value = WTERMSIG(status); }
                else failed = true;
            } else if (got < 0) {
                if (errno == EINTR) continue;
                if (errno == ECHILD) child = 0;
                failed = true;
            }
        }
        if (transport && !connected(fd)) transport = false;
        if (!cleaning && now() < deadline && !child && wait_kind && complete == 3 && transport) {
            reason = COMPLETED;
            break;
        }
        if (!cleaning && (failed || !transport || now() >= deadline)) {
            reason = !failed && transport && child && now() >= deadline ? TIMED_OUT : FAILED;
            cleaning = true;
            deadline = now() + 5;
            if (child) kill(child, SIGKILL);
        }
        // Keep polling waitpid while draining already buffered output.  A
        // queued frame must be sent before the terminal status can follow it.
        if (cleaning && (now() >= deadline - 1 ||
                         (!child && (!transport || (complete == 3 && !length)))))
            break;
        // Reap first, then spend the remaining cleanup budget on output.
        if (cleaning && child) {
            poll(NULL, 0, 20);
            continue;
        }

        struct pollfd ready[] = {
            {transport ? fd : -1, POLLIN | (length ? POLLOUT : 0), 0},
            {transport && !length ? pipes[0][0] : -1, POLLIN, 0},
            {transport && !length ? pipes[1][0] : -1, POLLIN, 0}
        };
        int rc = poll(ready, 3, 20);
        if (rc < 0 && errno == EINTR) continue;
        if (rc < 0 || ready[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) {
            transport = false;
            continue;
        }
        if (ready[0].revents & POLLOUT) {
            ssize_t n = send(fd, frame + offset, length - offset, 0);
            if (n > 0) {
                offset += (size_t)n;
                if (offset == length) {
                    counts[pending_stream] += length - 5;
                    length = 0;
                }
            } else if (n == 0 || (errno != EAGAIN && errno != EINTR)) {
                transport = false;
            }
        }
        for (int i = 0; i < 2 && !length; ++i) {
            if (!ready[i + 1].revents) continue;
            // Read at most one byte past the cap to distinguish EOF from overflow.
            size_t room = OUTPUT_CAP - counts[0] - counts[1];
            size_t limit = room < CHUNK ? room + 1 : CHUNK;
            ssize_t n = read(pipes[i][0], frame + 5, limit);
            if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
            if (n <= 0 || (size_t)n > room) {
                close(pipes[i][0]);
                pipes[i][0] = -1;
                if (n == 0) complete |= 1 << i;
                else if (!cleaning) {
                    cleaning = true;
                    reason = FAILED;
                    deadline = now() + 5;
                    if (child) kill(child, SIGKILL);
                }
                if (n > 0) n = (ssize_t)room;
            }
            if (n > 0) {
                frame[0] = i + 1;
                put_be(frame + 1, (uint64_t)n, 4);
                pending_stream = i;
                offset = 0;
                length = 5 + (size_t)n;
            }
        }
        if (cleaning && !child && !length && pipes[0][0] < 0 && pipes[1][0] < 0)
            break;
    }

finish:
    for (int i = 0; i < 2; ++i)
        for (int j = 0; j < 2; ++j)
            if (pipes[i][j] >= 0) close(pipes[i][j]);
    // A spawned child remains our responsibility even when draining timed out.
    if (child) {
        int status;
        if (!cleaning) kill(child, SIGKILL);
        double until = cleaning ? deadline : now() + 5;
        while (now() < until) {
            pid_t got = waitpid(child, &status, WNOHANG);
            if (got == child) {
                child = 0;
                if (WIFEXITED(status)) { wait_kind = 1; value = WEXITSTATUS(status); }
                else if (WIFSIGNALED(status)) { wait_kind = 2; value = WTERMSIG(status); }
                break;
            }
            if (got < 0 && errno != EINTR) break;
            poll(NULL, 0, 20);
        }
        if (child) return 1;
    }
    // Partial frames and lost transport cannot certify a result.
    if (!transport || child || length || (reason == TIMED_OUT && !wait_kind)) return 1;
    frame[0] = 3;
    put_be(frame + 1, 55, 4);
    memcpy(frame + 5, hello, TOKEN);
    frame[37] = reason;
    frame[38] = wait_kind;
    put_be(frame + 39, value, 4);
    put_be(frame + 43, counts[0], 8);
    put_be(frame + 51, counts[1], 8);
    frame[59] = complete;
    return transfer(fd, frame, 60, true, cleaning ? deadline : now() + 5) ? 0 : 1;
}

int main(void) {
    char path[PATH_MAX], config[PATH_MAX];
    uint32_t capacity = sizeof(path);
    if (_NSGetExecutablePath(path, &capacity) != 0 || path[0] != '/') return 1;
    char *basename = strrchr(path, '/');
    *basename = 0;
    int count = snprintf(config, sizeof(config), "%s/../Resources/config", path);
    if (count < 0 || count >= (int)sizeof(config)) return 1;
    if ((size_t)(basename - path) + sizeof("/smoke") > sizeof(path)) return 1;
    memcpy(basename, "/smoke", sizeof("/smoke"));

    unsigned char data[75];
    struct stat info;
    int file = open(config, O_RDONLY | O_NOFOLLOW);
    if (file < 0) return 1;
    bool valid = fstat(file, &info) == 0 && S_ISREG(info.st_mode) && info.st_size == 74
        && read(file, data, sizeof(data)) == 74;
    close(file);
    if (!valid) return 1;
    uint64_t bits = 0;
    for (int i = 66; i < 74; ++i) bits = bits << 8 | data[i];
    double cutoff;
    memcpy(&cutoff, &bits, sizeof(cutoff));
    double remaining = cutoff - now();
    if (!isfinite(cutoff) || remaining <= 0 || remaining > 35) return 1;

    struct sockaddr_in address = {.sin_len = sizeof(address), .sin_family = AF_INET,
                                  .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    memcpy(&address.sin_port, data, 2);
    if (!address.sin_port) return 1;
    int fd = socket(AF_INET, SOCK_STREAM, 0), no_sigpipe = 1;
    if (fd < 0) return 1;
    int result = 1;
    if (fcntl(fd, F_SETFL, O_NONBLOCK) == 0 &&
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe)) == 0) {
        int rc = connect(fd, (struct sockaddr *)&address, sizeof(address));
        if (rc < 0 && errno == EINPROGRESS) {
            struct pollfd ready = {fd, POLLOUT, 0};
            int error = 0;
            socklen_t size = sizeof(error);
            rc = poll(&ready, 1, (int)ceil(remaining * 1000)) > 0 &&
                 getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && !error ? 0 : -1;
        }
        if (rc == 0 && authenticate(fd, data + 2, data + 34, cutoff))
            result = supervise(fd, path, data + 2, cutoff);
    }
    close(fd);
    return result;
}
