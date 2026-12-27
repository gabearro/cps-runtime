## WANIPv6FirewallControl is a separate IGD service. A pinhole belongs to
## the global address of a real listener and never remaps its port number.

proc id*(hole: Ipv6Pinhole): uint16 =
  ## Read-only identifier assigned by the gateway. Zero is a valid ID.
  hole.uniqueId

proc isActive*(hole: Ipv6Pinhole): bool =
  ## Only a grant that has not expired, been withdrawn or reported absent
  ## can authorize another operation on this firewall ID.
  hole != nil and hole.active and hole.lifetime > 0 and
    (getMonoTime() - hole.grantedAt).inMilliseconds < hole.lifetime.int64 * 1000

proc renewInMs(hole: Ipv6Pinhole): int =
  int(hole.lifetime.int64 * 500 - (getMonoTime() - hole.grantedAt).inMilliseconds)

proc soapFlag(value: string): bool =
  case value.strip().toLowerAscii()
  of "true", "1", "yes": true
  of "false", "0", "no": false
  else: raise newException(NatError, "Invalid IPv6 firewall boolean")

proc firewallRequest(mgr: NatManager, action: string, fields = "", client = ""): CpsFuture[string] =
  if mgr.firewall.serviceType != FirewallService or
      action notin ["GetFirewallStatus", "AddPinhole", "UpdatePinhole",
                    "DeletePinhole", "CheckPinholeWorking"]:
    return failedFuture[string](newException(NatError, "No IPv6 firewall control service"))
  mgr.servicePost(mgr.firewall, action, actionBody(FirewallService, action, fields),
                  localV6 = client)

proc selectFirewallRoute(mgr: NatManager) =
  when defined(macosx) and not defined(ios):
    if mgr.autoGateway and mgr.gateway6.len == 0:
      let route = darwinDefaultRouter6()
      var router: array[16, byte]
      if route.interfaceIndex != 0 and
          inet_pton(AF_INET6.cint, route.address.cstring, cast[pointer](addr router[0])) == 1 and
          router[0] == 0xfe and (router[1] and 0xc0) == 0x80:
        mgr.gateway6 = route.address
        mgr.gateway6Interface = route.interfaceIndex

proc discoverIpv6Firewall*(mgr: NatManager, timeoutMs = 1800): CpsFuture[Ipv6FirewallStatus] {.cps.} =
  ## Read-only. An absent service says nothing about whether IPv6 is open.
  checkRequest(mgr, false)
  if mgr.depth != 0 or timeoutMs < 1:
    return ifsUnknown
  mgr.selectFirewallRoute()
  mgr.firewallError = ""
  mgr.firewallStatus = ifsUnknown
  let canSearch4 = mgr.gatewayIp.len > 0 and mgr.localIp.len > 0
  let budget6 = if canSearch4 and mgr.firewall.host.len == 0: timeoutMs div 2 else: timeoutMs
  var remaining = timeoutMs
  if mgr.gateway6.len > 0 and ':' notin mgr.firewall.host and budget6 > 0 and
      mgr.pinholes.len == 0 and mgr.pinholeKeys.len == 0:
    let started = getMonoTime()
    try:
      let probe6 = ssdpDiscover(mgr, budget6, dsFirewall, useV6 = true)
      defer:
        if not probe6.finished: probe6.cancel()
      await probe6
    except CatchableError as err:
      if mgr.isShuttingDown: return ifsUnknown
      mgr.firewallError = err.msg
    remaining = timeoutMs - int((getMonoTime() - started).inMilliseconds)
  if mgr.isShuttingDown: return ifsUnknown
  if mgr.firewall.host.len == 0:
    if not canSearch4 or remaining <= 0:
      if mgr.upnpControlUrl.len > 0: mgr.firewallStatus = ifsUnsupported
      return mgr.firewallStatus
    try:
      let probe = ssdpDiscover(mgr, remaining, dsFirewall)
      defer:
        if not probe.finished: probe.cancel()
      await probe
    except CatchableError as err:
      if mgr.isShuttingDown: return ifsUnknown
      mgr.firewallError = err.msg
      if mgr.upnpControlUrl.len > 0: mgr.firewallStatus = ifsUnsupported
      return mgr.firewallStatus
  if mgr.isShuttingDown: return ifsUnknown
  mgr.firewallError = ""
  try:
    let query = mgr.firewallRequest("GetFirewallStatus")
    defer:
      if not query.finished: query.cancel()
    let xml = await query
    let fields = validateSoapResponse(xml, FirewallService, "GetFirewallStatus")
    let enabled = soapFlag(fields.firewallEnabled)
    let permits = soapFlag(fields.inboundAllowed)
    if not mgr.isShuttingDown:
      mgr.firewallStatus = if not enabled: ifsDisabled
                           elif not permits: ifsProhibited
                           else: ifsEnabled
  except CatchableError as err:
    mgr.firewallError = err.msg
  return mgr.firewallStatus

