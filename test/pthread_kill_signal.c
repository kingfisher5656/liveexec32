#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <unistd.h>

static unsigned checks;
static unsigned failures;

static int report(const char *name, int passed) {
    ++checks;
    failures += !passed;
    printf("pthread-kill-signal-%s: %s\n", name, passed ? "PASS" : "FAIL");
    return passed;
}

static void dummy_siginfo_handler(int sig, siginfo_t *info, void *uap) {
    (void)sig;
    (void)info;
    (void)uap;
}

struct recv_worker_state {
    int fd;
    int block_sigusr1;
    int ready;
    int done;
    ssize_t rv;
    int err;
};

static void *recv_worker(void *opaque) {
    struct recv_worker_state *state = opaque;
    if (state->block_sigusr1) {
        sigset_t mask;
        sigemptyset(&mask);
        sigaddset(&mask, SIGUSR1);
        (void)pthread_sigmask(SIG_BLOCK, &mask, NULL);
    }
    __atomic_store_n(&state->ready, 1, __ATOMIC_RELEASE);
    char byte = 0;
    errno = 0;
    state->rv = recv(state->fd, &byte, 1, 0);
    state->err = errno;
    __atomic_store_n(&state->done, 1, __ATOMIC_RELEASE);
    return NULL;
}

static int wait_flag(const int *flag, unsigned ms_limit) {
    for (unsigned i = 0; i < ms_limit; ++i) {
        if (__atomic_load_n(flag, __ATOMIC_ACQUIRE)) {
            return 1;
        }
        usleep(1000);
    }
    return 0;
}

