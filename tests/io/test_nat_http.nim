## Exercise the private UPnP transport without discovery, DNS or a real router.
include cps/io/nat
import cps/io/timeouts
import std/monotimes
from std/os import osErrorMsg, OSErrorCode

const
  loopback = "127.0.0.1"
  service = "urn:schemas-upnp-org:service:WANIPConnection:1"
  envelope = "http://schemas.xmlsoap.org/soap/envelope/"
  success = "HTTP/1.1 200 OK\r\n"
  faultStatus = "HTTP/1.1 500 Internal Server Error\r\n"
  chunked = success & "Transfer-Encoding: ChUnKeD\r\n\r\n"
  add = "AddPortMapping"
  addResponse = "<m:AddPortMappingResponse xmlns:m=\"" & service & "\"/>"
  deleted = "<m:DeletePortMappingResponse xmlns:m=\"" & service & "\"/>"

proc gateway(server: TcpListener): NatManager =
  NatManager(protocol: npUpnpIgd, localIp: loopback, upnpHost: loopback,
             upnpPort: server.localPort(), upnpControlUrl: "/control", upnpServiceType: service)

proc soap(body: string): string =
  "<?xml version='1.0'?><env:Envelope xmlns:env='" & envelope &
    "'><env:Body>" & body & "</env:Body></env:Envelope>"

proc fault(code: int): string =
  soap("<env:Fault><faultcode>env:Client</faultcode><detail>" &
       "<e:UPnPError xmlns:e='urn:schemas-upnp-org:control-1-0'>" &
       "<e:errorCode>" & $code & "</e:errorCode></e:UPnPError></detail></env:Fault>")

proc entry(client = loopback, port = "6881", description = "CPS BitTorrent"): string =
  soap("<m:GetSpecificPortMappingEntryResponse xmlns:m='" & service & "'>" &
       "<NewInternalPort>" & port & "</NewInternalPort>" &
       "<NewInternalClient>" & client & "</NewInternalClient><NewEnabled>1</NewEnabled>" &
       "<NewPortMappingDescription>" & description & "</NewPortMappingDescription>" &
       "<NewLeaseDuration>7200</NewLeaseDuration></m:GetSpecificPortMappingEntryResponse>")

proc fixed(body: string, status = success): string =
  status & "Content-Length: " & $body.len & "\r\n\r\n" & body

proc chunk(body: string): string =
  body.len.toHex(4) & ";ext=ok\r\n" & body & "\r\n"

proc receiveRequest(server: TcpListener, action = "", externalPort: uint16 = 0,
                    proto = mpTcp): AsyncStream =
  result = runCps(withTimeout(server.accept(), 1500)).AsyncStream
  let reader = newBufferedReader(result)
  let headers = runCps(withTimeout(reader.readUntilHeaderEnd(), 1500))
  doAssert "Host: " & loopback & ":" & $server.localPort() in headers
  doAssert "Connection: close" in headers
  if action == "":
    doAssert headers.startsWith("GET /descriptor HTTP/1.1\r\n")
  else:
    doAssert headers.startsWith("POST /control HTTP/1.1\r\n")
    doAssert "SOAPAction: \"" & service & "#" & action & "\"" in headers
    doAssert "Content-Type: text/xml; charset=\"utf-8\"" in headers
    var length = 0
    for line in headers.splitLines():
      if line.startsWith("Content-Length: "): length = parseInt(line.split(": ")[1])
    doAssert length > 0
    let body = runCps(withTimeout(reader.readExact(length), 1500))
    doAssert "<u:" & action & " " in body
    if action == add: doAssert "<NewLeaseDuration>7200</NewLeaseDuration>" in body
    if externalPort != 0:
      let transport = if proto == mpTcp: "TCP" else: "UDP"
      doAssert "<NewRemoteHost></NewRemoteHost>" in body
      doAssert "<NewExternalPort>" & $externalPort & "</NewExternalPort>" in body
      doAssert "<NewProtocol>" & transport & "</NewProtocol>" in body

