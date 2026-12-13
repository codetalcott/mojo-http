/* A process or thread limit that falls exactly on a server's pools, for
 * `poe smoke-pool-refusal` (SPEC E46).
 *
 * Preloaded into `bin/m0serve` (LD_PRELOAD on Linux, DYLD_INSERT_LIBRARIES
 * on macOS), it lets every thread start until the process first listens,
 * then lets M0_CUT_THREADS_AFTER_LISTEN more start and refuses the rest
 * with EAGAIN, which is what `pthread_create` answers at RLIMIT_NPROC or a
 * container's pids limit. Counting from `listen` rather than from the
 * start is what makes it exact: the Mojo runtime starts threads of its own
 * before `main` (a process limit of 0 aborts m0serve with "LLVM ERROR:
 * pthread_create failed" before it reaches a pool), and m0serve binds
 * before it wires its pools. A worker forked after the bind inherits the
 * count as it stood, so each worker is cut at the same place.
 *
 * A real limit cannot do this as a test: RLIMIT_NPROC counts every process
 * and thread of the user on the machine, so it is exact only for a user
 * with nothing else running (the unit tests' `ThreadLimit` uses address
 * space instead, which is per process but needs a forked child to drain
 * glibc's stack cache, and macOS does not enforce it).
 */
#define _GNU_SOURCE /* RTLD_NEXT; before the first header, or it is not seen */
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/socket.h>

static atomic_int listened = 0;
static atomic_int after = 0;

/* Whether the next thread is refused. */
static int refuse_next(void) {
    if (!atomic_load(&listened))
        return 0;
    const char *allowed = getenv("M0_CUT_THREADS_AFTER_LISTEN");
    if (!allowed)
        return 0;
    return atomic_fetch_add(&after, 1) >= atoi(allowed);
}

#ifdef __APPLE__

/* dyld's interposition: calls from every other image go to these, and
 * calls from this image reach the real functions. */
static int cut_listen(int fd, int backlog) {
    int rc = listen(fd, backlog);
    if (rc == 0)
        atomic_store(&listened, 1);
    return rc;
}

static int cut_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                              void *(*start)(void *), void *arg) {
    if (refuse_next())
        return EAGAIN;
    return pthread_create(thread, attr, start, arg);
}

__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} interposers[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)&cut_listen, (const void *)&listen},
    {(const void *)&cut_pthread_create, (const void *)&pthread_create},
};

#else

#include <dlfcn.h>

int listen(int fd, int backlog) {
    static int (*real)(int, int);
    if (!real)
        real = (int (*)(int, int))dlsym(RTLD_NEXT, "listen");
    int rc = real(fd, backlog);
    if (rc == 0)
        atomic_store(&listened, 1);
    return rc;
}

int pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                   void *(*start)(void *), void *arg) {
    static int (*real)(pthread_t *, const pthread_attr_t *,
                       void *(*)(void *), void *);
    if (!real)
        real = (int (*)(pthread_t *, const pthread_attr_t *,
                        void *(*)(void *), void *))dlsym(RTLD_NEXT, "pthread_create");
    if (refuse_next())
        return EAGAIN;
    return real(thread, attr, start, arg);
}

#endif
