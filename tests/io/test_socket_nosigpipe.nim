## Check the kernel option directly. A global SIGPIPE handler could otherwise
## hide a failed setsockopt call when writing to a closed peer.
when defined(macosx) or (defined(bsd) and not defined(openbsd)):
  import std/[nativesockets, os, tempfiles]
  from std/posix import getsockopt
  import cps/eventloop
  import cps/io/[streams, udp, unix]

  var nativeOption {.importc: "SO_NOSIGPIPE", header: "<sys/socket.h>".}: cint

  proc noSigPipe(fd: SocketHandle): bool =
    var value: cint
    var size = sizeof(value).SockLen
    doAssert getsockopt(fd, SOL_SOCKET.cint, nativeOption, addr value, addr size) == 0
    value != 0

  proc verifySocketOptions() =
    let sock = newUdpSocket()
    defer: sock.close()
    doAssert noSigPipe(sock.fd)

    let dir = createTempDir("cps-nosigpipe-", "", "/tmp")
    defer: removeDir(dir)
    let listener = unixListen(dir / "socket")
    defer: listener.close()
    let accepting = listener.accept()
    let client = runCps(unixConnect(listener.path))
    defer: client.AsyncStream.close()
    let server = runCps(accepting)
    defer: server.AsyncStream.close()
    doAssert noSigPipe(client.fd)
    doAssert noSigPipe(server.fd)

  verifySocketOptions()
  echo "PASS: SO_NOSIGPIPE on UDP and both Unix stream endpoints"
