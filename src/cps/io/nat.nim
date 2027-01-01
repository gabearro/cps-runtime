## CPS I/O NAT Traversal
##
## Automatic port forwarding via NAT-PMP (RFC 6886), PCP (RFC 6887),
## and UPnP IGD (ISO/IEC 29341). Provides a unified NatManager API
## that auto-detects the available protocol and manages port mappings
## with automatic renewal.
##
## Discovery selects the first responsive service. A definitive mapping
## refusal advances only that transport to the next service. The owning
## protocol stays on the individual lease for renewal and removal.

import std/[nativesockets, net, strutils, times, tables, atomics, parsexml, monotimes, uri]
import std/sysrand
import std/streams as syncStreams
import ../runtime
import ../transform
import ../eventloop
import ../private/platform except AF_INET, AF_INET6, IPPROTO_IP, IPPROTO_IPV6
import ../private/xorshift
from ../private/socket_stream import writeStreamOwned
when defined(macosx) and not defined(ios):
  import ../private/darwin_gateway
import ./streams
import ./udp
import ./tcp
import ./buffered

# ============================================================
# Types
# ============================================================

type
  NatError* = object of streams.AsyncIoError
    ## Error during NAT traversal.

  MappingRefused = object of NatError
    ## A response for this exact request rules out an active grant.

  MappingTimeout = object of NatError
    ## A lost response does not imply that the gateway rejected the MAP.

  NatProtocol* = enum
    npNone        ## No NAT protocol available
    npNatPmp      ## NAT-PMP (RFC 6886)
    npPcp         ## PCP (RFC 6887)
    npUpnpIgd     ## UPnP IGD

  MappingProto* = enum
    mpTcp
    mpUdp

  GatewayService = object
    host, path, serviceType: string
    port: int

  DiscoveryService = enum
    dsWan, dsFirewall, dsWanInfo

  Ipv6FirewallStatus* = enum
    ifsUnknown, ifsUnsupported, ifsDisabled, ifsProhibited, ifsEnabled

  PinholeStatus* = enum
    phUnknown, phAbsent, phWorking, phNotWorking

  Ipv6Pinhole* = ref object
    proto*: MappingProto
    internalPort*: uint16
    uniqueId: uint16
    internalClient*: string
    lifetime*: uint32
    grantedAt: MonoTime
    active: bool
    deletion: CpsVoidFuture

  NatMapping* = ref object
    ## Tracks an active port mapping.
    proto*: MappingProto
    internalPort*: uint16
    externalPort*: uint16
    lifetime*: uint32           ## Granted lifetime in seconds
    createdAt*: float           ## epochTime when mapping was created/renewed
    unconfirmedUntil: float     ## Possible expiry after a reboot or unanswered renewal
    natProto*: NatProtocol      ## Which NAT protocol was used
    # PCP-specific: nonce needed for deletion/renewal
    pcpNonce*: array[12, byte]

  NatManager* = ref object
    ## Orchestrates NAT protocol discovery, port mapping, and renewal.
    protocol*: NatProtocol
    gatewayIp*: string
    gateway6: string             ## OS-selected router, scoped to its own interface
    gateway6Interface: cuint
    autoGateway: bool            ## Re-read the default route after failed discovery
    localIp*: string
    externalIp*: string
    innerWanIp*: string         ## Address on the first router, even after chaining
    upstreamNotice*: string
    available*: set[NatProtocol]
    probeErrors*: array[NatProtocol, string]
    tried: set[NatProtocol]
    probes: array[NatProtocol, CpsFuture[bool]]
    onlyProtocol: NatProtocol
    pendingPorts: seq[tuple[proto: MappingProto, port: uint16]]
    uncertain: seq[tuple[proto: MappingProto, port: uint16]]
    discoveryError*: string      ## Most recent failure, empty on success
    discoveryDone: CpsVoidFuture
    mappings*: seq[NatMapping]
    pendingAdds: seq[CpsFuture[NatMapping]]
    sock: UdpSocket              ## Shared UDP socket for NAT-PMP/PCP
    gatewayPort: int             ## Zero selects the standard NAT-PMP/PCP port
    # NAT-PMP/PCP pending requests
    pendingPmp: Table[uint32, CpsFuture[string]]  ## key=(opcode<<16|port) -> response future
    pendingPcp: Table[string, CpsFuture[string]]   ## key=nonce hex -> response future
    # UPnP state
    upnpControlUrl: string
    upnpServiceType: string
    upnpHost: string
    upnpPort: int
    upnpTimeoutMs: int           ## Optional shorter SOAP deadline
    firewall: GatewayService
    firewallStatus*: Ipv6FirewallStatus
    firewallError*: string
    pinholes*: seq[Ipv6Pinhole]
    pendingPinholes: seq[CpsFuture[Ipv6Pinhole]]
    pinholeKeys: seq[tuple[proto: MappingProto, port: uint16]]
    pinholeUnconfirmed: bool
    pinholeRenewal: CpsFuture[string]
    wanInfo: GatewayService
    wanScpd: GatewayService
    upnpRenewal: CpsFuture[string]  ## Only the active write, never the renewal timer
    ssdpPort: int                ## Nonzero directs discovery to a local fixture
    # NAT-PMP epoch tracking (RFC 6886 Section 3.6)
    lastPmpEpoch: uint32         ## Last observed SSSOE from gateway
    epochInitialized: bool       ## True after first response
    mappingsStale*: bool         ## Set true on epoch regression (gateway rebooted)
    # Renewal
    renewalDone: CpsVoidFuture
    shutdownError*: string       ## Unconfirmed cleanup, empty on successful shutdown
    shutdownFlag: bool
    shutdownSignal, shutdownDone: CpsVoidFuture
    gracefulStop: CpsVoidFuture  ## Wakes a live disable when the process quits
    # Double-NAT: chained outer manager for the upstream gateway
    outerMgr*: NatManager
    outerGatewayIp: string
    upstreamProbe: CpsVoidFuture
    upstreamChecked: bool
    doubleNat*: bool             ## True if double-NAT was detected
    depth: int                   ## Nesting depth (0=inner, 1=outer; max 1)
    # Cached gateway IP as raw bytes for fast packet matching
    gatewayAddr: Sockaddr_in     ## Parsed gateway address for onRecv comparison

proc isShuttingDown*(mgr: NatManager): bool {.inline.} =
  ## True once teardown has begun. No new discovery or mapping may start.
  mgr == nil or mgr.shutdownFlag

proc isActive*(mapping: NatMapping): bool =
  ## Check whether a granted mapping still has a usable lease. UPnP can
  ## explicitly grant a permanent lease, represented by a zero lifetime.
  if mapping == nil or mapping.natProto == npNone or mapping.createdAt <= 0 or
     mapping.internalPort == 0 or mapping.externalPort == 0:
    return false
  if mapping.lifetime == 0:
    return mapping.natProto == npUpnpIgd
  epochTime() < mapping.createdAt + float(mapping.lifetime)

proc stopSignal(mgr: NatManager): CpsVoidFuture =
  if mgr.isShuttingDown: return completedVoidFuture()
  if mgr.shutdownSignal == nil: mgr.shutdownSignal = newCpsVoidFuture()
  mgr.shutdownSignal

var gNatRng {.threadvar.}: XorShift32
var gNatRngInitialized {.threadvar.}: bool

proc ensureRng() =
  if not gNatRngInitialized:
    let seed = int(int64(epochTime() * 1e6) xor int64(platform.getProcessId()))
    gNatRng = initXorShift32(seed)
    gNatRngInitialized = true

proc jitteredTimeout(baseMs: int): int =
  ## Apply RFC 6887 Section 8.1.1 jitter: RAND in [-0.1, +0.1].
  ## Returns baseMs * (1.0 + RAND).
  ensureRng()
  # Map next() (0..2^32-1) to [-0.1, +0.1]: (val / 2^32) * 0.2 - 0.1
  let r = gNatRng.next()
  let factor = 1.0 + (float(r) / float(uint32.high) * 0.2 - 0.1)
  result = max(1, int(float(baseMs) * factor))

# ============================================================
# Big-endian encoding/decoding helpers
# ============================================================

proc putU16BE(buf: var string, offset: int, val: uint16) =
  buf[offset] = char((val shr 8) and 0xFF)
  buf[offset + 1] = char(val and 0xFF)

proc putU32BE(buf: var string, offset: int, val: uint32) =
  buf[offset] = char((val shr 24) and 0xFF)
  buf[offset + 1] = char((val shr 16) and 0xFF)
  buf[offset + 2] = char((val shr 8) and 0xFF)
  buf[offset + 3] = char(val and 0xFF)

proc getU16BE*(data: string, offset: int): uint16 =
  ## Decode a big-endian uint16 from the packet buffer.
  result = (uint16(data[offset].byte) shl 8) or uint16(data[offset + 1].byte)

proc getU32BE*(data: string, offset: int): uint32 =
  ## Decode a big-endian uint32 from the packet buffer.
  result = (uint32(data[offset].byte) shl 24) or
           (uint32(data[offset + 1].byte) shl 16) or
           (uint32(data[offset + 2].byte) shl 8) or
           uint32(data[offset + 3].byte)

proc rememberPossibleLease(mapping: NatMapping, since: float) =
  if since > 0 and mapping.lifetime > 0:
    mapping.unconfirmedUntil = max(mapping.unconfirmedUntil, since + float(mapping.lifetime))

proc checkPmpEpoch*(mgr: NatManager, epoch: uint32) =
  ## RFC 6886 Section 3.6: detect gateway reboot via epoch regression.
  ## If the gateway's Seconds Since Start of Epoch goes backwards,
  ## invalidate only NAT-PMP leases. Other transports can use PCP or IGD.
  if not mgr.epochInitialized:
    mgr.lastPmpEpoch = epoch
    mgr.epochInitialized = true
    return
  if epoch < mgr.lastPmpEpoch:
    # Epoch regressed — gateway rebooted, mappings invalidated
    mgr.mappingsStale = true
    for m in mgr.mappings:
      if m.natProto != npNatPmp: continue
      m.rememberPossibleLease(m.createdAt)
      m.createdAt = 0.0  # force immediate renewal
  mgr.lastPmpEpoch = epoch

proc sockaddrToIp(sa: Sockaddr_storage, addrLen: SockLen): string =
  ## Extract the IP string from a Sockaddr_storage. Returns "" on failure.
  var host: array[46, char]
  let rc = getnameinfo(cast[ptr SockAddr](unsafeAddr sa), addrLen,
                        cast[cstring](addr host[0]), 46.SockLen,
                        nil, 0.SockLen, NI_NUMERICHOST.cint)
  if rc == 0:
    result = $cast[cstring](addr host[0])
  else:
    result = ""

proc parseGatewayAddr(ip: string): Sockaddr_in =
  ## Parse an IPv4 address string into a Sockaddr_in for fast comparison.
  zeroMem(addr result, sizeof(result))
  result.sin_family = AF_INET.TSa_Family
  discard inet_pton(AF_INET.cint, ip.cstring, addr result.sin_addr)

proc matchesSrcAddr(sa: Sockaddr_storage, expected: Sockaddr_in): bool {.inline.} =
  ## Fast source-IP check: compare raw sin_addr bytes (no string alloc).
  let src = cast[ptr Sockaddr_in](unsafeAddr sa)
  src.sin_family == expected.sin_family and
    src.sin_addr.s_addr == expected.sin_addr.s_addr

# ============================================================
# Gateway Detection
# ============================================================

proc localIpFor(destination: string): string =
  # Connected UDP lets the kernel choose the interface without sending data.
  let fd = createNativeSocket(Domain.AF_INET, SockType.SOCK_DGRAM, Protocol.IPPROTO_UDP)
  if fd == osInvalidSocket:
    return ""
  defer: fd.close()

  var sa: Sockaddr_in
  zeroMem(addr sa, sizeof(sa))
  sa.sin_family = AF_INET.TSa_Family
  sa.sin_port = nativesockets.htons(53)
  if inet_pton(AF_INET.cint, destination.cstring, addr sa.sin_addr) != 1:
    return ""

  if connect(fd, cast[ptr SockAddr](addr sa), sizeof(sa).SockLen) != 0:
    return ""

  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  if getsockname(fd, cast[ptr SockAddr](addr localAddr), addr addrLen) != 0:
    return ""

  var buf: array[46, char]
  let p = inet_ntop(AF_INET.cint, addr localAddr.sin_addr, cast[cstring](addr buf[0]), 46.int32)
  if p == nil:
    return ""
  result = $cast[cstring](addr buf[0])

proc getLocalIp*(): string =
  ## Return the IPv4 source address for an Internet route. Sends no packets.
  localIpFor("8.8.8.8")

proc getLocalIpv6*(): string =
  ## Ask the OS which IPv6 source address it would choose for an Internet
  ## route. No datagram or DNS query is sent.
  ## Returns "" if no IPv6 connectivity is available.
  let fd = createNativeSocket(Domain.AF_INET6, SockType.SOCK_DGRAM, Protocol.IPPROTO_UDP)
  if fd == osInvalidSocket:
    return ""
  defer: fd.close()

  var sa6: Sockaddr_in6
  zeroMem(addr sa6, sizeof(sa6))
  sa6.sin6_family = toInt(AF_INET6).TSa_Family
  sa6.sin6_port = nativesockets.htons(53)
  if inet_pton(toInt(AF_INET6), "2001:4860:4860::8888".cstring, addr sa6.sin6_addr) != 1:
    return ""

  if connect(fd, cast[ptr SockAddr](addr sa6), sizeof(sa6).SockLen) != 0:
    return ""

  var localAddr: Sockaddr_in6
  var addrLen: SockLen = sizeof(localAddr).SockLen
  if getsockname(fd, cast[ptr SockAddr](addr localAddr), addr addrLen) != 0:
    return ""

  var buf: array[46, char]
  let p = inet_ntop(toInt(AF_INET6), addr localAddr.sin6_addr, cast[cstring](addr buf[0]), 46.int32)
  if p == nil:
    return ""
  result = $cast[cstring](addr buf[0])

