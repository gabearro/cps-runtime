## CPS I/O UDP
##
## Provides UDP socket support with non-blocking sendTo and recvFrom
## integrated with the CPS event loop.
##
## Also provides low-level building blocks for multiplexed UDP protocols
## (e.g., DNS): fire-and-forget sends to pre-resolved IPs, persistent
## read callbacks, and raw datagram access.

import std/[monotimes, nativesockets, net, os, strutils, times]
import ../runtime
import ../eventloop
import ../private/socket_release
import ../private/platform except AF_INET, AF_INET6, IPPROTO_UDP
import ./streams
import ./private/read_result

when defined(bsd) and not defined(openbsd) and not declared(SO_NOSIGPIPE):
  var SO_NOSIGPIPE {.importc, header: "<sys/socket.h>".}: cint

when defined(linux):
  import std/posix except AF_INET, AF_INET6, IPPROTO_UDP

  type UdpMMsgHdr {.importc: "struct mmsghdr", pure, final,
                     header: "<sys/socket.h>".} = object
    msg_hdr: Tmsghdr
    msg_len: cuint

  proc sendmmsg(fd: cint, msgvec: ptr UdpMMsgHdr, vlen: cuint,
                flags: cint): cint {.importc, header: "<sys/socket.h>".}

type
  UdpSocket* = ref object
    fd*: SocketHandle
    domain*: Domain
    closed*: bool
    watching: bool
    generation: uint64
    reading: CpsFuture[Datagram]
    sends: seq[PendingSend]

  PendingSend = ref object
    future: CpsVoidFuture
    timer: TimerHandle
    fd: SocketHandle
    slot: int

  Datagram* = object
    data*: string
    address*: string
    port*: int

  RawDatagram* = object
    ## A datagram with the raw sockaddr, avoiding getnameinfo cost.
    data*: string
    srcAddr*: Sockaddr_storage
    addrLen*: SockLen

  UdpRecvCallback* = proc(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) {.closure.}
  UdpRecvBorrowedCallback* = proc(data: openArray[byte], srcAddr: Sockaddr_storage,
                                  addrLen: SockLen) {.closure.}

const
  MaxUdpSendBatch* = 32

proc newUdpSocket*(domain: Domain = AF_INET): UdpSocket =
  ## Create a new non-blocking UDP socket.
  let fd = createNativeSocket(domain, nativesockets.SOCK_DGRAM, IPPROTO_UDP)
  if fd == osInvalidSocket:
    raise newException(streams.AsyncIoError, "Failed to create UDP socket")
  try:
    fd.configureNonBlocking()
  except OSError as err:
    fd.close()
    raise newException(AsyncIoError, "Cannot set nonblocking mode: " & err.msg)
  when declared(SO_NOSIGPIPE):
    var yes: cint = 1
    discard setsockopt(fd, SOL_SOCKET.cint, SO_NOSIGPIPE,
                       addr yes, sizeof(yes).SockLen)
  result = UdpSocket(fd: fd, domain: domain, closed: false)

proc bindAddr*(sock: UdpSocket, host: string, port: int,
               reusePort: bool = false) =
  ## Bind the UDP socket to a local address.
  var optval: cint = 1
  discard setsockopt(sock.fd, SOL_SOCKET.cint, SO_REUSEADDR.cint,
                     addr optval, sizeof(optval).SockLen)
  when defined(posix):
    if reusePort and setsockopt(sock.fd, SOL_SOCKET.cint, SO_REUSEPORT.cint,
                               addr optval, sizeof(optval).SockLen) != 0:
      raise newException(streams.AsyncIoError, "Failed to set UDP SO_REUSEPORT")

  let aiList = getAddrInfo(host, Port(port), sock.domain, nativesockets.SOCK_DGRAM, IPPROTO_UDP)
  if aiList == nil:
    raise newException(streams.AsyncIoError, "Could not resolve bind address: " & host)

  if bindAddr(sock.fd, aiList.ai_addr, aiList.ai_addrlen.SockLen) != 0:
    let err = osLastError()
    freeAddrInfo(aiList)
    raise newException(streams.AsyncIoError, "UDP bind failed: " & osErrorMsg(err))

  freeAddrInfo(aiList)

