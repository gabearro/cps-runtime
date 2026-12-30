/* Linux-only linker interposition for test_io_syscalls. No production hooks.
 * Each rule affects only the test thread, selected call and descriptor.
 * Short writes transmit a real prefix so retrying the wrong bytes is visible.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <pthread.h>
#include <stddef.h>
#include <poll.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/uio.h>

enum operation { Send, Vector, Receive, Duplicate, Accept, Dial, Status, Add, Wait, SetFlags, OpenPipe, Remove, PacketOut, PacketIn, Recheck, HintAdd, HintRenew, Count };
struct rule { int fd, left, error, limit, hits; };
static _Thread_local struct rule rules[Count];
static _Thread_local void (*on_attempt)(void);

void socket_fault(int op, int fd, int calls, int error, int limit) {
  rules[op] = (struct rule){fd, calls, error, limit, 0};
}
int socket_hits(int op) { return rules[op].hits; }
void socket_barrier(void (*action)(void)) { on_attempt = action; }

static struct rule *take(enum operation op, int fd) {
  struct rule *p = &rules[op];
  if (!p->left || (p->fd != -1 && p->fd != fd)) return NULL;
  --p->left;
  ++p->hits;
  if (on_attempt) {
    void (*action)(void) = on_attempt;
    on_attempt = NULL;
    action();
  }
  errno = p->error;
  return p;
}

static int interrupt_probe(struct pollfd *set, nfds_t n, int timeout) {
  /* Only the zero-time owner probes use this rule. */
  if (timeout == 0 && rules[Recheck].left) {
    for (nfds_t i = 0; i < n; ++i) {
      if (take(Recheck, set[i].fd)) return 1;
    }
  }
  return 0;
}

int __real_poll(struct pollfd *, nfds_t, int);
int __wrap_poll(struct pollfd *set, nfds_t n, int timeout) {
  if (interrupt_probe(set, n, timeout)) return -1;
  return __real_poll(set, n, timeout);
}

#if defined(__GLIBC__)
# if __GLIBC_PREREQ(2, 16)
/* With fortification, the compiler may check a stack array with a
 * runtime count via __poll_chk. Never inspect beyond the stated extent.
 * Leave invalid sizes and all uninjected calls to libc's checked entry. */
int __real___poll_chk(struct pollfd *, nfds_t, int, size_t);
int __wrap___poll_chk(struct pollfd *set, nfds_t n, int timeout, size_t bytes) {
  if (n <= bytes / sizeof(*set) && interrupt_probe(set, n, timeout)) return -1;
  return __real___poll_chk(set, n, timeout, bytes);
}
# endif
#endif

ssize_t __real_send(int, const void *, size_t, int);
ssize_t __wrap_send(int fd, const void *buf, size_t n, int flags) {
  struct rule *p = take(Send, fd);
  if (p && p->error) return -1;
  if (p && p->limit >= 0 && n > (size_t)p->limit) n = p->limit;
  return __real_send(fd, buf, n, flags);
}

ssize_t __real_writev(int, const struct iovec *, int);
ssize_t __wrap_writev(int fd, const struct iovec *vec, int n) {
  struct rule *p = take(Vector, fd);
  if (p && p->error) return -1;
  if (p && p->limit >= 0 && n == 2) {
    struct iovec cut[] = {vec[0], vec[1]};
    size_t left = p->limit;
    for (int i = 0; i < 2; ++i) {
      if (cut[i].iov_len > left) cut[i].iov_len = left;
      left -= cut[i].iov_len;
    }
    return __real_writev(fd, cut, n);
  }
  return __real_writev(fd, vec, n);
}

ssize_t __real_recv(int, void *, size_t, int);
ssize_t __wrap_recv(int fd, void *buf, size_t n, int flags) {
  struct rule *p = take(Receive, fd);
  if (p && p->error) return -1;
  return __real_recv(fd, buf, n, flags);
}

/* Pool bootstrap spans threads. Fail just the nth pipe or thread creation. */
static int pipes, workers, selectors;
void selector_fault(int n) { __atomic_store_n(&selectors, n, __ATOMIC_RELAXED); }
void startup_fault(int pipe_n, int worker_n) {
  __atomic_store_n(&pipes, pipe_n, __ATOMIC_RELAXED);
  __atomic_store_n(&workers, worker_n, __ATOMIC_RELAXED);
}
static int fail_next(int *counter) {
  int n = __atomic_load_n(counter, __ATOMIC_RELAXED);
  while (n > 0) {
    if (__atomic_compare_exchange_n(counter, &n, n - 1, 0,
                                    __ATOMIC_RELAXED, __ATOMIC_RELAXED))
      return n == 1;
  }
  return 0;
}
int __real_pthread_create(pthread_t *, const pthread_attr_t *,
                          void *(*)(void *), void *);
