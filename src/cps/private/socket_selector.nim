## Level-triggered socket readiness for an owner reactor. Each descriptor
## has a single read or write interest. Readiness is a hint to retry I/O.
## Only the socket operation itself may consume a pending SO_ERROR.
import std/[nativesockets, os, posix, selectors]
from ./platform import retryInterrupted

when defined(linux):
  import posix/epoll
  let closeOnExec {.importc: "EPOLL_CLOEXEC", header: "<sys/epoll.h>".}: cint
  type SocketEvent* = EpollEvent
elif defined(macosx):
  import posix/kqueue
  let immediate {.importc: "KEVENT_FLAG_IMMEDIATE", header: "<sys/event.h>".}: cuint
  type
    SocketEvent* {.importc: "struct kevent64_s", header: "<sys/event.h>", bycopy.} = object
      ident: uint64
      filter: int16
      flags: uint16
      fflags: uint32
      data: int64
      udata: uint64
      ext: array[2, uint64]

  proc kevent64(kq: cint, changes: ptr SocketEvent, nchanges: cint,
                events: ptr SocketEvent, nevents: cint, flags: cuint,
                timeout: ptr Timespec): cint {.importc, header: "<sys/event.h>".}

const SlotsPerPage = 128

type
  Interest[T] = object
    generation: uint32
    writing: bool
    data: T

  SocketSelector*[T] = ref object
    handle: cint
    when defined(linux) and sizeof(clong) == 8:
      coarse: bool
    needsRepair: bool
    count*: int
    generation: uint32
    # Allocate only the pages that contain registered descriptors.
    pages: seq[ref array[SlotsPerPage, Interest[T]]]

proc selectorError(err: OSErrorCode) {.noreturn.} =
  raise newException(IOSelectorsException, osErrorMsg(err))

proc newSocketSelector*[T](): SocketSelector[T] =
  ## Open an empty native socket selector for one reactor.
  when defined(linux):
    let handle = retryInterrupted(epoll_create1(closeOnExec))
  else:
    let handle = retryInterrupted(kqueue())
  if handle < 0: selectorError(osLastError())
  when defined(macosx):
    if retryInterrupted(fcntl(handle, F_SETFD, FD_CLOEXEC)) < 0:
      let err = osLastError()
      discard posix.close(handle)
      selectorError(err)
  SocketSelector[T](handle: handle)

proc close*[T](s: SocketSelector[T]) =
  ## Close the selector handle. The caller retains ownership of its sockets.
  discard posix.close(s.handle)

proc isEmpty*[T](s: SocketSelector[T]): bool {.inline.} =
  ## Return true when no descriptors are registered.
  s.count == 0

template slot(s, fd: untyped): untyped =
  s.pages[int(fd) div SlotsPerPage][int(fd) mod SlotsPerPage]

proc contains*[T](s: SocketSelector[T], fd: int | SocketHandle): bool {.inline.} =
  ## Check whether the selector has a live slot for this descriptor.
  let page = int(fd) div SlotsPerPage
  int(fd) >= 0 and page < s.pages.len and s.pages[page] != nil and
    slot(s, fd).generation != 0

proc getData*[T](s: SocketSelector[T], fd: int | SocketHandle): var T {.inline.} =
  ## Borrow the data of a registered descriptor until that registration is removed.
  slot(s, fd).data

proc readInterest*[T](s: SocketSelector[T], fd: SocketHandle): bool {.inline.} =
  ## The reactor has already established that the descriptor is registered.
  not slot(s, fd).writing

type Change = enum add, modify, remove

proc change(handle: cint, fd: SocketHandle, writing: bool, generation: uint32, op: Change) =
  # A duplicate may keep the old open file description in epoll even
  # after its number has been recycled. Tag events without storing a
  # managed pointer in the kernel.
  let token = (uint64(generation) shl 32) or uint32(int(fd)).uint64
  var event: SocketEvent
  when defined(linux):
    event.data.u64 = token
    # A peer that shuts down its write end can still read our response.
    # RDHUP must not wake a blocked writer until there is actual space.
    event.events = if writing: EPOLLOUT else: EPOLLIN or EPOLLRDHUP
    let command = case op
                  of add: EPOLL_CTL_ADD
                  of modify: EPOLL_CTL_MOD
                  of remove: EPOLL_CTL_DEL
    template submit(): untyped = epoll_ctl(handle, command.cint, fd, addr event)
  else:
    event.ident = uint64(int(fd))
    event.filter = if writing: EVFILT_WRITE else: EVFILT_READ
    event.udata = token
    event.flags = if op == remove: EV_DELETE else: EV_ADD
    template submit(): untyped = kevent64(handle, addr event, 1, nil, 0, 0, nil)
  if retryInterrupted(submit()) < 0:
    let err = osLastError()
    if op == remove and err.cint in [ENOENT, EBADF]: return
    selectorError(err)

proc rebuild[T](s: SocketSelector[T]) {.noinline.} =
  # Keep the page table, ownership, generations and pending event tokens
  # intact. Only swap kernel handles after all live filters are installed.
  let replacement = newSocketSelector[T]()
  try:
    for index, page in s.pages:
      if page == nil: continue
      for offset, item in page[]:
        if item.generation == 0: continue
        let fd = SocketHandle(index * SlotsPerPage + offset)
        change(replacement.handle, fd, item.writing, item.generation, add)
  except:
    replacement.close()
    raise
  let old = s.handle
  s.handle = replacement.handle
  s.needsRepair = false
  if old != s.handle: discard posix.close(old)