proc setBufferSizes*(sock: UdpSocket, receiveBytes: int = 0,
                     sendBytes: int = 0) =
  ## Request larger kernel UDP buffers. The kernel may clamp these values to
  ## its configured limits; that is still preferable to failing socket setup.
  if receiveBytes > 0:
    var value = receiveBytes.cint
    discard setsockopt(sock.fd, SOL_SOCKET.cint, SO_RCVBUF.cint,
                       addr value, sizeof(value).SockLen)
  if sendBytes > 0:
    var value = sendBytes.cint
    discard setsockopt(sock.fd, SOL_SOCKET.cint, SO_SNDBUF.cint,
                       addr value, sizeof(value).SockLen)

# ============================================================
# Address helpers
# ============================================================

proc detectDomain(ip: string, default: Domain): Domain {.inline.} =
  ## Auto-detect IPv6 when `ip` contains a colon.
  if ':' in ip: AF_INET6 else: default

proc fillSockaddrIp*(ip: string, port: int, domain: Domain,
                     sa: var Sockaddr_storage): SockLen =
  ## Convert an IP string + port into a Sockaddr_storage.
  ## Returns the address length. Raises AsyncIoError on invalid IP.
  zeroMem(addr sa, sizeof(sa))
  if domain == AF_INET:
    var sa4 = cast[ptr Sockaddr_in](addr sa)
    sa4.sin_family = toInt(AF_INET).TSa_Family
    sa4.sin_port = nativesockets.htons(port.uint16)
    if inet_pton(toInt(AF_INET), ip.cstring, addr sa4.sin_addr) != 1:
      raise newException(streams.AsyncIoError, "Invalid IPv4 address: " & ip)
    result = sizeof(Sockaddr_in).SockLen
  elif domain == AF_INET6:
    var sa6 = cast[ptr Sockaddr_in6](addr sa)
    sa6.sin6_family = toInt(AF_INET6).TSa_Family
    sa6.sin6_port = nativesockets.htons(port.uint16)
    if inet_pton(toInt(AF_INET6), ip.cstring, addr sa6.sin6_addr) != 1:
      raise newException(streams.AsyncIoError, "Invalid IPv6 address: " & ip)
    result = sizeof(Sockaddr_in6).SockLen
  else:
    raise newException(streams.AsyncIoError, "Unsupported domain: " & $domain)

proc extractEndpoint*(sa: ptr SockAddr, saLen: SockLen): (string, int) =
  ## Extract a numeric IP and port without resolver/service-database work for
  ## the normal IPv4 and IPv6 cases. Falls back to getnameinfo for any other
  ## address family.
  let family = cast[ptr Sockaddr_in](sa).sin_family
  var host: array[46, char]
  if family == toInt(AF_INET).TSa_Family:
    let sa4 = cast[ptr Sockaddr_in](sa)
    if inet_ntop(toInt(AF_INET), addr sa4.sin_addr,
                 cast[cstring](addr host[0]), host.len.int32) == nil:
      return ("", 0)
    return ($cast[cstring](addr host[0]), int(nativesockets.ntohs(sa4.sin_port)))
  if family == toInt(AF_INET6).TSa_Family:
    let sa6 = cast[ptr Sockaddr_in6](sa)
    if inet_ntop(toInt(AF_INET6), addr sa6.sin6_addr,
                 cast[cstring](addr host[0]), host.len.int32) == nil:
      return ("", 0)
    return ($cast[cstring](addr host[0]), int(nativesockets.ntohs(sa6.sin6_port)))

  var hostStr = newString(46)
  var portStr = newString(6)
  let rc = getnameinfo(sa, saLen,
                       cstring(hostStr), hostStr.len.SockLen,
                       cstring(portStr), portStr.len.SockLen,
                       (NI_NUMERICHOST or NI_NUMERICSERV).cint)
  if rc != 0:
    return ("", 0)
  hostStr.setLen(hostStr.cstring.len)
  portStr.setLen(portStr.cstring.len)
  let port = try: parseInt(portStr)
             except ValueError: 0
  (move(hostStr), port)

proc parseSockaddr(sa: ptr SockAddr, saLen: SockLen): (string, int) =
  result = extractEndpoint(sa, saLen)
  if result[0].len == 0:
    raise newException(streams.AsyncIoError, "Failed to parse socket address")