proc send(peer: AsyncStream, wire: string) =
  let sent = withTimeout(peer.write(wire), 1500)
  runCps(sent)
  sent.read()

proc expectClose(peer: AsyncStream, partialReply = false) =
  try:
    doAssert runCps(withTimeout(peer.read(1), 1000)) == ""
  except streams.AsyncIoError as err:
    # Shutdown can race delivery of our last bytes. TCP may report a
    # reset instead of EOF when the peer closes with unread data.
    let reset = when defined(windows): WSAECONNRESET else: ECONNRESET
    if not partialReply or osErrorMsg(OSErrorCode(reset)) notin err.msg: raise

proc settle[T](pending: CpsFuture[T]) =
  runCps(waitAllOrTimeout([pending], 1500))
  doAssert pending.finished, "HTTP request did not settle"

proc get(wire: string, closeAfter = false): CpsFuture[string] =
  let server = tcpListen(loopback, 0)
  defer: server.close()
  result = httpGet(gateway(server), loopback, server.localPort(), "/descriptor")
  let peer = server.receiveRequest()
  defer: peer.close()
  peer.send(wire)
  if closeAfter: peer.close()
  settle(result)
  if not closeAfter: peer.expectClose()

proc mapping(wire: string): CpsFuture[NatMapping] =
  let server = tcpListen(loopback, 0)
  defer: server.close()
  let mgr = gateway(server)
  result = mgr.addMapping(mpTcp, 6881)
  let peer = server.receiveRequest(add)
  defer: peer.close()
  peer.send(wire)
  settle(result)
  peer.expectClose()
  if result.hasError:
    doAssert result.getError() of NatError
    doAssert mgr.mappings.len == 0
  else:
    doAssert mgr.mappings == @[result.read()]

block validFraming:
  doAssert get(fixed("")).read() == ""
  doAssert get(fixed("hello")).read() == "hello"
  doAssert get("HTTP/1.0 200 OK\r\n\r\nhello", true).read() == "hello"
  doAssert get(chunked & chunk("hel") & chunk("lo") & "0\r\nTest: yes\r\n\r\n").read() == "hello"
  let limit = repeat('a', 65536)
  doAssert get(fixed(limit)).read() == limit
  doAssert get(success & "\r\n" & limit, true).read() == limit
  echo "PASS: fixed, zero-length, chunked, trailer and close-delimited replies"

block invalidFraming:
  for bad in [
      "HTTP/1.1 2000 fake\r\n\r\n", "HTTP/1.0 503 Unavailable\r\n\r\n",
      "HTTP/1.1 101 Switching Protocols\r\n\r\n",
      "HTTP/1.1 100 Continue\r\nContent-Length: 1\r\n\r\na",
      repeat("HTTP/1.1 100 Continue\r\n\r\n", 720) & fixed("ignored"),
      success & "Content-Length: -1\r\n\r\n", success & "Content-Length: 1_0\r\n\r\n",
      success & "Content-Length: 9000000000000000000000\r\n\r\n",
      success & "Content-Length: 0\r\nContent-Length: 1\r\n\r\n",
      success & "Transfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n",
      success & "Transfer-Encoding: gzip\r\n\r\n",
      success & repeat("Test: field\r\n", 1400) & "\r\n",
      chunked & "xyz\r\n", chunked & "1\r\naXX", chunked & "10001\r\n",
      chunked & chunk("abc") & "FFFF\r\n",
      chunked & "0\r\n" & repeat("Test: field\r\n", 1400) & "\r\n"]:
    let response = get(bad)
    doAssert response.hasError and response.getError() of NatError, bad[0 .. min(80, bad.high)]
  for short in [success, success & "Content-Length: 3\r\n\r\nhi",
                chunked & "1\r\nx\r\n", chunked & "0\r\n",
                success & "\r\n" & repeat('x', 65537)]:
    let response = get(short, true)
    doAssert response.hasError and response.getError() of NatError
  echo "PASS: malformed, incomplete, oversized and conflicting HTTP replies fail"

