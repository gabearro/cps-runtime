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
const RecheckLimit = 64

type
  Grant = enum unserved, queued, delivered

  ReplacementGrant* = object
    ## Valid only while this registration is between DEL and ADD.
    marker: uint32

  Interest[T] = object
    generation: uint32
    writing, replacing: bool
    grant: Grant
    # Intrusive FIFO of registrations renewed before service. Links are
    # descriptor numbers plus one, so zero also works for an empty list.
    earlier, later: uint32
    data: T

  SocketSelector*[T] = ref object
    handle: cint
    when defined(linux) and sizeof(clong) == 8:
      coarse: bool
    needsRepair, nextNative: bool
    first, last: uint32
    count*: int
    generation: uint32
    # Pages never move. Replacing a callback keeps its links in the
    # slot even if releasing the old callback enters another poll.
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
    slot(s, fd).generation != 0 and not slot(s, fd).replacing

proc getData*[T](s: SocketSelector[T], fd: int | SocketHandle): var T {.inline.} =
  ## Borrow the data of a registered descriptor until that registration is removed.
  slot(s, fd).data

proc readInterest*[T](s: SocketSelector[T], fd: SocketHandle): bool {.inline.} =
  ## The reactor has already established that the descriptor is registered.
  not slot(s, fd).writing

type Change = enum add, modify, remove

proc change(handle: cint, fd: SocketHandle, writing: bool, generation: uint32, op: Change,
            rebuilding: static bool = false) =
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
    when defined(linux) and rebuilding:
      # Other closed slots can be awaiting their owner's unregister.
      # Do not let one prevent an unrelated live registration. Verify
      # the descriptor independently so a real ADD error still fails.
      if err.cint == EBADF and retryInterrupted(fcntl(cint(fd), F_GETFD)) < 0 and
          osLastError().cint == EBADF: return
    # On Linux a duplicated open file can retain a live epoll watch
    # after its numeric descriptor is closed or reused. A failed DEL
    # must schedule a rebuild, even for EBADF or ENOENT.
    when defined(macosx):
      if op == remove and err.cint in [ENOENT, EBADF]: return
    selectorError(err)

proc rebuild[T](s: SocketSelector[T]) {.noinline.} =
  # Keep the page table, ownership, generations and pending event tokens
  # intact. Only swap kernel handles after all live filters are installed.
  let replacement = newSocketSelector[T]()
  try:
    for index, page in s.pages:
      if page == nil: continue
      for offset in 0 ..< SlotsPerPage:
        # Rebuilding only needs the slot metadata. Its payload can be
        # move-only and must stay installed throughout the repair.
        let item = addr page[offset]
        if item.generation == 0 or item.replacing: continue
        let fd = SocketHandle(index * SlotsPerPage + offset)
        when defined(linux):
          # The replacement can itself reuse an already closed number.
          if cint(fd) == replacement.handle: continue
        change(replacement.handle, fd, item.writing, item.generation, add,
               rebuilding = true)
  except:
    replacement.close()
    raise
  let old = s.handle
  s.handle = replacement.handle
  s.needsRepair = false
  if old != s.handle: discard posix.close(old)

when defined(linux):
  proc borrowSelector[T](s: SocketSelector[T]): cint =
    # Only for a synchronous owner-side wait. Another registration or
    # callback could replace this handle, so never save it across a turn.
    if unlikely(s.needsRepair): s.rebuild()
    s.handle

proc unlink[T](s: SocketSelector[T], fd: int) {.noinline.} =
  let item = addr slot(s, fd)
  assert item.grant == queued
  let before = item.earlier
  let after = item.later
  if before == 0: s.first = after
  else: slot(s, before - 1).later = after
  if after == 0: s.last = before
  else: slot(s, after - 1).earlier = before
  item.earlier = 0
  item.later = 0
  item.grant = unserved

proc prioritize[T](s: SocketSelector[T], fd: int) {.noinline.} =
  let item = addr slot(s, fd)
  if item.grant == queued: return
  let id = uint32(fd) + 1
  item.grant = queued
  item.earlier = s.last
  item.later = 0
  if s.last == 0: s.first = id
  else: slot(s, s.last - 1).later = id
  s.last = id

proc claimGrant[T](s: SocketSelector[T], fd: int) {.inline.} =
  let item = addr slot(s, fd)
  if unlikely(item.grant == queued): s.unlink(fd)
  item.grant = delivered