proc extractPort*(sa: ptr SockAddr, saLen: SockLen): int =
  ## Extract just the port from a sockaddr. Returns 0 on failure.
  let family = cast[ptr Sockaddr_in](sa).sin_family
  if family == toInt(AF_INET).TSa_Family:
    return int(nativesockets.ntohs(cast[ptr Sockaddr_in](sa).sin_port))
  if family == toInt(AF_INET6).TSa_Family:
    return int(nativesockets.ntohs(cast[ptr Sockaddr_in6](sa).sin6_port))
  var portStr = newString(6)
  let rc = getnameinfo(sa, saLen,
                       nil, 0.SockLen,
                       cstring(portStr), portStr.len.SockLen,
                       NI_NUMERICSERV.cint)
  if rc != 0:
    return 0
  portStr.setLen(portStr.cstring.len)
  try: parseInt(portStr)
  except ValueError: 0

proc parseSenderAddress*(rd: RawDatagram): (string, int) =
  ## Extract the sender IP and port from a RawDatagram.
  parseSockaddr(cast[ptr SockAddr](unsafeAddr rd.srcAddr), rd.addrLen)

# ============================================================
# Send helpers
# ============================================================

proc sendPacket[T](sock: UdpSocket, data: T, sa: var Sockaddr_storage,
                   length: SockLen): int {.inline.} =
  let bytes = if data.len == 0: nil else: unsafeAddr data[0]
  retryInterrupted(sendto(sock.fd, bytes, data.len.cint, 0'i32,
                           cast[ptr SockAddr](addr sa), length))

proc releaseWait(op: PendingSend, loop: EventLoop) =
  op.timer.cancel()
  if op.fd != osInvalidSocket:
    loop.unregister(op.fd)
    op.fd.close()
    op.fd = osInvalidSocket

proc sendLater[T](sock: UdpSocket, payload: sink T, dest: Sockaddr_storage,
                  length: SockLen, message: sink string): CpsVoidFuture =
  # Keep the payload only on the would-block path. A separate writable
  # registration must never replace a receive handler on the same socket.
  let data = move(payload)
  let context = move(message)
  let loop = getEventLoop()
  let fut = newCpsVoidFuture()
  fut.pinFutureRuntime()
  let op = PendingSend(future: fut, fd: osInvalidSocket, slot: sock.sends.len)
  sock.sends.add(op)
  var sa = dest

  proc trySend() =
    if sock.closed or not fut.beginIoAttempt(): return
    let n = sendPacket(sock, data, sa, length)
    if n >= 0:
      fut.endIoAttempt(true)
      fut.completeHandoff()
      return
    let err = osLastError()
    fut.endIoAttempt(false)
    if sock.closed or fut.finished: return
    if err.waitForIo():
      # Readiness is a hint. Repeated EAGAIN on a writable UDP socket
      # (including local port exhaustion) must not cause a busy loop.
      op.timer = loop.registerTimer(1, trySend)
    else:
      fut.fail(newException(AsyncIoError, context & ": " & osErrorMsg(err)))

  fut.addCallback(proc() =
    if sock.closed: return # Close detached the entire queue.
    op.releaseWait(loop)
    var last = sock.sends.pop()
    if op.slot < sock.sends.len:
      last.slot = op.slot
      sock.sends[op.slot] = move(last)
  )
  when defined(posix):
    # At most one extra descriptor per socket. Concurrent blocked sends
    # keep their own deadlines, including when a duplicate is unavailable.
    if op.slot == 0: op.fd = SocketHandle(duplicateSocket(sock.fd, 0))
  if op.fd != osInvalidSocket:
    loop.registerWrite(op.fd, proc() =
      if sock.closed or op.fd == osInvalidSocket: return
      op.releaseWait(loop)
      trySend()
    , proc(msg: string) =
      fut.fail(newException(AsyncIoError, "Cannot wait for UDP output: " & msg))
    )
  else:
    op.timer = loop.registerTimer(1, trySend)
  fut

template sendWithRetry(sock, data, sa, length, context: untyped): CpsVoidFuture =
  block:
    if sock.closed:
      failedVoidFuture(newException(ConnectionClosedError, "UDP socket closed"))
    elif data.len > high(cint).int:
      failedVoidFuture(newException(AsyncIoError, "Datagram too large"))
    elif sendPacket(sock, data, sa, length) >= 0:
      cachedCompletedVoidFuture()
    else:
      let err = osLastError()
      if err.waitForIo(): sendLater(sock, data, sa, length, context)
      else: failedVoidFuture(newException(AsyncIoError, context & ": " & osErrorMsg(err)))

# ============================================================
# High-level API
# ============================================================

