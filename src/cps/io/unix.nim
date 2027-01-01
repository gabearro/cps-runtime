## CPS I/O Unix Domain Sockets
##
## Provides Unix domain socket client (UnixStream) and server (UnixListener)
## for local IPC, integrated with the CPS event loop.

when not defined(posix):
  {.error: "Unix domain sockets are only available on POSIX systems".}

import std/[nativesockets, os]
import ../runtime
import ../eventloop
import ../private/platform except SOCK_STREAM
import ../private/socket_stream
import ./streams

when defined(bsd) and not defined(openbsd) and not declared(SO_NOSIGPIPE):
  var SO_NOSIGPIPE {.importc, header: "<sys/socket.h>".}: cint

const AF_UNIX_C = 1.cint  ## AF_UNIX / AF_LOCAL — same value on Linux and macOS

type
  SockaddrUn {.importc: "struct sockaddr_un", header: "<sys/un.h>".} = object
    sun_family {.importc.}: uint16
    sun_path {.importc.}: array[104, char]  # 104 on macOS, 108 on Linux — importc uses real C size

# ============================================================
# UnixStream - connected Unix socket as AsyncStream
# ============================================================

type
  UnixStream* = ref object of SocketStream

proc unixStreamClose(s: AsyncStream) =
  let us = UnixStream(s)
  us.closeSocketIo()
  us.fd.close()

proc newUnixStream*(fd: SocketHandle): UnixStream =
  ## Wrap a connected, non-blocking Unix socket fd into a UnixStream.
  when declared(SO_NOSIGPIPE):
    var nosigpipe: cint = 1
    discard setsockopt(fd, SOL_SOCKET.cint, SO_NOSIGPIPE,
                       addr nosigpipe, sizeof(nosigpipe).SockLen)
  new(result)
  result.initSocketIo(fd)
  result.closeProc = unixStreamClose

# ============================================================
# unixConnect - async Unix domain socket client connection
# ============================================================

proc fillSockaddrUn(path: string): SockaddrUn =
  ## Fill a sockaddr_un with the given path. Raises on path too long.
  if path.len >= sizeof(result.sun_path):
    raise newException(streams.AsyncIoError,
      "Unix socket path too long: " & $path.len & " >= " & $sizeof(result.sun_path))
  result.sun_family = AF_UNIX_C.uint16
  for i in 0 ..< path.len:
    result.sun_path[i] = path[i]
  result.sun_path[path.len] = '\0'

proc unixSocketIsReachable*(path: string): bool =
  ## Return true only when a process is actively accepting connections at
  ## `path`. A Unix socket directory entry can outlive its owner, so checking
  ## the filesystem alone is not enough for daemon discovery.
  if path.len == 0 or path.len >= sizeof(SockaddrUn().sun_path):
    return false
  let fd = createNativeSocket(AF_UNIX_C, SOCK_STREAM.cint, 0)
  if fd == osInvalidSocket:
    return false
  defer: fd.close()
  var addrUn: SockaddrUn
  try:
    addrUn = fillSockaddrUn(path)
  except CatchableError:
    return false
  connect(fd, cast[ptr SockAddr](addr addrUn), sizeof(addrUn).SockLen) == 0.cint