proc forgetPosition[T](s: SocketSelector[T], fd: SocketHandle) =
  let item = addr slot(s, fd)
  if item.grant == queued: s.unlink(fd.int)
  item.generation = 0
  item.grant = unserved
  item.replacing = false

proc unregisterImpl[T](s: SocketSelector[T], fd: SocketHandle,
                       preserveGrant: static bool): ReplacementGrant =
  let item = addr slot(s, fd)
  let generation = item.generation
  let writing = item.writing
  # The old callback's destructor may poll, unregister or replace this
  # slot. Finish all owner bookkeeping before allowing it to run.
  var old: T
  system.swap(old, item.data)
  dec s.count
  if preserveGrant and item.grant != delivered:
    item.replacing = true
    result.marker = generation
  else:
    s.forgetPosition(fd)
  try:
    change(s.handle, fd, writing, generation, remove)
  except IOSelectorsException:
    # A failed DEL can indicate a reused number with the original file
    # still alive through an alias. Its service position cannot transfer.
    s.needsRepair = true
    s.forgetPosition(fd)
    result.marker = 0
  finally:
    reset(old)

proc unregister*[T](s: SocketSelector[T], fd: SocketHandle) =
  ## End one registration and discard its scheduling position.
  discard s.unregisterImpl(fd, preserveGrant = false)

proc unregisterForReplacement*[T](s: SocketSelector[T],
                                  fd: SocketHandle): ReplacementGrant =
  ## Reserve the old position until the owner installs the new callback.
  s.unregisterImpl(fd, preserveGrant = true)

proc discardReplacement*[T](s: SocketSelector[T], fd: SocketHandle) =
  ## Explicit removal during callback destruction cancels the reservation.
  let page = int(fd) div SlotsPerPage
  if int(fd) >= 0 and page < s.pages.len and s.pages[page] != nil and
      slot(s, fd).replacing:
    s.forgetPosition(fd)

proc newGeneration[T](s: SocketSelector[T]): uint32 {.inline.} =
  inc s.generation
  if s.generation == 0: inc s.generation
  s.generation

proc noteRearm[T](s: SocketSelector[T], fd: SocketHandle) {.inline.} =
  # A retained filter was rearmed without a kernel registration change.
  let item = addr slot(s, fd)
  if item.grant == delivered: item.grant = unserved
  else: s.prioritize(fd.int)

proc refreshHandle[T](s: SocketSelector[T], fd: SocketHandle) =
  # Confirm the current kernel interest, even when the new callback
  # compares equal. The descriptor could have been closed and reused.
  # A fresh generation still rejects all earlier readiness records.
  if unlikely(s.needsRepair): s.rebuild()
  let generation = s.newGeneration()
  let item = addr slot(s, fd)
  change(s.handle, fd, item.writing, generation, modify)
  item.generation = generation
  if item.grant == delivered: item.grant = unserved
  else: s.prioritize(fd.int)

proc registerPending[T](s: SocketSelector[T], fd: SocketHandle,
                        events: set[Event], data: var T,
                        replacement = default(ReplacementGrant)) =
  # A failed ADD leaves the payload with the reactor for a retry. Only
  # consume it once all fallible kernel operations have succeeded.
  assert events == {Event.Read} or events == {Event.Write}
  if unlikely(s.needsRepair): s.rebuild()
  let page = int(fd) div SlotsPerPage
  if page >= s.pages.len: s.pages.setLen(page + 1)
  if s.pages[page] == nil: new(s.pages[page])
  let item = addr slot(s, fd)
  let preserve = item.replacing and replacement.marker == item.generation
  if item.replacing and not preserve: s.forgetPosition(fd)
  let writing = Event.Write in events
  let generation = s.newGeneration()
  try:
    change(s.handle, fd, writing, generation, add)
  except IOSelectorsException:
    if preserve: s.forgetPosition(fd)
    raise
  item.generation = generation
  item.replacing = false
  item.writing = writing
  # A user-defined assignment hook can raise or reenter the reactor.
  # Publish the already-owned payload without calling one during commit.
  system.swap(item.data, data)
  inc s.count
  if preserve: s.prioritize(fd.int)

proc registerOwned[T](s: SocketSelector[T], fd: SocketHandle,
                      events: set[Event], data: sink T,
                      replacement: ReplacementGrant) {.inline.} =
  # This scope owns the writable payload and drops it on failed ADD.
  s.registerPending(fd, events, data, replacement)