proc unregister*[T](s: SocketSelector[T], fd: SocketHandle) =
  ## Remove a registered descriptor and invalidate its outstanding events.
  # Clear the slot even when close already removed the kernel interest.
  # Keep the old callback alive until the deletion is finished.
  let old = move(slot(s, fd))
  dec s.count
  try:
    change(s.handle, fd, old.writing, old.generation, remove)
  except IOSelectorsException:
    # The operation no longer owns this descriptor. A leftover kernel
    # interest can cause a permanent wake loop or reject the next ADD.
    s.needsRepair = true

proc registerHandle*[T](s: SocketSelector[T], fd: SocketHandle,
                        events: set[Event], data: sink T) =
  ## Install a read or write interest and store its data after registration succeeds.
  assert events == {Event.Read} or events == {Event.Write}
  if unlikely(s.needsRepair): s.rebuild()
  let writing = Event.Write in events
  inc s.generation
  if s.generation == 0: inc s.generation
  change(s.handle, fd, writing, s.generation, add)
  let page = int(fd) div SlotsPerPage
  if page >= s.pages.len: s.pages.setLen(page + 1)
  if s.pages[page] == nil: new(s.pages[page])
  slot(s, fd) = Interest[T](writing: writing, generation: s.generation, data: move(data))
  inc s.count

proc updateHandle*[T](s: SocketSelector[T], fd: SocketHandle, events: set[Event]) =
  ## Change the interest of an existing descriptor while retaining its data.
  # Only an owner rearming the same socket may reuse the kernel filter.
  let item = addr slot(s, fd)
  let writing = Event.Write in events
  if item.writing != writing:
    when defined(macosx):
      change(s.handle, fd, item.writing, item.generation, remove)
    change(s.handle, fd, writing, item.generation, modify)
    item.writing = writing

when defined(linux) and sizeof(clong) == 8:
  # Ask the kernel directly so an older libc still gets precise waits.
  # Use the millisecond API on old headers, kernels or restricted systems.
  {.emit: """
  #include <sys/syscall.h>
  #ifndef SYS_epoll_pwait2
  #define SYS_epoll_pwait2 (-1)
  #endif
  """.}
  let pollWithDeadline {.importc: "SYS_epoll_pwait2", nodecl.}: clong
  proc systemCall(number: clong): clong {.importc: "syscall", header: "<unistd.h>", varargs.}

  proc timedWait(handle: cint, events: ptr SocketEvent, count: cint,
                 ns: int64, coarse: var bool): cint =
    if not coarse and pollWithDeadline >= 0:
      var ts = Timespec(tv_sec: posix.Time(ns div 1_000_000_000),
                        tv_nsec: clong(ns mod 1_000_000_000))
      result = cint(systemCall(pollWithDeadline, handle, events, count, addr ts,
                               nil, sizeof(culong)))
      if result >= 0 or errno notin [ENOSYS, EPERM]: return
      coarse = true
    result = epoll_wait(handle, events, count, cint(1 + (ns - 1) div 1_000_000))

proc pollKernel[T](s: SocketSelector[T], timeout: int64,
                   events: var openArray[SocketEvent]): int {.inline.} =
  let handle = s.handle
  when defined(linux):
    if timeout <= 0:
      result = int(epoll_wait(handle, addr events[0], cint(events.len), cint(timeout)))
    else:
      when sizeof(clong) == 8:
        result = int(timedWait(handle, addr events[0], cint(events.len), timeout, s.coarse))
      else:
        let ms = cint(1 + (timeout - 1) div 1_000_000)
        result = int(epoll_wait(handle, addr events[0], cint(events.len), ms))
  else:
    # Use kevent64 for both changes and waits. A zero timespec on legacy
    # kevent can still sleep after a socket drains. IMMEDIATE never waits.
    var ts: Timespec
    var flags: cuint
    var wait: ptr Timespec
    if timeout == 0:
      flags = immediate
    elif timeout > 0:
      ts.tv_sec = posix.Time(timeout div 1_000_000_000)
      ts.tv_nsec = clong(timeout mod 1_000_000_000)
      wait = addr ts
    result = int(kevent64(handle, nil, 0, addr events[0], cint(events.len), flags, wait))

proc selectInto*[T](s: SocketSelector[T], timeout: int64, events: var openArray[SocketEvent]): int =
  ## Wait up to the supplied number of nanoseconds and return the number of events written.
  if unlikely(s.needsRepair): s.rebuild()
  result = s.pollKernel(timeout, events)
  if unlikely(result < 0):
    # EINTR returns to the timer phase so we recompute the deadline. For
    # other failures rebuild once. Never repeat a relative timeout or
    # silently spin on a permanently unusable selector.
    if osLastError().int == EINTR: return 0
    s.needsRepair = true
    s.rebuild()
    result = s.pollKernel(0, events)
    if result < 0:
      let err = osLastError()
      if err.int == EINTR: return 0
      selectorError(err)

proc token(e: SocketEvent): uint64 {.inline.} =
  when defined(linux): e.data.u64
  else: e.udata

proc fd*(e: SocketEvent): int {.inline.} =
  ## Return the descriptor number carried by a native socket event.
  int(e.token and 0xffff_ffff'u64)

proc registration*[T](s: SocketSelector[T], e: SocketEvent): ptr T {.inline.} =
  ## Return the current data for an event from this selector, or nil if it is stale.
  # The kernel can only return a token we submitted. Pages never move or
  # disappear. Check the generation at delivery, including a saved suffix.
  let item = addr slot(s, e.fd)
  if item.generation == uint32(e.token shr 32): result = addr item.data