proc getDefaultGateway*(): string =
  ## Return the active IPv4 gateway, or an empty string when unavailable.
  when defined(macosx) and not defined(ios):
    let router = darwinDefaultRouter()
    var ip: InAddr
    if inet_pton(AF_INET.cint, router.cstring, addr ip) == 1 and router != "0.0.0.0":
      return router
  elif defined(linux):
    try:
      let content = readFile("/proc/net/route")
      var bestMetric = high(int)
      for line in content.splitLines():
        let parts = line.splitWhitespace()
        if parts.len >= 8 and parts[1] == "00000000" and parts[7] == "00000000" and
            parts[2].len == 8 and parts[2] != "00000000" and (parseHexInt(parts[3]) and 3) == 3:
          # Only UP|GATEWAY routes qualify. /proc uses native byte order.
          let metric = parseInt(parts[6])
          if metric < bestMetric:
            bestMetric = metric
            let gw = cast[array[4, uint8]](parseHexInt(parts[2]).uint32)
            result = $gw[0] & "." & $gw[1] & "." & $gw[2] & "." & $gw[3]
    except CatchableError:
      discard

# ============================================================
# Private / CGNAT IP detection (double-NAT)
# ============================================================

proc isPrivateIp*(ip: string): bool =
  ## True if the IPv4 address falls in a non-routable range:
  ##   10.0.0.0/8        (RFC 1918)
  ##   172.16.0.0/12     (RFC 1918)
  ##   192.168.0.0/16    (RFC 1918)
  ##   100.64.0.0/10     (CGNAT, RFC 6598)
  ##   169.254.0.0/16    (link-local)
  var address: InAddr
  if ip.len notin 7..15 or '\0' in ip or
      inet_pton(AF_INET.cint, ip.cstring, addr address) != 1:
    return false
  let octets = cast[array[4, uint8]](address)
  let a = octets[0]
  let b = octets[1]
  if a == 10: return true
  if a == 172 and b >= 16 and b <= 31: return true
  if a == 192 and b == 168: return true
  if a == 100 and b >= 64 and b <= 127: return true
  if a == 169 and b == 254: return true
  return false

# ============================================================
# NAT-PMP Wire Format (RFC 6886)
# ============================================================
#
# External address request: [version=0, opcode=0] (2 bytes)
# Mapping request: [version=0, opcode, reserved=0x0000, internalPort, externalPort, lifetime] (12 bytes)
# Response: [version=0, opcode+128, resultCode, epoch, ...] (variable)

const
  NatPmpVersion: byte = 0
  NatPmpPort = 5351
  NatPmpOpExternalAddr: byte = 0
  NatPmpOpMapUdp: byte = 1
  NatPmpOpMapTcp: byte = 2
  NatPmpBaseTimeoutMs = 250  # 250ms initial, doubling to 64s

proc natPmpBuildExternalAddrRequest*(): string =
  ## Build a 2-byte NAT-PMP external address request.
  result = newString(2)
  result[0] = char(NatPmpVersion)
  result[1] = char(NatPmpOpExternalAddr)

proc natPmpBuildMappingRequest*(proto: MappingProto, internalPort: uint16,
                                 externalPort: uint16, lifetime: uint32): string =
  ## Build a 12-byte NAT-PMP mapping request.
  result = newString(12)
  result[0] = char(NatPmpVersion)
  result[1] = char(if proto == mpUdp: NatPmpOpMapUdp else: NatPmpOpMapTcp)
  # bytes 2-3: reserved (zero)
  putU16BE(result, 4, internalPort)
  putU16BE(result, 6, externalPort)
  putU32BE(result, 8, lifetime)

proc natPmpParseResponse*(data: string): tuple[
    version: byte, opcode: byte, resultCode: uint16, epoch: uint32,
    externalIp: string, internalPort: uint16, externalPort: uint16, lifetime: uint32] =
  ## Parse a NAT-PMP response. Raises NatError on invalid data.
  if data.len < 8:
    raise newException(NatError, "NAT-PMP response too short: " & $data.len)

  result.version = data[0].byte
  result.opcode = data[1].byte
  result.resultCode = getU16BE(data, 2)
  result.epoch = getU32BE(data, 4)

  if result.opcode == NatPmpOpExternalAddr + 128:
    # External address response: 12 bytes total
    if data.len < 12:
      raise newException(NatError, "NAT-PMP external addr response too short")
    result.externalIp = $data[8].byte & "." & $data[9].byte & "." &
                        $data[10].byte & "." & $data[11].byte
  elif result.opcode == NatPmpOpMapUdp + 128 or result.opcode == NatPmpOpMapTcp + 128:
    # Mapping response: 16 bytes total
    if data.len < 16:
      raise newException(NatError, "NAT-PMP mapping response too short")
    result.internalPort = getU16BE(data, 8)
    result.externalPort = getU16BE(data, 10)
    result.lifetime = getU32BE(data, 12)

# ============================================================
# PCP Wire Format (RFC 6887)
# ============================================================
#
# Request header (24 bytes): [version=2, opcode, reserved, lifetime, clientIp(16 bytes)]
# MAP opcode (36 bytes): [nonce(12), protocol, reserved(3), internalPort, suggestedExternalPort, suggestedExternalIp(16)]
# Total MAP request: 60 bytes
#
# Response header (24 bytes): [version=2, R=1|opcode, reserved, resultCode, lifetime, epoch, reserved(12)]
# MAP opcode body same as request.

const
  PcpVersion: byte = 2
  PcpOpMap: byte = 1
  PcpBaseTimeoutMs = 3000  # 3s initial per RFC 6887

proc ipv4MappedIpv6(ip: string): array[16, byte] =
  ## Convert an IPv4 address string to an IPv4-mapped IPv6 address (16 bytes).
  ## ::ffff:a.b.c.d
  result[10] = 0xFF
  result[11] = 0xFF
  let parts = ip.split('.')
  if parts.len == 4:
    result[12] = byte(parseInt(parts[0]) and 0xFF)
    result[13] = byte(parseInt(parts[1]) and 0xFF)
    result[14] = byte(parseInt(parts[2]) and 0xFF)
    result[15] = byte(parseInt(parts[3]) and 0xFF)

proc generateNonce(): array[12, byte] =
  # A PCP mapping keeps this identifier for its entire life. Use the OS
  # random source independently of timer jitter and port selection.
  if not sysrand.urandom(result):
    raise newException(NatError, "Could not create a PCP mapping nonce")

proc nonceToHex(nonce: array[12, byte]): string =
  result = newStringOfCap(24)
  for b in nonce:
    result.add(b.int.toHex(2))

proc pcpBuildAnnounceRequest*(localIp: string): string =
  ## Read-only PCP discovery (RFC 6887 section 14.1). MAP with a zero
  ## lifetime is a deletion and must never be used to probe a gateway.
  result = newString(24)
  result[0] = char(PcpVersion)
  let clientIp = ipv4MappedIpv6(localIp)
  copyMem(addr result[8], unsafeAddr clientIp[0], clientIp.len)

proc pcpBuildMapRequest*(localIp: string, proto: MappingProto,
                          internalPort: uint16, externalPort: uint16,
                          lifetime: uint32, nonce: array[12, byte]): string =
  ## Build a 60-byte PCP MAP request.
  result = newString(60)

  # Header (24 bytes)
  result[0] = char(PcpVersion)
  result[1] = char(PcpOpMap)  # R=0, opcode=1
  # bytes 2-3: reserved
  putU32BE(result, 4, lifetime)
  # Client IP (16 bytes, IPv4-mapped)
  let clientIp = ipv4MappedIpv6(localIp)
  copyMem(addr result[8], unsafeAddr clientIp[0], 16)

  # MAP opcode (36 bytes at offset 24)
  copyMem(addr result[24], unsafeAddr nonce[0], 12)
  # Protocol: 6=TCP, 17=UDP
  result[36] = char(if proto == mpTcp: 6 else: 17)
  # bytes 37-39: reserved
  putU16BE(result, 40, internalPort)
  putU16BE(result, 42, externalPort)
  # Suggested external IP (16 bytes, zeros = wildcard)
  # bytes 44-59 already zero

proc pcpParseResponse*(data: string): tuple[
    version: byte, opcode: byte, resultCode: byte, lifetime: uint32,
    epoch: uint32, nonce: array[12, byte], protocol: byte,
    internalPort: uint16, externalPort: uint16,
    externalIp: string] =
  ## Parse a PCP response. Raises NatError on invalid data.
  if data.len < 60:
    raise newException(NatError, "PCP response too short: " & $data.len)

  result.version = data[0].byte
  result.opcode = data[1].byte and 0x7F  # mask out R bit
  result.resultCode = data[3].byte
  result.lifetime = getU32BE(data, 4)
  result.epoch = getU32BE(data, 8)

  # MAP opcode body at offset 24
  copyMem(addr result.nonce[0], unsafeAddr data[24], 12)
  result.protocol = data[36].byte
  result.internalPort = getU16BE(data, 40)
  result.externalPort = getU16BE(data, 42)

  # External IP at offset 44 (16 bytes, check for IPv4-mapped)
  if data[44].byte == 0 and data[45].byte == 0 and data[46].byte == 0 and data[47].byte == 0 and
     data[48].byte == 0 and data[49].byte == 0 and data[50].byte == 0 and data[51].byte == 0 and
     data[52].byte == 0 and data[53].byte == 0 and data[54].byte == 0xFF and data[55].byte == 0xFF:
    # IPv4-mapped IPv6
    result.externalIp = $data[56].byte & "." & $data[57].byte & "." &
                        $data[58].byte & "." & $data[59].byte
  else:
    # Full IPv6 (simplified)
    var parts: seq[string]
    var i = 44
    while i < 60:
      let word = (uint16(data[i].byte) shl 8) or uint16(data[i + 1].byte)
      parts.add(word.toHex(4).toLowerAscii())
      i += 2
    result.externalIp = parts.join(":")

proc validatePmpGrant(mgr: NatManager, data: string, proto: MappingProto,
                      internalPort: uint16): auto =
  let grant = natPmpParseResponse(data)
  let opcode = if proto == mpUdp: NatPmpOpMapUdp else: NatPmpOpMapTcp
  if grant.version != NatPmpVersion or grant.opcode != opcode + 128 or
      grant.internalPort != internalPort:
    raise newException(NatError, "Mismatched NAT-PMP mapping response")
  mgr.checkPmpEpoch(grant.epoch)
  if grant.resultCode != 0:
    raise newException(MappingRefused, "NAT-PMP mapping failed, result code: " & $grant.resultCode)
  if grant.externalPort == 0 or grant.lifetime == 0:
    raise newException(NatError, "NAT-PMP did not grant a lease")
  grant

proc validatePcpGrant(mgr: NatManager, data: string, proto: MappingProto,
                      internalPort: uint16, nonce: array[12, byte]): auto =
  let grant = pcpParseResponse(data)
  let transport = if proto == mpTcp: 6'u8 else: 17'u8
  if grant.version != PcpVersion or grant.opcode != PcpOpMap or
      (data[1].byte and 0x80) == 0 or grant.protocol != transport or
      grant.nonce != nonce or grant.internalPort != internalPort:
    raise newException(NatError, "Mismatched PCP mapping response")
  if grant.resultCode != 0:
    raise newException(MappingRefused, "PCP mapping failed, result code: " & $grant.resultCode)
  if grant.externalPort == 0 or grant.lifetime == 0:
    raise newException(NatError, "PCP did not grant a lease")
  if grant.externalIp notin ["", "0.0.0.0", "::", "0000:0000:0000:0000:0000:0000:0000:0000"]:
    mgr.innerWanIp = grant.externalIp
    if isPrivateIp(grant.externalIp): mgr.doubleNat = true
    if mgr.outerMgr == nil: mgr.externalIp = grant.externalIp
  grant

# ============================================================
# UPnP IGD Parsing
# ============================================================

proc parseSsdpResponse*(data: string): tuple[location: string, server: string, st: string] =
  ## Parse an SSDP M-SEARCH response, extracting LOCATION, SERVER, and ST headers.
  for line in data.splitLines():
    let stripped = line.strip()
    if stripped.toLowerAscii().startsWith("location:"):
      result.location = stripped[9..^1].strip()
    elif stripped.toLowerAscii().startsWith("server:"):
      result.server = stripped[7..^1].strip()
    elif stripped.toLowerAscii().startsWith("st:"):
      result.st = stripped[3..^1].strip()

proc localTag(name: string): string =
  let pos = name.rfind(':')
  if pos < 0: name else: name[pos + 1 .. ^1]

proc validXmlReferences(xml: string): bool =
  # parsexml accumulates numeric references in an int. Check the Unicode
  # range before passing a number from the network to the tokenizer.
  var pos = 0
  while pos < xml.len:
    let start = xml.find("&#", pos)
    if start < 0: break
    pos = start + 2
    let hex = pos < xml.len and xml[pos] == 'x'
    if hex: inc pos
    let digits = pos
    var value = 0
    while pos < xml.len and xml[pos] != ';':
      let c = xml[pos]
      let digit = if c in {'0'..'9'}: ord(c) - ord('0')
                  elif hex and c in HexDigits: ord(c.toLowerAscii) - ord('a') + 10
                  else: return false
      value = value * (if hex: 16 else: 10) + digit
      if value > 0x10ffff: return false
      inc pos
    if pos == digits or pos == xml.len or value in 0xd800 .. 0xdfff or
       (value < 32 and value notin [9, 10, 13]):
      return false
    inc pos
  true

