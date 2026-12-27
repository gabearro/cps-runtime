## Exercise the public discovery and mapping API with a local gateway.
## Both the PCP/NAT-PMP and SSDP destinations are ephemeral loopback ports.
include cps/io/nat
import cps/io/timeouts
from std/os import sleep

const
  Loopback = "127.0.0.1"
  Service = "urn:schemas-upnp-org:service:WANIPConnection:1"
  Control = "/routers/control/wan?instance=1"
  TimeoutMs = 1500

type Gateway = tuple[mgr: NatManager, udp, ssdp: UdpSocket]

proc openGateway(): Gateway =
  result.udp = newUdpSocket()
  result.udp.bindAddr(Loopback, 0)
  result.ssdp = newUdpSocket()
  result.ssdp.bindAddr(Loopback, 0)
  result.mgr = newNatManager(Loopback)
  result.mgr.gatewayPort = result.udp.localPort()
  result.mgr.ssdpPort = result.ssdp.localPort()
  doAssert result.mgr.localIp == Loopback

proc finish(fut: CpsVoidFuture) =
  let guard = withTimeout(fut, TimeoutMs)
  runCps(guard)
  guard.read()

proc checkStopped(g: Gateway) =
  g.udp.close()
  g.ssdp.close()
  doAssert g.mgr.isShuttingDown and g.mgr.sock == nil
  doAssert g.mgr.discoveryDone == nil and g.mgr.mappings.len == 0
  doAssert g.mgr.pendingPmp.len == 0 and g.mgr.pendingPcp.len == 0
  let loop = getEventLoop()
  discard loop.poll()
  doAssert not loop.hasWork and loop.userIoHandleCount == 0

proc receive(sock: UdpSocket): Datagram =
  result = runCps(withTimeout(sock.recvFrom(4096), TimeoutMs))
  doAssert result.address == Loopback

proc reply(sock: UdpSocket, packet: Datagram, data: string) =
  doAssert sock.trySendToAddr(data, Loopback, packet.port)

proc receiveAnnounce(g: Gateway): Datagram =
  result = g.udp.receive()
  # A zero-lifetime MAP here would delete a lease. Only ANNOUNCE is safe.
  doAssert result.data == "\x02" & newString(17) & "\xff\xff\x7f\x00\x00\x01"

proc announceReply(code = 0): string =
  result = newString(24)
  result[0] = char(2)
  result[1] = char(128)
  result[3] = char(code)

proc testRouteRecovery() =
  let g = openGateway()
  # Simulate the cached result of starting offline. The explicitly selected
  # loopback gateway is still reachable when the next discovery runs.
  g.mgr.localIp = ""
  finish(g.mgr.discover())
  doAssert g.mgr.protocol == npNone and g.mgr.sock == nil
  doAssert "No local IPv4" in g.mgr.discoveryError
  let retry = g.mgr.discover()
  doAssert g.mgr.gatewayIp == Loopback and g.mgr.localIp == Loopback
  g.udp.reply(g.receiveAnnounce(), announceReply())
  finish(retry)
  doAssert g.mgr.protocol == npPcp and g.mgr.discoveryError.len == 0
  finish(g.mgr.shutdown())
  g.checkStopped()
  echo "PASS: retry after an offline start selects a fresh local address"

proc mapReply(packet: Datagram, port: uint16, lifetime: uint32): string =
  result = newString(60)
  result[0] = char(2)
  result[1] = char(129)
  putU32BE(result, 4, lifetime)
  copyMem(addr result[24], unsafeAddr packet.data[24], 18)
  putU16BE(result, 42, port)
  let external = ipv4MappedIpv6("203.0.113.42")
  copyMem(addr result[44], unsafeAddr external[0], external.len)

proc checkDelete(packet: Datagram, grant: Datagram) =
  doAssert packet.data.len == 60 and packet.data[0 .. 1] == "\x02\x01"
  doAssert getU32BE(packet.data, 4) == 0
  doAssert packet.data[24 .. 41] == grant.data[24 .. 41]

