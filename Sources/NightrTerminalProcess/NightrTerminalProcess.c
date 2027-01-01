#include "NightrTerminalProcess.h"
#include <errno.h>
#include <pthread.h>
#include <stddef.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <crt_externs.h>
#else
extern char **environ;
#endif

int nightr_exec_in_terminal(char *const argv[]) {
    sigset_t mask;
    sigemptyset(&mask);
    int error = pthread_sigmask(SIG_SETMASK, &mask, NULL);
    if (error) return error;
    execv(argv[0], argv);
    return errno;
}

// This CLI owns exactly one installer job. Never signal the caller's group.
static volatile sig_atomic_t interrupted;
static void cancel(int number) { interrupted = number; }

static double now(void) {
    struct timespec value;
    clock_gettime(CLOCK_MONOTONIC, &value);
    return value.tv_sec + value.tv_nsec / 1e9;
}

// Like a shell, give the job the terminal for the duration of its command.
// The launcher is in the background when taking it back, so block SIGTTOU.
static int foreground(pid_t group) {
    sigset_t block, previous;
    sigemptyset(&block);
    sigaddset(&block, SIGTTOU);
    int error = pthread_sigmask(SIG_BLOCK, &block, &previous);
    if (error) return error;
    while (tcsetpgrp(STDIN_FILENO, group) < 0) {
        if (errno != EINTR) { error = errno; break; }
    }
    int restore = pthread_sigmask(SIG_SETMASK, &previous, NULL);
    return error ? error : restore;
}

static int wait_for_installer(pid_t child, unsigned timeout, unsigned cleanup, int *exit_status) {
    double deadline = now() + timeout;
    int status, cancellation = 0;
    for (;;) {
        // Keep the group leader waitable until its last descendants have
        // been signalled. Its PID (and thus this group ID) cannot be reused.
        siginfo_t info = {0};
        if (waitid(P_PID, child, &info, WEXITED | WSTOPPED | WNOHANG | WNOWAIT) < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        if (info.si_pid == child && (info.si_code == CLD_EXITED || info.si_code == CLD_KILLED ||
                                    info.si_code == CLD_DUMPED)) break;
        // A suspended foreground installer cannot read the terminal or run
        // its cleanup. Queue cancellation before resuming the private job.
        int suspended = info.si_pid == child && info.si_code == CLD_STOPPED && info.si_status == SIGTSTP;
        if (!cancellation && (interrupted || suspended || now() >= deadline)) {
            cancellation = interrupted ? interrupted : (suspended ? SIGINT : SIGALRM);
            kill(-child, SIGINT);
            deadline = now() + cleanup;
        } else if (cancellation && now() >= deadline) {
            break;
        }
        if (suspended) kill(-child, SIGCONT);
        struct timespec delay = { .tv_nsec = 50000000 };
        nanosleep(&delay, NULL);
    }
    // A timed-out subprocess can leave a worker behind even if Python
    // returned normally. Only this private job is ours, never PackageKit.
    kill(-child, SIGKILL);
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) return errno;
    }
    if (cancellation == SIGALRM) return ETIMEDOUT;
    if (cancellation) *exit_status = 128 + cancellation;
    else if (WIFEXITED(status)) *exit_status = WEXITSTATUS(status);
    else if (WIFSIGNALED(status)) *exit_status = 128 + WTERMSIG(status);
    else return ECHILD;
    return 0;
}

int nightr_run_in_terminal(char *const argv[], unsigned timeout_seconds,
                           unsigned cleanup_seconds, int *exit_status) {
#ifdef __APPLE__
    char **environment = *_NSGetEnviron();
#else
    char **environment = environ;
#endif
    posix_spawnattr_t attributes;
    int terminal = isatty(STDIN_FILENO);
    pid_t caller = getpgrp();
    if (terminal && tcgetpgrp(STDIN_FILENO) != caller) return ENOTTY;
    int error = posix_spawnattr_init(&attributes);
    if (error != 0) return error;

    // Swift dispatch threads can start with a blocked signal mask.
    sigset_t mask, defaults, previous_mask;
    sigemptyset(&mask);
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGINT);
    sigaddset(&defaults, SIGTERM);
    error = posix_spawnattr_setsigmask(&attributes, &mask);
    if (!error) error = posix_spawnattr_setsigdefault(&attributes, &defaults);
    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP;
#ifdef __APPLE__
    // Prevent a read from /dev/tty before the foreground transfer.
    if (terminal) flags |= POSIX_SPAWN_START_SUSPENDED;
#endif
    if (!error) error = posix_spawnattr_setpgroup(&attributes, 0);
    if (!error) error = posix_spawnattr_setflags(&attributes, flags);
    struct sigaction handler = {0}, previous_int, previous_term;
    handler.sa_handler = cancel;
    sigemptyset(&handler.sa_mask);
    interrupted = 0;
    if (error) goto done;
    if (sigaction(SIGINT, &handler, &previous_int) < 0) { error = errno; goto done; }
    if (sigaction(SIGTERM, &handler, &previous_term) < 0) { error = errno; goto restore_int; }
    error = pthread_sigmask(SIG_UNBLOCK, &defaults, &previous_mask);
    if (!error) {
        pid_t child;
        error = posix_spawn(&child, argv[0], NULL, &attributes, argv, environment);
        if (!error) {
            if (terminal) {
                error = foreground(child);
                if (!error) kill(-child, SIGCONT);
            }
            if (error) {
                kill(-child, SIGKILL);
                while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
            } else {
                error = wait_for_installer(child, timeout_seconds, cleanup_seconds, exit_status);
                if (terminal && tcgetpgrp(STDIN_FILENO) == child) {
                    int restore = foreground(caller);
                    if (!error) error = restore;
                }
            }
        }
        int restore = pthread_sigmask(SIG_SETMASK, &previous_mask, NULL);
        if (!error) error = restore;
    }
    if (sigaction(SIGTERM, &previous_term, NULL) < 0 && !error) error = errno;
restore_int:
    if (sigaction(SIGINT, &previous_int, NULL) < 0 && !error) error = errno;
done:
    posix_spawnattr_destroy(&attributes);
    return error;
}