iterator xmlFields(xml: string): tuple[name, value: string] =
  # Emit leaf values and service boundaries. The UPnP description often
  # contains several unrelated services or uses namespace prefixes.
  if validXmlReferences(xml):
    var parser: XmlParser
    parser.open(syncStreams.newStringStream(xml), "UPnP", {})
    defer: parser.close()
    var fields: seq[string]
    var value = ""
    while true:
      parser.next()
      case parser.kind
      of xmlElementOpen, xmlElementStart:
        if fields.len >= 64: break
        fields.add(parser.elementName)
        value = ""
      of xmlCharData, xmlCData:
        value.add(parser.charData)
      of xmlElementEnd:
        if fields.len == 0 or fields[^1] != parser.elementName: break
        let name = localTag(fields.pop())
        yield (name, value.strip())
        value = ""
      of xmlEof, xmlError, xmlEntity, xmlSpecial: break
      else: discard

const
  FirewallService = "urn:schemas-upnp-org:service:WANIPv6FirewallControl:1"
  WanConfigService = "urn:dslforum-org:service:WANIPConnection:1"
  WanServices = [
    "urn:schemas-upnp-org:service:WANIPConnection:1",
    "urn:schemas-upnp-org:service:WANIPConnection:2",
    "urn:schemas-upnp-org:service:WANPPPConnection:1"
  ]
iterator gatewayServices(xml: string): tuple[kind, control, scpd: string] =
  var service, control, scpd: string
  for name, value in xmlFields(xml):
    case name
    of "serviceType": service = value
    of "controlURL": control = value
    of "SCPDURL": scpd = value
    of "service":
      if control.len > 0: yield (service, control, scpd)
      service = ""
      control = ""
      scpd = ""
    else: discard

proc parseUpnpControlUrl*(xml: string): tuple[controlUrl: string, serviceType: string] =
  ## Extract the matching WAN service and its control URL together.
  for kind, control, _ in gatewayServices(xml):
    if kind in WanServices: return (control, kind)

proc parseSoapResponse*(xml: string, tagName: string): string =
  ## Return the text of the first matching local XML element name.
  for name, value in xmlFields(xml):
    if name == tagName: return value

proc parseUrlComponents*(url: string): tuple[host: string, port: int, path: string, isHttps: bool] =
  ## Parse a URL into host, port, path components.
  var s = url
  result.isHttps = false
  if s.startsWith("https://"):
    s = s[8..^1]
    result.isHttps = true
    result.port = 443
  elif s.startsWith("http://"):
    s = s[7..^1]
    result.port = 80
  else:
    result.port = 80

  let pathIdx = s.find('/')
  var hostPart: string
  if pathIdx >= 0:
    hostPart = s[0 ..< pathIdx]
    result.path = s[pathIdx..^1]
  else:
    hostPart = s
    result.path = "/"

  let colonIdx = hostPart.find(':')
  if colonIdx >= 0:
    result.host = hostPart[0 ..< colonIdx]
    try:
      result.port = parseInt(hostPart[colonIdx + 1..^1])
    except ValueError:
      discard
  else:
    result.host = hostPart

# ============================================================
# UPnP SOAP Templates
# ============================================================

const
  MappingDescription = "CPS BitTorrent"
  SpecificMapping = "GetSpecificPortMappingEntry"
  GenericMapping = "GetGenericPortMappingEntry"
  DeletePort = "DeletePortMapping"
  SoapTimeoutMs = 5000
  ExitDeleteMs = 500

proc soapAddPortMapping*(serviceType: string, externalPort: uint16,
                          proto: MappingProto, internalPort: uint16,
                          internalIp: string, description: string,
                          lifetime: uint32): string =
  ## Build a SOAP AddPortMapping XML envelope.
  let protoStr = if proto == mpTcp: "TCP" else: "UDP"
  let lifetimeStr = $lifetime
  result = "<?xml version=\"1.0\"?>\r\n" &
    "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " &
    "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">\r\n" &
    "<s:Body>\r\n" &
    "<u:AddPortMapping xmlns:u=\"" & serviceType & "\">\r\n" &
    "<NewRemoteHost></NewRemoteHost>\r\n" &
    "<NewExternalPort>" & $externalPort & "</NewExternalPort>\r\n" &
    "<NewProtocol>" & protoStr & "</NewProtocol>\r\n" &
    "<NewInternalPort>" & $internalPort & "</NewInternalPort>\r\n" &
    "<NewInternalClient>" & internalIp & "</NewInternalClient>\r\n" &
    "<NewEnabled>1</NewEnabled>\r\n" &
    "<NewPortMappingDescription>" & description & "</NewPortMappingDescription>\r\n" &
    "<NewLeaseDuration>" & lifetimeStr & "</NewLeaseDuration>\r\n" &
    "</u:AddPortMapping>\r\n" &
    "</s:Body>\r\n" &
    "</s:Envelope>"

proc soapMappingKey(serviceType, action: string, externalPort: uint16,
                    proto: MappingProto): string =
  let protoStr = if proto == mpTcp: "TCP" else: "UDP"
  result = "<?xml version=\"1.0\"?>\r\n" &
    "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " &
    "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">\r\n" &
    "<s:Body>\r\n" &
    "<u:" & action & " xmlns:u=\"" & serviceType & "\">\r\n" &
    "<NewRemoteHost></NewRemoteHost>\r\n" &
    "<NewExternalPort>" & $externalPort & "</NewExternalPort>\r\n" &
    "<NewProtocol>" & protoStr & "</NewProtocol>\r\n" &
    "</u:" & action & ">\r\n" &
    "</s:Body>\r\n" &
    "</s:Envelope>"

proc soapDeletePortMapping*(serviceType: string, externalPort: uint16,
                             proto: MappingProto): string =
  ## Ask the gateway to remove a SOAP port mapping.
  soapMappingKey(serviceType, DeletePort, externalPort, proto)

proc soapGetExternalIPAddress*(serviceType: string): string =
  ## Ask the gateway for its external IP address over SOAP.
  result = "<?xml version=\"1.0\"?>\r\n" &
    "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " &
    "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">\r\n" &
    "<s:Body>\r\n" &
    "<u:GetExternalIPAddress xmlns:u=\"" & serviceType & "\"/>\r\n" &
    "</s:Body>\r\n" &
    "</s:Envelope>"

# ============================================================
# withTimeoutBool helper
# ============================================================
# Returns true if timed out, false if completed.

proc withTimeoutBool*[T](fut: CpsFuture[T], timeoutMs: int): CpsFuture[bool] =
  ## True if the deadline elapsed first. The operation remains pending.
  let resultFut = newCpsFuture[bool]()
  resultFut.pinFutureRuntime()

  var resolved: Atomic[bool]
  resolved.store(false, moRelaxed)

  let loop = getEventLoop()

  proc makeTimerCb(rf: CpsFuture[bool]): proc() {.closure.} =
    result = proc() =
      var expected = false
      if resolved.compareExchange(expected, true):
        rf.complete(true)  # timed out

  proc makeCompleteCb(rf: CpsFuture[bool], timer: TimerHandle): proc() {.closure.} =
    result = proc() =
      var expected = false
      if resolved.compareExchange(expected, true):
        timer.cancel()
        rf.complete(false)  # completed

  let timerHandle = loop.registerTimer(timeoutMs, makeTimerCb(resultFut))
  fut.addCallback(makeCompleteCb(resultFut, timerHandle))

  result = resultFut

proc withTimeoutBool*(fut: CpsVoidFuture, timeoutMs: int): CpsFuture[bool] =
  ## True if the deadline elapsed first. The operation remains pending.
  let resultFut = newCpsFuture[bool]()
  resultFut.pinFutureRuntime()

  var resolved: Atomic[bool]
  resolved.store(false, moRelaxed)

  let loop = getEventLoop()

  proc makeTimerCb(rf: CpsFuture[bool]): proc() {.closure.} =
    result = proc() =
      var expected = false
      if resolved.compareExchange(expected, true):
        rf.complete(true)

  proc makeCompleteCb(rf: CpsFuture[bool], timer: TimerHandle): proc() {.closure.} =
    result = proc() =
      var expected = false
      if resolved.compareExchange(expected, true):
        timer.cancel()
        rf.complete(false)

  let timerHandle = loop.registerTimer(timeoutMs, makeTimerCb(resultFut))
  fut.addCallback(makeCompleteCb(resultFut, timerHandle))

  result = resultFut

# ============================================================
# NAT-PMP/PCP Async Operations (UDP + onRecv)
# ============================================================

proc requestPort(mgr: NatManager): int {.inline.} =
  if mgr.gatewayPort > 0: mgr.gatewayPort else: NatPmpPort

proc pmpPcpKey(opcode: byte, port: uint16): uint32 =
  (uint32(opcode) shl 16) or uint32(port)

proc retireGatewaySocket(sock: UdpSocket) =
  # These sockets use OS-assigned source ports. Stop callbacks immediately.
  # A missed probe can leave macOS waiting in close(2) for about a second.
  sock.closeOn(getEventLoop(), deferRelease = true)