proc sendTo*(sock: UdpSocket, data: string, host: string, port: int): CpsVoidFuture =
  ## Send a datagram to the specified host:port (uses getAddrInfo).
  let aiList = getAddrInfo(host, Port(port), sock.domain, nativesockets.SOCK_DGRAM, IPPROTO_UDP)
  if aiList == nil:
    let fut = newCpsVoidFuture()
    fut.pinFutureRuntime()
    fut.fail(newException(streams.AsyncIoError, "Could not resolve address: " & host))
    return fut

  # Copy address data and free immediately — avoids holding aiList across retries
  var sa: Sockaddr_storage
  copyMem(addr sa, aiList.ai_addr, aiList.ai_addrlen)
  let saLen = aiList.ai_addrlen.SockLen
  freeAddrInfo(aiList)

  result = sendWithRetry(sock, data, sa, saLen,
    "sendTo host=" & host & " port=" & $port & " bytes=" & $data.len)

proc receivePacket(sock: UdpSocket, buf: var string, sa: var Sockaddr_storage,
                   length: var SockLen): int {.inline.} =
  retryInterrupted(recvfrom(sock.fd, addr buf[0], buf.len.cint, 0'i32,
                            cast[ptr SockAddr](addr sa), addr length))

proc packet(data: sink string, n: int, sa: var Sockaddr_storage,
            length: SockLen): Datagram =
  var endpoint = parseSockaddr(cast[ptr SockAddr](addr sa), length)
  result = Datagram(data: takeReadBuffer(move(data), n),
                    address: move(endpoint[0]), port: endpoint[1])

proc receiveLater(sock: UdpSocket, storage: sink string): CpsFuture[Datagram] =
  let fut = newCpsFuture[Datagram]()
  fut.pinFutureRuntime()
  let loop = getEventLoop()
  var buf = move(storage)
  sock.reading = fut

  proc failed(msg: string) =
    if sock.reading == fut: sock.reading = nil
    fut.fail(newException(AsyncIoError, "Cannot wait for UDP input: " & msg))

  proc ready() =
    if sock.closed or sock.reading != fut: return
    loop.disarm(sock.fd)
    if not fut.beginIoAttempt(): return
    var sa: Sockaddr_storage
    var length = sizeof(sa).SockLen
    let n = receivePacket(sock, buf, sa, length)
    if n < 0:
      let err = osLastError()
      fut.endIoAttempt(false)
      if sock.closed or sock.reading != fut or fut.finished: return
      if err.waitForIo():
        loop.registerRead(sock.fd, ready, failed)
      else:
        sock.reading = nil
        fut.fail(newException(AsyncIoError, "recvFrom failed: " & osErrorMsg(err)))
      return
    sock.reading = nil
    var value: Datagram
    try:
      value = packet(move(buf), n, sa, length)
    except CatchableError as err:
      fut.endIoAttempt(false)
      fut.fail(err)
      return
    fut.endIoAttempt(true)
    fut.completeHandoff(move(value))

  fut.addFailureCallback(proc() =
    if fut.isCancelled and sock.reading == fut:
      sock.reading = nil
      if not sock.closed and not sock.watching: loop.unregister(sock.fd)
  )
  loop.registerRead(sock.fd, ready, failed)
  fut

proc recvFrom*(sock: UdpSocket, maxSize: int = 65535): CpsFuture[Datagram] =
  ## Receive one datagram, including an empty packet. Only one reader
  ## or persistent callback may consume input on the socket at a time.
  if sock.closed:
    return failedFuture[Datagram](newException(ConnectionClosedError, "UDP socket closed"))
  if sock.watching or (sock.reading != nil and not sock.reading.finished):
    return failedFuture[Datagram](newException(AsyncIoError, "UDP receive already pending"))
  if maxSize <= 0 or maxSize > high(cint).int:
    return failedFuture[Datagram](newException(ValueError, "Invalid datagram buffer size"))
  var buf = when declared(newStringUninit): newStringUninit(maxSize)
            else: newString(maxSize)
  var sa: Sockaddr_storage
  var length = sizeof(sa).SockLen
  let n = receivePacket(sock, buf, sa, length)
  if n < 0:
    let err = osLastError()
    if err.waitForIo(): return receiveLater(sock, move(buf))
    return failedFuture[Datagram](newException(AsyncIoError, "recvFrom failed: " & osErrorMsg(err)))
  try:
    return completedFutureOwned(packet(move(buf), n, sa, length))
  except CatchableError as err:
    return failedFuture[Datagram](err)

