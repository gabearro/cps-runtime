## CPS I/O TCP
##
## Provides TCP client (TcpStream) and server (TcpListener) sockets
## integrated with the CPS event loop.

import std/[nativesockets, net, os]
when defined(linux):
  from std/posix import shutdown, SHUT_WR, TCP_NODELAY, IPV6_V6ONLY,
    accept4, SOCK_CLOEXEC, O_NONBLOCK
elif defined(posix):
  from std/posix import shutdown, SHUT_WR, TCP_NODELAY, IPV6_V6ONLY
else:
  from std/winlean import shutdown
  const WindowsShutdownWrite = 1.cint
import ../runtime
when not defined(posix):
  import ../transform
import ../eventloop
import ../private/platform
import ../private/socket_stream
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
  proc c_signal(sig: cint, handler: pointer): pointer
    {.importc: "signal", header: "<signal.h>".}
  const SIG_IGN_PTR = cast[pointer](1)
  const SIGPIPE_C = 13.cint
  discard c_signal(SIGPIPE_C, SIG_IGN_PTR)

# ============================================================
# TcpStream - connected TCP socket as AsyncStream
# ============================================================

type
  TcpStream* = ref object of SocketStream
    domain: Domain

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
  ts.closeSocketIo()
  ts.fd.close()

proc newTcpStream*(fd: SocketHandle, domain: Domain = AF_INET): TcpStream =
  ## Wrap a connected, non-blocking socket fd into a TcpStream.
  result = TcpStream(domain: domain)
  result.initSocketIo(fd)
  when not defined(posix):
    result.writevBorrowedProc = tcpStreamWritevBorrowed
  result.closeProc = tcpStreamClose

# ============================================================
# tcpConnectIp - async TCP connection to a pre-resolved IP
# ============================================================

proc tcpConnectIp*(ip: string, port: int, domain: Domain = AF_INET,
                   configureSocket: proc(fd: SocketHandle) {.closure.} = nil): CpsFuture[TcpStream] =
  ## Connect to a pre-resolved IP:port asynchronously. Returns a TcpStream.
  ## Use this when you already have the IP address and want to skip DNS.
  ## An optional source binding runs before connect(). A failed binding
  ## closes the new socket and fails this dial without sending a SYN.
  let fut = newCpsFuture[TcpStream]()
  fut.pinFutureRuntime()
  let loop = getEventLoop()

  let fd = createNativeSocket(domain, SOCK_STREAM, IPPROTO_TCP)
  if fd == osInvalidSocket:
    fut.fail(newException(streams.AsyncIoError, "Failed to create socket"))
    return fut

  fd.setBlocking(false)
  fd.setSoNosigpipe()

  var writeRegistered = false
  var fdClosed = false

  proc closePendingFd() =
    if fdClosed:
      return
    if writeRegistered:
      try:
        loop.unregister(fd)
      except Exception:
        discard
      writeRegistered = false
    fd.close()
    fdClosed = true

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

  let res = connect(fd, cast[ptr SockAddr](addr sa), saLen)

  if res == 0.cint:
    fdClosed = true
    fut.complete(newTcpStream(fd, domain))
    return fut

  let errCode = osLastError()
  if errCode.isInProgress():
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
      var optVal: cint = 0
      var optLen: SockLen = sizeof(optVal).SockLen
      let r = getsockopt(fd, SOL_SOCKET.cint, SO_ERROR.cint,
                          cast[pointer](addr optVal), addr optLen)
      if r != 0 or optVal != 0:
        closePendingFd()
        fut.fail(newException(streams.AsyncIoError,
          "Connection failed: " & osErrorMsg(OSErrorCode(optVal))))
      elif fut.tryClaimHandoff():
        fdClosed = true
        fut.completeHandoff(newTcpStream(fd, domain))
      else:
        closePendingFd()
    )
  else:
    closePendingFd()
    fut.fail(newException(streams.AsyncIoError, "Connect failed: " & osErrorMsg(errCode)))

  fut.addCallback(proc() =
    if fut.isCancelled():
      closePendingFd()
  )

  result = fut