proc registerHandle*[T](s: SocketSelector[T], fd: SocketHandle,
                        events: set[Event], data: sink T,
                        replacement = default(ReplacementGrant)) {.nodestroy.} =
  ## Install a read or write interest and store its data after registration succeeds.
  # Large sink arguments can point into a read-only literal. Transfer
  # ownership through writable storage before swapping with the slot.
  var pending = data
  s.registerOwned(fd, events, pending, replacement)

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

proc recheck[T](s: SocketSelector[T],
                events: var openArray[SocketEvent]): int {.noinline.} =
  # Probe a bounded prefix. A held position is neither ready nor stale.
  # Skip it without unlinking, including when all other probes are dry.
  var probes {.noinit.}: array[RecheckLimit, TPollfd]
  var id = s.first
  var n = 0
  for i in 0 ..< RecheckLimit:
    if id == 0: break
    let fd = cint(id - 1)
    let item = addr slot(s, fd)
    id = item.later
    if item.replacing: continue
    probes[n] = TPollfd(fd: fd,
      events: cshort(if item.writing: POLLOUT else: POLLIN))
    inc n
  if n == 0: return
  let ready = posix.poll(addr probes[0], Tnfds(n), 0)
  if ready < 0:
    if osLastError().cint == EINTR: return -1
    # The native selector is authoritative if the auxiliary probe fails.
    return
  for i in 0 ..< n:
    let probe = probes[i]
    if probe.revents == 0 or (probe.revents and POLLNVAL) != 0:
      s.unlink(probe.fd.int)
      continue
    if result == events.len: break
    let item = addr slot(s, probe.fd)
    let id = (uint64(item.generation) shl 32) or uint32(probe.fd).uint64
    var e: SocketEvent
    when defined(linux):
      e.data.u64 = id
      if (probe.revents and POLLIN) != 0: e.events = e.events or EPOLLIN
      if (probe.revents and POLLOUT) != 0: e.events = e.events or EPOLLOUT
      if (probe.revents and POLLERR) != 0: e.events = e.events or EPOLLERR
      if (probe.revents and POLLHUP) != 0: e.events = e.events or EPOLLHUP
    else:
      e.udata = id
      e.ident = probe.fd.uint64
      e.filter = if item.writing: EVFILT_WRITE else: EVFILT_READ
    events[result] = e
    inc result
  s.nextNative = result != 0

proc token(e: SocketEvent): uint64 {.inline.} =
  when defined(linux): e.data.u64
  else: e.udata

proc fd*(e: SocketEvent): int {.inline.} =
  ## Return the descriptor number carried by a native socket event.
  int(e.token and 0xffff_ffff'u64)

proc selectInto*[T](s: SocketSelector[T], timeout: int64, events: var openArray[SocketEvent],
                    reportInterrupt: static bool = false): int =
  ## Wait for events. When requested, return -1 for an interrupted
  ## wait so the caller can distinguish it from an empty ready list.
  const interrupted = if reportInterrupt: -1 else: 0
  if unlikely(s.needsRepair): s.rebuild()
  # Always give native events a chance after a productive recheck.
  if unlikely(s.nextNative):
    s.nextNative = false
  elif unlikely(s.first != 0):
    result = s.recheck(events)
    if result < 0: return interrupted
    if result > 0:
      return
  result = s.pollKernel(timeout, events)
  if unlikely(result < 0):
    # EINTR returns to the timer phase so we recompute the deadline. For
    # other failures rebuild once. Never repeat a relative timeout or
    # silently spin on a permanently unusable selector.
    if osLastError().int == EINTR: return interrupted
    s.needsRepair = true
    s.rebuild()
    result = s.pollKernel(0, events)
    if result < 0:
      let err = osLastError()
      if err.int == EINTR: return interrupted
      selectorError(err)

proc registration*[T](s: SocketSelector[T], e: SocketEvent): ptr T {.inline.} =
  ## Return the current data for an event from this selector, or nil if it is stale.
  # Native events and rechecks carry the generation at observation.
  # Pages never move. Revalidate at delivery, including a saved suffix.
  let item = addr slot(s, e.fd)
  if item.generation == uint32(e.token shr 32) and not item.replacing:
    result = addr item.data