# ============================================================
# Low-level send (pre-resolved IP, no getAddrInfo)
# ============================================================

proc fillSockaddrForSocket*(sock: UdpSocket, ip: string, port: int,
                            sa: var Sockaddr_storage): SockLen =
  ## Build a sockaddr for sending on this socket.
  ## Handles dual-stack: IPv4 addresses on IPv6 sockets use IPv4-mapped IPv6.
  let ipDomain = detectDomain(ip, AF_INET)
  if sock.domain == AF_INET6 and ipDomain == AF_INET:
    # Build ::ffff:x.x.x.x mapped address
    zeroMem(addr sa, sizeof(sa))
    var sa6 = cast[ptr Sockaddr_in6](addr sa)
    sa6.sin6_family = toInt(AF_INET6).TSa_Family
    sa6.sin6_port = nativesockets.htons(port.uint16)
    let addrBytes = cast[ptr array[16, byte]](unsafeAddr sa6.sin6_addr)
    addrBytes[10] = 0xFF
    addrBytes[11] = 0xFF
    var tmpSa4: Sockaddr_in
    if inet_pton(toInt(AF_INET), ip.cstring, addr tmpSa4.sin_addr) != 1:
      raise newException(streams.AsyncIoError, "Invalid IPv4 address: " & ip)
    let v4Bytes = cast[ptr array[4, byte]](addr tmpSa4.sin_addr)
    addrBytes[12] = v4Bytes[0]
    addrBytes[13] = v4Bytes[1]
    addrBytes[14] = v4Bytes[2]
    addrBytes[15] = v4Bytes[3]
    result = sizeof(Sockaddr_in6).SockLen
  else:
    result = fillSockaddrIp(ip, port, detectDomain(ip, sock.domain), sa)

proc trySendToAddr*(sock: UdpSocket, data: string, ip: string, port: int,
                    domain: Domain = AF_INET): bool =
  ## Fire-and-forget send to a pre-resolved IP address.
  ## Returns true on success, false on EAGAIN/EWOULDBLOCK.
  ## Raises AsyncIoError on hard errors.
  ## Auto-detects IPv6 when `ip` contains a colon.
  ## On dual-stack IPv6 sockets, IPv4 addresses are sent as IPv4-mapped IPv6.
  var sa: Sockaddr_storage
  let saLen = fillSockaddrForSocket(sock, ip, port, sa)
  if sock.closed: raise newException(ConnectionClosedError, "UDP socket closed")
  if data.len > high(cint).int: raise newException(AsyncIoError, "Datagram too large")
  let n = sendPacket(sock, data, sa, saLen)
  if n < 0:
    let err = osLastError()
    if err.waitForIo():
      return false
    else:
      raise newException(streams.AsyncIoError, "sendToAddr failed: " & osErrorMsg(err))
  return true

proc sendToAddr*(sock: UdpSocket, data: string, ip: string, port: int,
                 domain: Domain = AF_INET): CpsVoidFuture =
  ## Async send to a pre-resolved IP address with write-readiness waiting.
  ## Auto-detects IPv6 when `ip` contains a colon.
  ## On dual-stack IPv6 sockets, IPv4 addresses are sent as IPv4-mapped IPv6.
  var sa: Sockaddr_storage
  let saLen = fillSockaddrForSocket(sock, ip, port, sa)
  result = sendWithRetry(sock, data, sa, saLen,
    "sendToAddr ip=" & ip & " port=" & $port & " bytes=" & $data.len)

proc sendToAddrBytes*(sock: UdpSocket, data: seq[byte], ip: string,
                      port: int): CpsVoidFuture =
  ## Send owned byte data to a numeric address without converting it to a
  ## string or resolving it. Ownership is retained across an EAGAIN retry.
  var sa: Sockaddr_storage
  let saLen = fillSockaddrForSocket(sock, ip, port, sa)
  sendWithRetry(sock, data, sa, saLen, "sendToAddrBytes failed")