proc ensureNatSocket(mgr: NatManager) =
  ## Create the shared UDP socket for NAT-PMP/PCP and register the receive handler.
  if mgr.sock != nil:
    return

  mgr.sock = newUdpSocket(AF_INET)
  mgr.pendingPmp = initTable[uint32, CpsFuture[string]]()
  mgr.pendingPcp = initTable[string, CpsFuture[string]]()

  mgr.sock.onRecv(1100, proc(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
    if data.len < 2:
      return

    let src = cast[ptr Sockaddr_in](unsafeAddr srcAddr)
    if addrLen.int < sizeof(Sockaddr_in) or not matchesSrcAddr(srcAddr, mgr.gatewayAddr) or
        nativesockets.ntohs(src.sin_port).int != mgr.requestPort:
      return

    let version = data[0].byte
    # Take the outstanding registration before waking a caller that can
    # immediately issue the same request. The UDP callback lends its data.
    var fut: CpsFuture[string]
    # ANNOUNCE has no MAP nonce. A legacy NAT-PMP gateway can immediately
    # reject version 2 with an eight-byte Unsupported Version reply.
    if data[1].byte == 128 and
       ((version == PcpVersion and data.len >= 24 and data.len mod 4 == 0) or
        (version == NatPmpVersion and data.len >= 8 and getU16BE(data, 2) == 1)) and
        mgr.pendingPcp.pop("", fut):
      fut.complete(data)
      return
    if version == 0:
      # NAT-PMP response: opcode high bit must be set (>= 128)
      let opcode = data[1].byte
      if opcode >= 128 and data.len >= 8:
        var port: uint16 = 0
        if opcode == NatPmpOpExternalAddr + 128:
          port = 0
        elif data.len >= 12:
          port = getU16BE(data, 8)
        let key = pmpPcpKey(opcode - 128, port)
        if mgr.pendingPmp.pop(key, fut):
          fut.complete(data)
    elif version == 2:
      # PCP response: R-bit (bit 7 of byte 1) must be set (RFC 6887 Section 7.2)
      if data[1].byte == PcpOpMap + 128 and data.len >= 60 and data.len mod 4 == 0:
        var nonce: array[12, byte]
        copyMem(addr nonce[0], unsafeAddr data[24], 12)
        let key = nonceToHex(nonce)
        if mgr.pendingPcp.pop(key, fut):
          fut.complete(data)
  )

proc checkRequest(mgr: NatManager, allowShutdown: bool) =
  # Only bounded delete requests can use an existing socket during teardown.
  if mgr.isShuttingDown and
     (not allowShutdown or mgr == nil or mgr.sock == nil or mgr.sock.closed):
    raise newException(NatError, "NAT manager is shutting down")

proc announcePcp(mgr: NatManager): CpsFuture[bool] {.cps.} =
  checkRequest(mgr, false)
  ensureNatSocket(mgr)
  let response = newCpsFuture[string]()
  response.pinFutureRuntime()
  mgr.pendingPcp[""] = response
  defer:
    if mgr.pendingPcp.getOrDefault("") == response: mgr.pendingPcp.del("")
    if not response.finished: response.cancel()
  if not mgr.sock.trySendToAddr(pcpBuildAnnounceRequest(mgr.localIp),
                               mgr.gatewayIp, mgr.requestPort, AF_INET):
    return false
  await waitAllOrSignal([response], 1000, mgr.stopSignal())
  if not response.finished or mgr.isShuttingDown: return false
  let data = response.read()
  if data.len >= 24 and data[0].byte == PcpVersion and data[3].byte == 0: return true
  mgr.probeErrors[npPcp] = "PCP ANNOUNCE declined (" & $data[3].byte & ")"
  return false

proc natPmpRequest(mgr: NatManager, request: sink string, opcode: byte,
                   port: uint16, maxRetries: int = 9,
                   allowShutdown: bool = false): CpsFuture[string] {.cps.} =
  ## Send a NAT-PMP request with exponential retry (250ms -> 64s).
  checkRequest(mgr, allowShutdown)
  ensureNatSocket(mgr)
  let key = pmpPcpKey(opcode, port)
  if key in mgr.pendingPmp:
    raise newException(NatError, "NAT-PMP request already pending")
  let response = newCpsFuture[string]()
  response.pinFutureRuntime()
  mgr.pendingPmp[key] = response
  defer:
    if mgr.pendingPmp.getOrDefault(key) == response: mgr.pendingPmp.del(key)
    if not response.finished: response.cancel()

  var attempt = 0
  while attempt < maxRetries:
    checkRequest(mgr, allowShutdown)
    discard mgr.sock.trySendToAddr(request, mgr.gatewayIp, mgr.requestPort(), AF_INET)
    let timeoutMs = NatPmpBaseTimeoutMs * (1 shl attempt)
    let timedOut = await withTimeoutBool(response, timeoutMs)
    if not timedOut or response.finished: return response.read()
    if mgr.isShuttingDown:
      # A retry timer can expire during the shutdown grace period. Leave
      # the response registered until the grace timer cancels it.
      if not allowShutdown and mgr.pendingAdds.len > 0: return await response
      break
    inc attempt
  raise newException(MappingTimeout, "NAT-PMP request timed out")

proc pcpRequest(mgr: NatManager, request: sink string, nonce: array[12, byte],
                maxRetries: int = 6,
                allowShutdown: bool = false): CpsFuture[string] {.cps.} =
  ## Send a PCP request with exponential retry and jitter.
  checkRequest(mgr, allowShutdown)
  ensureNatSocket(mgr)
  let key = nonceToHex(nonce)
  if key in mgr.pendingPcp:
    raise newException(NatError, "PCP request already pending")
  let response = newCpsFuture[string]()
  response.pinFutureRuntime()
  mgr.pendingPcp[key] = response
  defer:
    if mgr.pendingPcp.getOrDefault(key) == response: mgr.pendingPcp.del(key)
    if not response.finished: response.cancel()

  var attempt = 0
  while attempt < maxRetries:
    checkRequest(mgr, allowShutdown)
    discard mgr.sock.trySendToAddr(request, mgr.gatewayIp, mgr.requestPort(), AF_INET)
    let baseMs = min(PcpBaseTimeoutMs * (1 shl attempt), 1024_000)
    let timeoutMs = if mgr.isShuttingDown: 250 else: jitteredTimeout(baseMs)
    let timedOut = await withTimeoutBool(response, timeoutMs)
    if not timedOut or response.finished: return response.read()
    if mgr.isShuttingDown:
      if not allowShutdown and mgr.pendingAdds.len > 0: return await response
      break
    inc attempt
  raise newException(MappingTimeout, "PCP request timed out")

# ============================================================
# UPnP IGD Operations (SSDP + HTTP + SOAP)
# ============================================================

type
  UpnpSoapError = object of NatError
    code: int
  UpnpTimeoutError = object of NatError
  UpnpEntry = object
    client, port, description, external, protocol, enabled, lease, remote: string
    firewallEnabled, inboundAllowed, uniqueId, working, gateway, subnet: string
  RouterMapping* = object
    ## A read-only UPnP table row. Never adopted as an application lease.
    client*, description*, protocol*, remote*: string
    externalPort*, internalPort*: int
    enabled*: bool
    leaseSeconds*: int64
  RouterMappingList* = object
    ## A bounded snapshot. A nonempty notice means the list is incomplete.
    entries*: seq[RouterMapping]
    notice*: string

proc validateSoapResponse(xml, service, action: string): UpnpEntry =
  # Resolve names in scope, including xmlns declarations on the element
  # itself. A comment, header or nested result is not an action response.
  const soap = "http://schemas.xmlsoap.org/soap/envelope/"
  const control = "urn:schemas-upnp-org:control-1-0"
  template invalid() =
    raise newException(NatError, "Invalid UPnP " & action & " response")

  if xml.len == 0 or '\0' in xml or not validXmlReferences(xml): invalid()
  var parser: XmlParser
  parser.open(syncStreams.newStringStream(xml), "UPnP SOAP")
  defer: parser.close()
  var tags: seq[string]
  var bindings: seq[tuple[depth: int, key, uri: string]]
  var envelope, header, body, response, fault: bool
  var detail, upnpError, hasCode: bool
  var hasClient, hasPort, hasDescription: bool
  var seen: set[0..12]
  var errorCode = ""
  while true:
    parser.next()
    case parser.kind
    of xmlElementStart, xmlElementOpen:
      let tag = parser.elementName
      let name = localTag(tag)
      let depth = tags.len
      if depth >= 32 or name.len == 0: invalid()
      if parser.kind == xmlElementOpen:
        parser.next()
        while parser.kind == xmlAttribute:
          let key = parser.attrKey
          if key == "xmlns" or key.startsWith("xmlns:"):
            if bindings.len >= 64: invalid()
            for i in countdown(bindings.high, 0):
              if bindings[i].depth != depth: break
              if bindings[i].key == key: invalid()
            bindings.add((depth, key, parser.attrValue))
          parser.next()
        if parser.kind != xmlElementClose: invalid()
      let colon = tag.find(':')
      if colon == 0 or colon != tag.rfind(':'): invalid()
      let key = if colon < 0: "xmlns" else: "xmlns:" & tag[0 ..< colon]
      var ns = ""
      for i in countdown(bindings.high, 0):
        if bindings[i].key == key:
          ns = bindings[i].uri
          break
      if depth == 0:
        if envelope or name != "Envelope" or ns != soap: invalid()
        envelope = true
      elif depth == 1:
        if ns != soap or body: invalid()
        if name == "Header" and not header: header = true
        elif name == "Body": body = true
        else: invalid()
      elif depth == 2 and body:
        if response or fault: invalid()
        if name == "Fault" and ns == soap: fault = true
        elif name == action & "Response" and ns == service: response = true
        else: invalid()
      elif fault:
        # A missing entry can confirm a deletion. Only trust one code in
        # the UPnP detail of the SOAP Fault, never arbitrary nested text.
        if name == "detail":
          if depth != 3 or detail or ns notin ["", soap]: invalid()
          detail = true
        elif name == "UPnPError":
          if depth != 4 or localTag(tags[3]) != "detail" or
              upnpError or ns != control: invalid()
          upnpError = true
        elif name == "errorCode":
          if depth != 5 or localTag(tags[4]) != "UPnPError" or
              hasCode or ns != control: invalid()
          hasCode = true
        elif depth >= 6 and localTag(tags[5]) == "errorCode": invalid()
      elif response:
        if action notin ["GetExternalIPAddress", SpecificMapping, GenericMapping,
                         "GetFirewallStatus", "AddPinhole", "CheckPinholeWorking",
                         "GetInfo", "GetDefaultGateway"] or
            name in ["Fault", "UPnPError"]: invalid()
        if action notin [SpecificMapping, GenericMapping]:
          if depth != 3 or ns notin ["", service] or (colon >= 0 and ns == ""): invalid()
          # A response cannot borrow arguments from another action, even if
          # the same service supports both. GetInfo has optional vendor data.
          let index = case action
            of "GetExternalIPAddress": ["NewExternalIPAddress"].find(name)
            of "GetFirewallStatus": ["FirewallEnabled", "InboundPinholeAllowed"].find(name)
            of "AddPinhole": ["UniqueID"].find(name)
            of "CheckPinholeWorking": ["IsWorking"].find(name)
            else: ["NewDefaultGateway", "NewSubnetMask", "NewExternalIPAddress"].find(name)
          if index >= 0:
            if index in seen: invalid()
            seen.incl(index)
          elif action notin ["GetInfo", "GetDefaultGateway"]: invalid()
        else:
          # Only direct, unambiguous output arguments identify the owner.
          if depth != 3 or ns notin ["", service] or (colon >= 0 and ns == ""): invalid()
          case name
          of "NewInternalClient":
            if hasClient: invalid()
            hasClient = true
          of "NewInternalPort":
            if hasPort: invalid()
            hasPort = true
          of "NewPortMappingDescription":
            if hasDescription: invalid()
            hasDescription = true
          else:
            let index = ["NewExternalPort", "NewProtocol", "NewEnabled",
                         "NewLeaseDuration", "NewRemoteHost"].find(name)
            if index >= 0:
              if index in seen: invalid()
              seen.incl(index)
            elif name == "NewExternalIPAddress": invalid()
      tags.add(tag)
    of xmlElementEnd:
      if tags.len == 0 or tags.pop() != parser.elementName: invalid()
      while bindings.len > 0 and bindings[^1].depth >= tags.len:
        discard bindings.pop()
    of xmlEof:
      if tags.len > 0 or not (response or fault): invalid()
      break
    of xmlCharData, xmlCData:
      if (tags.len <= 2 or (response and tags.len == 3)) and
          parser.charData.strip.len > 0:
        invalid()
      if fault and tags.len == 6 and localTag(tags[^1]) == "errorCode":
        errorCode.add(parser.charData)
      if response and tags.len == 4:
        case localTag(tags[^1])
        of "NewInternalClient": result.client.add(parser.charData)
        of "NewInternalPort": result.port.add(parser.charData)
        of "NewPortMappingDescription": result.description.add(parser.charData)
        of "NewExternalPort": result.external.add(parser.charData)
        of "NewProtocol": result.protocol.add(parser.charData)
        of "NewEnabled": result.enabled.add(parser.charData)
        of "NewLeaseDuration": result.lease.add(parser.charData)
        of "NewRemoteHost": result.remote.add(parser.charData)
        of "FirewallEnabled": result.firewallEnabled.add(parser.charData)
        of "InboundPinholeAllowed": result.inboundAllowed.add(parser.charData)
        of "UniqueID": result.uniqueId.add(parser.charData)
        of "IsWorking": result.working.add(parser.charData)
        of "NewDefaultGateway": result.gateway.add(parser.charData)
        of "NewSubnetMask": result.subnet.add(parser.charData)
        of "NewExternalIPAddress": result.external.add(parser.charData)
        else: discard
    of xmlWhitespace, xmlComment: discard
    else: invalid()

  if fault:
    let code = errorCode.strip
    let err = newException(UpnpSoapError, "UPnP " & action & " SOAP fault")
    if code.len == 3 and code.allCharsInSet(Digits):
      err.code = parseInt(code)
      err.msg.add(" " & code)
    raise err

proc httpSize(value: string, base, limit: int): int =
  # Strict unsigned decimal or hexadecimal without integer overflow.
  if value.len == 0: raise newException(NatError, "Missing HTTP length")
  for c in value:
    let digit = case c
      of '0'..'9': ord(c) - ord('0')
      of 'a'..'f': ord(c) - ord('a') + 10
      of 'A'..'F': ord(c) - ord('A') + 10
      else: -1
    if digit < 0 or digit >= base:
      raise newException(NatError, "Invalid HTTP length")
    if result > limit div base or result * base + digit > limit:
      raise newException(NatError, "UPnP HTTP body too large")
    result = result * base + digit

proc checkHttpLine(reader: BufferedReader, line: string, remaining: var int) =
  # readLine also returns partial lines at EOF and at its limit.
  remaining -= line.len + 2
  if remaining < 0 or reader.atEof or line.find({'\0'..'\8', '\10'..'\31', '\127'}) >= 0:
    raise newException(NatError, "Incomplete or excessive HTTP framing")

proc readHttpBody(reader: BufferedReader, maxSize: int = 65536,
                  action: string = "", service: string = ""): CpsFuture[string] {.cps.} =
  # Bound framing separately from decoded content.
  var remaining = 16384
  var code = ""
  var length = -1
  var chunked = false
  while true:
    let line = await reader.readLine("\r\n", remaining)
    reader.checkHttpLine(line, remaining)
    if code.len == 0:
      if line.len < 12 or line[0 .. 8] notin ["HTTP/1.0 ", "HTTP/1.1 "] or
          not line[9 .. 11].allCharsInSet(Digits) or
          (line.len > 12 and line[12] != ' '):
        raise newException(NatError, "Invalid UPnP HTTP status")
      code = line[9 .. 11]
      # SOAP 1.1 faults commonly carry HTTP 500 and a useful UPnP code.
      if code != "200" and not (code == "500" and action.len > 0) and
          (code[0] != '1' or code == "101"):
        raise newException(NatError, "UPnP HTTP status " & code)
      continue
    if line.len == 0:
      if code[0] != '1': break
      # An informational reply (e.g. 100 Continue) has no body. Keep
      # charging its headers to the same budget as the final response.
      if length >= 0 or chunked: raise newException(NatError, "Invalid interim HTTP framing")
      code = ""
      continue
    let sep = line.find(':')
    if sep < 1 or line[0 ..< sep].find({' ', '\t'}) >= 0:
      raise newException(NatError, "Invalid UPnP HTTP header")
    let value = line[sep + 1 .. ^1].strip(chars = {' ', '\t'})
    case line[0 ..< sep].toLowerAscii()
    of "content-length":
      if length >= 0 or chunked: raise newException(NatError, "Conflicting HTTP lengths")
      length = httpSize(value, 10, maxSize)
    of "transfer-encoding":
      if chunked or length >= 0 or value.toLowerAscii() != "chunked":
        raise newException(NatError, "Unsupported HTTP transfer encoding")
      chunked = true
    else: discard

  var body = ""
  if length >= 0:
    body = await reader.readExact(length)
  elif chunked:
    while true:
      let sizeLine = await reader.readLine("\r\n", remaining)
      reader.checkHttpLine(sizeLine, remaining)
      let size = httpSize(sizeLine.split(';', 1)[0].strip(leading = false), 16, maxSize - body.len)
      if size == 0: break
      let chunk = await reader.readExact(size)
      body.add(chunk)
      let separator = await reader.readExact(2)
      remaining -= 2
      if separator != "\r\n": raise newException(NatError, "Invalid HTTP chunk delimiter")
    while true:
      let trailer = await reader.readLine("\r\n", remaining)
      reader.checkHttpLine(trailer, remaining)
      if trailer.len == 0: break
      if trailer.find(':') < 1: raise newException(NatError, "Invalid HTTP trailer")
  else:
    # Read one byte past the limit so a truncated reply can never succeed.
    while true:
      let data = await reader.read(maxSize - body.len + 1)
      if data.len == 0: break
      if data.len > maxSize - body.len:
        raise newException(NatError, "UPnP HTTP body too large")
      body.add(data)

  if action.len > 0: discard validateSoapResponse(body, service, action)
  if code != "200": raise newException(NatError, "UPnP HTTP status " & code)
  return move(body)

proc exchangeHttp(connection: CpsFuture[TcpStream], request: sink string,
                  action, service: string): CpsFuture[string] {.cps.} =
  let stream = await connection
  await stream.writeStreamOwned(move(request))
  return await readHttpBody(newBufferedReader(stream.AsyncStream), action = action, service = service)

proc closeHttp(connection: CpsFuture[TcpStream]) =
  # A connect that already claimed a successful handoff can still be
  # publishing its stream when cancellation returns.
  if not connection.finished: connection.cancel()
  if not connection.finished:
    connection.addCallback(proc() = closeHttp(connection))
  elif not connection.hasError:
    connection.read().close()

when defined(macosx) and not defined(ios):
  var v6BoundInterface {.importc: "IPV6_BOUND_IF", header: "<netinet/in.h>".}: cint
  var v6MulticastInterface {.importc: "IPV6_MULTICAST_IF", header: "<netinet/in.h>".}: cint

proc bindGateway6(fd: SocketHandle, interfaceIndex: cuint, localAddress = "") =
  when defined(macosx) and not defined(ios):
    var idx = interfaceIndex
    if idx != 0 and setsockopt(fd, cint(toInt(IPPROTO_IPV6)), v6BoundInterface,
                               addr idx, sizeof(idx).SockLen) != 0:
      raise newException(NatError, "Could not select the IPv6 gateway interface")
  if localAddress.len > 0:
    # IGD2 can require InternalClient to be the control point's own address.
    # Keep every change on the listener's selected IPv6 address.
    var source: Sockaddr_storage
    let length = fillSockaddrIp(localAddress, 0, AF_INET6, source)
    if nativesockets.bindAddr(fd, cast[ptr SockAddr](addr source), length) != 0:
      raise newException(NatError, "The IPv6 listener address is no longer available")

proc connectGateway(mgr: NatManager, host: string, port: int, localV6: string): CpsFuture[TcpStream] =
  if ':' notin host: return tcpConnectIp(host, port, AF_INET, deferRelease = true)
  let idx = mgr.gateway6Interface
  tcpConnectIp(host, port, AF_INET6, deferRelease = true,
    configureSocket = proc(fd: SocketHandle) = fd.bindGateway6(idx, localV6))

proc httpRequest(mgr: NatManager, host: string, port: int, path: string,
                 request: sink string, action: string, timeoutMs: int,
                 service = "", localV6 = ""): CpsFuture[string] {.cps.} =
  let teardown = action in [DeletePort, SpecificMapping, "DeletePinhole"] and mgr.isShuttingDown
  if mgr == nil or (mgr.isShuttingDown and not teardown):
    raise newException(NatError, "NAT manager is shutting down")
  if host.len == 0 or port notin 1..65535 or not path.startsWith("/") or
      host.find({'\0'..' ', '\127'}) >= 0 or path.find({'\0'..' ', '\127'}) >= 0:
    raise newException(NatError, "Invalid UPnP HTTP destination")
  if timeoutMs <= 0: raise newException(UpnpTimeoutError, "UPnP HTTP request timed out")
  let signal = if teardown: mgr.gracefulStop else: mgr.stopSignal()
  let deadline = if teardown and signal == nil: min(ExitDeleteMs, timeoutMs) else: timeoutMs
  let started = getMonoTime()
  let connection = mgr.connectGateway(host, port, localV6)
  defer: closeHttp(connection)
  # One deadline covers connect, write, headers and the entire response.
  let response = exchangeHttp(connection, move(request), action,
    if service.len > 0: service else: mgr.upnpServiceType)
  var wait = waitAllOrSignal([response], deadline, signal)
  defer:
    if not wait.finished: wait.cancel()
    if not response.finished: response.cancel()
  await wait
  if signal != nil and signal.finished:
    if not teardown:
      raise newException(NatError, "NAT manager is shutting down")
    # A quit interrupted live cleanup. Give the outstanding delete its
    # usual exit window without extending the original deadline.
    let remaining = deadline - int((getMonoTime() - started).inMilliseconds)
    if action in [DeletePort, "DeletePinhole"] and not response.finished and remaining > 0:
      wait = waitAllOrTimeout([response], min(remaining, ExitDeleteMs))
      await wait
  if not response.finished: raise newException(UpnpTimeoutError, "UPnP HTTP request timed out")
  if response.hasError and not (response.getError() of NatError):
    raise newException(NatError, "UPnP HTTP request failed: " & response.getError().msg)
  return response.read()

proc httpHost(host: string, port: int): string =
  (if ':' in host: "[" & host & "]" else: host) & ":" & $port

proc httpGet(mgr: NatManager, host: string, port: int, path: string,
             timeoutMs: int = 5000): CpsFuture[string] =
  let request = "GET " & path & " HTTP/1.1\r\n" &
    "Host: " & httpHost(host, port) & "\r\n" &
    "Connection: close\r\n\r\n"
  httpRequest(mgr, host, port, path, request, "", timeoutMs)

proc soapBudget(mgr: NatManager): int =
  if mgr.upnpTimeoutMs > 0: min(mgr.upnpTimeoutMs, SoapTimeoutMs) else: SoapTimeoutMs

proc servicePost(mgr: NatManager, endpoint: GatewayService, action, body: string,
                 budgetMs = SoapTimeoutMs, localV6 = ""): CpsFuture[string] =
  let request = "POST " & endpoint.path & " HTTP/1.1\r\n" &
    "Host: " & httpHost(endpoint.host, endpoint.port) & "\r\n" &
    "Content-Type: text/xml; charset=\"utf-8\"\r\n" &
    "Content-Length: " & $body.len & "\r\n" &
    "SOAPAction: \"" & endpoint.serviceType & "#" & action & "\"\r\n" &
    "Connection: close\r\n\r\n" & body
  httpRequest(mgr, endpoint.host, endpoint.port, endpoint.path, request,
              action, min(budgetMs, mgr.soapBudget()), endpoint.serviceType, localV6)

proc httpPost(mgr: NatManager, action, body: string, budgetMs = SoapTimeoutMs): CpsFuture[string] =
  mgr.servicePost(GatewayService(host: mgr.upnpHost, port: mgr.upnpPort,
    path: mgr.upnpControlUrl, serviceType: mgr.upnpServiceType), action, body, budgetMs)

proc actionBody(service, action, fields: string): string =
  # Callers supply fixed service/action names and validated numeric data.
  "<?xml version=\"1.0\"?>\r\n<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"" &
    " s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:" &
    action & " xmlns:u=\"" & service & "\">" & fields & "</u:" & action &
    "></s:Body></s:Envelope>"

const
  IgdMulticast = "239.255.255.250"
  IgdTargets = ["urn:schemas-upnp-org:device:InternetGatewayDevice:1",
                "urn:schemas-upnp-org:service:WANIPConnection:1",
                "urn:schemas-upnp-org:service:WANPPPConnection:1"]

proc sameGateway(host, source: string): bool =
  if host == source: return true
  if ':' notin source or ':' notin host or host.find({'%', '\0'}) >= 0: return false
  try:
    return parseIpAddress(host) == parseIpAddress(source)
  except ValueError:
    return false

proc igdUrl(url: Uri, source: string): tuple[host: string, port: int, path: string] =
  # Follow only an HTTP description/control endpoint on the gateway that
  # answered. In particular, never resolve an unrelated advertised host.
  if url.scheme.toLowerAscii() != "http" or not sameGateway(url.hostname, source) or
      url.username.len != 0 or url.password.len != 0 or url.anchor.len != 0:
    raise newException(NatError, "UPnP endpoint does not match the responding gateway")
  result.host = source
  result.port = if url.port.len == 0: 80 else: parseInt(url.port)
  if result.port notin 1..65535: raise newException(NatError, "Invalid UPnP port")
  result.path = if url.path.len == 0: "/" else: url.path
  if url.query.len > 0: result.path.add("?" & url.query)
  if not result.path.startsWith("/") or result.path.find({'\0'..' ', '\127'}) >= 0:
    raise newException(NatError, "Invalid UPnP request path")

proc serviceLocation(base: Uri, source, relative, kind: string): GatewayService =
  if relative.len == 0: return
  var endpoint = igdUrl(combine(base, parseUri(relative)), source)
  GatewayService(host: move(endpoint.host), port: endpoint.port, path: move(endpoint.path),
                 serviceType: kind)

proc loadIgd(mgr: NatManager, location, source: string, timeoutMs: int,
             purpose = dsWan): CpsVoidFuture {.cps.} =
  let description = parseUri(location)
  let endpoint = igdUrl(description, source)
  let fetch = httpGet(mgr, endpoint.host, endpoint.port, endpoint.path, timeoutMs)
  defer:
    if not fetch.finished: fetch.cancel()
  let body: string = await fetch
  let urlBase = parseSoapResponse(body, "URLBase")
  let base = if urlBase.len > 0: combine(description, parseUri(urlBase)) else: description
  var wan, firewall, info, scpd: GatewayService
  for kind, control, document in gatewayServices(body):
    # Optional services must never replace a working IPv4 control endpoint.
    # The descriptor, control and service definition stay on the same host.
    try:
      if kind == FirewallService:
        firewall = serviceLocation(base, source, control, kind)
      elif kind in WanServices and wan.host.len == 0:
        wan = serviceLocation(base, source, control, kind)
        if info.host.len == 0 and document.len > 0:
          info = wan
          scpd = serviceLocation(base, source, document, kind)
      elif kind == WanConfigService and document.len > 0:
        let candidate = serviceLocation(base, source, control, kind)
        let serviceDoc = serviceLocation(base, source, document, kind)
        info = candidate
        scpd = serviceDoc
    except ValueError, NatError:
      discard
  checkRequest(mgr, false)
  let hasFirewall = firewall.host.len > 0
  if hasFirewall and mgr.depth == 0 and mgr.pinholes.len == 0 and
      mgr.pinholeKeys.len == 0:
    mgr.firewall = move(firewall)
  if purpose == dsFirewall:
    if not hasFirewall:
      raise newException(NatError, "IPv6 firewall control was not advertised")
  elif purpose == dsWanInfo:
    if info.host.len == 0 or scpd.host.len == 0:
      raise newException(NatError, "WAN gateway information was not advertised")
    mgr.wanInfo = move(info)
    mgr.wanScpd = move(scpd)
  else:
    if wan.host.len == 0:
      raise newException(NatError, "UPnP device did not advertise a WAN connection")
    mgr.upnpHost = move(wan.host)
    mgr.upnpPort = wan.port
    mgr.upnpServiceType = move(wan.serviceType)
    mgr.upnpControlUrl = move(wan.path)
    mgr.wanInfo = move(info)
    mgr.wanScpd = move(scpd)
  if mgr.gatewayIp.len == 0 and ':' notin source:
    mgr.gatewayIp = source
    mgr.gatewayAddr = parseGatewayAddr(source)

when defined(posix):
  var multicastInterface {.importc: "IP_MULTICAST_IF", header: "<netinet/in.h>".}: cint

proc searchIgd(mgr: NatManager, sock: UdpSocket, purpose = dsWan) =
  let localOnly = mgr.ssdpPort > 0 or mgr.gatewayIp.startsWith("127.") or
                  mgr.depth > 0 or purpose == dsWanInfo
  let target = if localOnly: mgr.gatewayIp else: IgdMulticast
  let port = if mgr.ssdpPort > 0: mgr.ssdpPort else: 1900
  if mgr.localIp.len > 0 and mgr.depth == 0:
    sock.bindAddr(mgr.localIp, 0)
  var sent = false
  # UPnP 1.1 also supports a directed search. Some access points suppress
  # multicast. Only ask the OS-selected (or explicitly configured) router.
  if not localOnly and mgr.gatewayIp.len != 0:
    let directed = "M-SEARCH * HTTP/1.1\r\nHOST: " & mgr.gatewayIp &
      ":1900\r\nMAN: \"ssdp:discover\"\r\nST: " &
      (if purpose == dsFirewall: FirewallService else: IgdTargets[0]) & "\r\n\r\n"
    try:
      sent = sock.trySendToAddr(directed, mgr.gatewayIp, port, AF_INET)
    except CatchableError:
      discard
  when defined(posix):
    if not localOnly and mgr.localIp.len > 0 and mgr.depth == 0:
      var local = parseGatewayAddr(mgr.localIp)
      if setsockopt(sock.fd, toInt(IPPROTO_IP), multicastInterface,
                    addr local.sin_addr, sizeof(InAddr).SockLen) != 0:
        if sent: return
        raise newException(NatError, "Could not select the gateway's multicast interface")
  let targets = case purpose
    of dsFirewall: @[FirewallService, "urn:schemas-upnp-org:device:InternetGatewayDevice:2"]
    of dsWanInfo: @[WanConfigService, IgdTargets[0]]
    of dsWan: @IgdTargets
  for st in targets:
    let msg = "M-SEARCH * HTTP/1.1\r\nHOST: " & target & ":" & $port &
      "\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: " & st & "\r\n\r\n"
    try:
      if sock.trySendToAddr(msg, target, port, AF_INET): sent = true
    except CatchableError:
      if sent: return
      raise
  if not sent: raise newException(NatError, "Could not send UPnP discovery")

proc searchFirewall6(mgr: NatManager, sock: UdpSocket) =
  # Never take an interface index from an SSDP packet or URL. Scope the
  # search and all subsequent HTTP traffic to the OS-provided route.
  let gateway = mgr.gateway6
  if gateway.len == 0 or mgr.depth != 0: raise newException(NatError, "No IPv6 gateway")
  sock.fd.bindGateway6(mgr.gateway6Interface)
  let port = if mgr.ssdpPort > 0: mgr.ssdpPort else: 1900
  let directed = "M-SEARCH * HTTP/1.1\r\nHOST: " & httpHost(gateway, port) &
    "\r\nMAN: \"ssdp:discover\"\r\nST: " & FirewallService & "\r\n\r\n"
  var sent = false
  try:
    sent = sock.trySendToAddr(directed, gateway, port, AF_INET6)
  except CatchableError: discard
  when defined(macosx) and not defined(ios):
    if mgr.gateway6Interface != 0 and mgr.ssdpPort == 0:
      var idx = mgr.gateway6Interface
      if setsockopt(sock.fd, toInt(IPPROTO_IPV6), v6MulticastInterface, addr idx, sizeof(idx).SockLen) == 0:
        let query = "M-SEARCH * HTTP/1.1\r\nHOST: [FF02::C]:1900\r\n" &
          "MAN: \"ssdp:discover\"\r\nMX: 1\r\nST: " & FirewallService & "\r\n\r\n"
        try:
          if sock.trySendToAddr(query, "ff02::c", 1900, AF_INET6): sent = true
        except CatchableError: discard
  if not sent: raise newException(NatError, "Could not send IPv6 firewall discovery")

proc ssdpDiscover(mgr: NatManager, timeoutMs: int = 3500,
                  purpose = dsWan, useV6 = false): CpsVoidFuture {.cps.} =
  ## Wait for a usable IGD. Ignore unrelated or malformed advertisements.
  checkRequest(mgr, false)
  let sock = newUdpSocket(if useV6: Domain.AF_INET6 else: Domain.AF_INET)
  defer: sock.retireGatewaySocket()
  if useV6: searchFirewall6(mgr, sock)
  else: searchIgd(mgr, sock, purpose)
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var descriptorDeadline = deadline
  var usedGrace = false
  var draining = false
  var problem = if useV6: "No IPv6 firewall service responded" else: "No UPnP gateway responded"
  var attempts = 0
  while attempts < 32 and not mgr.isShuttingDown:
    # recvFrom first checks the kernel queue without blocking. A busy
    # reactor can fire our timer before dispatching an already readable
    # socket. Drain that queue once, without starting another timed wait.
    let response: CpsFuture[Datagram] = sock.recvFrom(4096)
    if not response.finished:
      let now = getMonoTime()
      if draining or now >= deadline:
        response.cancel()
        break
      block receive:
        let remaining = max(1, (deadline - now).inMilliseconds.int)
        let wait = waitAllOrSignal([response], remaining, mgr.stopSignal())
        defer:
          if not wait.finished: wait.cancel()
          if not response.finished: response.cancel()
        await wait
        draining = not response.finished
      if draining: continue
    if mgr.isShuttingDown: break
    if response.hasError:
      raise newException(NatError, "UPnP discovery receive failed: " & response.getError().msg)
    inc attempts
    let dg = response.read()
    if attempts == 1: problem = "No matching UPnP gateway advertisement received"
    if useV6:
      if not sameGateway(dg.address, mgr.gateway6): continue
    elif mgr.gatewayIp.len != 0:
      if dg.address != mgr.gatewayIp: continue
    elif not isPrivateIp(dg.address): continue
    if not (dg.data.startsWith("HTTP/1.1 200 ") or dg.data.startsWith("HTTP/1.0 200 ")): continue
    let info = parseSsdpResponse(dg.data)
    if info.location.len == 0: continue
    # Leave a late response time for one descriptor fetch. Share the
    # extension across all candidates and never extend the UDP wait.
    let now = getMonoTime()
    let grace = initDuration(milliseconds = min(1000, timeoutMs))
    if not usedGrace and descriptorDeadline - now < grace:
      descriptorDeadline = now + grace
      usedGrace = true
    let budget = (descriptorDeadline - now).inMilliseconds.int
    if budget <= 0: break
    try:
      let description = loadIgd(mgr, info.location, dg.address, budget, purpose)
      defer:
        if not description.finished: description.cancel()
      await description
      return
    except CatchableError as err:
      problem = err.msg
  raise newException(NatError, problem)

proc upnpSoapRequest(mgr: NatManager, soapAction: string,
                     soapBody: string, budgetMs = SoapTimeoutMs): CpsFuture[string] =
  ## Only a matching SOAP action response confirms success.
  if mgr == nil or mgr.upnpServiceType.len == 0 or
      mgr.upnpServiceType.find({'\0'..' ', '"', '\127'}) >= 0 or
      soapAction notin ["AddPortMapping", DeletePort, SpecificMapping, GenericMapping, "GetExternalIPAddress"]:
    return failedFuture[string](newException(NatError, "Invalid UPnP SOAP request"))
  httpPost(mgr, soapAction, soapBody, budgetMs)

proc mappingRow(entry: UpnpEntry): RouterMapping =
  template invalid() = raise newException(NatError, "Invalid UPnP mapping entry")
  proc number(raw: string, maximum: int64): int64 =
    let value = raw.strip()
    if value.len notin 1..10 or not value.allCharsInSet(Digits): invalid()
    result = parseBiggestInt(value)
    if result > maximum: invalid()
  result.client = entry.client.strip()
  result.remote = entry.remote.strip()
  result.description = entry.description.splitWhitespace.join(" ")
  result.protocol = entry.protocol.strip().toUpperAscii()
  if result.client.len notin 1..255 or result.remote.len > 255 or
      result.description.len > 512 or result.protocol notin ["UDP", "TCP"] or
      result.client.find({'\0'..' ', '\127'}) >= 0 or
      result.remote.find({'\0'..' ', '\127'}) >= 0: invalid()
  result.externalPort = int(number(entry.external, 65535))
  result.internalPort = int(number(entry.port, 65535))
  if result.internalPort == 0: invalid()
  result.leaseSeconds = if entry.lease.len == 0: -1'i64 else: number(entry.lease, 4294967295'i64)
  case entry.enabled.strip().toLowerAscii()
  of "1", "true", "yes": result.enabled = true
  of "0", "false", "no": result.enabled = false
  else: invalid()