block soapValidation:
  let xml = soap(addResponse)
  let grant = mapping(chunked & chunk(xml) & "0\r\n\r\n").read()
  doAssert grant.isActive and grant.externalPort == 6881
  doAssert mapping("HTTP/1.1 100 Continue\r\n\r\n" & fixed(xml)).read().isActive
  let defaultNs = "<Envelope xmlns='" & envelope & "'><Body>" &
    "<AddPortMappingResponse xmlns='" & service & "'/></Body></Envelope>"
  doAssert mapping(fixed(defaultNs)).read().isActive
  let inherited = "<s:Envelope xmlns:s='" & envelope & "' xmlns:m='" & service & "'>" &
    "<s:Header xmlns:m='other'><m:Info/></s:Header>" &
    "<s:Body><m:AddPortMappingResponse/></s:Body></s:Envelope>"
  doAssert mapping(fixed(inherited)).read().isActive
  for bad in ["", "<html>OK</html>", "<!--" & addResponse & "-->", soap(""),
              soap("<m:AddPortMappingResponse/>"), xml.replace(service, "wrong"),
              inherited.replace("<s:Body>", "<s:Body xmlns:m='wrong'>"),
              xml.replace(envelope, "wrong"), xml.replace("AddPort", "DeletePort"),
              xml.replace("Response", "ResponseExtra"), soap(addResponse & addResponse),
              soap(addResponse & "<env:Fault/>"), soap("<nested>" & addResponse & "</nested>"),
              xml.replace("/>", "><env:Fault/></m:AddPortMappingResponse>"),
              xml.replace("env:Body>", "env:Header>"),
              xml.replace("</env:Body>", ""), xml & "more", xml & "\0",
              xml & "&#999999999999999999999999999;"]:
    doAssert mapping(fixed(bad)).hasError, bad
  doAssert mapping(fixed(xml, faultStatus)).hasError
  for status in [success, faultStatus]:
    let failed = mapping(fixed(fault(725), status))
    doAssert failed.hasError and "725" in failed.getError().msg
  echo "PASS: only a complete matching SOAP action grants a port, faults never grant leases"

block conflictRetry:
  let server = tcpListen(loopback, 0)
  defer: server.close()
  let mgr = gateway(server)
  let pending = mgr.addMapping(mpTcp, 6881)
  let conflict = server.receiveRequest(add)
  defer: conflict.close()
  conflict.send(fixed(fault(718), faultStatus))
  conflict.expectClose()
  let retry = server.receiveRequest(add)
  defer: retry.close()
  doAssert mgr.mappings.len == 0
  retry.send(fixed(soap(addResponse)))
  settle(pending)
  let lease = pending.read()
  doAssert mgr.mappings == @[lease]
  doAssert lease.externalPort != 6881 and lease.internalPort == 6881 and lease.lifetime == 7200
  retry.expectClose()
  echo "PASS: an explicit port conflict can retry without duplicating a lease"

block otherActions:
  let server = tcpListen(loopback, 0)
  defer: server.close()
  let mgr = gateway(server)
  const action = "GetExternalIPAddress"
  let lookup = upnpSoapRequest(mgr, action, soapGetExternalIPAddress(service))
  let peer = server.receiveRequest(action)
  defer: peer.close()
  let body = soap("<x:GetExternalIPAddressResponse xmlns:x='" & service & "'>" &
    "<NewExternalIPAddress>192.0.2.1</NewExternalIPAddress></x:GetExternalIPAddressResponse>")
  peer.send(fixed(body))
  settle(lookup)
  doAssert lookup.read() == body
  peer.expectClose()
  let lease = NatMapping(proto: mpTcp, externalPort: 6881, internalPort: 6881,
                         createdAt: epochTime(), lifetime: 7200, natProto: npUpnpIgd)
  mgr.mappings.add(lease)
  let previous = lease.createdAt
  let renewal = mgr.renewMapping(lease)
  let renewPeer = server.receiveRequest(add)
  defer: renewPeer.close()
  renewPeer.send(fixed(fault(718), faultStatus))
  runCps(waitAllOrTimeout([renewal], 1500))
  doAssert renewal.finished and renewal.hasError and renewal.getError() of UpnpSoapError
  doAssert (ref UpnpSoapError)(renewal.getError()).code == 718
  doAssert lease.createdAt == previous
  renewPeer.expectClose()
  let absent = fault(714).replace("e:", "").replace("xmlns:e=", "xmlns=")
  for reply in [fault(606), fault(714).replace("control-1-0", "unrelated"),
                fault(714).replace("detail>", "other>"),
                fault(714).replace("714", "71<x/>4"), absent]:
    let ok = reply == absent
    let removal = mgr.deleteMapping(lease)
    let deletePeer = server.receiveRequest("DeletePortMapping")
    defer: deletePeer.close()
    deletePeer.send(fixed(reply, faultStatus))
    runCps(waitAllOrTimeout([removal], 1500))
    doAssert removal.finished and removal.hasError != ok
    doAssert (mgr.mappings.len == 0) == ok
    deletePeer.expectClose()
  echo "PASS: only a valid missing-entry fault confirms removal"