# ============================================================
# tcpConnect - async TCP client connection with async DNS
# ============================================================

proc tcpConnect*(host: string, port: int, domain: Domain = AF_INET,
                 resolvedAddressTimeoutMs: Positive = TcpConnectPerAddressTimeoutMs): CpsFuture[TcpStream] =
  ## Connect to a remote host:port asynchronously. Resolves the hostname
  ## via the async DNS resolver (with caching), then connects to the IP.
  ## Each address returned by DNS gets up to `resolvedAddressTimeoutMs`
  ## before the next address is tried. Literal IPs skip this retry policy.
  ## Use an outer deadline to limit DNS and all connection attempts together.
  # Short-circuit for IP addresses — skip DNS entirely.
  # Auto-detect IPv6 from the address string so callers don't need to pass AF_INET6.
  if dns.isIpAddress(host):
    let actualDomain = if ':' in host: AF_INET6 else: domain
    return tcpConnectIp(host, port, actualDomain)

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
          tcpConnectIp(ip, p, d), resolvedAddressTimeoutMs)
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

  TcpAcceptHandler* = proc(client: TcpStream) {.closure.}
  TcpAcceptErrorHandler* = proc(err: ref CatchableError) {.closure.}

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

  fd.setBlocking(false)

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

proc acceptNative(listener: TcpListener): SocketHandle {.inline.} =
  when defined(linux):
    accept4(listener.fd, cast[ptr SockAddr](nil), cast[ptr SockLen](nil),
            SOCK_CLOEXEC or O_NONBLOCK)
  else:
    accept(listener.fd, cast[ptr SockAddr](nil), cast[ptr SockLen](nil))

proc prepareAccepted(listener: TcpListener,
                     clientFd: SocketHandle): TcpStream {.inline.} =
  when not defined(linux):
    clientFd.setBlocking(false)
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
    let clientFd = listener.acceptNative()
    if clientFd == osInvalidSocket:
      let err = osLastError()
      if err.isWouldBlock():
        loop.registerRead(listener.fd, proc() =
          if listener.closed or listener.pendingAccept != fut: return
          loop.disarm(listener.fd)
          if not fut.finished: tryAccept()
        )
      else:
        listener.pendingAccept = nil
        fut.fail(newException(streams.AsyncIoError, "Accept failed: " & osErrorMsg(err)))
      return
    listener.pendingAccept = nil
    let client = listener.prepareAccepted(clientFd)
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
  ## timers still get reactor time. The default deliberately favors a short
  ## reactor turn; callers with unusually cheap callbacks can raise `maxBatch`.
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

  proc acceptReady()

  proc queueAccept() =
    # Do not accept and recycle descriptor numbers while processIo is still
    # walking the readiness batch that made the listener readable. Deferring
    # until the ready phase prevents a stale event later in that batch from
    # being mistaken for a newly accepted socket that reused the same fd.
    loop.scheduleCallback(acceptReady)

  proc acceptReady() =
    if listener.closed:
      return
    var accepted = 0
    while accepted < batchLimit and not listener.closed:
      let clientFd = listener.acceptNative()
      if clientFd == osInvalidSocket:
        let err = osLastError()
        if not err.isWouldBlock() and onError != nil:
          onError(newException(streams.AsyncIoError,
            "Accept failed: " & osErrorMsg(err)))
        return

      let client = listener.prepareAccepted(clientFd)
      try:
        onAccept(client)
      except CatchableError as err:
        client.closeImmediately()
        if onError != nil:
          onError(err)
      inc accepted

  listener.persistentAccept = true
  loop.registerRead(listener.fd, queueAccept)

proc close*(listener: TcpListener) =
  ## Close the listening socket.
  if not listener.closed:
    listener.closed = true
    try:
      let loop = getEventLoop()
      loop.unregister(listener.fd)
    except Exception:
      discard
    listener.fd.close()
    let pending = move(listener.pendingAccept)
    if pending != nil and not pending.finished:
      pending.fail(newException(ConnectionClosedError, "Listener closed"))
