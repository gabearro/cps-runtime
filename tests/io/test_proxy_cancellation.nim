## Cancelling a pending proxy handshake closes its underlying connection.
import cps/runtime
import cps/eventloop
import cps/io/[tcp, streams, buffered, proxy, timeouts]
import std/nativesockets
from std/posix import Sockaddr_in, getsockname, SockLen

proc getListenerPort(listener: TcpListener): int =
  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  doAssert getsockname(listener.fd, cast[ptr SockAddr](addr localAddr), addr addrLen) == 0
  ntohs(localAddr.sin_port).int

block cancelSilentProxy:
  # The first proxy can also be the tunnel to a silent second proxy. In
  # either case cancelling the outer future must release the TCP connection.
  for chained in [false, true]:
    let listener = tcpListen("127.0.0.1", 0)
    defer: listener.close()
    let proxy = httpProxy("127.0.0.1", getListenerPort(listener))
    let accepting = listener.accept()
    let connecting =
      if chained:
        proxyChainConnect([proxy, httpProxy("second.invalid", 8080)], "irc.invalid", 6697)
      else:
        proxyConnect(proxy, "irc.invalid", 6697)
    let peer = runCps(withTimeout(accepting, 3000)).AsyncStream
    defer: peer.close()
    let reader = newBufferedReader(peer)
    for hop in 0 .. ord(chained):
      let target = if chained and hop == 0: "second.invalid:8080" else: "irc.invalid:6697"
      doAssert runCps(withTimeout(reader.readLine("\r\n"), 3000)) ==
        "CONNECT " & target & " HTTP/1.1"
      doAssert runCps(withTimeout(reader.readLine("\r\n"), 3000)) == "Host: " & target
      doAssert runCps(withTimeout(reader.readLine("\r\n"), 3000)) == ""
      if chained and hop == 0:
        let reply = withTimeout(peer.write("HTTP/1.1 200 OK\r\n\r\n"), 3000)
        runCps(reply)
        reply.read()
    doAssert not connecting.finished
    connecting.cancel()
    doAssert runCps(withTimeout(peer.read(1), 3000)) == ""
    doAssert connecting.isCancelled()
  echo "PASS: cancelling a silent proxy closes single and chained tunnels"