block totalDeadline:
  let server = tcpListen(loopback, 0)
  defer: server.close()
  let req = httpGet(gateway(server), loopback, server.localPort(), "/descriptor", 200)
  let peer = server.receiveRequest()
  defer: peer.close()
  peer.send(success & "Content-Length: 100\r\n\r\n")
  # Sending a byte regularly must not extend the request deadline.
  for i in 0 ..< 20:
    if req.finished: break
    peer.send("x")
    runCps(cpsSleep(25))
  doAssert req.finished and req.hasError and "timed out" in req.getError().msg
  peer.expectClose()
  echo "PASS: a trickle of bytes cannot extend the HTTP deadline"

block cancellation:
  for mode in ["cancel", "shutdown", "add"]:
    let server = tcpListen(loopback, 0)
    defer: server.close()
    let mgr = gateway(server)
    if mode == "add":
      let req = mgr.addMapping(mpTcp, 6881)
      let peer = server.receiveRequest(add)
      defer: peer.close()
      peer.send(chunked & "FF\r\n<")
      runCps(mgr.shutdown())
      settle(req)
      doAssert req.hasError and mgr.mappings.len == 0
      doAssert mgr.shutdownError.len > 0
      peer.expectClose(partialReply = true)
    else:
      let req = httpGet(mgr, loopback, server.localPort(), "/descriptor")
      let peer = server.receiveRequest()
      defer: peer.close()
      if mode == "cancel":
        req.cancel()
        doAssert req.isCancelled
      else:
        peer.send("HTTP/1.1 200")
        runCps(mgr.shutdown())
        settle(req)
        doAssert req.hasError and "shutting down" in req.getError().msg
      peer.expectClose(partialReply = mode == "shutdown")
  echo "PASS: cancellation and shutdown close silent and partial HTTP exchanges"

block shutdownDuringGrant:
  let server = tcpListen(loopback, 0)
  defer: server.close()
  let mgr = gateway(server)
  let adding = mgr.addMapping(mpTcp, 6881)
  let peer = server.receiveRequest(add)
  defer: peer.close()
  let stopping = mgr.shutdown()
  doAssert not stopping.finished
  peer.send(fixed(soap(addResponse)))
  let removal = server.receiveRequest("DeletePortMapping")
  defer: removal.close()
  let lease = adding.read()
  doAssert lease.isActive
  removal.send(fixed(fault(606), faultStatus))
  runCps(waitAllOrTimeout([stopping], 1500))
  stopping.read()
  doAssert not lease.isActive and mgr.mappings.len == 0
  doAssert "TCP port 6881" in mgr.shutdownError and "606" in mgr.shutdownError
  echo "PASS: shutdown removes a late UPnP grant and reports a rejected delete"