proc testPcp() =
  let g = openGateway()
  let finding = g.mgr.discover()
  let observer = g.mgr.discover()
  let probe = g.receiveAnnounce()
  # Even a correct response from a different UDP port must be ignored.
  g.ssdp.reply(probe, announceReply())
  runCps(waitAllOrTimeout([finding], 10))
  doAssert not finding.finished and not observer.finished
  g.udp.reply(probe, announceReply())
  finish(finding)
  finish(observer)
  doAssert g.mgr.protocol == npPcp and g.mgr.externalIp == ""
  doAssert g.mgr.mappings.len == 0 and g.mgr.discoveryError == ""

  let adding = g.mgr.addMapping(mpTcp, 6881, 6881, 120)
  let request = g.udp.receive()
  doAssert request.data.len == 60 and request.data[0 .. 1] == "\x02\x01"
  doAssert getU32BE(request.data, 4) == 120 and request.data[36].byte == 6
  doAssert getU16BE(request.data, 40) == 6881 and getU16BE(request.data, 42) == 6881
  let granted = mapReply(request, 50123, 90)
  g.udp.reply(request, granted)
  let lease = runCps(withTimeout(adding, TimeoutMs))
  doAssert lease.isActive and lease.internalPort == 6881 and lease.externalPort == 50123
  doAssert lease.lifetime == 90 and g.mgr.getExternalIp() == "203.0.113.42"

  # A delayed successful grant uses the same nonce as a delete. Its
  # positive lifetime must not acknowledge deletion or remove the lease.
  let deleting = g.mgr.deleteMapping(lease)
  let stale = g.udp.receive()
  stale.checkDelete(request)
  g.udp.reply(stale, granted)
  doAssertRaises(NatError): finish(deleting)
  doAssert lease.isActive and g.mgr.mappings == @[lease]

  let stopping = g.mgr.shutdown()
  let deletion = g.udp.receive()
  deletion.checkDelete(request)
  g.udp.reply(deletion, mapReply(deletion, 0, 0))
  finish(stopping)
  doAssert not lease.isActive
  g.checkStopped()
  echo "PASS: PCP shares read-only discovery, accepts a remap and verifies deletion"

proc pmpAddress(g: Gateway, pcpReply: string): Datagram =
  let announce = g.receiveAnnounce()
  let response = g.mgr.pendingPcp[""]
  g.udp.reply(announce, pcpReply)
  result = g.udp.receive()
  # A fallback after a full probe timeout would send the same request.
  doAssert response.finished and not response.hasError and response.read() == pcpReply
  doAssert result.data == "\x00\x00"

proc testNatPmp() =
  let g = openGateway()
  let finding = g.mgr.discover()
  # A legacy gateway reports its unsupported PCP version in NAT-PMP format.
  let packet = g.pmpAddress("\x00\x80\x00\x01" & newString(4))
  g.udp.reply(packet, "\x00\x80\x00\x00\x00\x00\x00\x01\xc0\xa8\x32\x07")
  finish(finding)
  doAssert g.mgr.protocol == npNatPmp and g.mgr.externalIp == "192.168.50.7"
  doAssert g.mgr.doubleNat and g.mgr.outerMgr == nil and g.mgr.outerGatewayIp == ""

  let adding = g.mgr.addMapping(mpUdp, 6881)
  let request = g.udp.receive()
  doAssert request.data.len == 12 and request.data[0 .. 1] == "\x00\x01"
  let denied = "\x00\x81\x00\x02\x00\x00\x00\x02" & request.data[4 .. 11]
  g.mgr.upnpTimeoutMs = 100
  g.udp.reply(request, denied)
  doAssert g.ssdp.receive().data.startsWith("M-SEARCH ")
  doAssertRaises(NatError): discard runCps(withTimeout(adding, TimeoutMs))
  doAssert g.mgr.mappings.len == 0
  finish(g.mgr.shutdown())
  g.checkStopped()
  echo "PASS: legacy NAT-PMP reports upstream NAT and a denied grant stays inactive"

proc reachSsdp(g: Gateway): Datagram =
  let packet = g.pmpAddress(announceReply(2))
  g.udp.reply(packet, "\x00\x80\x00\x02" & newString(8))
  result = g.ssdp.receive()
  doAssert result.data.startsWith("M-SEARCH * HTTP/1.1\r\n")
  doAssert "HOST: " & Loopback & ":" & $g.ssdp.localPort() in result.data

