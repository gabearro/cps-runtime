## Exercise real UDP requests and HTTP envelopes over loopback. Missing
## packets can be injected directly into a pending timer's response future
## without slowing every CI run by the production retry interval.

proc openPcp(): Gateway =
  result = openGateway()
  let finding = result.mgr.discover()
  result.udp.reply(result.receiveAnnounce(), announceReply())
  finish(finding)

proc refusePcp(g: Gateway, packet: Datagram) =
  var refusal = mapReply(packet, 0, 0)
  refusal[3] = char(2) # NOT_AUTHORIZED
  g.udp.reply(packet, refusal)

proc pmpGrant(g: Gateway, packet: Datagram, external: uint16, lifetime = 60'u32, code = 0) =
  doAssert packet.data.len == 12 and packet.data[0] == '\0'
  var response = "\0" & char(packet.data[1].byte + 128) & "\0" & char(code) & newString(12)
  putU32BE(response, 4, 20)
  putU16BE(response, 8, getU16BE(packet.data, 4))
  putU16BE(response, 10, external)
  putU32BE(response, 12, lifetime)
  g.udp.reply(packet, response)

proc pmpPublic(g: Gateway) =
  let query = g.udp.receive()
  doAssert query.data == "\0\0"
  g.udp.reply(query, "\0\x80\0\0\0\0\0\x13\xcb\0\x71\x2a")

proc mixedLeases() =
  let g = openPcp()
  let adding = g.mgr.addMapping(mpTcp, 8100, 8100, 60)
  let tcp = g.udp.receive()
  g.udp.reply(tcp, mapReply(tcp, 48000, 60))
  let a = runCps(withTimeout(adding, TimeoutMs))
  let second = g.mgr.addMapping(mpUdp, 8100, 48000, 60)
  let udp = g.udp.receive()
  doAssert udp.data[36].byte == 17
  g.refusePcp(udp)
  g.pmpPublic()
  let request = g.udp.receive()
  doAssert request.data[1].byte == 1 and getU16BE(request.data, 6) == 48000
  g.pmpGrant(request, 48000)
  let b = runCps(withTimeout(second, TimeoutMs))
  doAssert g.mgr.protocol == npPcp and g.mgr.available == {npPcp, npNatPmp}
  doAssert a.natProto == npPcp and b.natProto == npNatPmp and g.mgr.mappings == @[a, b]
  doAssert runCps(g.mgr.addMapping(mpTcp, 8100)) == a # No duplicate.
  a.createdAt -= 31
  b.createdAt -= 31
  let renewing = g.mgr.renewAllDue()
  let ra = g.udp.receive()
  doAssert ra.data[24..41] == tcp.data[24..41] and getU32BE(ra.data, 4) == 60
  g.udp.reply(ra, mapReply(ra, 48000, 120))
  let rb = g.udp.receive()
  doAssert rb.data[1].byte == 1 and getU32BE(rb.data, 8) == 60
  g.pmpGrant(rb, 48000, 120)
  finish(renewing)
  doAssert a.lifetime == 120 and b.lifetime == 120
  let stop = g.mgr.shutdown(graceful = true)
  let da = g.udp.receive()
  da.checkDelete(tcp)
  g.udp.reply(da, mapReply(da, 0, 0))
  let db = g.udp.receive()
  doAssert db.data[1].byte == 1 and getU32BE(db.data, 8) == 0
  g.pmpGrant(db, 0, 0)
  finish(stop)
  doAssert g.mgr.shutdownError.len == 0
  g.checkStopped()
  echo "PASS: TCP remains on PCP while UDP falls back to NAT-PMP, renews and deletes on its own protocol"

proc fullFallback() =
  let g = openPcp()
  let http = tcpListen(Loopback, 0)
  let adding = g.mgr.addMapping(mpUdp, 8123, 8124, 60)
  g.refusePcp(g.udp.receive())
  g.pmpPublic()
  let pmp = g.udp.receive()
  g.pmpGrant(pmp, 0, 0, code = 2)
  let search = g.ssdp.receive()
  let url = "http://" & Loopback & ":" & $http.localPort() & "/gateway.xml"
  g.ssdp.reply(search, "HTTP/1.1 200 OK\r\nLOCATION: " & url & "\r\n\r\n")
  http.httpExchange("/gateway.xml", "<root><service><serviceType>" & Service &
    "</serviceType><controlURL>" & Control & "</controlURL></service></root>")
  http.soapExchange("GetExternalIPAddress", "<NewExternalIPAddress>203.0.113.42</NewExternalIPAddress>")
  http.soapExchange("AddPortMapping")
  let lease = runCps(withTimeout(adding, TimeoutMs))
  doAssert lease.natProto == npUpnpIgd and lease.internalPort == 8123 and lease.externalPort == 8124
  doAssert g.mgr.available == {npPcp, npNatPmp, npUpnpIgd} and g.mgr.protocol == npPcp
  let stop = g.mgr.shutdown()
  http.soapExchange(DeletePort)
  finish(stop)
  http.close()
  g.checkStopped()
  echo "PASS: two matched mapping refusals fall through to UPnP IGD and only one mapping is owned"

proc lostResponse() =
  for withdrawn in [false, true]:
    let g = openPcp()
    let adding = g.mgr.addMapping(mpTcp, 8124)
    let request = g.udp.receive()
    let nonce = pcpParseResponse(mapReply(request, 8124, 60)).nonce
    let response = g.mgr.pendingPcp[nonceToHex(nonce)]
    response.fail(newException(MappingTimeout, "lost PCP response"))
    let removal = g.udp.receive()
    removal.checkDelete(request)
    if withdrawn:
      g.udp.reply(removal, mapReply(removal, 0, 0))
      g.pmpPublic()
      let map = g.udp.receive()
      g.pmpGrant(map, 8124)
      let lease = runCps(withTimeout(adding, TimeoutMs))
      doAssert lease.natProto == npNatPmp
      let stop = g.mgr.shutdown()
      g.pmpGrant(g.udp.receive(), 0, 0)
      finish(stop)
      doAssert g.mgr.shutdownError.len == 0
    else:
      # The original delayed reply cannot authorize a second grant.
      g.udp.reply(removal, mapReply(request, 8124, 60))
      doAssertRaises(NatError): discard runCps(withTimeout(adding, TimeoutMs))
      doAssertRaises(NatError): discard runCps(withTimeout(g.mgr.addMapping(mpTcp, 8124), TimeoutMs))
      doAssert g.mgr.tried == {npPcp} and g.mgr.uncertain.len == 1
      finish(g.mgr.shutdown())
      doAssert "unconfirmed" in g.mgr.shutdownError
    g.checkStopped()
  let g = openPcp()
  let adding = g.mgr.addMapping(mpUdp, 8125)
  g.refusePcp(g.udp.receive())
  g.pmpPublic()
  let request = g.udp.receive()
  let pending = g.mgr.pendingPmp[pmpPcpKey(request.data[1].byte, 8125)]
  pending.fail(newException(MappingTimeout, "lost NAT-PMP response"))
  doAssertRaises(NatError): discard runCps(withTimeout(adding, TimeoutMs))
  doAssert g.mgr.tried == {npPcp, npNatPmp} and g.mgr.uncertain.len == 1
  finish(g.mgr.shutdown())
  doAssert "unconfirmed" in g.mgr.shutdownError
  g.checkStopped()
  echo "PASS: ambiguous replies never create another grant, nonce-confirmed withdrawal permits fallback"

proc serviceReply(connection: AsyncStream, serviceType, action, fields: string, fault = 0) =
  let response = if fault == 0:
      "<u:" & action & "Response xmlns:u='" & serviceType & "'>" & fields & "</u:" & action & "Response>"
    else:
      "<s:Fault><detail><UPnPError xmlns='urn:schemas-upnp-org:control-1-0'><errorCode>" &
        $fault & "</errorCode></UPnPError></detail></s:Fault>"
  let xml = "<s:Envelope xmlns:s='http://schemas.xmlsoap.org/soap/envelope/'><s:Body>" &
    response & "</s:Body></s:Envelope>"
  let status = if fault == 0: "200 OK" else: "500 Error"
  defer: connection.close()
  finish(connection.write("HTTP/1.1 " & status & "\r\nContent-Length: " & $xml.len & "\r\n\r\n" & xml))

const FirewallPath = "/firewall"
const V6Addr = "2001:db8:1::12"

proc firewallReply(server: TcpListener, action: string, fields = "", expected: seq[string] = @[], fault = 0) =
  let connection = server.receiveRequest(FirewallPath, action, FirewallService, expected)
  connection.serviceReply(FirewallService, action, fields, fault)

proc firewallFixture(http: TcpListener, g: Gateway) =
  let probe = g.mgr.discoverIpv6Firewall()
  let search = g.ssdp.receive()
  doAssert ("ST: " & FirewallService) in search.data
  let url = "http://" & Loopback & ":" & $http.localPort() & "/v6.xml"
  g.ssdp.reply(search, "HTTP/1.1 200 OK\r\nLOCATION: " & url & "\r\n\r\n")
  http.httpExchange("/v6.xml", "<root><service><serviceType>" & FirewallService &
    "</serviceType><controlURL>" & FirewallPath & "</controlURL></service></root>")
  http.firewallReply("GetFirewallStatus",
    "<FirewallEnabled>true</FirewallEnabled><InboundPinholeAllowed>1</InboundPinholeAllowed>")
  doAssert runCps(withTimeout(probe, TimeoutMs)) == ifsEnabled
  doAssert g.mgr.protocol == npPcp and g.mgr.upnpControlUrl.len == 0

proc ipv6Discovery() =
  let g = openGateway()
  let http = tcpListen("::1", 0, domain = Domain.AF_INET6)
  let ssdp = newUdpSocket(Domain.AF_INET6)
  ssdp.bindAddr("::1", 0)
  g.mgr.gatewayIp = ""
  g.mgr.localIp = ""
  g.mgr.gateway6 = "::1"
  g.mgr.ssdpPort = ssdp.localPort()
  let probe = g.mgr.discoverIpv6Firewall()
  let packet = runCps(withTimeout(ssdp.recvFrom(4096), TimeoutMs))
  doAssert packet.address == "::1" and "HOST: [::1]:" in packet.data and FirewallService in packet.data
  for ip in ["::2", "0:0:0:0:0:0:0:1"]:
    let url = "http://[" & ip & "]:" & $http.localPort() & "/v6.xml"
    doAssert ssdp.trySendToAddr("HTTP/1.1 200 OK\r\nLOCATION: " & url & "\r\n\r\n", "::1", packet.port)
  http.httpExchange("/v6.xml", "<root><service><serviceType>" & FirewallService &
    "</serviceType><controlURL>" & FirewallPath & "</controlURL></service></root>")
  http.firewallReply("GetFirewallStatus",
    "<FirewallEnabled>1</FirewallEnabled><InboundPinholeAllowed>true</InboundPinholeAllowed>")
  doAssert runCps(withTimeout(probe, TimeoutMs)) == ifsEnabled
  doAssert g.mgr.firewall.host == "::1" and g.mgr.gatewayIp.len == 0
  doAssert not sameGateway("::1%25other", "::1")
  finish(g.mgr.shutdown())
  http.close()
  ssdp.close()
  g.checkStopped()
  echo "PASS: IPv6-only SSDP and HTTP accept only the gateway, independently of IPv4"

proc v6Grants() =
  let g = openPcp()
  let http = tcpListen(Loopback, 0)
  http.firewallFixture(g)
  for ip in ["", "127.0.0.1", "::", "::ffff:203.0.113.1", "fe80::1%lo0", "fc00::1", "ff02::1"]:
    doAssertRaises(NatError): discard runCps(g.mgr.addPinhole(mpTcp, 8100, ip))
  for value in [0'u32, 86401]:
    doAssertRaises(NatError): discard runCps(g.mgr.addPinhole(mpTcp, 8100, V6Addr, value))
  for proto in MappingProto:
    let id = if proto == mpTcp: "0" else: "65535"
    let wire = if proto == mpTcp: "6" else: "17"
    let pending = g.mgr.addPinhole(proto, 8100, V6Addr, 60)
    doAssertRaises(NatError): discard runCps(g.mgr.addPinhole(proto, 8100, V6Addr, 60))
    http.firewallReply("AddPinhole", "<UniqueID>" & id & "</UniqueID>", @[
      "<InternalClient>" & V6Addr & "</InternalClient>", "<InternalPort>8100</InternalPort>",
      "<Protocol>" & wire & "</Protocol>", "<LeaseTime>60</LeaseTime>",
      "<RemoteHost></RemoteHost>", "<RemotePort>0</RemotePort>"])
    let pin = runCps(withTimeout(pending, TimeoutMs))
    doAssert pin.isActive and $pin.id == id and runCps(g.mgr.addPinhole(proto, 8100, V6Addr)) == pin
    let check = g.mgr.checkPinhole(pin)
    http.firewallReply("CheckPinholeWorking", "<IsWorking>1</IsWorking>", @[pin.idField])
    doAssert runCps(withTimeout(check, TimeoutMs)) == phWorking
    pin.grantedAt = getMonoTime() - initDuration(seconds = 31)
    doAssert g.mgr.renewalDelayMs(false) == 0
    let renew = g.mgr.renewAllDue()
    http.firewallReply("UpdatePinhole", "", @[pin.idField, "<NewLeaseTime>60</NewLeaseTime>"])
    finish(renew)
    doAssert pin.renewInMs > 0
  let a = g.mgr.pinholes[0]
  let b = g.mgr.pinholes[1]
  let packetless = g.mgr.checkPinhole(a)
  http.firewallReply("CheckPinholeWorking", fault = 709)
  doAssert runCps(withTimeout(packetless, TimeoutMs)) == phUnknown and a.isActive
  let gone = g.mgr.checkPinhole(b)
  http.firewallReply("CheckPinholeWorking", fault = 704)
  doAssert runCps(withTimeout(gone, TimeoutMs)) == phAbsent and not b.isActive
  let stopping = g.mgr.shutdown(graceful = true)
  http.firewallReply("DeletePinhole", expected = @[a.idField])
  finish(stopping)
  doAssert not a.isActive and g.mgr.pinholes.len == 0 and g.mgr.shutdownError.len == 0
  http.close()
  g.checkStopped()
  echo "PASS: IPv6 TCP and UDP grants, unique IDs, renewal, no-packet result, absence and owned cleanup"

proc firewallPolicy() =
  let g = openPcp()
  let http = tcpListen(Loopback, 0)
  http.firewallFixture(g)
  for mode in [ifsDisabled, ifsProhibited, ifsUnknown]:
    let pending = g.mgr.discoverIpv6Firewall()
    let enabled = if mode == ifsDisabled: "0" else: "1"
    let permission = if mode == ifsUnknown: "unknown" else: "false"
    http.firewallReply("GetFirewallStatus", "<FirewallEnabled>" & enabled & "</FirewallEnabled>" &
      "<InboundPinholeAllowed>" & permission & "</InboundPinholeAllowed>")
    doAssert runCps(withTimeout(pending, TimeoutMs)) == mode
    doAssertRaises(NatError): discard runCps(g.mgr.addPinhole(mpUdp, 8100, V6Addr))
  doAssert g.mgr.pinholes.len == 0
  finish(g.mgr.shutdown())
  http.close()
  g.checkStopped()
  echo "PASS: no IPv6 writes under disabled, prohibited or ambiguous firewall policy"

proc latePinhole() =
  let g = openPcp()
  let http = tcpListen(Loopback, 0)
  http.firewallFixture(g)
  let adding = g.mgr.addPinhole(mpTcp, 8100, V6Addr)
  let connection = http.receiveRequest(FirewallPath, "AddPinhole", FirewallService)
  let stop = g.mgr.shutdown(graceful = true)
  doAssert not stop.finished
  connection.serviceReply(FirewallService, "AddPinhole", "<UniqueID>18</UniqueID>")
  http.firewallReply("DeletePinhole", expected = @["<UniqueID>18</UniqueID>"])
  finish(stop)
  doAssert adding.finished and not adding.read().isActive and g.mgr.pinholes.len == 0
  http.close()
  g.checkStopped()
  echo "PASS: disabling mapping drains and deletes an in-flight IPv6 grant"

proc pinholeOwnership() =
  let g = openPcp()
  let http = tcpListen(Loopback, 0)
  http.firewallFixture(g)
  let adding = g.mgr.addPinhole(mpTcp, 8100, V6Addr)
  http.firewallReply("AddPinhole", "<UniqueID>0</UniqueID>")
  let first = runCps(withTimeout(adding, TimeoutMs))
  doAssert first.id == 0
  # A separate manager must not act on this handle or its ID.
  let other = NatManager()
  finish(other.deletePinhole(first))
  doAssert first.isActive
  let a = g.mgr.deletePinhole(first)
  let b = g.mgr.deletePinhole(first)
  let deleting = http.receiveRequest(FirewallPath, "DeletePinhole", FirewallService, @[first.idField])
  doAssertRaises(NatError): discard runCps(g.mgr.addPinhole(mpTcp, 8100, V6Addr))
  deleting.serviceReply(FirewallService, "DeletePinhole", "")
  finish(a)
  finish(b)
  doAssert not first.isActive
  let again = g.mgr.addPinhole(mpTcp, 8100, V6Addr)
  http.firewallReply("AddPinhole", "<UniqueID>0</UniqueID>")
  let second = runCps(withTimeout(again, TimeoutMs))
  finish(g.mgr.deletePinhole(first))
  doAssert second.isActive and second != first
  second.grantedAt = getMonoTime() - initDuration(seconds = 8000)
  finish(g.mgr.deletePinhole(second))
  let bad = g.mgr.addPinhole(mpUdp, 8101, V6Addr)
  http.firewallReply("AddPinhole", "<UniqueID>999999</UniqueID>")
  doAssertRaises(NatError): discard runCps(withTimeout(bad, TimeoutMs))
  doAssertRaises(NatError): discard runCps(g.mgr.addPinhole(mpUdp, 8101, V6Addr))
  finish(g.mgr.shutdown())
  doAssert "unconfirmed IPv6" in g.mgr.shutdownError
  http.close()
  g.checkStopped()
  echo "PASS: pinhole ownership survives duplicate deletes, reused IDs, expiry and malformed grants"

proc upstreamRoutes() =
  let g = openGateway()
  let http = tcpListen(Loopback, 0)
  let info = GatewayService(host: Loopback, path: "/wan", port: http.localPort(), serviceType: WanConfigService)
  g.mgr.wanInfo = info
  g.mgr.wanScpd = info
  g.mgr.wanScpd.path = "/wan.xml"
  g.mgr.noteWan("192.168.10.9")
  let route = g.mgr.readUpstream()
  http.httpExchange("/wan.xml", "<scpd><actionList><action><name>GetInfo</name></action></actionList></scpd>")
  let query = http.receiveRequest("/wan", "GetInfo", WanConfigService)
  query.serviceReply(WanConfigService, "GetInfo",
    "<NewExternalIPAddress>192.168.10.9</NewExternalIPAddress><NewSubnetMask>255.255.255.0</NewSubnetMask>" &
    "<NewDefaultGateway>192.168.10.254</NewDefaultGateway><NewConnectionStatus>Connected</NewConnectionStatus>")
  doAssert runCps(withTimeout(route, TimeoutMs)) == "192.168.10.254"
  var entry = UpnpEntry(external: "192.168.10.9", subnet: "255.255.255.0")
  for ip in ["192.168.10.0", "192.168.10.255", "192.168.10.9", "192.168.0.1",
             "10.1.2.3", "100.64.1.1", "127.0.0.1", "8.8.8.8", "example.org", ""]:
    entry.gateway = ip
    doAssert g.mgr.verifiedUpstream(entry) == ""
  entry.gateway = "192.168.10.254"
  for mask in ["255.255.255.255", "255.0.255.0", "0.0.0.0", "255.255.255.252", ""]:
    entry.subnet = mask
    doAssert g.mgr.verifiedUpstream(entry) == ""
  entry.subnet = "255.255.255.0"
  entry.external = "192.168.10.10"
  doAssert g.mgr.verifiedUpstream(entry) == ""
  doAssert isCarrierGradeNat("100.64.0.1") and isCarrierGradeNat("100.127.255.254")
  doAssert not isCarrierGradeNat("100.63.255.255") and not isCarrierGradeNat("100.128.0.1")
  g.mgr.noteWan("100.64.8.1")
  finish(g.mgr.discoverOuter())
  doAssert "CGNAT" in g.mgr.upstreamNotice and g.mgr.outerMgr == nil
  finish(g.mgr.shutdown())
  http.close()
  g.checkStopped()
  echo "PASS: advertised WAN routes require a matching subnet and WAN IP, shared carrier space stays unmapped"

proc automaticChain() =
  # Resolve the address returned by the real descriptor and GetInfo parser
  # to a second independent loopback server. Never dial the fixture WAN.
  var outer {.global.}: Gateway
  proc openFixture(ip: string): NatManager =
    doAssert ip == "192.168.10.254"
    result = outer.mgr
    result.depth = 1
  outer = openGateway()
  let inner = openGateway()
  let http = tcpListen(Loopback, 0)
  inner.mgr.protocol = npNatPmp
  inner.mgr.noteWan("192.168.10.9")
  let endpoint = "http://" & Loopback & ":" & $http.localPort() & "/root.xml"
  let descriptor = inner.mgr.loadIgd(endpoint, Loopback, TimeoutMs, dsWanInfo)
  http.httpExchange("/root.xml", "<root><service><serviceType>" & WanConfigService &
    "</serviceType><controlURL>/wan</controlURL><SCPDURL>/wan.xml</SCPDURL></service></root>")
  finish(descriptor)
  let chain = inner.mgr.discoverOuter(openFixture)
  let joined = inner.mgr.discoverOuter(openFixture)
  http.httpExchange("/wan.xml", "<scpd><actionList><action><name>GetInfo</name></action></actionList></scpd>")
  let query = http.receiveRequest("/wan", "GetInfo", WanConfigService)
  query.serviceReply(WanConfigService, "GetInfo",
    "<NewExternalIPAddress>192.168.10.9</NewExternalIPAddress><NewSubnetMask>255.255.255.0</NewSubnetMask>" &
    "<NewDefaultGateway>192.168.10.254</NewDefaultGateway>")
  let announce = outer.udp.receive()
  doAssert announce.data == pcpBuildAnnounceRequest("192.168.10.9")
  outer.udp.reply(announce, announceReply())
  finish(chain)
  finish(joined)
  doAssert inner.mgr.outerMgr == outer.mgr and outer.mgr.protocol == npPcp
  doAssert inner.mgr.protocol == npNatPmp and inner.mgr.upstreamNotice.len == 0
  let grant = inner.mgr.addMapping(mpTcp, 8100, 8100, 60)
  inner.pmpGrant(inner.udp.receive(), 48000)
  let second = outer.udp.receive()
  doAssert getU16BE(second.data, 40) == 48000 and second.data[36].byte == 6
  outer.udp.reply(second, mapReply(second, 48001, 60))
  let lease = runCps(withTimeout(grant, TimeoutMs))
  doAssert lease.externalPort == 48000 and outer.mgr.mappings[0].externalPort == 48001
  doAssert inner.mgr.externalIp == "203.0.113.42" and inner.mgr.innerWanIp == "192.168.10.9"
  let stop = inner.mgr.shutdown()
  let removeOuter = outer.udp.receive()
  removeOuter.checkDelete(second)
  outer.udp.reply(removeOuter, mapReply(removeOuter, 0, 0))
  let removeInner = inner.udp.receive()
  doAssert getU16BE(removeInner.data, 4) == 8100 and getU32BE(removeInner.data, 8) == 0
  inner.pmpGrant(removeInner, 0, 0)
  finish(stop)
  doAssert inner.mgr.shutdownError.len == 0 and not lease.isActive
  http.close()
  inner.udp.close()
  inner.ssdp.close()
  outer.checkStopped()
  inner.checkStopped()
  echo "PASS: advertised upstream discovery joins concurrent calls, links both routers and removes both leases"

ipv6Discovery()
v6Grants()
firewallPolicy()
latePinhole()
pinholeOwnership()
upstreamRoutes()
automaticChain()
mixedLeases()
fullFallback()
lostResponse()