block expiredLease:
  for scenario in ["expired", "denied", "unanswered"]:
    let server = tcpListen(loopback, 0)
    defer: server.close()
    let mgr = gateway(server)
    let lease = NatMapping(proto: mpTcp, externalPort: 6881, internalPort: 6881,
                           createdAt: epochTime() - 7201, lifetime: 7200, natProto: npUpnpIgd)
    mgr.mappings.add(lease)
    var peer: AsyncStream
    defer:
      if peer != nil: peer.close()
    if scenario == "denied":
      let renewal = mgr.renewMapping(lease)
      peer = server.receiveRequest(add)
      peer.send(fixed(fault(718), faultStatus))
      runCps(waitAllOrTimeout([renewal], 1500))
      doAssert renewal.finished and renewal.hasError
    elif scenario == "unanswered":
      discard mgr.startRenewal()
      peer = server.receiveRequest(add)
    let extra = server.accept()
    defer: extra.cancel()
    let stopping = mgr.shutdown()
    runCps(waitAllOrTimeout([stopping], 1500))
    stopping.read()
    doAssert not extra.finished and mgr.mappings.len == 0 and not lease.isActive
    if scenario == "unanswered":
      doAssert "TCP port 6881" in mgr.shutdownError
    else:
      doAssert mgr.shutdownError.len == 0
  echo "PASS: stale UPnP ports are left alone and only an unanswered renewal warns"

block shutdownDelete:
  let server = tcpListen(loopback, 0)
  defer: server.close()
  let mgr = gateway(server)
  # A confirmed permanent lease has no expiry and still needs deletion.
  mgr.mappings.add(NatMapping(proto: mpTcp, externalPort: 6881, internalPort: 6881,
                              createdAt: epochTime(), lifetime: 0, natProto: npUpnpIgd))
  let abandoned = mgr.mappings[0]
  doAssert abandoned.isActive
  let started = getMonoTime()
  let stopping = mgr.shutdown()
  let peer = server.receiveRequest("DeletePortMapping")
  defer: peer.close()
  runCps(waitAllOrTimeout([stopping], 1500))
  doAssert stopping.finished and not stopping.hasError
  doAssert (getMonoTime() - started).inMilliseconds < 1500
  peer.expectClose()
  doAssert mgr.mappings.len == 0 and not abandoned.isActive
  doAssert "TCP port 6881" in mgr.shutdownError and "timed out" in mgr.shutdownError
  let late = httpGet(mgr, loopback, server.localPort(), "/descriptor")
  settle(late)
  doAssert late.hasError and "shutting down" in late.getError().msg
  echo "PASS: shutdown permits one bounded delete and blocks new HTTP requests"

block liveDisable:
  let server = tcpListen(loopback, 0)
  defer: server.close()
  let mgr = gateway(server)
  mgr.mappings.add(NatMapping(proto: mpTcp, externalPort: 6881, internalPort: 6881,
                              createdAt: epochTime() - 4000, lifetime: 7200, natProto: npUpnpIgd))
  let renewing = mgr.startRenewal()
  let renewal = server.receiveRequest(add, 6881, mpTcp)
  defer: renewal.close()
  let adding = mgr.addMapping(mpUdp, 6881)
  let grant = server.receiveRequest(add, 6881, mpUdp)
  defer: grant.close()
  let first = mgr.shutdown(graceful = true)
  let stopping = mgr.shutdown(graceful = true)
  first.cancel()
  doAssert first.isCancelled and not stopping.finished
  let early = server.accept()
  runCps(cpsSleep(200))
  grant.send(fixed(soap(addResponse)))
  settle(adding)
  doAssert adding.read().isActive and not early.finished and not stopping.finished
  early.cancel()
  renewal.send(fixed(soap(addResponse)))
  for proto in [mpTcp, mpUdp]:
    let peer = server.receiveRequest("DeletePortMapping", 6881, proto)
    defer: peer.close()
    runCps(cpsSleep(650))
    doAssert not stopping.finished
    peer.send(fixed(soap(deleted)))
    peer.expectClose()
  runCps(waitAllOrTimeout([stopping, renewing], 1500))
  stopping.read()
  renewing.read()
  doAssert mgr.shutdownError.len == 0 and mgr.mappings.len == 0
  echo "PASS: live disable drains pending grants and renewals before slow TCP and UDP deletes"