proc trySendToAddrBytes*(sock: UdpSocket, data: openArray[byte], ip: string,
                         port: int): bool =
  ## Attempt an owned/borrowed byte datagram without allocating a future or
  ## retry closure. Returns false only when the non-blocking socket would block;
  ## callers can then fall back to `sendToAddrBytes` for readiness-based retry.
  var sa: Sockaddr_storage
  let saLen = fillSockaddrForSocket(sock, ip, port, sa)
  if sock.closed: raise newException(ConnectionClosedError, "UDP socket closed")
  if data.len > high(cint).int: raise newException(AsyncIoError, "Datagram too large")
  let n = sendPacket(sock, data, sa, saLen)
  if n < 0:
    let err = osLastError()
    if err.waitForIo():
      return false
    raise newException(streams.AsyncIoError,
      "trySendToAddrBytes failed: " & osErrorMsg(err))
  true

proc trySendToAddrBatchBytes*(sock: UdpSocket,
                              datagrams: openArray[seq[byte]],
                              ip: string,
                              port: int): int =
  ## Send a bounded prefix of datagrams to one numeric address without futures.
  ## Linux uses one `sendmmsg`; other platforms preserve the same partial-send
  ## contract with the ordinary non-blocking send path.
  if sock.closed: raise newException(ConnectionClosedError, "UDP socket closed")
  let count = min(datagrams.len, MaxUdpSendBatch)
  if count == 0:
    return 0
  when defined(linux):
    var sa: Sockaddr_storage
    let saLen = fillSockaddrForSocket(sock, ip, port, sa)
    var iov: array[MaxUdpSendBatch, IOVec]
    var msgs: array[MaxUdpSendBatch, UdpMMsgHdr]
    for i in 0 ..< count:
      iov[i].iov_base =
        if datagrams[i].len == 0: nil
        else: unsafeAddr datagrams[i][0]
      iov[i].iov_len = datagrams[i].len.csize_t
      msgs[i].msg_hdr.msg_name = addr sa
      msgs[i].msg_hdr.msg_namelen = saLen
      msgs[i].msg_hdr.msg_iov = addr iov[i]
      msgs[i].msg_hdr.msg_iovlen = 1
    let sent = retryInterrupted(sendmmsg(sock.fd.cint, addr msgs[0], count.cuint, 0))
    if sent < 0:
      let err = osLastError()
      if err.waitForIo():
        return 0
      raise newException(streams.AsyncIoError,
        "trySendToAddrBatchBytes failed: " & osErrorMsg(err))
    int(sent)
  else:
    while result < count and
        sock.trySendToAddrBytes(datagrams[result], ip, port):
      inc result

# ============================================================
# Persistent read callback (for multiplexed protocols like DNS)
# ============================================================

proc watchPackets[T: UdpRecvCallback | UdpRecvBorrowedCallback](
    sock: UdpSocket, maxSize: int, maxDatagrams: Positive, callback: T,
    onBurstEnd: proc() {.closure.}, maxBurstUs: Natural = 0) =
  if sock.closed: raise newException(ConnectionClosedError, "UDP socket closed")
  if sock.reading != nil and not sock.reading.finished:
    raise newException(AsyncIoError, "UDP receive already pending")
  if maxSize <= 0 or maxSize > high(cint).int:
    raise newException(ValueError, "Invalid datagram buffer size")
  if callback == nil: raise newException(ValueError, "Missing UDP callback")
  let loop = getEventLoop()
  var buf = newString(maxSize)
  inc sock.generation
  let token = sock.generation
  sock.watching = true
  template active: bool = sock.watching and token == sock.generation

  proc failed(msg: string) =
    if active:
      sock.watching = false
      raise newException(AsyncIoError, "Cannot wait for UDP input: " & msg)

  proc readHandler() =
    if not active: return
    loop.disarm(sock.fd)
    var remaining: int = maxDatagrams
    let started = if maxBurstUs > 0: getMonoTime() else: MonoTime()
    while active and remaining > 0:
      var sa: Sockaddr_storage
      var length = sizeof(sa).SockLen
      let n = receivePacket(sock, buf, sa, length)
      if n < 0: break
      dec remaining
      try:
        when T is UdpRecvBorrowedCallback:
          callback(buf.toOpenArrayByte(0, n - 1), sa, length)
        else:
          callback(buf[0 ..< n], sa, length)
      except CatchableError:
        discard
      # A callback can involve another syscall or be descheduled. Test
      # after the first packet to always make progress, including on errors.
      if maxBurstUs > 0 and (getMonoTime() - started).inMicroseconds >= maxBurstUs:
        break
    if onBurstEnd != nil and remaining < maxDatagrams:
      try:
        onBurstEnd()
      except CatchableError:
        discard
    # A callback may cancel itself, close, or install a replacement. A
    # stale batch must neither consume more input nor rearm over it.
    if active: loop.registerRead(sock.fd, readHandler, failed)

  loop.registerRead(sock.fd, readHandler, failed)