proc unixConnect*(path: string): CpsFuture[UnixStream] =
  ## Connect to a Unix domain socket at `path` asynchronously.
  ## Returns a UnixStream.
  var addr_un = fillSockaddrUn(path)
  let fut = newCpsFuture[UnixStream]()
  fut.pinFutureRuntime()
  let loop = getEventLoop()

  let fd = createNativeSocket(AF_UNIX_C, SOCK_STREAM.cint, 0)
  if fd == osInvalidSocket:
    fut.fail(newException(streams.AsyncIoError, "Failed to create Unix socket"))
    return fut

  try:
    fd.prepareSocket()
  except AsyncIoError as err:
    fut.fail(err)
    return fut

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

  let res = connect(fd, cast[ptr SockAddr](addr addr_un), sizeof(addr_un).SockLen)

  if res == 0.cint:
    fdClosed = true
    fut.completeOwned(newUnixStream(fd))
    return fut

  let errCode = osLastError()
  if errCode.isInProgress() or errCode.isInterrupted():
    writeRegistered = true
    loop.registerWrite(fd, proc() =
      # A queued readiness hint can outlive cancellation or handoff.
      if not writeRegistered: return
      writeRegistered = false
      try:
        loop.unregister(fd)
      except Exception:
        discard
      if fut.finished:
        closePendingFd()
        return
      let error = finishConnect(fd, errCode.isInterrupted() or errCode.isWouldBlock())
      if error.int != 0:
        closePendingFd()
        fut.fail(newException(AsyncIoError, "Connection failed: " & osErrorMsg(error)))
      elif fut.tryClaimHandoff():
        fdClosed = true
        fut.completeHandoff(newUnixStream(fd))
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

# ============================================================
# UnixListener - Unix domain socket server
# ============================================================

type
  UnixListener* = ref object
    pendingAccept: CpsFuture[UnixStream]
    fd*: SocketHandle
    path*: string
    closed*: bool

proc unixListen*(path: string, backlog: int = 128): UnixListener =
  ## Create a Unix domain socket listener. Binds to the given path and
  ## starts listening. This is a synchronous operation -- the socket is
  ## ready for accept() calls.
  ## If the socket file already exists it will be unlinked first.

  var addr_un = fillSockaddrUn(path)
  let fd = createNativeSocket(AF_UNIX_C, SOCK_STREAM.cint, 0)
  if fd == osInvalidSocket:
    raise newException(streams.AsyncIoError, "Failed to create Unix socket")

  fd.prepareSocket()

  # Unlink existing socket file if present
  discard unlink(path.cstring)

  if bindAddr(fd, cast[ptr SockAddr](addr addr_un),
              sizeof(addr_un).SockLen) != 0:
    let err = osLastError()
    fd.close()
    raise newException(streams.AsyncIoError, "Bind failed: " & osErrorMsg(err))

  if nativesockets.listen(fd, backlog.cint) != 0:
    let err = osLastError()
    fd.close()
    raise newException(streams.AsyncIoError, "Listen failed: " & osErrorMsg(err))

  result = UnixListener(fd: fd, path: path, closed: false)

proc accept*(listener: UnixListener): CpsFuture[UnixStream] =
  ## Accept a new connection asynchronously. Returns a UnixStream.
  if listener.closed:
    return failedFuture[UnixStream](newException(ConnectionClosedError, "Listener closed"))
  if (listener.pendingAccept != nil and not listener.pendingAccept.finished):
    return failedFuture[UnixStream](newException(AsyncIoError, "Accept already pending"))
  let fut = newCpsFuture[UnixStream]()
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
        return
      else:
        listener.pendingAccept = nil
        fut.fail(newException(streams.AsyncIoError, "Accept failed: " & osErrorMsg(err)))
        return

    listener.pendingAccept = nil
    when not defined(linux):
      try:
        clientFd.prepareSocket()
      except AsyncIoError as err:
        fut.fail(err)
        return
    if fut.tryClaimHandoff():
      fut.completeHandoff(newUnixStream(clientFd))
    else:
      clientFd.close()

  tryAccept()
  if not fut.finished:
    fut.addCallback(proc() =
      if fut.isCancelled and listener.pendingAccept == fut:
        listener.pendingAccept = nil
        if not listener.closed: loop.unregister(listener.fd)
    )
  result = fut

proc close*(listener: UnixListener) =
  ## Close the listening socket and unlink the socket file.
  if not listener.closed:
    listener.closed = true
    try:
      let loop = getEventLoop()
      loop.unregister(listener.fd)
    except Exception:
      discard
    listener.fd.close()
    # Remove the socket file
    discard unlink(listener.path.cstring)
    let pending = move(listener.pendingAccept)
    if pending != nil and not pending.finished:
      pending.fail(newException(ConnectionClosedError, "Listener closed"))
