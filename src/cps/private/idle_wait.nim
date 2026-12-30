## An extra set of one-shot read hints for an interchangeable TCP service.
## The owner's normal selector is always authoritative. Nothing here takes
## a callback, an event or a managed object from another reactor.
import std/[nativesockets, os, posix]
import posix/epoll
from ./platform import retryInterrupted
import ./lease_progress
import ./lease_retry

let closeOnExec {.importc: "EPOLL_CLOEXEC", header: "<sys/epoll.h>".}: cint
let once {.importc: "EPOLLONESHOT", header: "<sys/epoll.h>".}: uint32
const UseLocalWait* = -2

proc newHintQueue*(): cint =
  ## Create a service-owned input queue with close-on-exec set.
  result = retryInterrupted(epoll_create1(closeOnExec))
  if result < 0: raiseOSError(osLastError(), "Cannot create TCP readiness queue")

proc watchInput*(queue: cint, fd: SocketHandle, key: uint64, renew: bool): bool =
  ## Install or renew one read hint for the lifetime of this enrollment.
  var e: EpollEvent
  e.events = EPOLLIN or once
  e.data.u64 = key
  let op = if renew: EPOLL_CTL_MOD else: EPOLL_CTL_ADD
  retryInterrupted(epoll_ctl(queue, op.cint, fd, addr e)) == 0

proc forgetInput*(queue: cint, fd: SocketHandle) =
  ## Remove interest before closing the original descriptor. A duplicate
  ## can keep its file alive. A failed deletion can leave at most one stale
  ## hint with the old identity.
  discard retryInterrupted(epoll_ctl(queue, EPOLL_CTL_DEL.cint, fd, nil))

proc nextHint*(queue: cint, key: var uint64): bool =
  ## Consume one hint under the lane lock without waiting for input.
  var e: EpollEvent
  if epoll_wait(queue, addr e, 1, 0) != 1: return false
  key = e.data.u64
  true

type PeerWait* = ref object
  ## Construct once on the worker. The peer queue handles stay valid for
  ## the lifetime of the group, including worker detach and reattachment.
  handles*: seq[TPollfd]
  own*, cursor*: int
  progress*: ptr ReactorProgress
  retries*: seq[ptr RetrySlot]
  available*: proc(): bool {.closure, raises: [].}
  service*: proc(source: int, ownerReady: proc(): bool {.nimcall, gcsafe.}) {.closure.}

proc publishSelected*(p: PeerWait, batch: uint64, outstanding: int,
                      executing: bool) {.inline.} =
  ## The installed service closure keeps the native lane alive. No pointer
  ## to this worker's selector or a managed callback is published.
  if p.progress != nil:
    p.progress.publish(batch, outstanding, executing)

proc pollForInput(fds: ptr TPollfd, n: Tnfds, timeout: ptr Timespec,
                  mask: pointer): cint {.importc: "ppoll", header: "<poll.h>".}

proc waitForPeer*(p: PeerWait, local: cint, timeoutNs: int64): int =
  ## Called only when about to park. Borrow the local selector for this
  ## wait only. A timeout, interruption or local wake goes to the ordinary
  ## nonblocking poll. The scheduler recomputes any remaining deadline.
  let n = p.handles.len
  if p.retries.len > 0:
    for i in 0 ..< n:
      p.handles[i].fd = p.retries[i].input()
  p.handles[p.own].fd = local
  var ts: Timespec
  var duration: ptr Timespec
  if timeoutNs >= 0:
    ts.tv_sec = posix.Time(timeoutNs div 1_000_000_000)
    ts.tv_nsec = clong(timeoutNs mod 1_000_000_000)
    duration = addr ts
  let rc = pollForInput(addr p.handles[0], Tnfds(n), duration, nil)
  p.handles[p.own].fd = -1
  if rc < 0 and osLastError().cint != EINTR:
    # Keep the ordinary selector and its deadline if a restricted kernel
    # rejects ppoll. The failure itself is not a source of runnable work.
    return UseLocalWait
  if rc <= 0 or p.handles[p.own].revents != 0: return -1
  for _ in 0 ..< n:
    let i = p.cursor
    p.cursor = (i + 1) mod n
    if i != p.own and (p.handles[i].revents and POLLIN) != 0: return i
  -1
