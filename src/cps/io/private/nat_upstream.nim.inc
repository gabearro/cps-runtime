## A private WAN address is evidence of another hop, not the address of the
## next gateway. Ask only the current gateway for its advertised WAN route.
## Normal IGD devices need not expose the optional TR-064 GetInfo service.

proc ipv4Number(ip: string): uint32 =
  var a: InAddr
  if ip.len in 7..15 and '\0' notin ip and
      inet_pton(AF_INET.cint, ip.cstring, addr a) == 1:
    let b = cast[array[4, uint8]](a)
    for octet in b: result = result shl 8 or uint32(octet)

proc isCarrierGradeNat*(address: string): bool =
  ## RFC 6598 shared address space. A local grant alone cannot establish
  ## whether the provider forwards inbound requests through this address.
  (ipv4Number(address) and 0xffc00000'u32) == 0x64400000'u32

proc privateWan(ip: string): bool =
  isPrivateIp(ip) and not ip.isCarrierGradeNat and not ip.startsWith("169.254.")

proc verifiedUpstream(mgr: NatManager, route: UpnpEntry): string =
  let gateway = route.gateway.strip
  let wan = mgr.innerWanIp
  if not wan.privateWan or not gateway.privateWan or
      route.external.strip != wan or gateway in [wan, mgr.localIp, mgr.gatewayIp]:
    return
  let mask = ipv4Number(route.subnet.strip)
  let hosts = not mask
  # Require a contiguous /8 ... /30, two distinct usable hosts, and a
  # distinct WAN subnet. Reject default, broadcast and overlapping routes.
  if hosts < 3 or hosts > 0x00ffffff'u32 or (hosts and (hosts + 1'u32)) != 0: return
  let target = ipv4Number(gateway)
  let source = ipv4Number(wan)
  let network = source and mask
  if (target and mask) != network or (target and hosts) in [0'u32, hosts] or
      (source and hosts) in [0'u32, hosts] or
      (ipv4Number(mgr.localIp) and mask) == network or
      (ipv4Number(mgr.gatewayIp) and mask) == network:
    return
  gateway

proc wanRouteAction(document: string): string =
  # Never post to an unadvertised action. Match the first name in each
  # action, not an argument or state variable of the same name.
  var candidate: string
  for field, value in xmlFields(document):
    case field
    of "name":
      if candidate.len == 0: candidate = value
    of "action":
      if candidate == "GetInfo": return candidate
      if candidate == "GetDefaultGateway": result = candidate
      candidate = ""
    else: discard

proc advertisedUpstream(mgr: NatManager): CpsFuture[string] {.cps.} =
  let doc = mgr.wanScpd
  let endpoint = mgr.wanInfo
  if doc.host.len == 0 or doc.host != mgr.gatewayIp or endpoint.host != doc.host or
      doc.serviceType != endpoint.serviceType: return ""
  let budget = min(1500, mgr.soapBudget())
  let request = httpGet(mgr, doc.host, doc.port, doc.path, budget)
  defer:
    if not request.finished: request.cancel()
  let action = wanRouteAction(await request)
  if action.len == 0 or mgr.isShuttingDown: return ""
  let query = mgr.servicePost(endpoint, action, actionBody(endpoint.serviceType, action, ""), budget)
  defer:
    if not query.finished: query.cancel()
  let xml = await query
  return mgr.verifiedUpstream(validateSoapResponse(xml, endpoint.serviceType, action))

proc readUpstream(mgr: NatManager): CpsFuture[string] {.cps.} =
  try:
    let ip = await mgr.advertisedUpstream()
    if ip.len > 0: return ip
  except CatchableError: discard
  if mgr.isShuttingDown or mgr.gatewayIp.len == 0 or mgr.wanInfo.serviceType == WanConfigService or
      not mgr.autoGateway: return ""
  # A separate configuration service may have its own descriptor. Use a
  # single directed query to our own gateway. Never guess subnet addresses.
  let probe = ssdpDiscover(mgr, min(1200, mgr.soapBudget()), dsWanInfo)
  defer:
    if not probe.finished: probe.cancel()
  try:
    await probe
    if not mgr.isShuttingDown: return await mgr.advertisedUpstream()
  except CatchableError: discard
  return ""

proc openUpstream(ip: string): NatManager =
  newNatManager(ip, maxDepth = 1)

proc discoverOuter(mgr: NatManager,
                   open: proc(ip: string): NatManager {.nimcall.} = openUpstream): CpsVoidFuture {.cps.} =
  if mgr.isShuttingDown or mgr.depth > 0: return
  if mgr.upstreamProbe != nil:
    await mgr.upstreamProbe
    return
  if mgr.upstreamChecked or mgr.outerMgr != nil: return
  let wan = if mgr.innerWanIp.len > 0: mgr.innerWanIp else: mgr.externalIp
  if not isPrivateIp(wan): return
  mgr.doubleNat = true
  if wan.isCarrierGradeNat:
    mgr.upstreamNotice = "Shared carrier address (possible CGNAT). The provider controls inbound forwarding."
    return
  if not wan.privateWan:
    mgr.upstreamNotice = "No routable WAN address is available."
    return
  if mgr.onlyProtocol != npNone: return
  let done = newCpsVoidFuture()
  mgr.upstreamProbe = done
  defer:
    mgr.upstreamProbe = nil
    done.complete()
  mgr.upstreamChecked = true
  mgr.upstreamNotice = "The router did not provide a usable upstream gateway."
  var ip = mgr.outerGatewayIp
  if ip.len == 0:
    ip = await mgr.readUpstream()
    if mgr.isShuttingDown or mgr.innerWanIp != wan: return
  if ip.len == 0 or ip in [mgr.gatewayIp, mgr.localIp, wan]: return
  let outer = open(ip)
  if outer.localIp.len == 0 or (mgr.outerGatewayIp.len == 0 and outer.localIp != mgr.localIp):
    mgr.upstreamNotice = "The reported upstream gateway is not reachable through this interface."
    return
  # The upstream router sees our first router's WAN address as its client.
  outer.localIp = wan
  mgr.outerMgr = outer
  let upstream = discoverInner(outer)
  defer:
    if not upstream.finished: upstream.cancel()
  await upstream
  if mgr.isShuttingDown: return
  if outer.protocol == npNone:
    mgr.upstreamNotice = "The upstream gateway did not respond to port mapping requests."
  elif outer.externalIp.isCarrierGradeNat:
    mgr.upstreamNotice = "The upstream router has a shared carrier address (possible CGNAT)."
  elif outer.doubleNat:
    mgr.upstreamNotice = "More than two gateways detected. Further forwarding is unverified."
  else:
    mgr.upstreamNotice = ""
    if outer.externalIp.len > 0: mgr.externalIp = outer.externalIp