proc ipv6ListenerAddress*(ip: string): bool =
  ## Global unicast only. Do not send link-local, ULA, mapped or unspecified
  ## addresses, scope identifiers or hostnames in the SOAP request.
  if ip.len notin 2..45 or ip.find({'\0', '%', '/', ' '}) >= 0: return false
  var v6: array[16, byte]
  inet_pton(AF_INET6.cint, ip.cstring, cast[pointer](addr v6[0])) == 1 and (v6[0] and 0xe0) == 0x20

proc pinholeId(fields: UpnpEntry): uint16 =
  let value = fields.uniqueId.strip
  if value.len notin 1..5 or not value.allCharsInSet(Digits) or parseInt(value) > 65535:
    raise newException(NatError, "Invalid IPv6 pinhole ID")
  uint16(parseInt(value))

proc idField(hole: Ipv6Pinhole): string =
  "<UniqueID>" & $hole.id & "</UniqueID>"

proc issuePinhole(mgr: NatManager, proto: MappingProto, internalPort: uint16,
                  localAddress: string, lifetime: uint32): CpsFuture[Ipv6Pinhole] {.cps.} =
  checkRequest(mgr, false)
  if mgr.firewallStatus != ifsEnabled or not ipv6ListenerAddress(localAddress) or
      internalPort < 1024 or lifetime notin 1'u32..86400'u32:
    raise newException(NatError, "IPv6 pinhole requires permission, a global IPv6 listener and a finite lease")
  let key = (proto: proto, port: internalPort)
  if key in mgr.pinholeKeys:
    raise newException(NatError, "IPv6 pinhole request pending or unconfirmed")
  for prior in mgr.pinholes:
    if prior.proto == proto and prior.internalPort == internalPort and prior.deletion != nil:
      raise newException(NatError, "IPv6 pinhole removal is in progress")
    if prior.proto == proto and prior.internalPort == internalPort and prior.isActive:
      if prior.internalClient != localAddress:
        raise newException(NatError, "IPv6 listener address changed")
      return prior
  mgr.pinholeKeys.add(key)
  var uncertain = false
  defer:
    let pos = mgr.pinholeKeys.find(key)
    if pos >= 0 and not uncertain: mgr.pinholeKeys.delete(pos)
  let fields = "<RemoteHost></RemoteHost><RemotePort>0</RemotePort>" &
    "<InternalClient>" & localAddress & "</InternalClient><InternalPort>" & $internalPort &
    "</InternalPort><Protocol>" & (if proto == mpTcp: "6" else: "17") &
    "</Protocol><LeaseTime>" & $lifetime & "</LeaseTime>"
  let started = getMonoTime()
  try:
    let xml = await mgr.firewallRequest("AddPinhole", fields, localAddress)
    let id = pinholeId(validateSoapResponse(xml, FirewallService, "AddPinhole"))
    for prior in mgr.pinholes:
      if prior.isActive and prior.id == id:
        raise newException(NatError, "Router returned an already active IPv6 pinhole ID")
    let hole = Ipv6Pinhole(uniqueId: id, internalPort: internalPort, proto: proto,
      internalClient: localAddress, lifetime: lifetime, active: true, grantedAt: started)
    mgr.pinholes.add(hole)
    return hole
  except UpnpSoapError as fault:
    raise fault
  except CatchableError as err:
    uncertain = true
    mgr.pinholeUnconfirmed = true
    raise err