proc receiveRequest(server: TcpListener, path: string, action = "", serviceType = Service,
                    expected: seq[string] = @[]): AsyncStream =
  result = runCps(withTimeout(server.accept(), TimeoutMs)).AsyncStream
  let reader = newBufferedReader(result)
  let headers = runCps(withTimeout(reader.readUntilHeaderEnd(), TimeoutMs))
  if action == "":
    doAssert headers.startsWith("GET " & path & " HTTP/1.1\r\n")
  else:
    doAssert headers.startsWith("POST " & path & " HTTP/1.1\r\n"), headers
    doAssert "SOAPAction: \"" & serviceType & "#" & action & "\"" in headers
    var length = 0
    for line in headers.splitLines():
      if line.startsWith("Content-Length: "): length = parseInt(line.split(": ")[1])
    doAssert length > 0
    let request = runCps(withTimeout(reader.readExact(length), TimeoutMs))
    doAssert "<u:" & action & " " in request
    for field in expected: doAssert field in request, field

proc httpExchange(server: TcpListener, path, body: string, action = "") =
  let peer = server.receiveRequest(path, action)
  defer: peer.close()
  finish(peer.write("HTTP/1.1 200 OK\r\nContent-Length: " & $body.len & "\r\n\r\n" & body))

proc soapExchange(server: TcpListener, action: string, inner = "") =
  let xml = "<s:Envelope xmlns:s='http://schemas.xmlsoap.org/soap/envelope/'>" &
    "<s:Body><u:" & action & "Response xmlns:u='" & Service & "'>" & inner &
    "</u:" & action & "Response></s:Body></s:Envelope>"
  server.httpExchange(Control, xml, action)

proc testUpnp() =
  let g = openGateway()
  let http = tcpListen(Loopback, 0)
  let base = "http://" & Loopback & ":" & $http.localPort()
  let finding = g.mgr.discover()
  let search = g.reachSsdp()
  let ok = "HTTP/1.1 200 OK\r\nST: " & Service & "\r\nLOCATION: "
  g.ssdp.reply(search, "NOTIFY * HTTP/1.1\r\n\r\n")
  g.ssdp.reply(search, ok & "/missing-host.xml\r\n\r\n")
  g.ssdp.reply(search, ok & base & "/other.xml\r\n\r\n")
  g.ssdp.reply(search, ok & base & "/devices/root.xml\r\n\r\n")
  http.httpExchange("/other.xml", "<root><device><friendlyName>Other</friendlyName></device></root>")
  let description = "<root><URLBase>" & base & "/routers/gateway/</URLBase>" &
    "<device><serviceList><service><serviceType>" & Service & "</serviceType>" &
    "<controlURL>../control/wan?instance=1</controlURL></service></serviceList></device></root>"
  http.httpExchange("/devices/root.xml", description)
  http.soapExchange("GetExternalIPAddress", "<NewExternalIPAddress>203.0.113.8</NewExternalIPAddress>")
  finish(finding)
  doAssert g.mgr.protocol == npUpnpIgd and g.mgr.discoveryError == ""
  doAssert g.mgr.getExternalIp() == "203.0.113.8" and g.mgr.upnpControlUrl == Control
  let adding = g.mgr.addMapping(mpTcp, 6881)
  http.soapExchange("AddPortMapping")
  let lease = runCps(withTimeout(adding, TimeoutMs))
  doAssert lease.isActive
  let stopping = g.mgr.shutdown()
  http.soapExchange("DeletePortMapping")
  finish(stopping)
  doAssert not lease.isActive
  http.close()
  g.checkStopped()
  echo "PASS: SSDP skips irrelevant replies and resolves the relative SOAP endpoint against URLBase"

