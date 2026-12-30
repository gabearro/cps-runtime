## CPS I/O TCP
##
## Provides TCP client (TcpStream) and server (TcpListener) sockets
## integrated with the CPS event loop.

import std/[monotimes, nativesockets, net, os]
when defined(linux):
  from std/posix import shutdown, SHUT_WR, TCP_NODELAY, IPV6_V6ONLY,
    sysconf, SC_OPEN_MAX
  from std/bitops import fastLog2
elif defined(posix):
  from std/posix import shutdown, SHUT_WR, SHUT_RDWR, TCP_NODELAY, IPV6_V6ONLY
else:
  from std/winlean import shutdown
  const WindowsShutdownWrite = 1.cint
import ../runtime
when not defined(posix):
  import ../transform
import ../eventloop
import ../private/platform except AF_INET, AF_INET6, IPPROTO_TCP, IPPROTO_IPV6, SOCK_STREAM
import ../private/socket_stream
when defined(posix):
  import ../private/idle_slots
  export IdleTcpGroup, newIdleTcpGroup
  when defined(linux):
    from ../eventloop {.all.} as reactorDetails import NativeSockets
    when NativeSockets:
      from ../eventloop {.all.} as sharingDetails import setPeerWait
      import ../private/idle_wait
      export ReadyTcpGroup, newReadyTcpGroup
import ../private/socket_release
export FrameSignal, SignalReadDriver, stopped
import ../private/turn_budget
import ./streams
import ./dns
import ./timeouts
import ./udp

when defined(linux):
  const TCP_DEFER_ACCEPT_OPT = 9.cint  # Linux <netinet/tcp.h>
const TcpConnectPerAddressTimeoutMs = 5000

proc ipprotoTcp(): cint {.inline.} =
  result = cint(toInt(IPPROTO_TCP))

proc ipprotoIpv6(): cint {.inline.} =
  result = cint(toInt(IPPROTO_IPV6))

proc setSoNosigpipe(fd: SocketHandle) {.inline.} =
  ## On macOS/BSD, set SO_NOSIGPIPE to prevent SIGPIPE on broken-pipe writes.
  ## Combined with the global SIGPIPE ignore, this provides defense in depth.
  when defined(macosx) or defined(bsd):
    var yes: cint = 1
    discard setsockopt(fd, SOL_SOCKET.cint, SO_NOSIGPIPE,
                       addr yes, sizeof(yes).SockLen)

# Ensure SIGPIPE is ignored at module init — before any socket I/O.
when defined(posix):
  from std/posix import signal, SIGPIPE, SIG_IGN
  posix.signal(SIGPIPE, SIG_IGN)

# ============================================================
# TcpStream - connected TCP socket as AsyncStream
# ============================================================

type
  TcpStream* = ref object of SocketStream
    domain: Domain
    when defined(macosx):
      deferredRelease: bool

proc defersSocketRelease*(s: TcpStream): bool {.inline.} =
  ## True if the caller permitted deferred release of this ephemeral TCP fd.
  when defined(macosx): s.deferredRelease
  else: false

when defined(posix):
  proc writeWaitHandle*(s: TcpStream): SocketHandle =
    ## Borrow the stream's separate selector handle for write-side waits.
    ## TLS may wait for either readability or writability here while a read
    ## is pending on s.fd. The handle is allocated lazily and closed by the
    ## stream. Raises AsyncIoError if the socket is closed or duplication fails.
    s.socketWriteHandle()

proc waitReadable*(s: TcpStream, timeoutMs: int = 0): CpsVoidFuture =
  ## Wait for input or EOF without consuming bytes. Positive deadlines fail
  ## with TimeoutError. Only one read or read wait may be pending per socket.
  ## Keep the stream on its reactor and close it through the stream API.
  s.waitSocketReadable(timeoutMs)

proc startWritevBorrowed*(s: TcpStream, first: string, second: pointer,
                          size: int, pending: var CpsVoidFuture) {.inline.} =
  ## Poll directly into an empty slot. On immediate success it remains nil.
  ## Otherwise keep both buffers alive and unchanged until completion.
  s.startSocketWritev(first, second, size, pending)

proc pollWritevBorrowed*(s: TcpStream, first: string,
                         second: pointer, size: int): CpsVoidFuture =
  ## Poll a two-part write. A nil result indicates synchronous success. Otherwise keep both buffers
  ## valid until the returned future finishes, including on partial writes.
  s.startWritevBorrowed(first, second, size, result)

proc waitReadableFrame*(s: TcpStream, timeoutMs: int = 0): auto =
  ## Await input or EOF from a CPS frame. A local reactor can arm the
  ## frame directly. Cancelling the task releases its own pending wait on
  ## the socket's reactor. Use waitReadable for an independent future.
  s.socketReadableFrame(timeoutMs)

