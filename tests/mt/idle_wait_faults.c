/* Inject failures only on the helper that enables them. */
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <time.h>
static _Thread_local int failing;
static _Atomic unsigned int interruptions, refusals, normal;
void cpsWaitFaultStart(void) { failing = 1; }
void cpsWaitFaultEnd(void) { failing = 0; }
unsigned int cpsWaitFaultCount(int which) {
    return atomic_load(which == 0 ? &interruptions : which == 1 ? &refusals : &normal);
}
extern int __real_ppoll(struct pollfd *, nfds_t, const struct timespec *, const sigset_t *);
int __wrap_ppoll(struct pollfd *set, nfds_t count, const struct timespec *duration, const sigset_t *mask) {
    if (failing == 1) {
        ++failing;
        atomic_fetch_add(&interruptions, 1);
        errno = EINTR;
        return -1;
    }
    if (failing == 2) {
        atomic_fetch_add(&refusals, 1);
        errno = ENOSYS;
        return -1;
    }
    atomic_fetch_add(&normal, 1);
    return __real_ppoll(set, count, duration, mask);
}