int __wrap_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                          void *(*start)(void *), void *arg) {
  if (fail_next(&workers)) return EAGAIN;
  return __real_pthread_create(thread, attr, start, arg);
}

int __real_epoll_create1(int);
int __wrap_epoll_create1(int flags) {
  if (fail_next(&selectors)) { errno = EMFILE; return -1; }
  return __real_epoll_create1(flags);
}

int __real_pipe2(int *, int);
int __wrap_pipe2(int *fds, int flags) {
  if (fail_next(&pipes)) { errno = EMFILE; return -1; }
  if (take(OpenPipe, -1)) return -1;
  return __real_pipe2(fds, flags);
}

/* Only the integer-valued fcntl operations used by this test are linked here. */
int __real_fcntl(int, int, ...);
int __wrap_fcntl(int fd, int cmd, ...) {
  if (cmd == F_GETFL || cmd == F_GETFD) return __real_fcntl(fd, cmd);
  if (cmd == F_SETFL && take(SetFlags, fd)) return -1;
  if ((cmd == F_DUPFD_CLOEXEC || cmd == F_DUPFD) && take(Duplicate, fd)) return -1;
  va_list ap;
  va_start(ap, cmd);
  int arg = va_arg(ap, int);
  va_end(ap);
  return __real_fcntl(fd, cmd, arg);
}

ssize_t __real_sendto(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
ssize_t __wrap_sendto(int fd, const void *buf, size_t n, int flags,
                      const struct sockaddr *addr, socklen_t len) {
  if (take(PacketOut, fd)) return -1;
  return __real_sendto(fd, buf, n, flags, addr, len);
}

ssize_t __real_recvfrom(int, void *, size_t, int, struct sockaddr *, socklen_t *);
ssize_t __wrap_recvfrom(int fd, void *buf, size_t n, int flags,
                        struct sockaddr *addr, socklen_t *len) {
  if (take(PacketIn, fd)) return -1;
  return __real_recvfrom(fd, buf, n, flags, addr, len);
}

int __real_accept4(int, struct sockaddr *, socklen_t *, int);
int __wrap_accept4(int fd, struct sockaddr *addr, socklen_t *len, int flags) {
  if (take(Accept, fd)) return -1;
  return __real_accept4(fd, addr, len, flags);
}

int __real_connect(int, const struct sockaddr *, socklen_t);
int __wrap_connect(int fd, const struct sockaddr *addr, socklen_t len) {
  /* EINTR may leave the dial in progress. Hard errors start no connection. */
  if (rules[Dial].error != EINTR && take(Dial, fd)) return -1;
  int rc = __real_connect(fd, addr, len);
  if ((rc == 0 || errno == EINPROGRESS) && take(Dial, fd)) return -1;
  return rc;
}

int __real_getsockopt(int, int, int, void *, socklen_t *);
int __wrap_getsockopt(int fd, int level, int name, void *val, socklen_t *len) {
  if (level == SOL_SOCKET && name == SO_ERROR && take(Status, fd)) return -1;
  return __real_getsockopt(fd, level, name, val, len);
}

int __real_epoll_ctl(int, int, int, struct epoll_event *);
int __wrap_epoll_ctl(int epfd, int cmd, int fd, struct epoll_event *ev) {
  if (ev && (ev->events & EPOLLONESHOT)) {
    if (cmd == EPOLL_CTL_ADD && take(HintAdd, fd)) return -1;
    if (cmd == EPOLL_CTL_MOD && take(HintRenew, fd)) return -1;
  }
  if (cmd == EPOLL_CTL_ADD && take(Add, fd)) return -1;
  if (cmd == EPOLL_CTL_DEL && take(Remove, fd)) return -1;
  return __real_epoll_ctl(epfd, cmd, fd, ev);
}

int __real_epoll_wait(int, struct epoll_event *, int, int);
int __wrap_epoll_wait(int epfd, struct epoll_event *ev, int n, int ms) {
  if (take(Wait, epfd)) return -1;
  return __real_epoll_wait(epfd, ev, n, ms);
}
