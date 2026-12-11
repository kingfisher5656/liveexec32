#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>

enum {
    MAX_WORKERS = 36,
};

struct barrier_state {
    pthread_mutex_t lock;
    pthread_cond_t cond;
    int started;
    int release_index;
    int release_all;
};

struct worker_arg {
    struct barrier_state *state;
    int index;
    int ran;
};

static void *worker_main(void *opaque) {
    struct worker_arg *arg = (struct worker_arg *)opaque;
    struct barrier_state *state = arg->state;
    pthread_mutex_lock(&state->lock);
    state->started++;
    arg->ran = 1;
    pthread_cond_broadcast(&state->cond);
    while (!state->release_all && state->release_index != arg->index) {
        pthread_cond_wait(&state->cond, &state->lock);
    }
    pthread_mutex_unlock(&state->lock);
    return arg;
}

static int parse_env_int(const char *name, int fallback) {
    const char *v = getenv(name);
    if (!v || !v[0]) return fallback;
    return atoi(v);
}

int main(void) {
    /*
     * Mode A (default, TEST_EXPECT_FAIL_AT=0): spawn TEST_CONCURRENT threads
     * simultaneously, verify all start and join cleanly.
     * Mode B (TEST_EXPECT_FAIL_AT=K > 0): spawn K concurrent threads (all must
     * succeed), verify thread K+1 fails with EAGAIN, release+join thread K-1
     * (exercising pool reuse of a spare-backed JIT), then spawn one more thread
     * and verify it succeeds.
     */
    const int expect_fail_at = parse_env_int("TEST_EXPECT_FAIL_AT", 0);
    const int target = expect_fail_at > 0
        ? expect_fail_at
        : parse_env_int("TEST_CONCURRENT", 16);
    if (target < 2 || target > MAX_WORKERS) {
        fprintf(stderr, "invalid target %d\n", target);
        return 2;
    }

    struct barrier_state state = {
        .lock = PTHREAD_MUTEX_INITIALIZER,
        .cond = PTHREAD_COND_INITIALIZER,
        .started = 0,
        .release_index = -1,
        .release_all = 0,
    };
    pthread_t threads[MAX_WORKERS];
    struct worker_arg args[MAX_WORKERS];

    for (int i = 0; i < target; ++i) {
        args[i].state = &state;
        args[i].index = i;
        args[i].ran = 0;
        const int rc = pthread_create(&threads[i], NULL, worker_main, &args[i]);
        if (rc != 0) {
            fprintf(stderr, "jit26_pthread_pool: create %d failed rc=%d\n", i, rc);
            return 10 + i;
        }
    }

    pthread_mutex_lock(&state.lock);
    while (state.started < target) {
        pthread_cond_wait(&state.cond, &state.lock);
    }
    pthread_mutex_unlock(&state.lock);

    if (expect_fail_at > 0) {
        pthread_t overflow_thread;
        struct worker_arg overflow_arg = {.state = &state, .index = target, .ran = 0};
        const int rc = pthread_create(
            &overflow_thread, NULL, worker_main, &overflow_arg);
        if (rc != EAGAIN) {
            fprintf(stderr,
                "jit26_pthread_pool: expected EAGAIN (%d) on overflow thread %d, got %d\n",
                EAGAIN, target, rc);
            return 50;
        }

        /* Retire one of the spare-backed workers and verify its pooled JIT can
         * immediately serve a newly created thread without trapping. */
        const int recycle_idx = target - 1;
        pthread_mutex_lock(&state.lock);
        state.release_index = recycle_idx;
        pthread_cond_broadcast(&state.cond);
        pthread_mutex_unlock(&state.lock);

        void *ret = NULL;
        const int jrc = pthread_join(threads[recycle_idx], &ret);
        if (jrc != 0 || ret != &args[recycle_idx]) {
            fprintf(stderr, "jit26_pthread_pool: join recycled %d failed rc=%d\n",
                recycle_idx, jrc);
            return 51;
        }

        pthread_mutex_lock(&state.lock);
        state.release_index = -1;
        pthread_mutex_unlock(&state.lock);

        args[recycle_idx].ran = 0;
        const int rrc = pthread_create(
            &threads[recycle_idx], NULL, worker_main, &args[recycle_idx]);
        if (rrc != 0) {
            fprintf(stderr,
                "jit26_pthread_pool: recreated thread after retirement failed rc=%d\n",
                rrc);
            return 52;
        }

        pthread_mutex_lock(&state.lock);
        while (state.started < target + 1) {
            pthread_cond_wait(&state.cond, &state.lock);
        }
        pthread_mutex_unlock(&state.lock);
    }

    pthread_mutex_lock(&state.lock);
    state.release_all = 1;
    pthread_cond_broadcast(&state.cond);
    pthread_mutex_unlock(&state.lock);

    for (int i = 0; i < target; ++i) {
        void *ret = NULL;
        const int rc = pthread_join(threads[i], &ret);
        if (rc != 0 || ret != &args[i] || !args[i].ran) {
            fprintf(stderr, "jit26_pthread_pool: join %d failed rc=%d ran=%d\n",
                i, rc, args[i].ran);
            return 80 + i;
        }
    }

    fprintf(stderr, "jit26_pthread_pool: PASS (target=%d expect_fail_at=%d)\n",
        target, expect_fail_at);
    return 0;
}