proc addPinhole*(mgr: NatManager, proto: MappingProto, internalPort: uint16,
                 localAddress: string, lifetime = 7200'u32): CpsFuture[Ipv6Pinhole] =
  ## The caller supplies the address selected for its bound IPv6 listener.
  let adding = mgr.issuePinhole(proto, internalPort, localAddress, lifetime)
  if not adding.finished:
    mgr.pendingPinholes.add(adding)
    adding.addCallback(proc() =
      let pos = mgr.pendingPinholes.find(adding)
      if pos >= 0: mgr.pendingPinholes.delete(pos))
  adding

proc checkPinhole*(mgr: NatManager, hole: Ipv6Pinhole): CpsFuture[PinholeStatus] {.cps.} =
  ## This is the gateway's view, not evidence of a packet from the Internet.
  checkRequest(mgr, false)
  if hole == nil or not hole.isActive or hole notin mgr.pinholes: return phUnknown
  try:
    let xml = await mgr.firewallRequest("CheckPinholeWorking", hole.idField, hole.internalClient)
    let values = validateSoapResponse(xml, FirewallService, "CheckPinholeWorking")
    return if soapFlag(values.working): phWorking else: phNotWorking
  except UpnpSoapError as fault:
    if fault.code == 704:
      hole.active = false
      return phAbsent
    if fault.code == 709: return phUnknown # No packets have arrived.
    raise fault

proc withdrawPinhole(mgr: NatManager, hole: Ipv6Pinhole): CpsVoidFuture {.cps.} =
  # The device can reuse an expired ID. Never touch that ID after expiry.
  defer:
    hole.active = false
    let pos = mgr.pinholes.find(hole)
    if pos >= 0: mgr.pinholes.delete(pos)
  if not hole.isActive: return
  try:
    discard await mgr.firewallRequest("DeletePinhole", hole.idField, hole.internalClient)
  except UpnpSoapError as fault:
    if fault.code == 704: return
    mgr.pinholeUnconfirmed = true
    raise fault
  except CatchableError as err:
    # Do not retry a delete blindly. Its response may have been lost and
    # the gateway may already have handed this ID to another client.
    mgr.pinholeUnconfirmed = true
    raise err

proc deletePinhole*(mgr: NatManager, hole: Ipv6Pinhole): CpsVoidFuture {.cps.} =
  ## Remove an owned pinhole once. A simultaneous shutdown joins the same
  ## withdrawal even if the caller cancelled its own wait.
  if mgr == nil or hole == nil or hole notin mgr.pinholes: return
  if hole.deletion == nil: hole.deletion = mgr.withdrawPinhole(hole)
  await hole.deletion

proc deleteAllPinholes(mgr: NatManager): CpsVoidFuture {.cps.} =
  while mgr.pinholes.len > 0:
    let hole = mgr.pinholes[^1]
    try:
      await mgr.deletePinhole(hole)
    except CatchableError as err:
      hole.active = false
      let pos = mgr.pinholes.find(hole)
      if pos >= 0: mgr.pinholes.delete(pos)
      mgr.reportShutdownError("Could not confirm IPv6 pinhole removal for port " &
                              $hole.internalPort & " (" & err.msg & ").")

proc renewPinholes(mgr: NatManager): CpsVoidFuture {.cps.} =
  var i = 0
  while i < mgr.pinholes.len and not mgr.isShuttingDown:
    let hole = mgr.pinholes[i]
    inc i
    if not hole.active or hole.deletion != nil or hole.renewInMs > 0: continue
    if not hole.isActive:
      hole.active = false
      continue
    let started = getMonoTime()
    let fields = hole.idField & "<NewLeaseTime>" & $hole.lifetime & "</NewLeaseTime>"
    let renewal = mgr.firewallRequest("UpdatePinhole", fields, hole.internalClient)
    mgr.pinholeRenewal = renewal
    try:
      discard await renewal
      hole.grantedAt = started
    except UpnpSoapError as fault:
      if fault.code == 704: hole.active = false
    except CatchableError:
      if not hole.isActive: mgr.pinholeUnconfirmed = true
    finally:
      mgr.pinholeRenewal = nil
