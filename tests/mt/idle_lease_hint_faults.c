/* Fail only the next auxiliary MOD from the borrowing worker. */
#include <errno.h>
#include <sys/epoll.h>

static _Thread_local int target = -1;
static _Thread_local int problem;
static _Thread_local int attempts;

void fail_lease_hint(int fd, int error) {
  target = fd;
  problem = error;
  attempts = 0;
}

int lease_hint_attempts(void) { return attempts; }

int __real_epoll_ctl(int epfd, int cmd, int fd, struct epoll_event *ev);
int __wrap_epoll_ctl(int epfd, int cmd, int fd, struct epoll_event *ev) {
  if (fd == target && cmd == EPOLL_CTL_MOD && ev && (ev->events & EPOLLONESHOT)) {
    if (++attempts == 1) {
      errno = problem;
      return -1;
    }
  }
  return __real_epoll_ctl(epfd, cmd, fd, ev);
}