int main(void) {
    /* 1. sigaction round-trip ABI (sa_handler, sa_mask, sa_flags) and EINVAL. */
    struct sigaction act;
    memset(&act, 0, sizeof(act));
    act.sa_sigaction = dummy_siginfo_handler;
    sigemptyset(&act.sa_mask);
    sigaddset(&act.sa_mask, SIGUSR2);
    sigaddset(&act.sa_mask, SIGKILL);
    sigaddset(&act.sa_mask, SIGSTOP);
    act.sa_flags = SA_SIGINFO;

    struct sigaction prev;
    memset(&prev, 0xaa, sizeof(prev));
    int rc = sigaction(SIGUSR1, &act, &prev);
    report("sigaction-install", rc == 0 && prev.sa_handler == SIG_DFL);

    struct sigaction queried;
    memset(&queried, 0, sizeof(queried));
    rc = sigaction(SIGUSR1, NULL, &queried);
    report("sigaction-query-abi",
        rc == 0 &&
        queried.sa_sigaction == dummy_siginfo_handler &&
        queried.sa_flags == SA_SIGINFO &&
        sigismember(&queried.sa_mask, SIGUSR2) == 1 &&
        sigismember(&queried.sa_mask, SIGKILL) == 0 &&
        sigismember(&queried.sa_mask, SIGSTOP) == 0);

    errno = 0;
    rc = sigaction(SIGKILL, &act, NULL);
    report("sigaction-sigkill-einval", rc == -1 && errno == EINVAL);

    /* 2. Signal zero probe and invalid signal number. */
    report("probe-self", pthread_kill(pthread_self(), 0) == 0);
    report("invalid-signal-einval", pthread_kill(pthread_self(), 99) == EINVAL);

    /* 3. Ignored and default-ignore signals do not crash. */
    struct sigaction ign;
    memset(&ign, 0, sizeof(ign));
    ign.sa_handler = SIG_IGN;
    rc = sigaction(SIGPIPE, &ign, NULL);
    report("sigpipe-ign", rc == 0 && pthread_kill(pthread_self(), SIGPIPE) == 0);
    report("sigcont-default-ign", pthread_kill(pthread_self(), SIGCONT) == 0);

    /* 4. Mono Thread.Abort pattern: SIGUSR1 with handler (no SA_RESTART)
     * wakes a worker blocked in recv() with EINTR. */
    int fds[2] = {-1, -1};
    report("socketpair-eintr", socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    if (fds[0] >= 0 && fds[1] >= 0) {
        struct recv_worker_state st;
        memset(&st, 0, sizeof(st));
        st.fd = fds[0];
        pthread_t worker;
        int created = pthread_create(&worker, NULL, recv_worker, &st);
        int ready = (created == 0) && wait_flag(&st.ready, 2000);
        int kill_rc = ready ? 0 : -1;
        int done = 0;
        if (ready) {
            /* Give the worker a moment to enter SYS_recvfrom, then retry
             * SIGUSR1 until it wakes so load or cold JIT does not flake. */
            usleep(10000);
            for (unsigned attempt = 0; attempt < 100; ++attempt) {
                if (__atomic_load_n(&st.done, __ATOMIC_ACQUIRE)) {
                    done = 1;
                    break;
                }
                int rc_kill = pthread_kill(worker, SIGUSR1);
                if (rc_kill == ESRCH &&
                        __atomic_load_n(&st.done, __ATOMIC_ACQUIRE)) {
                    done = 1;
                    break;
                }
                if (rc_kill != 0) {
                    kill_rc = rc_kill;
                    break;
                }
                if (wait_flag(&st.done, 20)) {
                    done = 1;
                    break;
                }
            }
        }
        if (!done) {
            close(fds[1]);
            fds[1] = -1;
        }
        if (created == 0) {
            pthread_join(worker, NULL);
        }
        if (fds[0] >= 0) close(fds[0]);
        if (fds[1] >= 0) close(fds[1]);
        report("sigusr1-wakes-recv-eintr",
            created == 0 && ready && kill_rc == 0 && done &&
            st.rv == -1 && st.err == EINTR);
    }

    /* 5. Masked SIGUSR1 does not prematurely wake blocked recv(). */
    fds[0] = fds[1] = -1;
    int masked_sp = socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
    report("socketpair-masked", masked_sp == 0);
    if (masked_sp == 0) {
        struct recv_worker_state st;
        memset(&st, 0, sizeof(st));
        st.fd = fds[0];
        st.block_sigusr1 = 1;
        pthread_t worker;
        int created = pthread_create(&worker, NULL, recv_worker, &st);
        int ready = (created == 0) && wait_flag(&st.ready, 2000);
        if (ready) {
            usleep(30000);
        }
        int kill_rc = ready ? pthread_kill(worker, SIGUSR1) : -1;
        int woke_early = ready && wait_flag(&st.done, 80);
        close(fds[1]);
        fds[1] = -1;
        int done = ready && wait_flag(&st.done, 2000);
        if (created == 0) {
            pthread_join(worker, NULL);
        }
        close(fds[0]);
        report("masked-sigusr1-keeps-recv",
            created == 0 && ready && kill_rc == 0 && !woke_early &&
            done && st.rv == 0);
    }

    /* 6. SA_RESTART handler does not wake blocked recv() with EINTR. */
    struct sigaction restart_act;
    memset(&restart_act, 0, sizeof(restart_act));
    restart_act.sa_sigaction = dummy_siginfo_handler;
    restart_act.sa_flags = SA_SIGINFO | SA_RESTART;
    rc = sigaction(SIGUSR2, &restart_act, NULL);
    fds[0] = fds[1] = -1;
    int restart_sp = (rc == 0) ? socketpair(AF_UNIX, SOCK_STREAM, 0, fds) : -1;
    report("socketpair-sa-restart", restart_sp == 0);
    if (restart_sp == 0) {
        struct recv_worker_state st;
        memset(&st, 0, sizeof(st));
        st.fd = fds[0];
        pthread_t worker;
        int created = pthread_create(&worker, NULL, recv_worker, &st);
        int ready = (created == 0) && wait_flag(&st.ready, 2000);
        if (ready) {
            usleep(30000);
        }
        int kill_rc = ready ? pthread_kill(worker, SIGUSR2) : -1;
        int woke_early = ready && wait_flag(&st.done, 80);
        close(fds[1]);
        fds[1] = -1;
        int done = ready && wait_flag(&st.done, 2000);
        if (created == 0) {
            pthread_join(worker, NULL);
        }
        close(fds[0]);
        report("sa-restart-keeps-recv",
            created == 0 && ready && kill_rc == 0 && !woke_early &&
            done && st.rv == 0);
    }

    /* 7. Unregistered / dead thread port returns ESRCH even for default-fatal signals. */
    errno = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    rc = syscall(SYS___pthread_kill, 0x7fff1234, SIGUSR1);
    int esrch_caught = (rc == -1 && errno == ESRCH);
    errno = 0;
    rc = syscall(SYS___pthread_kill, 0x7fff1234, SIGTERM);
    int esrch_fatal = (rc == -1 && errno == ESRCH);
#pragma clang diagnostic pop
    report("dead-port-esrch-caught", esrch_caught);
    report("dead-port-esrch-default-fatal", esrch_fatal);

    printf("pthread-kill-signal: %u/%u passed\n", checks - failures, checks);
    return failures ? 1 : 0;
}