when defined(posix):
  proc waitAtMessageBoundary*(s: TcpStream, timeoutMs: int = 0): auto =
    ## Wait for input without retaining any protocol state across messages.
    ## An enrolled socket can move to a peer during this wait. In that case
    ## the old task sees a closed stream and must end without retrying.
    ## A partial message, buffered input or pending write is not a boundary.
    s.socketReadableBoundary(timeoutMs, default(ScopedReadDriver))

proc driveReadableFrame*(s: TcpStream, timeoutMs: int, drive: ReadDriver): auto =
  ## Wait for input. On the owning reactor, drive one synchronous step
  ## when ready. Returning true requests another wait with a fresh deadline.
  ## On false, on fallback or if rearm is declined, resume the awaiting task.
  ## The driver must record its progress before returning, check done after
  ## invoking user code, and own any buffers passed to a pending operation.
  s.socketReadableFrame(timeoutMs, drive)

proc driveReadableSignal*(s: TcpStream, timeoutMs: int, drive: SignalReadDriver): auto =
  ## Wait for input. On the owning reactor, drive one synchronous step
  ## when ready. Returning true requests another wait with a fresh deadline.
  ## On false, on fallback or if rearm is declined, resume the awaiting task.
  ## The driver must record its progress before returning, check signal.stopped after
  ## invoking user code, and own any buffers passed to a pending operation.
  s.socketReadableSignal(timeoutMs, drive)

when not defined(posix):
  proc tcpStreamWritevBorrowed(s: AsyncStream, first: pointer, firstLen: int,
                               second: pointer,
                               secondLen: int): CpsVoidFuture {.cps.} =
    ## Windows has no writev; retain borrowed storage and issue both sends.
    if firstLen > 0:
      await s.writeBorrowed(first, firstLen)
    if secondLen > 0:
      await s.writeBorrowed(second, secondLen)