proc listRouterMappings*(mgr: NatManager): CpsFuture[RouterMappingList] {.cps.} =
  ## Read the gateway's UPnP table after discovery on a dedicated diagnostic
  ## manager. A PCP or NAT-PMP response can precede UPnP discovery.
  var snapshot: RouterMappingList
  if mgr == nil or mgr.protocol == npNone or mgr.mappings.len != 0 or mgr.isShuttingDown:
    raise newException(NatError, "A fresh router check is required")
  try:
    if mgr.upnpControlUrl.len == 0:
      let search = ssdpDiscover(mgr, 1800)
      defer:
        if not search.finished: search.cancel()
      await search
    let deadline = getMonoTime() + initDuration(seconds = 6)
    while snapshot.entries.len < 128:
      let remaining = (deadline - getMonoTime()).inMilliseconds.int
      if remaining <= 0:
        snapshot.notice = "The router took too long to return the full list."
        return move(snapshot)
      let body = "<?xml version=\"1.0\"?>\r\n" &
        "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " &
        "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>" &
        "<u:" & GenericMapping & " xmlns:u=\"" & mgr.upnpServiceType & "\">" &
        "<NewPortMappingIndex>" & $snapshot.entries.len & "</NewPortMappingIndex>" &
        "</u:" & GenericMapping & "></s:Body></s:Envelope>"
      let request = upnpSoapRequest(mgr, GenericMapping, body, remaining)
      defer:
        if not request.finished: request.cancel()
      let xml = await request
      snapshot.entries.add(mappingRow(validateSoapResponse(xml, mgr.upnpServiceType, GenericMapping)))
    snapshot.notice = "Showing the first 128 entries."
  except UpnpSoapError as fault:
    # SpecifiedArrayIndexInvalid marks the end, including an empty table.
    if fault.code != 713: snapshot.notice = fault.msg
  except CatchableError as err:
    snapshot.notice = err.msg
  return move(snapshot)