proc onRecvBurst*(sock: UdpSocket, maxSize: int, maxDatagrams: Positive,
                  callback: UdpRecvCallback, onBurstEnd: proc() {.closure.},
                  maxBurstUs: Positive) =
  ## Limit each drain by packet count and elapsed microseconds. The current
  ## packet always finishes. Run onBurstEnd once, including on a time limit,
  ## then rearm so other work on this reactor can proceed.
  watchPackets(sock, maxSize, maxDatagrams, callback, onBurstEnd, maxBurstUs)

proc onRecvBurst*(sock: UdpSocket, maxSize: int, maxDatagrams: Positive,
                  callback: UdpRecvCallback, onBurstEnd: proc() {.closure.}) =
  ## Invoke callback for up to maxDatagrams packets per readiness notification.
  ## Rearm the socket even if more packets are queued so a busy receiver
  ## yields to other descriptors and ready tasks. The limit counts packets,
  ## including callbacks that raise, and does not limit callback duration.
  ## If supplied, onBurstEnd runs once after each nonempty batch before
  ## rearming, even if a callback closed the socket. Like a packet callback,
  ## it runs synchronously on the reactor and should do bounded work.
  watchPackets(sock, maxSize, maxDatagrams, callback, onBurstEnd)

proc onRecvBurst*(sock: UdpSocket, maxSize: int, maxDatagrams: Positive,
                  callback: UdpRecvCallback) =
  ## Invoke callback for up to maxDatagrams packets per readiness notification.
  sock.onRecvBurst(maxSize, maxDatagrams, callback, nil)

proc onRecv*(sock: UdpSocket, maxSize: int, callback: UdpRecvCallback) =
  ## Invoke callback for every available datagram before rearming the socket.
  ## Use onRecvBurst to bound work under sustained input.
  sock.onRecvBurst(maxSize, high(int), callback)

proc onRecvBorrowed*(sock: UdpSocket, maxSize: int,
                     callback: UdpRecvBorrowedCallback) =
  ## Persistent zero-copy receive callback. `data` is valid only for the
  ## duration of callback execution and must be copied if retained.
  watchPackets(sock, maxSize, high(int), callback, nil)

proc cancelOnRecv*(sock: UdpSocket) =
  ## Cancel only a persistent read. A concurrent one-shot receive keeps
  ## its own registration, even when cancellation is invoked by a callback.
  if sock.watching:
    sock.watching = false
    getEventLoop().unregister(sock.fd)

# ============================================================
# Utilities and close
# ============================================================

proc localPort*(sock: UdpSocket): int =
  ## Get the local port the socket is bound to (useful for ephemeral ports).
  var sa: Sockaddr_storage
  var saLen: SockLen = sizeof(sa).SockLen
  if getsockname(sock.fd, cast[ptr SockAddr](addr sa), addr saLen) != 0:
    raise newException(streams.AsyncIoError, "getsockname failed")
  if sock.domain == AF_INET:
    result = int(nativesockets.ntohs(cast[ptr Sockaddr_in](addr sa).sin_port))
  else:
    result = int(nativesockets.ntohs(cast[ptr Sockaddr_in6](addr sa).sin6_port))

proc closeOn*(sock: UdpSocket, loop: EventLoop, deferRelease = false) =
  ## Close on the selector that owns the socket. Watches and pending I/O
  ## retire immediately. For ephemeral sockets on a macOS MT reactor,
  ## deferRelease permits the blocking pool to release the port later.
  ## Use the ordinary close before rebinding a port.
  if sock.closed: return
  sock.closed = true
  sock.watching = false
  loop.unregister(sock.fd)
  let reading = move(sock.reading)
  let sends = move(sock.sends)
  for op in sends: op.releaseWait(loop)
  loop.releaseSocketFd(sock.fd, deferRelease)
  if reading != nil and not reading.finished:
    reading.fail(newException(ConnectionClosedError, "UDP socket closed"))
  for op in sends:
    if not op.future.finished:
      op.future.fail(newException(ConnectionClosedError, "UDP socket closed"))

proc close*(sock: UdpSocket) =
  ## Close the UDP socket synchronously.
  if not sock.closed: sock.closeOn(getEventLoop())