proc testDelayedSsdp() =
  # Delay the reactor after both replies have reached the socket. The
  # unrelated packet cannot hide the valid one behind an expired timer.
  for answer in [true, false]:
    let g = openGateway()
    let http = tcpListen(Loopback, 0)
    let finding = ssdpDiscover(g.mgr, 250)
    let search = g.ssdp.receive()
    let url = "http://" & Loopback & ":" & $http.localPort() & "/late.xml"
    g.ssdp.reply(search, "NOTIFY * HTTP/1.1\r\n\r\n")
    for i in 0 .. 1:
      g.ssdp.reply(search, "HTTP/1.1 200 OK\r\nLOCATION: " & url & "\r\n\r\n")
    sleep(300)
    if answer:
      http.httpExchange("/late.xml", "<root><device><serviceList><service><serviceType>" &
        Service & "</serviceType><controlURL>/wan</controlURL></service></serviceList></device></root>")
      finish(finding)
      doAssert g.mgr.upnpControlUrl == "/wan"
    else:
      let peer = http.receiveRequest("/late.xml")
      runCps(waitAllOrTimeout([finding], TimeoutMs))
      doAssert finding.finished and finding.hasError
      doAssert "UPnP HTTP request timed out" in finding.getError().msg
      # A duplicate advertisement cannot restart the HTTP allowance.
      let extra = http.accept()
      doAssert not extra.finished
      extra.cancel()
      peer.close()
    http.close()
    finish(g.mgr.shutdown())
    g.checkStopped()
  echo "PASS: delayed SSDP checks queued replies and shares a bounded descriptor deadline"

proc testSsdpDiagnostics() =
  for unrelated in [false, true]:
    let g = openGateway()
    let finding = ssdpDiscover(g.mgr, 30)
    let search = g.ssdp.receive()
    if unrelated: g.ssdp.reply(search, "NOTIFY * HTTP/1.1\r\n\r\n")
    runCps(waitAllOrTimeout([finding], TimeoutMs))
    doAssert finding.finished and finding.hasError
    doAssert finding.getError().msg == (if unrelated: "No matching UPnP gateway advertisement received"
                                       else: "No UPnP gateway responded")
    finish(g.mgr.shutdown())
    g.checkStopped()
  echo "PASS: SSDP distinguishes unrelated replies from a silent gateway"

proc testShutdown() =
  for atSsdp in [false, true]:
    let g = openGateway()
    let finding = g.mgr.discover()
    if atSsdp: discard g.reachSsdp()
    else: discard g.receiveAnnounce()
    finish(g.mgr.shutdown())
    finish(finding)
    doAssert g.mgr.protocol == npNone
    g.checkStopped()
  echo "PASS: shutdown interrupts both ANNOUNCE and SSDP discovery"

proc testCancelDiscovery() =
  let g = openGateway()
  let finding = g.mgr.discover()
  let probe = g.receiveAnnounce()
  finding.cancel()
  g.udp.reply(probe, announceReply())
  discard getEventLoop().poll()
  doAssert finding.isCancelled and g.mgr.protocol == npNone
  doAssert g.mgr.pendingPcp.len == 0 and g.mgr.discoveryDone == nil
  doAssert not getEventLoop().hasWork()
  let retry = g.mgr.discover()
  g.udp.reply(g.receiveAnnounce(), announceReply())
  finish(retry)
  doAssert g.mgr.protocol == npPcp
  finish(g.mgr.shutdown())
  g.checkStopped()
  echo "PASS: a late ANNOUNCE cannot select a protocol after cancellation"

proc testCancelDescription() =
  let g = openGateway()
  let http = tcpListen(Loopback, 0)
  let finding = g.mgr.discover()
  let search = g.reachSsdp()
  let url = "http://" & Loopback & ":" & $http.localPort() & "/pending.xml"
  g.ssdp.reply(search, "HTTP/1.1 200 OK\r\nLOCATION: " & url & "\r\n\r\n")
  let peer = http.receiveRequest("/pending.xml")
  finding.cancel()
  doAssert runCps(withTimeout(peer.read(1), TimeoutMs)) == ""
  peer.close()
  http.close()
  doAssert g.mgr.protocol == npNone and not getEventLoop().hasWork()
  finish(g.mgr.shutdown())
  g.checkStopped()
  echo "PASS: cancelling discovery closes an unanswered description fetch"

include "./nat_gateway_cases.nim.inc"

testRouteRecovery()
testPcp()
testNatPmp()
testUpnp()
testDelayedSsdp()
testSsdpDiagnostics()
testShutdown()
testCancelDiscovery()
testCancelDescription()