# ============================================================
# NatManager - Unified API
# ============================================================

proc selectRoute(mgr: NatManager) =
  if mgr.autoGateway: mgr.gatewayIp = getDefaultGateway()
  mgr.gatewayAddr = parseGatewayAddr(mgr.gatewayIp)
  if mgr.gatewayIp.len > 0:
    mgr.localIp = localIpFor(mgr.gatewayIp)
  else:
    mgr.localIp = getLocalIp()

const NatPreference* = [npPcp, npNatPmp, npUpnpIgd]

proc newNatManager*(gatewayIp: string = "", maxDepth: int = 0,
                    outerGatewayIp: string = "",
                    onlyProtocol = npNone): NatManager =
  ## By default use the active IPv4 gateway. onlyProtocol pins discovery
  ## and mapping to one protocol for diagnostics or a fixed configuration.
  ## An explicit upstream address overrides advertised WAN route information.
  result = NatManager(gatewayIp: gatewayIp, autoGateway: gatewayIp.len == 0,
                      depth: maxDepth, outerGatewayIp: outerGatewayIp,
                      onlyProtocol: onlyProtocol)
  result.selectRoute()

proc noteWan(mgr: NatManager, ip: sink string) =
  var value: InAddr
  if ip.len notin 7..15 or '\0' in ip or ip == "0.0.0.0" or
      inet_pton(AF_INET.cint, ip.cstring, addr value) != 1: return
  if mgr.innerWanIp.len > 0 and mgr.innerWanIp != ip:
    # A fallback protocol may describe another WAN. Do not silently
    # switch the endpoint belonging to a confirmed primary lease.
    if mgr.mappings.len > 0: return
  if mgr.outerMgr == nil: mgr.externalIp = ip
  if isPrivateIp(ip): mgr.doubleNat = true
  mgr.innerWanIp = move(ip)

proc probeGateway(mgr: NatManager, via: NatProtocol, timeoutMs: int): CpsFuture[bool] {.cps.} =
  checkRequest(mgr, false)
  mgr.probeErrors[via] = ""
  try:
    case via
    of npPcp:
      let probe = announcePcp(mgr)
      defer:
        if not probe.finished: probe.cancel()
      let accepted = await probe
      if not accepted:
        if mgr.probeErrors[via].len == 0: mgr.probeErrors[via] = "No PCP ANNOUNCE reply"
        return false
    of npNatPmp:
      let getAddress = natPmpRequest(mgr, natPmpBuildExternalAddrRequest(),
                                     NatPmpOpExternalAddr, 0, 2)
      defer:
        if not getAddress.finished: getAddress.cancel()
      let data = await getAddress
      let reply = natPmpParseResponse(data)
      if reply.version != NatPmpVersion or reply.opcode != NatPmpOpExternalAddr + 128 or
          reply.resultCode != 0 or reply.externalIp in ["", "0.0.0.0"]:
        mgr.probeErrors[via] = "NAT-PMP address request failed (" & $reply.resultCode & ")"
        return false
      mgr.checkPmpEpoch(reply.epoch)
      mgr.noteWan(reply.externalIp)
    of npUpnpIgd:
      if mgr.upnpControlUrl.len == 0:
        let search = ssdpDiscover(mgr, timeoutMs)
        defer:
          if not search.finished: search.cancel()
        await search
      if mgr.isShuttingDown: return false
      try:
        let soapBody = soapGetExternalIPAddress(mgr.upnpServiceType)
        let getExternal = upnpSoapRequest(mgr, "GetExternalIPAddress", soapBody, timeoutMs)
        defer:
          if not getExternal.finished: getExternal.cancel()
        let xml = await getExternal
        mgr.noteWan(validateSoapResponse(xml, mgr.upnpServiceType, "GetExternalIPAddress").external.strip)
      except CatchableError:
        # External address reporting is optional for an IGD lease.
        discard
    of npNone: return false
    if mgr.isShuttingDown: return false
    mgr.available.incl(via)
    return true
  except CatchableError as err:
    mgr.probeErrors[via] = err.msg
    return false

proc probeProtocol*(mgr: NatManager, via: NatProtocol, timeoutMs = 3500): CpsFuture[bool] =
  ## A diagnostic probe never sends MAP, AddPortMapping or a deletion.
  ## Share concurrent queries. The caller owns a fresh manager for a new check.
  if mgr.isShuttingDown or via == npNone or mgr.localIp.len == 0 or
      (via != npUpnpIgd and mgr.gatewayIp.len == 0) or
      (mgr.onlyProtocol != npNone and mgr.onlyProtocol != via):
    return completedFuture(false)
  if mgr.probes[via] != nil and not mgr.probes[via].finished: return mgr.probes[via]
  if via in mgr.tried: return completedFuture(via in mgr.available)
  mgr.tried.incl(via)
  let probe = mgr.probeGateway(via, timeoutMs)
  mgr.probes[via] = probe
  probe.addCallback(proc() =
    if mgr.probes[via] == probe: mgr.probes[via] = nil)
  probe

proc discoverInner(mgr: NatManager): CpsVoidFuture {.cps.} =
  if mgr.localIp.len == 0:
    mgr.discoveryError = "No local IPv4 route to the gateway"
    return
  var i = 0
  while i < NatPreference.len and not mgr.isShuttingDown:
    let via = NatPreference[i]
    inc i
    if mgr.onlyProtocol != npNone and mgr.onlyProtocol != via: continue
    let probe = mgr.probeProtocol(via)
    defer:
      if not probe.finished: probe.cancel()
    let ok = await probe
    if mgr.isShuttingDown: return
    if ok:
      mgr.protocol = via
      mgr.discoveryError = ""
      if via == npUpnpIgd and mgr.sock != nil and
          mgr.pendingPmp.len == 0 and mgr.pendingPcp.len == 0:
        mgr.sock.retireGatewaySocket()
        mgr.sock = nil
      return
    mgr.discoveryError = mgr.probeErrors[via]
  if mgr.discoveryError.len == 0: mgr.discoveryError = "No compatible port mapping service responded"

include "./private/nat_upstream.nim.inc"