proc tcpStreamClose(s: AsyncStream) =
  let ts = TcpStream(s)
  when defined(posix):
    if ts.idleTicket != nil and ts.idleTicket.retire():
      # A duplicate now belongs to another reactor. shutdown and recv
      # would also affect that descriptor, even after unregister.
      ts.closeSocketIo()
      ts.fd.close()
      return
  ts.closeSocketIo()
  # Half-close write side first: the kernel sends FIN *after* all pending
  # send-buffer data has been transmitted. Without this, close() on a socket
  # with unread receive-buffer data sends TCP RST, which causes the peer
  # kernel to discard ALL unread data from its receive buffer — including
  # data we just wrote (e.g. an IRC QUIT message).
  when defined(posix):
    discard shutdown(ts.fd, SHUT_WR)
  else:
    discard shutdown(ts.fd, WindowsShutdownWrite)
  # Drain the receive buffer so close() finds it empty and sends FIN
  # instead of RST. Non-blocking socket: recv returns -1/EAGAIN when empty.
  var drainBuf: array[4096, byte]
  for i in 0 ..< 16:
    if recv(ts.fd, addr drainBuf[0], 4096.cint, 0'i32) <= 0:
      break
  when defined(macosx):
    if ts.deferredRelease:
      getEventLoop().releaseSocketFd(ts.fd, true)
      return
  ts.fd.close()

proc closeImmediately*(ts: TcpStream) =
  ## Close a TCP stream without half-close/drain processing.
  ##
  ## This is appropriate when a protocol implementation has consumed the
  ## complete inbound message and has already queued its complete response.
  ## Generic `close()` remains graceful for protocols such as IRC where unread
  ## peer data could otherwise turn the close into a reset.
  if ts.isNil or ts.closed:
    return
  ts.closed = true
  when defined(posix):
    if ts.idleTicket != nil: discard ts.idleTicket.retire()
  ts.closeSocketIo()
  ts.fd.close()

proc newTcpStream*(fd: SocketHandle, domain: Domain = AF_INET): TcpStream =
  ## Wrap a connected, non-blocking socket fd into a TcpStream.
  result = TcpStream(domain: domain)
  result.initSocketIo(fd)
  when not defined(posix):
    result.writevBorrowedProc = tcpStreamWritevBorrowed
  result.closeProc = tcpStreamClose

when defined(posix):
  const MaxIdleTcpBatch* = 16

  type IdleTcpWorker* = ref object
    ## Local half of an opt-in group. Keep this object on its reactor.
    endpoint: IdleEndpoint
    loop: EventLoop
    probing: bool
    watching: bool

  proc openIdleTcpWorker*(group: IdleTcpGroup, worker: int): IdleTcpWorker =
    ## Join one service's group on its reactor. Use one distinct index per
    ## worker and close the worker before stopping its event loop.
    let loop = getEventLoop()
    if not loop.isCurrentThreadOwner():
      raise newException(ValueError, "Idle TCP worker needs a local reactor")
    # Validate membership before allocating the wrapper. An exception in
    # a ref-object initializer can leave the partial allocation unowned.
    let endpoint = group.attachIdleEndpoint(worker)
    IdleTcpWorker(endpoint: endpoint, loop: loop)

  when declared(setPeerWait):
    proc openIdleTcpWorker*(group: ReadyTcpGroup, worker: int): IdleTcpWorker =
      ## Join one interchangeable service on this reactor. Install
      ## watchReadyTcp before relying on automatic peer service.
      let loop = getEventLoop()
      if not loop.isCurrentThreadOwner():
        raise newException(ValueError, "Ready TCP worker needs a local reactor")
      let endpoint = group.attachIdleEndpoint(worker)
      IdleTcpWorker(endpoint: endpoint, loop: loop)

  proc checkWorker(w: IdleTcpWorker) =
    if w == nil or not w.loop.isCurrentThreadOwner() or
        not w.loop.isCurrentEventLoop():
      raise newException(ValueError, "Idle TCP worker used outside its reactor")

  proc enrollIdleTcp*(w: IdleTcpWorker, client: TcpStream): bool =
    ## Opt in a fresh, owner-local TCP stream. Only explicit message boundary
    ## waits are eligible. No application may use the stream between messages.
    ## False means the stream stays on this worker.
    w.checkWorker()
    if client == nil or client.closed or client.idleTicket != nil: return false
    client.idleTicket = w.endpoint.enroll(client, client.fd, client.domain)
    client.idleTicket != nil

  proc beginIdleProbe(w: IdleTcpWorker): IdleTcpWorker =
    # Keep a strong reference if a nested callback closes the worker and
    # clears the service's handle. Do not start a recursive probe.
    w.checkWorker()
    if w.endpoint.stopped or w.probing: return
    w.probing = true
    result = w

  proc serviceLocal(ep: IdleEndpoint): bool =
    result = true
    for _ in 0 ..< 32:
      let i = ep.nextMoved()
      if i < 0: break
      let client = TcpStream(ep.clients[i])
      assert client != nil and client.idleTicket.transferred()
      client.close()
      # A close callback can consume capacity or enter a nested loop.
      result = false
      if ep.stopped: return

  iterator takeFrom(w: IdleTcpWorker, maxBatch, selected: int): TcpStream =
    if maxBatch < 0 or maxBatch > MaxIdleTcpBatch:
      raise newException(ValueError, "Invalid idle TCP batch size")
    let active = w.beginIdleProbe()
    if active != nil:
      try:
        let ep = active.endpoint
        if selected < 0: ep.heartbeat()
        if (selected >= 0 or ep.serviceLocal()) and maxBatch > 0:
          let source = if selected >= 0: selected else: ep.nextPeer()
          let start = if maxBatch > 1: getMonoTime().ticks else: 0'i64
          for i in 0 ..< maxBatch:
            if i > 0 and (ep.stopped or not active.loop.isCurrentEventLoop() or
                not active.loop.isCurrentThreadOwner() or
                getMonoTime().ticks - start >= ReactorSliceNs):
              break
            var domain: Domain
            let fd = ep.tryTake(source, domain)
            if fd == osInvalidSocket: break
            yield newTcpStream(fd, domain)
      finally:
        active.probing = false

  iterator takeIdleTcpBatch*(w: IdleTcpWorker, maxBatch: int): TcpStream =
    ## Manually visit one peer. Zero only performs local cleanup. Each
    ## yield transfers one stream. Start service or close it before
    ## continuing. Break when capacity runs out. No second socket is
    ## claimed while application code is running.
    for client in w.takeFrom(maxBatch, -1):
      yield client

  proc takeIdleTcp*(w: IdleTcpWorker, accept = true): TcpStream =
    ## Call at regular intervals on the reactor, even when at capacity.
    ## A false accept only publishes progress and retires local duplicates.
    ## On success the caller owns one new TCP stream at a message boundary.
    for client in w.takeIdleTcpBatch(ord(accept)):
      result = client

  when declared(setPeerWait):
    proc watchReadyTcp*(w: IdleTcpWorker, maxBatch: int,
                        available: proc(): bool {.closure, raises: [].},
                        accept: proc(client: TcpStream) {.closure.}) =
      ## On an MT worker, include peer input when this reactor would park.
      ## The capacity check must only inspect owner-local state. The
      ## receiver owns each new stream and must start service or close it.
      ## Only one service can install this wait on a worker.
      w.checkWorker()
      if w.watching or w.endpoint.stopped or maxBatch notin 1 .. MaxIdleTcpBatch or
          available == nil or accept == nil:
        raise newException(ValueError, "Invalid ready TCP worker configuration")
      let ep = w.endpoint
      let peers = ep.peerWait()
      peers.available = available
      peers.service = proc(source: int) =
        if ep.stopped or not available(): return
        for client in w.takeFrom(maxBatch, source):
          try:
            accept(client)
          except CatchableError:
            client.closeImmediately()
            raise
          if ep.stopped or not available(): break
      w.loop.setPeerWait(peers)
      try:
        w.loop.armReadWatch(ep.retirementFd(), proc() =
          if ep.stopped: return
          ep.drainRetirements()
          try:
            discard ep.serviceLocal()
          finally:
            if not ep.stopped: ep.continueRetirements()
        )
        w.watching = true
      except:
        w.loop.setPeerWait(nil)
        raise

  proc close*(w: IdleTcpWorker) =
    ## Prevent new transfers. Already claimed sockets continue on their new
    ## workers. All other streams stay on their original event loops.
    if w == nil or w.endpoint.stopped: return
    w.checkWorker()
    let ep = w.endpoint
    ep.stopOffering()
    when declared(setPeerWait):
      if w.watching:
        w.watching = false
        w.loop.setPeerWait(nil)
        w.loop.unregister(ep.retirementFd())
    for i in 0 ..< ep.clients.len:
      let client = TcpStream(ep.clients[i])
      if client == nil: continue
      if client.idleTicket.transferred(): client.close()
      else: discard client.idleTicket.retire()
    ep.detach()

# ============================================================
# tcpConnectIp - async TCP connection to a pre-resolved IP
# ============================================================

proc tcpConnectIp*(ip: string, port: int, domain: Domain = AF_INET,
                   deferRelease: bool,
                   configureSocket: proc(fd: SocketHandle) {.closure.} = nil): CpsFuture[TcpStream] =
  ## Connect to a pre-resolved IP:port asynchronously. Returns a TcpStream.
  ## Use this when you already have the IP address and want to skip DNS.
  ## An optional source binding runs before connect(). A failed binding
  ## closes the new socket and fails this dial without sending a SYN.
  ## For ephemeral ports, deferRelease lets the macOS worker pool retire
  ## the final fd after a failed attempt or graceful stream close. Explicit
  ## closeImmediately and all ordinary calls stay synchronous.
  let fut = newCpsFuture[TcpStream]()
  fut.pinFutureRuntime()
  let loop = getEventLoop()

  let fd = createNativeSocket(domain, SOCK_STREAM, IPPROTO_TCP)
  if fd == osInvalidSocket:
    fut.fail(newException(streams.AsyncIoError, "Failed to create socket"))
    return fut

  try:
    fd.prepareSocket()
  except AsyncIoError as err:
    fut.fail(err)
    return fut
  fd.setSoNosigpipe()

  var writeRegistered = false
  var fdClosed, started = false

  template connectedStream(): TcpStream =
    let stream = newTcpStream(fd, domain)
    when defined(macosx): stream.deferredRelease = deferRelease
    stream

  proc closePendingFd() =
    if fdClosed:
      return
    if writeRegistered:
      try:
        loop.unregister(fd)
      except Exception:
        discard
      writeRegistered = false
    fdClosed = true
    when defined(macosx):
      if deferRelease and started:
        # Stop any kernel-side connection attempt before handing off the fd.
        discard posix.shutdown(fd, posix.SHUT_RDWR)
        loop.releaseSocketFd(fd, true)
        return
    fd.close()

  # Disable Nagle's algorithm for low-latency sends
  var optOne: cint = 1
  discard setsockopt(fd, ipprotoTcp(), TCP_NODELAY,
                     addr optOne, sizeof(optOne).SockLen)

  # Build sockaddr directly from IP via inet_pton (no getAddrInfo)
  var sa: Sockaddr_storage
  var saLen: SockLen
  try:
    if configureSocket != nil: configureSocket(fd)
    saLen = fillSockaddrIp(ip, port, domain, sa)
  except CatchableError:
    closePendingFd()
    fut.fail(newException(streams.AsyncIoError, getCurrentExceptionMsg()))
    return fut

  started = true
  let res = connect(fd, cast[ptr SockAddr](addr sa), saLen)

  if res == 0.cint:
    fdClosed = true
    fut.complete(connectedStream())
    return fut

  let errCode = osLastError()
  if errCode.isInProgress() or errCode.isInterrupted():
    writeRegistered = true
    loop.registerWrite(fd, proc() =
      # A queued readiness hint can outlive cancellation or handoff. Never
      # unregister a descriptor that now belongs to another operation.
      if not writeRegistered: return
      writeRegistered = false
      try:
        loop.unregister(fd)
      except Exception:
        discard
      if fut.finished:
        closePendingFd()
        return
      let error = finishConnect(fd, errCode.isInterrupted())
      if error.int != 0:
        closePendingFd()
        fut.fail(newException(AsyncIoError, "Connection failed: " & osErrorMsg(error)))
      elif fut.tryClaimHandoff():
        fdClosed = true
        fut.completeHandoff(connectedStream())
      else:
        closePendingFd()
    , proc(msg: string) =
      writeRegistered = false
      closePendingFd()
      fut.fail(newException(AsyncIoError, "Cannot wait for connect: " & msg))
    )
  else:
    closePendingFd()
    fut.fail(newException(streams.AsyncIoError, "Connect failed: " & osErrorMsg(errCode)))

  fut.addCallback(proc() =
    if fut.isCancelled():
      closePendingFd()
  )

  result = fut

proc tcpConnectIp*(ip: string, port: int, domain: Domain = AF_INET,
                   configureSocket: proc(fd: SocketHandle) {.closure.} = nil): CpsFuture[TcpStream] =
  ## Dial a numeric address, optionally configuring the socket before connect.
  ## The final descriptor release is synchronous.
  tcpConnectIp(ip, port, domain, false, configureSocket)

# ============================================================
# tcpConnect - async TCP client connection with async DNS
# ============================================================

proc tcpConnect*(host: string, port: int, domain: Domain = AF_INET,
                 resolvedAddressTimeoutMs: Positive = TcpConnectPerAddressTimeoutMs,
                 deferRelease: bool): CpsFuture[TcpStream] =
  ## Connect to a remote host:port asynchronously. Resolves the hostname
  ## via the async DNS resolver (with caching), then connects to the IP.
  ## Each address returned by DNS gets up to `resolvedAddressTimeoutMs`
  ## before the next address is tried. Literal IPs skip this retry policy.
  ## Use an outer deadline to limit DNS and all connection attempts together.
  ## deferRelease has the same ephemeral-port semantics as tcpConnectIp.
  # Short-circuit for IP addresses — skip DNS entirely.
  # Auto-detect IPv6 from the address string so callers don't need to pass AF_INET6.
  if dns.isIpAddress(host):
    let actualDomain = if ':' in host: AF_INET6 else: domain
    return tcpConnectIp(host, port, actualDomain, deferRelease = deferRelease)

  let fut = newCpsFuture[TcpStream]()
  fut.pinFutureRuntime()

  let dnsFut = resolve(host, Port(port), domain)
  var activeConnect: CpsFuture[TcpStream]
  fut.addCallback(proc() =
    if fut.isCancelled:
      if activeConnect != nil: activeConnect.cancel()
      elif not dnsFut.finished: dnsFut.cancel()
  )

  proc makeDnsCb(df: CpsFuture[seq[string]], rf: CpsFuture[TcpStream],
                 h: string, p: int, d: Domain): proc() {.closure.} =
    result = proc() =
      if rf.finished: return
      if df.hasError():
        rf.fail(df.getError())
        return
      let ips = df.read()
      if ips.len == 0:
        rf.fail(newException(streams.AsyncIoError, "DNS resolved no addresses for host"))
        return
      proc tryIp(idx: int, lastErr: string)
      proc tryIp(idx: int, lastErr: string) =
        if rf.finished:
          return
        if idx >= ips.len:
          let suffix = if lastErr.len > 0: ": " & lastErr else: ""
          rf.fail(newException(streams.AsyncIoError,
            "Connect failed for " & h & " on all resolved addresses" & suffix))
          return

        let ip = ips[idx]
        let connectFut = withTimeout(
          tcpConnectIp(ip, p, d, deferRelease = deferRelease), resolvedAddressTimeoutMs)
        activeConnect = connectFut
        connectFut.addCallback(proc() =
          if connectFut.hasError():
            if rf.finished: return
            let e = connectFut.getError()
            let msg =
              if e != nil and e.msg.len > 0: e.msg
              else: "connect failed"
            tryIp(idx + 1, ip & " (" & msg & ")")
          elif rf.tryClaimHandoff():
            rf.completeHandoff(connectFut.read())
          else:
            # The connect succeeded but cancellation won the handoff.
            connectFut.read().closeImmediately()
        )

      tryIp(0, "")

  dnsFut.addCallback(makeDnsCb(dnsFut, fut, host, port, domain))
  result = fut

proc tcpConnect*(host: string, port: int, domain: Domain = AF_INET,
                 resolvedAddressTimeoutMs: Positive = TcpConnectPerAddressTimeoutMs): CpsFuture[TcpStream] =
  ## Resolve and dial with a timeout per resolved address. The final
  ## descriptor release is synchronous.
  tcpConnect(host, port, domain, resolvedAddressTimeoutMs, false)

# ============================================================
# TcpListener - TCP server socket
# ============================================================

type
  TcpListener* = ref object
    pendingAccept: CpsFuture[TcpStream]
    fd*: SocketHandle
    domain: Domain
    closed*: bool
    noDelay: bool
    persistentAccept: bool
    retryAcceptTimer: TimerHandle

  TcpAcceptPressureError* = object of AsyncIoError
    ## A persistent listener is backing off after a temporary resource
    ## shortage. The reactor will retry automatically unless it is closed.

  TcpAcceptHandler* = proc(client: TcpStream) {.closure.}
  TcpAcceptErrorHandler* = proc(err: ref CatchableError) {.closure.}

when defined(linux):
  proc prepareAcceptCapacity(fd: SocketHandle, backlog: int) =
    # Expanding Linux's shared fd table during accept4 can park every
    # worker behind one RCU grace period. Grow it before publishing the
    # listener. Use the backlog as a hint and bound the process-wide cost.
    const MaxSlots = 4096
    if not isSchedulerWorker or backlog <= 64: return
    let slots = min(min(backlog, MaxSlots), sysconf(SC_OPEN_MAX))
    if slots <= 64: return
    # Linux grows this table in powers of two. Ask for the start of the
    # new half so concurrent listeners don't push each other past its end.
    let first = 1 shl fastLog2(slots - 1)
    if fd.int >= first: return
    # F_DUPFD_CLOEXEC only uses a free slot. Failure to reserve space
    # must not prevent a listener from serving within the current limit.
    let probe = duplicateSocket(fd, first.cint)
    if probe >= 0: SocketHandle(probe).close()

proc tcpListen*(host: string, port: int, backlog: int = 4096,
                domain: Domain = AF_INET, dualStack: bool = false,
                reusePort: bool = false,
                deferAcceptSeconds: int = 0,
                noDelay: bool = false): TcpListener =
  ## Create a TCP listening socket. Binds to host:port and starts listening.
  ## This is a synchronous operation — the socket is ready for accept() calls.
  ## When `dualStack` is true and `domain` is AF_INET6, sets IPV6_V6ONLY=0 so
  ## the socket accepts both IPv4 (as ::ffff:x.x.x.x) and IPv6 connections.
  ## `reusePort` opts into kernel flow distribution across matching listeners.
  ## On Linux, `deferAcceptSeconds > 0` delays accept readiness until request
  ## data arrives (or the timeout expires), avoiding empty-socket wakeups.
  ## `noDelay` disables Nagle once on the listener. Linux inherits this option
  ## into accepted sockets, avoiding a setsockopt syscall for every connection.
  let fd = createNativeSocket(domain, SOCK_STREAM, IPPROTO_TCP)
  if fd == osInvalidSocket:
    raise newException(streams.AsyncIoError, "Failed to create socket")

  fd.setSoNosigpipe()

  # SO_REUSEADDR
  var yes: cint = 1
  if setsockopt(fd, SOL_SOCKET.cint, SO_REUSEADDR.cint,
                addr yes, sizeof(yes).SockLen) != 0:
    fd.close()
    raise newException(streams.AsyncIoError, "Failed to set SO_REUSEADDR")

  # Explicit opt-in for independent reactor/process sharding on one address.
  # This is intentionally not implied by SO_REUSEADDR because it changes bind
  # exclusivity and load-balances new flows across all matching listeners.
  if reusePort and setsockopt(fd, SOL_SOCKET.cint, SO_REUSEPORT.cint,
                              addr yes, sizeof(yes).SockLen) != 0:
    fd.close()
    raise newException(streams.AsyncIoError, "Failed to set SO_REUSEPORT")

  if noDelay and setsockopt(fd, ipprotoTcp(), TCP_NODELAY,
                            addr yes, sizeof(yes).SockLen) != 0:
    fd.close()
    raise newException(streams.AsyncIoError, "Failed to set TCP_NODELAY")

  # Dual-stack: allow IPv6 socket to accept IPv4 connections too
  if dualStack and domain == AF_INET6:
    var no: cint = 0
    discard setsockopt(fd, ipprotoIpv6(), IPV6_V6ONLY,
                       addr no, sizeof(no).SockLen)

  when defined(linux):
    if deferAcceptSeconds > 0:
      var seconds = deferAcceptSeconds.cint
      if setsockopt(fd, ipprotoTcp(), TCP_DEFER_ACCEPT_OPT,
                    addr seconds, sizeof(seconds).SockLen) != 0:
        fd.close()
        raise newException(streams.AsyncIoError, "Failed to set TCP_DEFER_ACCEPT")

  fd.prepareSocket()

  let aiList = getAddrInfo(host, Port(port), domain)
  if aiList == nil:
    fd.close()
    raise newException(streams.AsyncIoError, "Could not resolve bind address: " & host)

  if bindAddr(fd, aiList.ai_addr, aiList.ai_addrlen.SockLen) != 0:
    let err = osLastError()
    freeAddrInfo(aiList)
    fd.close()
    raise newException(streams.AsyncIoError, "Bind failed: " & osErrorMsg(err))

  freeAddrInfo(aiList)

  when defined(linux):
    prepareAcceptCapacity(fd, backlog)

  if nativesockets.listen(fd, backlog.cint) != 0:
    let err = osLastError()
    fd.close()
    raise newException(streams.AsyncIoError, "Listen failed: " & osErrorMsg(err))

  result = TcpListener(
    fd: fd,
    domain: domain,
    closed: false,
    noDelay: noDelay
  )

proc localPort*(listener: TcpListener): int =
  ## Return the port the listener is bound to. Useful when bound to port 0
  ## (OS-assigned) to discover the actual port.
  ## Works for both IPv4 and IPv6 listeners.
  var sa: Sockaddr_storage
  var saLen: SockLen = sizeof(sa).SockLen
  if getsockname(listener.fd, cast[ptr SockAddr](addr sa), addr saLen) != 0:
    return 0
  extractPort(cast[ptr SockAddr](addr sa), saLen)

proc peerEndpoint*(stream: TcpStream): tuple[ip: string, port: uint16] =
  ## Return the connected peer endpoint for this stream.
  ## The endpoint is queried on demand so accepting a connection does not
  ## allocate or format an address that most protocols never inspect.
  ## On failure, returns ("", 0).
  var sa: Sockaddr_storage
  var saLen: SockLen = sizeof(sa).SockLen
  if getpeername(stream.fd, cast[ptr SockAddr](addr sa), addr saLen) != 0:
    return ("", 0'u16)
  let (ip, port) = extractEndpoint(cast[ptr SockAddr](addr sa), saLen)
  if port <= 0 or port > 65535:
    return (ip, 0'u16)
  (ip, uint16(port))

proc acceptPressure(err: OSErrorCode): bool {.inline.} =
  when defined(posix):
    err.cint in [EMFILE, ENFILE, ENOBUFS, ENOMEM]
  else:
    false

proc prepareAccepted(listener: TcpListener,
                     clientFd: SocketHandle): TcpStream {.inline.} =
  when not defined(linux):
    clientFd.prepareSocket()
    if listener.noDelay:
      var yes: cint = 1
      discard setsockopt(clientFd, ipprotoTcp(), TCP_NODELAY,
                         addr yes, sizeof(yes).SockLen)
  clientFd.setSoNosigpipe()
  result = newTcpStream(clientFd, listener.domain)

proc accept*(listener: TcpListener): CpsFuture[TcpStream] =
  ## Accept a new connection asynchronously. Returns a TcpStream.
  if listener.closed:
    return failedFuture[TcpStream](newException(ConnectionClosedError, "Listener closed"))
  if listener.persistentAccept or
      (listener.pendingAccept != nil and not listener.pendingAccept.finished):
    return failedFuture[TcpStream](newException(AsyncIoError, "Accept already pending"))
  let fut = newCpsFuture[TcpStream]()
  fut.pinFutureRuntime()
  let loop = getEventLoop()
  listener.pendingAccept = fut

  proc tryAccept() =
    let clientFd = acceptSocket(listener.fd)
    if clientFd == osInvalidSocket:
      let err = osLastError()
      if err.isWouldBlock() or err.retryAccept():
        loop.registerRead(listener.fd, proc() =
          if listener.closed or listener.pendingAccept != fut: return
          loop.disarm(listener.fd)
          if not fut.finished: tryAccept()
        , proc(msg: string) =
          if listener.pendingAccept == fut: listener.pendingAccept = nil
          fut.fail(newException(AsyncIoError, "Cannot wait for accept: " & msg))
        )
      else:
        listener.pendingAccept = nil
        fut.fail(newException(streams.AsyncIoError, "Accept failed: " & osErrorMsg(err)))
      return
    listener.pendingAccept = nil
    var client: TcpStream
    try:
      client = listener.prepareAccepted(clientFd)
    except AsyncIoError as err:
      fut.fail(err)
      return
    if fut.tryClaimHandoff():
      fut.completeHandoff(client)
    else:
      client.closeImmediately()

  tryAccept()
  if not fut.finished:
    fut.addCallback(proc() =
      if fut.isCancelled and listener.pendingAccept == fut:
        listener.pendingAccept = nil
        if not listener.closed: loop.unregister(listener.fd)
    )
  result = fut

proc acceptEach*(listener: TcpListener, onAccept: TcpAcceptHandler,
                 onError: TcpAcceptErrorHandler = nil,
                 maxBatch: int = 16) =
  ## Register a persistent, allocation-light accept callback.
  ##
  ## This is intended for servers that continuously consume a listener. It
  ## avoids constructing and completing a Future for every accepted socket,
  ## while bounding each readiness callback so established connections and
  ## timers still get reactor time. Each batch ends after `maxBatch`
  ## sockets or when the time budget is spent, whichever comes first.
  ## A callback is always allowed to finish. On file descriptor or
  ## memory pressure the listener suspends readiness and retries after
  ## 1 to 64 ms. `onError` still receives each failed attempt.
  ## A listener must have only one active accept consumer (`accept` or
  ## `acceptEach`) at a time.
  if listener.isNil or listener.closed:
    raise newException(streams.AsyncIoError, "Cannot accept on a closed listener")
  if listener.persistentAccept or
      (listener.pendingAccept != nil and not listener.pendingAccept.finished):
    raise newException(AsyncIoError, "Accept already pending")
  if onAccept.isNil:
    raise newException(ValueError, "acceptEach requires an accept callback")

  let loop = getEventLoop()
  let batchLimit = max(1, maxBatch)

  var queued = false
  var delayMs = 1
  proc acceptReady()
  proc armListener()

  proc backoff() =
    # With a full accept queue and no free descriptors, a level-triggered
    # listener otherwise wakes every poll. Disarm before calling onError,
    # which can drive a nested loop or close the listener.
    loop.unregister(listener.fd)
    listener.retryAcceptTimer = loop.registerTimer(delayMs, armListener)
    delayMs = min(64, delayMs * 2)

  proc queueAccept() =
    # The listener is level-triggered. Several polls can observe it
    # before the ready queue reaches this listener's previous callback.
    if queued: return
    queued = true
    # Do not accept and recycle descriptor numbers while processIo is still
    # walking the readiness batch that made the listener readable. Deferring
    # until the ready phase prevents a stale event later in that batch from
    # being mistaken for a newly accepted socket that reused the same fd.
    loop.scheduleCallback(acceptReady)

  proc armListener() =
    if listener.closed: return
    loop.registerRead(listener.fd, queueAccept, proc(msg: string) =
      listener.persistentAccept = false
      let failure = newException(AsyncIoError, "Cannot wait for accept: " & msg)
      if onError != nil: onError(failure)
      else: raise failure
    )

  proc acceptReady() =
    queued = false
    if listener.closed:
      return
    let started = if batchLimit > 1: getMonoTime().ticks else: 0'i64
    var accepted = 0
    while accepted < batchLimit and not listener.closed:
      let clientFd = acceptSocket(listener.fd)
      if clientFd == osInvalidSocket:
        let err = osLastError()
        if err.isWouldBlock() or err.retryAccept(): return
        backoff()
        if onError != nil:
          let msg = "Accept failed: " & osErrorMsg(err)
          if err.acceptPressure(): onError(newException(TcpAcceptPressureError, msg))
          else: onError(newException(AsyncIoError, msg))
        return

      var client: TcpStream
      try:
        client = listener.prepareAccepted(clientFd)
      except AsyncIoError as err:
        backoff()
        if onError != nil: onError(err)
        return
      delayMs = 1
      try:
        onAccept(client)
      except CatchableError as err:
        client.closeImmediately()
        if onError != nil:
          onError(err)
      inc accepted
      # onAccept may execute a handler synchronously. A busy listener
      # stays readable so it can continue on a later reactor turn.
      if accepted < batchLimit and getMonoTime().ticks - started >= ReactorSliceNs:
        return

  # A cancelled one-shot accept may still have its cleanup queued.
  # Relinquish its slot before installing the replacement registration.
  listener.pendingAccept = nil
  listener.persistentAccept = true
  armListener()

proc close*(listener: TcpListener) =
  ## Close the listening socket.
  if not listener.closed:
    listener.closed = true
    listener.retryAcceptTimer.cancel()
    try:
      let loop = getEventLoop()
      loop.unregister(listener.fd)
    except Exception:
      discard
    listener.fd.close()
    let pending = move(listener.pendingAccept)
    if pending != nil and not pending.finished:
      pending.fail(newException(ConnectionClosedError, "Listener closed"))