block unconfirmedDelete:
  for scenario in ["absent", "retry", "retryLost", "silent", "rejected",
                   "client", "port", "description", "duplicate", "nested"]:
    let server = tcpListen(loopback, 0)
    defer: server.close()
    let mgr = gateway(server)
    mgr.upnpTimeoutMs = 120
    mgr.mappings.add(NatMapping(proto: mpUdp, externalPort: 16881, internalPort: 6881,
                                createdAt: epochTime(), lifetime: 7200, natProto: npUpnpIgd))
    let stopping = mgr.shutdown(graceful = true)
    let first = server.receiveRequest("DeletePortMapping", 16881, mpUdp)
    defer: first.close()
    first.expectClose()
    let lookup = server.receiveRequest("GetSpecificPortMappingEntry", 16881, mpUdp)
    defer: lookup.close()
    case scenario
    of "absent": lookup.send(fixed(fault(714), faultStatus))
    of "rejected": lookup.send(fixed(fault(606), faultStatus))
    of "silent": discard
    of "client": lookup.send(fixed(entry(client = "127.0.0.2")))
    of "port": lookup.send(fixed(entry(port = "16881")))
    of "description": lookup.send(fixed(entry(description = "CPS BitTorrent Other")))
    of "duplicate":
      lookup.send(fixed(entry().replace("<NewEnabled>", "<NewInternalPort>5</NewInternalPort><NewEnabled>")))
    of "nested": lookup.send(fixed(entry(client = "<nested>" & loopback & "</nested>")))
    else:
      lookup.send(fixed(entry()))
      let retry = server.receiveRequest("DeletePortMapping", 16881, mpUdp)
      defer: retry.close()
      if scenario == "retry": retry.send(fixed(soap(deleted)))
      retry.expectClose()
    let extra = server.accept()
    defer: extra.cancel()
    runCps(waitAllOrTimeout([stopping], 1500))
    stopping.read()
    lookup.expectClose()
    doAssert not extra.finished, scenario
    doAssert (mgr.shutdownError.len == 0) == (scenario in ["absent", "retry"]), scenario
  echo "PASS: a lost delete triggers verification and at most one retry for the exact owner"

block interruptedLiveDisable:
  for scenario in ["add", "expiry", "delete", "outer"]:
    let server = tcpListen(loopback, 0)
    defer: server.close()
    let mgr = gateway(server)
    let root = if scenario == "outer": NatManager(outerMgr: mgr) else: mgr
    if scenario == "expiry": mgr.upnpTimeoutMs = 120
    var pending: CpsFuture[NatMapping]
    var peer: AsyncStream
    defer: peer.close()
    if scenario in ["add", "expiry"]:
      pending = mgr.addMapping(mpTcp, 6881)
      peer = server.receiveRequest(add)
    else:
      mgr.mappings.add(NatMapping(proto: mpTcp, internalPort: 6881, externalPort: 6881,
                                  createdAt: epochTime(), lifetime: 7200, natProto: npUpnpIgd))
    let live = root.shutdown(graceful = true)
    if peer == nil: peer = server.receiveRequest("DeletePortMapping")
    let extra = server.accept()
    defer: extra.cancel()
    let quit = if scenario == "expiry": live else: root.shutdown()
    runCps(waitAllOrTimeout([live, quit], 1500))
    doAssert live.finished and quit.finished and not extra.finished, scenario
    live.read()
    quit.read()
    if pending != nil:
      settle(pending)
      doAssert pending.hasError
    doAssert root.shutdownError.len > 0 and mgr.shutdownError in root.shutdownError, scenario
    peer.expectClose()
  echo "PASS: unacknowledged writes warn and process exit expedites live cleanup on either gateway"

let loop = getEventLoop()
runCps(cpsYield())
doAssert not loop.hasWork()
doAssert loop.userIoHandleCount() == 0
doAssert loop.pendingTimerCount() == 0
echo "PASS: no HTTP handles or timers remain"