proc discover*(mgr: NatManager): CpsVoidFuture {.cps.} =
  ## Detect PCP, NAT-PMP, then UPnP IGD. On failure protocol is npNone and
  ## discoveryError explains the last failure. Concurrent callers share a probe.
  if mgr.isShuttingDown: return
  if mgr.discoveryDone != nil:
    await mgr.discoveryDone
    return
  if mgr.protocol != npNone: return
  let done = newCpsVoidFuture()
  mgr.discoveryDone = done
  defer:
    mgr.discoveryDone = nil
    done.complete()
  # Discovery can start before Wi-Fi has a route. Re-select both the
  # gateway and the source interface on retry, preserving an explicit IP.
  if mgr.discoveryError.len > 0 and mgr.mappings.len == 0:
    mgr.selectRoute()
  mgr.discoveryError = ""
  mgr.tried = mgr.available
  let inner = discoverInner(mgr)
  defer:
    if not inner.finished: inner.cancel()
    if mgr.protocol == npNone and mgr.sock != nil:
      mgr.sock.retireGatewaySocket()
      mgr.sock = nil
  await inner
  let outer = discoverOuter(mgr)
  defer:
    if not outer.finished: outer.cancel()
  await outer

proc requestMappingVia(mgr: NatManager, via: NatProtocol, proto: MappingProto, internalPort: uint16,
                    externalPort: uint16, lifetime: uint32): CpsFuture[NatMapping] {.cps.} =
  ## Add a single-layer port mapping on this manager's gateway.
  checkRequest(mgr, false)
  if internalPort == 0 or (lifetime == 0 and via != npUpnpIgd):
    raise newException(NatError, "A mapping needs a listening port and a positive lease duration")
  let requestedExtPort: uint16 = if externalPort == 0: internalPort else: externalPort

  case via
  of npNatPmp:
    let opcode: byte = if proto == mpUdp: NatPmpOpMapUdp else: NatPmpOpMapTcp
    let request: string = natPmpBuildMappingRequest(proto, internalPort, requestedExtPort, lifetime)
    let data: string = await natPmpRequest(mgr, request, opcode, internalPort, 4)
    let pmpAddResp = validatePmpGrant(mgr, data, proto, internalPort)
    let mapping = NatMapping(
      proto: proto,
      internalPort: internalPort,
      externalPort: pmpAddResp.externalPort,
      lifetime: pmpAddResp.lifetime,
      createdAt: epochTime(),
      natProto: npNatPmp,
    )
    mgr.mappings.add(mapping)
    return mapping

  of npPcp:
    let nonce = generateNonce()
    let request: string = pcpBuildMapRequest(mgr.localIp, proto, internalPort,
                                              requestedExtPort, lifetime, nonce)
    var data: string
    try:
      data = await pcpRequest(mgr, request, nonce, 2)
    except MappingTimeout as timeout:
      # Only PCP's random nonce identifies the exact grant if MAP was
      # processed but its response was lost. Never delete by port alone.
      if mgr.isShuttingDown: raise timeout
      let remove = pcpBuildMapRequest(mgr.localIp, proto, internalPort, 0, 0, nonce)
      let response = await pcpRequest(mgr, remove, nonce, 1)
      let ack = pcpParseResponse(response)
      if ack.resultCode == 0 and ack.lifetime == 0 and ack.nonce == nonce and
          ack.internalPort == internalPort and ack.protocol == request[36].byte:
        raise newException(MappingRefused, "Timed-out PCP lease was withdrawn")
      raise newException(MappingTimeout, "Could not confirm withdrawal of the PCP lease")
    let pcpAddResp = validatePcpGrant(mgr, data, proto, internalPort, nonce)
    let mapping = NatMapping(
      proto: proto,
      internalPort: internalPort,
      externalPort: pcpAddResp.externalPort,
      lifetime: pcpAddResp.lifetime,
      createdAt: epochTime(),
      natProto: npPcp,
      pcpNonce: nonce,
    )
    mgr.mappings.add(mapping)
    return mapping

  of npUpnpIgd:
    var actualExtPort: uint16 = requestedExtPort
    var attempt: int = 0
    while attempt < 3:
      let soapBody: string = soapAddPortMapping(mgr.upnpServiceType, actualExtPort,
        proto, internalPort, mgr.localIp, MappingDescription, lifetime)
      try:
        discard await upnpSoapRequest(mgr, "AddPortMapping", soapBody)
      except UpnpSoapError as fault:
        if mgr.isShuttingDown: raise fault
        if fault.code == 725:
          # Never turn a requested temporary mapping into a permanent rule.
          raise newException(NatError, "Router only supports permanent UPnP leases (725)")
        if fault.code != 718: raise fault
        # ConflictInMappingEntry: leave the current owner alone and try a
        # different external port.
        ensureRng()
        actualExtPort = uint16(49152 + (gNatRng.next() mod 16384))
        inc attempt
        continue
      let mapping = NatMapping(proto: proto, internalPort: internalPort,
        externalPort: actualExtPort, lifetime: lifetime, createdAt: epochTime(),
        natProto: npUpnpIgd)
      mgr.mappings.add(mapping)
      return mapping

    raise newException(NatError, "UPnP AddPortMapping failed after " & $attempt & " retries")

  of npNone:
    raise newException(NatError, "No NAT protocol available")

proc requestMapping(mgr: NatManager, proto: MappingProto, internalPort: uint16,
                    externalPort: uint16, lifetime: uint32): CpsFuture[NatMapping] {.cps.} =
  checkRequest(mgr, false)
  if mgr.protocol == npNone: raise newException(NatError, "No NAT protocol available")
  if internalPort == 0 or (lifetime == 0 and mgr.protocol != npUpnpIgd):
    raise newException(NatError, "A mapping needs a listening port and a positive lease duration")
  let key = (proto: proto, port: internalPort)
  if key in mgr.pendingPorts or key in mgr.uncertain:
    raise newException(NatError, "A mapping for this listener is pending or unconfirmed")
  for prior in mgr.mappings:
    if prior.proto == proto and prior.internalPort == internalPort:
      if prior.isActive: return prior
      raise newException(NatError, "An expired mapping still owns this listener")
  mgr.pendingPorts.add(key)
  defer:
    let pos = mgr.pendingPorts.find(key)
    if pos >= 0: mgr.pendingPorts.delete(pos)
  var i = NatPreference.find(mgr.protocol)
  var reason = ""
  while i < NatPreference.len:
    let via = NatPreference[i]
    inc i
    checkRequest(mgr, false)
    if via != mgr.protocol:
      # Explicitly selected managers, including application-provided
      # managers with no discovery, are single-protocol by definition.
      if mgr.onlyProtocol != npNone or mgr.protocol notin mgr.available: break
      let available = await mgr.probeProtocol(via, min(3500, mgr.soapBudget()))
      if not available:
        if mgr.probeErrors[via].len > 0: reason.add(". " & mgr.probeErrors[via])
        continue
    try:
      return await requestMappingVia(mgr, via, proto, internalPort, externalPort, lifetime)
    except MappingRefused as refused:
      if reason.len > 0: reason.add(". ")
      reason.add(refused.msg)
    except UpnpSoapError as fault:
      raise fault
    except MappingTimeout, UpnpTimeoutError:
      mgr.uncertain.add(key)
      raise newException(NatError, "Mapping reply timed out. A lease may remain until it expires. " &
        "No second mapping was requested.")
  if reason.len == 0: reason = "No compatible port mapping service responded"
  raise newException(NatError, reason)

proc addMappingSingle(mgr: NatManager, proto: MappingProto, internalPort: uint16,
                      externalPort: uint16, lifetime: uint32): CpsFuture[NatMapping] =
  # Track the operation that records the grant. The public future may
  # already have been cancelled or may still be linking an outer lease.
  let adding = requestMapping(mgr, proto, internalPort, externalPort, lifetime)
  if not adding.finished:
    mgr.pendingAdds.add(adding)
    adding.addCallback(proc() =
      let index = mgr.pendingAdds.find(adding)
      if index >= 0: mgr.pendingAdds.delete(index))
  adding

proc linkedMapping(outer: NatManager, proto: MappingProto, port: uint16): NatMapping =
  for mapping in outer.mappings:
    if mapping.proto == proto and mapping.internalPort == port: return mapping

proc forgetMapping(mgr: NatManager, mapping: NatMapping) =
  mapping.createdAt = 0.0
  let index = mgr.mappings.find(mapping)
  if index >= 0: mgr.mappings.delete(index)

proc deleteUpnpMapping(mgr: NatManager, mapping: NatMapping): CpsVoidFuture {.cps.} =
  let deletion = soapDeletePortMapping(mgr.upnpServiceType, mapping.externalPort, mapping.proto)
  var retry = false
  while true:
    try:
      discard await upnpSoapRequest(mgr, DeletePort, deletion)
      return
    except UpnpSoapError as fault:
      if fault.code == 714: return  # NoSuchEntryInArray
      raise fault
    except UpnpTimeoutError as timeout:
      if retry or mgr.gracefulStop == nil: raise timeout

    # The router may have processed the delete even if the reply was lost.
    # Look up the exact tuple before issuing a single conditional retry.
    let key = soapMappingKey(mgr.upnpServiceType, SpecificMapping, mapping.externalPort, mapping.proto)
    try:
      let xml = await upnpSoapRequest(mgr, SpecificMapping, key)
      let entry = validateSoapResponse(xml, mgr.upnpServiceType, SpecificMapping)
      if mgr.localIp.len == 0 or entry.client != mgr.localIp or
          entry.port != $mapping.internalPort or entry.description != MappingDescription:
        raise newException(NatError, "UPnP mapping ownership could not be verified")
    except UpnpSoapError as fault:
      if fault.code == 714: return
      raise fault
    if mgr.gracefulStop == nil or not mapping.isActive:
      raise newException(NatError, "UPnP delete timed out")
    retry = true

proc deleteMappingSingle(mgr: NatManager, mapping: NatMapping): CpsVoidFuture {.cps.} =
  ## Delete a single-layer port mapping on this manager's gateway.
  # UPnP and NAT-PMP deletes identify only a port and transport. Once the
  # grant lapses or the gateway restarts, that tuple may have a new owner.
  # A PCP delete still identifies the original grant with its nonce.
  if mapping.natProto in {npNatPmp, npUpnpIgd} and not mapping.isActive:
    mapping.rememberPossibleLease(mapping.createdAt)
    if mapping.unconfirmedUntil <= 0 or mapping.unconfirmedUntil > epochTime():
      raise newException(NatError, "Lease ownership is uncertain. The port may have been reassigned")
    mgr.forgetMapping(mapping)
    return
  case mapping.natProto
  of npNatPmp:
    let opcode: byte = if mapping.proto == mpUdp: NatPmpOpMapUdp else: NatPmpOpMapTcp
    let request: string = natPmpBuildMappingRequest(mapping.proto, mapping.internalPort, 0, 0)
    let data: string = await natPmpRequest(mgr, request, opcode, mapping.internalPort,
                                           4, allowShutdown = true)
    let pmpDelResp = natPmpParseResponse(data)
    if pmpDelResp.version != NatPmpVersion or pmpDelResp.opcode != opcode + 128 or
        pmpDelResp.internalPort != mapping.internalPort or pmpDelResp.lifetime != 0:
      raise newException(NatError, "Mismatched NAT-PMP deletion response")
    mgr.checkPmpEpoch(pmpDelResp.epoch)
    if pmpDelResp.resultCode != 0:
      raise newException(NatError, "NAT-PMP delete failed, result code: " & $pmpDelResp.resultCode)

  of npPcp:
    let request: string = pcpBuildMapRequest(mgr.localIp, mapping.proto, mapping.internalPort,
                                              0, 0, mapping.pcpNonce)
    let data: string = await pcpRequest(mgr, request, mapping.pcpNonce, 4,
                                       allowShutdown = true)
    let pcpDelResp = pcpParseResponse(data)
    let transport: byte = if mapping.proto == mpTcp: 6 else: 17
    if pcpDelResp.version != PcpVersion or pcpDelResp.opcode != PcpOpMap or
        pcpDelResp.internalPort != mapping.internalPort or pcpDelResp.protocol != transport or
        pcpDelResp.nonce != mapping.pcpNonce or pcpDelResp.lifetime != 0:
      raise newException(NatError, "Mismatched PCP deletion response")
    if pcpDelResp.resultCode != 0:
      raise newException(NatError, "PCP delete failed, result code: " & $pcpDelResp.resultCode)

  of npUpnpIgd:
    await deleteUpnpMapping(mgr, mapping)

  of npNone:
    discard

  mgr.forgetMapping(mapping)

proc ensureOuterMapping(mgr: NatManager, mapping: NatMapping,
                        previousPort: uint16, lifetime: uint32): CpsVoidFuture {.cps.} =
  let outer = mgr.outerMgr
  if mgr.isShuttingDown or outer.isShuttingDown or outer.protocol == npNone: return
  var requested = mapping.externalPort
  if previousPort != mapping.externalPort:
    # A renewal changed the endpoint on the inner router. The outer rule
    # can no longer reach us. Retire it before requesting the same WAN port.
    let old = outer.linkedMapping(mapping.proto, previousPort)
    if old != nil:
      requested = old.externalPort
      try:
        await deleteMappingSingle(outer, old)
      except CatchableError:
        if mgr.isShuttingDown or outer.isShuttingDown: return
        # Never renew a stale route, even if its deletion went unanswered.
        outer.forgetMapping(old)
  if mgr.isShuttingDown or outer.isShuttingDown or not mapping.isActive or
      outer.linkedMapping(mapping.proto, mapping.externalPort) != nil: return
  try:
    discard await addMappingSingle(outer, mapping.proto, mapping.externalPort, requested, lifetime)
    if outer.externalIp.len > 0 and not isPrivateIp(outer.externalIp):
      mgr.externalIp = outer.externalIp
  except CatchableError:
    # The inner grant remains valid. Retry missing links on a renewal pass.
    discard

proc addMapping*(mgr: NatManager, proto: MappingProto, internalPort: uint16,
                  externalPort: uint16 = 0, lifetime: uint32 = 7200): CpsFuture[NatMapping] {.cps.} =
  ## Add a port mapping. If an upstream gateway was discovered,
  ## also try to forward the granted port through that gateway.
  ## Returns the innermost mapping. Its natProto identifies the service
  ## that owns this listener's lease, which can differ from mgr.protocol.
  let inner = await addMappingSingle(mgr, proto, internalPort, externalPort, lifetime)
  if mgr.doubleNat and mgr.outerMgr == nil:
    await discoverOuter(mgr)
  if mgr.outerMgr != nil:
    await ensureOuterMapping(mgr, inner, inner.externalPort, lifetime)
  return inner

proc deleteMapping*(mgr: NatManager, mapping: NatMapping): CpsVoidFuture {.cps.} =
  ## Delete a port mapping. In double-NAT, removes the corresponding
  ## outer mapping first (by matching on the external port), then the inner.
  if mgr == nil or mapping == nil or mapping notin mgr.mappings: return
  if mgr.outerMgr != nil:
    let outer = mgr.outerMgr
    let linked = outer.linkedMapping(mapping.proto, mapping.externalPort)
    if linked != nil:
      try:
        await deleteMappingSingle(outer, linked)
      except CatchableError:
        outer.forgetMapping(linked)

  await deleteMappingSingle(mgr, mapping)

proc reportShutdownError(mgr: NatManager, detail: string) =
  if mgr.shutdownError.len > 0: mgr.shutdownError.add(' ')
  mgr.shutdownError.add(detail)

include "./private/nat_ipv6.nim.inc"

proc deleteAllMappings*(mgr: NatManager): CpsVoidFuture {.cps.} =
  ## Delete all tracked port mappings.
  while mgr.mappings.len > 0:
    let mapping = mgr.mappings[0]
    try:
      await deleteMapping(mgr, mapping)
    except CatchableError as err:
      if mgr.isShuttingDown:
        let transport = if mapping.proto == mpTcp: "TCP" else: "UDP"
        mgr.reportShutdownError("Could not confirm removal of " & transport &
          " port " & $mapping.externalPort & " (" & err.msg & ").")
      # Once abandoned, this lease must not be advertised by old handles.
      mgr.forgetMapping(mapping)
  await mgr.deleteAllPinholes()

proc renewMapping(mgr: NatManager, mapping: NatMapping): CpsVoidFuture {.cps.} =
  ## Renew a single mapping by re-issuing the request.
  if mgr.isShuttingDown or mapping.lifetime == 0: return
  # A lost renewal reply can leave a router lease beyond the last
  # confirmed expiry. Preserve the uncertainty without extending isActive.
  var awaitingReply = false
  defer:
    if awaitingReply: mapping.rememberPossibleLease(epochTime())
  case mapping.natProto
  of npNatPmp:
    let opcode: byte = if mapping.proto == mpUdp: NatPmpOpMapUdp else: NatPmpOpMapTcp
    let request: string = natPmpBuildMappingRequest(mapping.proto, mapping.internalPort,
                                                     mapping.externalPort, mapping.lifetime)
    awaitingReply = true
    let data: string = await natPmpRequest(mgr, request, opcode, mapping.internalPort, 4)
    if mgr.isShuttingDown: return
    awaitingReply = false
    let pmpRenewResp = validatePmpGrant(mgr, data, mapping.proto, mapping.internalPort)
    mapping.externalPort = pmpRenewResp.externalPort
    mapping.lifetime = pmpRenewResp.lifetime
    mapping.createdAt = epochTime()

  of npPcp:
    # RFC 6887 Section 11.1: mapping nonce MUST be the same for all MAP
    # requests for a given mapping (create, renew, delete).
    let request: string = pcpBuildMapRequest(mgr.localIp, mapping.proto, mapping.internalPort,
                                              mapping.externalPort, mapping.lifetime,
                                              mapping.pcpNonce)
    let data: string = await pcpRequest(mgr, request, mapping.pcpNonce, 4)
    if mgr.isShuttingDown: return
    let pcpRenewResp = validatePcpGrant(mgr, data, mapping.proto, mapping.internalPort,
                                        mapping.pcpNonce)
    mapping.externalPort = pcpRenewResp.externalPort
    mapping.lifetime = pcpRenewResp.lifetime
    mapping.createdAt = epochTime()

  of npUpnpIgd:
    let soapBody: string = soapAddPortMapping(mgr.upnpServiceType, mapping.externalPort,
      mapping.proto, mapping.internalPort, mgr.localIp, MappingDescription, mapping.lifetime)
    awaitingReply = true
    let renewal = upnpSoapRequest(mgr, "AddPortMapping", soapBody)
    mgr.upnpRenewal = renewal
    defer: mgr.upnpRenewal = nil
    try:
      discard await renewal
    except UpnpSoapError as fault:
      awaitingReply = false
      raise fault
    awaitingReply = false
    mapping.createdAt = epochTime()

  of npNone:
    return
  mapping.unconfirmedUntil = 0

proc renewAllDue(mgr: NatManager): CpsVoidFuture {.cps.} =
  ## An epoch change during a renewal must survive for the next pass.
  let forceAll = mgr.mappingsStale
  mgr.mappingsStale = false
  var i = 0
  while i < mgr.mappings.len and not mgr.isShuttingDown:
    let mapping = mgr.mappings[i]
    let previousPort = mapping.externalPort
    if mapping.lifetime > 0 and ((forceAll and mapping.natProto == npNatPmp) or
        epochTime() >= mapping.createdAt + float(mapping.lifetime) / 2.0):
      try:
        await renewMapping(mgr, mapping)
      except CatchableError:
        discard
    if mgr.outerMgr != nil and mapping.isActive:
      await ensureOuterMapping(mgr, mapping, previousPort, mapping.lifetime)
    if i < mgr.mappings.len and mgr.mappings[i] == mapping: inc i
  if not mgr.isShuttingDown and mgr.pinholes.len > 0:
    await mgr.renewPinholes()
  if not mgr.isShuttingDown and mgr.outerMgr != nil:
    let outer = mgr.outerMgr
    await renewAllDue(outer)
    if not mgr.isShuttingDown and outer.externalIp.len > 0 and
        not isPrivateIp(outer.externalIp):
      mgr.externalIp = outer.externalIp

proc renewalDelayMs(mgr: NatManager, retry: bool): int =
  # Keep the existing 30s upper bound, but wake earlier for short leases.
  # Back off failed renewals so an overdue lease never spins the reactor.
  result = 30_000
  let now = epochTime()
  for mapping in mgr.mappings:
    if mapping.lifetime == 0: continue
    let remaining = mapping.createdAt + float(mapping.lifetime) / 2.0 - now
    if remaining <= 0 or mgr.mappingsStale:
      if not retry: return 0
      result = min(result, min(120, int(mapping.lifetime)) * 250)
    elif remaining < 30:
      result = min(result, int(remaining * 1000) + 1)
  for hole in mgr.pinholes:
    if not hole.active: continue
    let remaining = hole.renewInMs()
    if remaining <= 0:
      if not retry: return 0
      result = min(result, min(120, int(hole.lifetime)) * 250)
    else:
      result = min(result, remaining)
  if mgr.outerMgr != nil:
    result = min(result, renewalDelayMs(mgr.outerMgr, retry))

proc startRenewal*(mgr: NatManager): CpsVoidFuture {.cps.} =
  ## Renew leases at half-life until shutdown interrupts the timer or request.
  if mgr.isShuttingDown or mgr.renewalDone != nil: return
  let done = newCpsVoidFuture()
  mgr.renewalDone = done
  var pause: CpsVoidFuture
  defer:
    if pause != nil and not pause.finished: pause.cancel()
    mgr.renewalDone = nil
    done.complete()

  var retry = false
  while not mgr.isShuttingDown:
    pause = sleepOrSignal(renewalDelayMs(mgr, retry), mgr.stopSignal())
    await pause
    if mgr.isShuttingDown: return
    await renewAllDue(mgr)
    retry = true

proc cancelPendingRequests(mgr: NatManager) =
  # Detach first. Cancellation can synchronously resume the request and its
  # cleanup, or issue a delete with the same port or nonce.
  let additions = move(mgr.pendingAdds)
  let holes = move(mgr.pendingPinholes)
  for request in holes:
    if not request.finished:
      mgr.pinholeUnconfirmed = true
      request.cancel()
  var unconfirmed = false
  for request in additions:
    if not request.finished:
      unconfirmed = true
      request.cancel()
  if unconfirmed:
    mgr.reportShutdownError("A pending port mapping was not confirmed. " &
      "A lease may remain until it expires.")
  if mgr.shutdownSignal != nil: mgr.shutdownSignal.complete()
  let pmp = move(mgr.pendingPmp)
  let pcp = move(mgr.pendingPcp)
  for response in pmp.values: response.cancel()
  for response in pcp.values: response.cancel()

proc expediteShutdown(mgr: NatManager) =
  if mgr == nil or mgr.gracefulStop == nil: return
  let wake = move(mgr.gracefulStop)
  expediteShutdown(mgr.outerMgr)
  wake.complete()

proc shutdownManager(mgr: NatManager, graceful: bool): CpsVoidFuture {.cps.} =
  if mgr == nil: return
  if mgr.shutdownFlag:
    if not graceful: expediteShutdown(mgr)
    if mgr.shutdownDone != nil: await mgr.shutdownDone
    return
  mgr.shutdownFlag = true
  if graceful: mgr.gracefulStop = newCpsVoidFuture()
  let done = newCpsVoidFuture()
  mgr.shutdownDone = done
  var settled = false
  defer:
    if not settled: mgr.reportShutdownError("Port mapping cleanup was interrupted.")
    cancelPendingRequests(mgr)
    if mgr.sock != nil:
      mgr.sock.retireGatewaySocket()
      mgr.sock = nil
    mgr.gracefulStop = nil
    mgr.shutdownDone = nil
    done.complete()

  let renewing = mgr.renewalDone
  # A grant can already be in the socket buffer while the manager's lease
  # list is still empty. During live disable, also let a SOAP renewal finish
  # before sending a delete that it might otherwise undo. Share one deadline
  # across all writes and never wait for the idle renewal timer here.
  let upnpRenewal = mgr.upnpRenewal
  let holeRenewal = mgr.pinholeRenewal
  let holes = mgr.pendingPinholes
  if mgr.gracefulStop != nil and (holes.len > 0 or holeRenewal != nil or
      ((mgr.protocol == npUpnpIgd or npUpnpIgd in mgr.available) and
       (mgr.pendingAdds.len > 0 or upnpRenewal != nil))):
    let additions = mgr.pendingAdds
    let writes = [waitAll(additions), waitAll([upnpRenewal, holeRenewal]), waitAll(holes)]
    await waitAllOrSignal(writes, mgr.soapBudget(), mgr.gracefulStop)
    if mgr.gracefulStop == nil and mgr.pendingAdds.len > 0:
      await waitAllOrTimeout(mgr.pendingAdds, 150)
    # A transport failure can remove the request from pendingAdds before
    # cancellation runs. Its grant might still exist on the gateway.
    for request in additions:
      if request.finished and request.hasError and not (request.getError() of UpnpSoapError):
        mgr.reportShutdownError("A pending UPnP port mapping was not confirmed. " &
          "A lease may remain until it expires.")
        break
  elif mgr.pendingAdds.len > 0 or holes.len > 0:
    await waitAllOrTimeout([waitAll(mgr.pendingAdds), waitAll(holes)], 150)
  if upnpRenewal != nil and (not upnpRenewal.finished or
      (upnpRenewal.hasError and not (upnpRenewal.getError() of UpnpSoapError))):
    mgr.reportShutdownError("A pending UPnP renewal was not confirmed. " &
      "A lease may remain until it expires.")
  cancelPendingRequests(mgr)
  if mgr.uncertain.len > 0:
    mgr.reportShutdownError("An unconfirmed mapping may remain until its lease expires.")
  if mgr.pinholeUnconfirmed or (holeRenewal != nil and not holeRenewal.finished):
    mgr.reportShutdownError("An unconfirmed IPv6 pinhole may remain until its lease expires.")
  # Wake outer requests too. The inner renewal loop covers both gateways.
  if mgr.outerMgr != nil:
    let outer = mgr.outerMgr
    try:
      await shutdownManager(outer, graceful = mgr.gracefulStop != nil)
      if outer.shutdownError.len > 0:
        mgr.reportShutdownError("Upstream router cleanup was incomplete. " & outer.shutdownError)
    except CatchableError as err:
      mgr.reportShutdownError("Could not confirm upstream port removal. " & err.msg)
    mgr.outerMgr = nil
  if renewing != nil: await renewing

  try:
    await deleteAllMappings(mgr)
  except CatchableError as err:
    mgr.reportShutdownError("Could not confirm removal of port mappings. " & err.msg)
  settled = true

proc shutdown*(mgr: NatManager, graceful: bool = false): CpsVoidFuture {.cps.} =
  ## Stop new requests, wake pending operations and delete mappings before
  ## closing the sockets. Cancelling one caller's wait leaves the shared
  ## cleanup running for the other callers.
  ## Live disable can use graceful = true to allow a normal SOAP deadline
  ## and verify a lost delete reply. A subsequent default shutdown switches
  ## in-progress cleanup back to the shorter process-exit deadlines.
  ## Check shutdownError after completion for unconfirmed router changes.
  await shutdownManager(mgr, graceful)

proc getExternalIp*(mgr: NatManager): string =
  ## Get the discovered external IP address.
  mgr.externalIp
