## CPS I/O DNS
##
## Async DNS resolution using DNS wire protocol (RFC 1035) over UDP,
## driven by the CPS event loop.
##
## Features:
##   - Non-blocking: async UDP via event loop
##   - Caching: TTL-based with configurable duration
##   - /etc/hosts: parsed once into table for O(1) lookup
##   - /etc/resolv.conf: system nameservers (falls back to 8.8.8.8)
##   - IPv4/IPv6: both address families
##   - CNAME following: chains up to 8 deep with cycle detection
##   - Concurrent queries: multiplexed via transaction ID
##   - macOS: -d:cpsDnsSystemFallback retries stalled queries through DNS-SD

import std/[nativesockets, os, tables, times, strutils]
import std/net except TimeoutError
import ../runtime
import ../transform
import ../eventloop
import ../private/platform except AF_INET, AF_INET6
import ../private/xorshift
import ./streams
import ./udp

# ============================================================
# Types
# ============================================================

type
  DnsError* = object of streams.AsyncIoError
    ## Error during DNS resolution.

  DnsSocketFactory* = proc(family: Domain): UdpSocket {.closure.}
    ## Return a fresh, already bound socket for one private DNS exchange.

  DnsCacheEntry = object
    addresses: seq[string]
    expireTime: float  ## epochTime + TTL
    family: Domain

  DnsCache* = ref object
    ## DNS cache with TTL-based expiry.
    entries: Table[string, DnsCacheEntry]
    ttlSeconds: int

  Nameserver = object
    address: string
    family: Domain
    port: int = 53

  DnsRR = object
    name: string
    rrtype: uint16
    rrclass: uint16
    ttl: uint32
    rdata: string

  DnsResponse = object
    id: uint16
    flags: uint16
    questions: int
    answers: seq[DnsRR]
    rcode: uint8
    truncated: bool

# ============================================================
# Constants
# ============================================================

const
  DnsHeaderSize = 12
  TypeA: uint16 = 1
  TypeAAAA: uint16 = 28
  TypeCNAME: uint16 = 5
  ClassIN: uint16 = 1
  FlagRD: uint16 = 0x0100  # Recursion Desired
  FlagTC: uint16 = 0x0200  # Truncated
  RcodeMask: uint16 = 0x000F
  MaxUdpSize = 512
  MaxRetries = 3
  BaseTimeoutMs = 2000  # 2s, then 4s, then 8s
  MaxCnameDepth = 8
  UseSystemFallback = defined(macosx) and defined(cpsDnsSystemFallback)

# ============================================================
# Resolver ownership
# ============================================================

type
  QueryOwner = ref object
    loop: EventLoop

when UseSystemFallback:
  import ./timeouts
  proc finishSystemQuery(owner: QueryOwner, key: pointer)
  include ../private/darwin_dns

type
  DnsState = ref object
    loopKey: pointer
    runtimeId: int64
    active: QueryOwner
    cache: DnsCache
    hosts: Table[string, seq[string]]
    hostsLoaded: bool
    nameservers: seq[Nameserver]
    rng: XorShift32
    sock4, sock6: UdpSocket
    pending: Table[uint16, CpsFuture[DnsResponse]]
    when UseSystemFallback:
      resetCount: uint64
      systemPending: Table[pointer, SystemLookup]

# Workers have separate reactors. A thread can also drive several runtimes
# alternately, so a thread-local singleton alone is not sufficient.
var dnsStates {.threadvar.}: seq[DnsState]

proc closeSockets(state: DnsState, allowDeferred = false) =
  # Cancellation can run inside another runtime on this thread. Disarm the
  # selector that registered the fd, never the caller's current selector.
  let owner = move(state.active)
  for sock in [move(state.sock4), move(state.sock6)]:
    if sock != nil:
      # Clear the persistent receive watch even when this is called from
      # inside it. A retired fd must never be drained or rearmed.
      sock.closeOn(owner.loop, deferRelease = allowDeferred)

when declared(onThreadDestruction):
  proc releaseDnsStates() {.gcsafe, raises: [].} =
    # A worker may stop with queries still in flight. Its scheduler is no
    # longer available to run callbacks, so only retire the descriptors.
    {.cast(gcsafe).}:
      for state in dnsStates:
        try:
          let owner = state.active
          state.closeSockets()
          # A timer can own an unresolved future whose cleanup would
          # otherwise keep the entire stopped selector alive.
          if owner != nil: owner.loop = nil
          when UseSystemFallback:
            for entry in state.systemPending.values:
              entry.close()
        except Exception:
          discard
      reset(dnsStates)

proc dnsState(loop: EventLoop): DnsState =
  let key = cast[pointer](loop)
  let runtimeId = loop.ownerRuntime.toHandle().runtimeId()
  for state in dnsStates:
    if state.loopKey == key and state.runtimeId == runtimeId:
      return state
  # Never retain old event loops to keep their caches alive. Bound idle
  # metadata on threads repeatedly creating and discarding runtimes.
  when declared(onThreadDestruction):
    if dnsStates.len == 0:
      onThreadDestruction(releaseDnsStates)
  var i = 0
  while dnsStates.len >= 8 and i < dnsStates.len:
    when UseSystemFallback:
      if dnsStates[i].systemPending.len > 0:
        inc i
        continue
    if dnsStates[i].pending.len == 0:
      dnsStates.delete(i)
    else:
      inc i
  result = DnsState(loopKey: key, runtimeId: runtimeId,
                    rng: initXorShift32(seedFromTime()))
  dnsStates.add(result)

# ============================================================
# DNS wire format encoder
# ============================================================

proc encodeName(name: string): string =
  ## Encode a domain name in DNS wire format (label-length-prefixed).
  result = newStringOfCap(name.len + 2)
  for label in name.split('.'):
    if label.len > 63:
      raise newException(DnsError, "DNS label too long: " & label)
    result.add(char(label.len))
    result.add(label)
  result.add('\0')

proc buildQuery(name: string, qtype: uint16, txId: uint16): string =
  ## Build a complete DNS query packet (single allocation).
  let encoded = encodeName(name)
  result = newString(DnsHeaderSize + encoded.len + 4)
  # Transaction ID
  result[0] = char((txId shr 8) and 0xFF)
  result[1] = char(txId and 0xFF)
  # Flags: RD=1
  result[2] = char((FlagRD shr 8) and 0xFF)
  result[3] = char(FlagRD and 0xFF)
  # QDCOUNT = 1, ANCOUNT/NSCOUNT/ARCOUNT = 0
  result[4] = '\0'; result[5] = char(1)
  for i in 6 .. 11: result[i] = '\0'
  # Question section: encoded name + QTYPE + QCLASS
  copyMem(addr result[DnsHeaderSize], unsafeAddr encoded[0], encoded.len)
  let off = DnsHeaderSize + encoded.len
  result[off] = char((qtype shr 8) and 0xFF)
  result[off + 1] = char(qtype and 0xFF)
  result[off + 2] = char((ClassIN shr 8) and 0xFF)
  result[off + 3] = char(ClassIN and 0xFF)

# ============================================================
# DNS wire format decoder
# ============================================================

proc decodeName(data: string, offset: int): tuple[name: string, newOffset: int] =
  ## Decode a DNS name from wire format with compression pointer support.
  var parts: seq[string]
  var pos = offset
  var jumped = false
  var savedPos = -1
  var jumps = 0

  while pos < data.len:
    let length = int(data[pos].uint8)
    if length == 0:
      pos += 1
      break
    elif (length and 0xC0) == 0xC0:
      # Compression pointer
      if pos + 1 >= data.len:
        raise newException(DnsError, "Invalid DNS compression pointer")
      if not jumped:
        savedPos = pos + 2
      jumped = true
      pos = ((length and 0x3F) shl 8) or int(data[pos + 1].uint8)
      jumps += 1
      if jumps > 10:
        raise newException(DnsError, "DNS compression loop detected")
    else:
      pos += 1
      if pos + length > data.len:
        raise newException(DnsError, "DNS name extends past packet")
      parts.add(data[pos ..< pos + length])
      pos += length

  (name: parts.join("."), newOffset: if jumped: savedPos else: pos)

proc parseIpv4(rdata: string): string =
  ## Convert 4-byte rdata to dotted decimal (single allocation).
  if rdata.len != 4:
    raise newException(DnsError, "Invalid A record: " & $rdata.len & " bytes")
  result = newStringOfCap(15)
  result.add($rdata[0].uint8)
  result.add('.')
  result.add($rdata[1].uint8)
  result.add('.')
  result.add($rdata[2].uint8)
  result.add('.')
  result.add($rdata[3].uint8)

proc parseIpv6(rdata: string): string =
  ## Convert 16-byte rdata to IPv6 string via inet_ntop.
  if rdata.len != 16:
    raise newException(DnsError, "Invalid AAAA record: " & $rdata.len & " bytes")
  var buf: array[46, char]  # INET6_ADDRSTRLEN
  let p = inet_ntop(toInt(AF_INET6), cast[pointer](unsafeAddr rdata[0]),
                     cast[cstring](addr buf[0]), 46.int32)
  if p == nil:
    raise newException(DnsError, "inet_ntop failed for IPv6")
  $cast[cstring](addr buf[0])

proc parseResponse(data: string): DnsResponse =
  ## Parse a DNS response packet.
  if data.len < DnsHeaderSize:
    raise newException(DnsError, "DNS response too short")

  result.id = (uint16(data[0].uint8) shl 8) or uint16(data[1].uint8)
  result.flags = (uint16(data[2].uint8) shl 8) or uint16(data[3].uint8)
  result.rcode = uint8(result.flags and RcodeMask)
  result.truncated = (result.flags and FlagTC) != 0
  result.questions = int((uint16(data[4].uint8) shl 8) or uint16(data[5].uint8))
  let ancount = int((uint16(data[6].uint8) shl 8) or uint16(data[7].uint8))

  # Skip question section
  var pos = DnsHeaderSize
  for i in 0 ..< result.questions:
    let (_, newPos) = decodeName(data, pos)
    pos = newPos + 4  # skip QTYPE + QCLASS

  # Parse answer RRs
  result.answers = @[]
  for i in 0 ..< ancount:
    if pos >= data.len: break
    var ownerName = decodeName(data, pos)
    pos = ownerName.newOffset
    if pos + 10 > data.len: break

    let rrtype = (uint16(data[pos].uint8) shl 8) or uint16(data[pos + 1].uint8)
    let rrclass = (uint16(data[pos + 2].uint8) shl 8) or uint16(data[pos + 3].uint8)
    let ttl = (uint32(data[pos + 4].uint8) shl 24) or (uint32(data[pos + 5].uint8) shl 16) or
              (uint32(data[pos + 6].uint8) shl 8) or uint32(data[pos + 7].uint8)
    let rdlength = int((uint16(data[pos + 8].uint8) shl 8) or uint16(data[pos + 9].uint8))
    pos += 10
    if pos + rdlength > data.len: break

    var rdata: string
    if rrtype == TypeCNAME:
      rdata = decodeName(data, pos).name
    else:
      rdata = data[pos ..< pos + rdlength]

    result.answers.add(DnsRR(
      name: move(ownerName.name), rrtype: rrtype, rrclass: rrclass, ttl: ttl,
      rdata: move(rdata)
    ))
    pos += rdlength

# ============================================================
# /etc/hosts (parsed once into table for O(1) lookup)
# ============================================================

proc loadHostsFile(state: DnsState) =
  state.hostsLoaded = true
  let path = platform.hostsFilePath()
  if not fileExists(path): return
  try:
    for line in readFile(path).splitLines():
      let stripped = line.strip()
      if stripped.len == 0 or stripped[0] == '#': continue
      let parts = stripped.splitWhitespace()
      if parts.len < 2: continue
      let ip = parts[0]
      let familyInt = if ':' in ip: AF_INET6.int else: AF_INET.int
      for i in 1 ..< parts.len:
        let key = parts[i].toLowerAscii() & ":" & $familyInt
        if key notin state.hosts:
          state.hosts[key] = @[ip]
        elif ip notin state.hosts[key]:
          state.hosts[key].add(ip)
  except CatchableError:
    discard

proc checkHostsFile(host: string, family: Domain): seq[string] =
  ## Look up a host in the cached /etc/hosts table.
  let state = dnsState(getEventLoop())
  if not state.hostsLoaded:
    state.loadHostsFile()
  let key = host.toLowerAscii() & ":" & $family.int
  state.hosts.getOrDefault(key)

# ============================================================
# /etc/resolv.conf
# ============================================================

proc loadNameservers(state: DnsState, allowFallback = true) =
  let path = platform.resolvConfPath()
  if path.len > 0 and fileExists(path):
    try:
      for line in readFile(path).splitLines():
        let stripped = line.strip()
        if stripped.startsWith("nameserver"):
          var parts = stripped.splitWhitespace()
          if parts.len >= 2:
            let family = if ':' in parts[1]: AF_INET6 else: AF_INET
            state.nameservers.add(Nameserver(
              address: move(parts[1]), family: family
            ))
    except CatchableError:
      discard

  if not allowFallback: return
  # Append public DNS fallbacks (deduplicated)
  let fallbacks = [
    Nameserver(address: "8.8.8.8", family: AF_INET),
    Nameserver(address: "8.8.4.4", family: AF_INET),
    Nameserver(address: "2001:4860:4860::8888", family: AF_INET6),
    Nameserver(address: "2001:4860:4860::8844", family: AF_INET6)
  ]
  for fb in fallbacks:
    var found = false
    for ns in state.nameservers:
      if ns.address == fb.address:
        found = true
        break
    if not found:
      state.nameservers.add(fb)

proc getNameservers(): seq[Nameserver] =
  let state = dnsState(getEventLoop())
  if state.nameservers.len == 0:
    state.loadNameservers()
  state.nameservers

# ============================================================
# DNS Cache
# ============================================================

proc initDnsCache*(ttlSeconds: int = 300): DnsCache =
  ## Create a new DNS cache with the given TTL (default 5 minutes).
  DnsCache(entries: initTable[string, DnsCacheEntry](), ttlSeconds: ttlSeconds)

proc getDnsCache*(): DnsCache =
  ## Get the current resolver's cache, creating one if needed.
  let state = dnsState(getEventLoop())
  if state.cache.isNil:
    state.cache = initDnsCache()
  state.cache

proc clearDnsCache*() =
  ## Clear all entries from the current resolver's cache.
  let state = dnsState(getEventLoop())
  if state.cache != nil:
    state.cache.entries.clear()

proc setDnsCacheTtl*(ttlSeconds: int) =
  ## Set the TTL for the current resolver's cache.
  getDnsCache().ttlSeconds = ttlSeconds

proc cacheKey(host: string, family: Domain): string =
  host & ":" & $family.int

proc cacheLookup(cache: DnsCache, host: string, family: Domain): seq[string] =
  ## Look up a host in the cache. Returns empty seq on miss or expiry.
  let key = cacheKey(host, family)
  if key in cache.entries:
    let entry = cache.entries[key]
    if epochTime() < entry.expireTime:
      return entry.addresses
    cache.entries.del(key)
  @[]

proc cacheStore(cache: DnsCache, host: string, family: Domain, addresses: seq[string]) =
  ## Store resolved addresses in the cache.
  cache.entries[cacheKey(host, family)] = DnsCacheEntry(
    addresses: addresses,
    expireTime: epochTime() + float(cache.ttlSeconds),
    family: family
  )

# ============================================================
# IP address detection
# ============================================================

proc isIpAddress*(host: string): bool =
  ## Check if the string is already an IP address (v4 or v6).
  if host.len == 0: return false
  if ':' in host: return true
  var hasDot = false
  for c in host:
    if c == '.': hasDot = true
    elif c < '0' or c > '9': return false
  hasDot

# ============================================================
# Initialization & cleanup
# ============================================================

proc finishQuery(state: DnsState, id: uint16, expected: pointer) =
  # A delayed cancellation must not erase a later query reusing this ID.
  if cast[pointer](state.pending.getOrDefault(id)) == expected:
    state.pending.del(id)
    if state.pending.len == 0:
      state.closeSockets(allowDeferred = UseSystemFallback)

proc receiveResponse(state: DnsState, data: string) =
  var resp = parseResponse(data)
  var fut: CpsFuture[DnsResponse]
  # Take just this registration before any callback can reuse the ID.
  if state.pending.pop(resp.id, fut):
    if state.pending.len == 0:
      state.closeSockets(allowDeferred = UseSystemFallback)
    fut.completeOwned(move(resp))

proc openSocket(state: DnsState, family: Domain): UdpSocket =
  result = newUdpSocket(family)
  try:
    result.bindAddr(if family == AF_INET6: "::" else: "0.0.0.0", 0)
    result.onRecv(MaxUdpSize + 512,
      proc(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
        state.receiveResponse(data))
  except CatchableError:
    result.close()
    raise

proc resetUdpResolver() =
  let state = dnsState(getEventLoop())
  # Detach all old work before invoking callbacks. They can synchronously
  # cancel another request or start a fresh query in this same resolver.
  var pending = move(state.pending)
  when UseSystemFallback:
    inc state.resetCount
    var pendingSystem = move(state.systemPending)
    # Cancelling even the first UDP request can run a nested event loop.
    # Disarm every old DNS-SD descriptor and timer before any callback.
    for entry in pendingSystem.values:
      entry.close()
  state.closeSockets()
  if state.cache != nil:
    state.cache = initDnsCache(state.cache.ttlSeconds)
  state.hosts.clear()
  state.hostsLoaded = false
  state.nameservers = @[]
  for fut in pending.values:
    fut.cancel()
  when UseSystemFallback:
    for entry in pendingSystem.values:
      entry.future.cancel()

proc resetDnsResolver*() =
  ## Reset DNS resolver state. Closes sockets, clears pending queries and caches.
  let loop = getEventLoop()
  if loop.shouldProxyToReactor():
    # The caller's local lookup cache is separate from the reactor's.
    resetUdpResolver()
    loop.scheduleCallback(resetUdpResolver)
  else:
    resetUdpResolver()

# ============================================================
# Deprecated stubs
# ============================================================

proc initDnsResolver*(numThreads: int = 2) {.deprecated: "DNS resolver no longer needs initialization".} =
  ## Initialize DNS resolver.
  discard

proc deinitDnsResolver*() {.deprecated: "DNS resolver no longer needs deinitialization".} =
  ## Release resources owned by DNS resolver.
  discard

# ============================================================
# Single-query engine (manual future — interfaces with reactor I/O)
# ============================================================

proc nextTxId(state: DnsState): uint16 =
  ## Avoid collisions, including when all available IDs are in use.
  if state.pending.len > high(uint16).int:
    raise newException(DnsError, "Too many pending DNS queries")
  result = uint16(state.rng.next() and 0xFFFF'u32)
  while result in state.pending:
    result += 1'u16

proc retireQuery(owner: QueryOwner, id: uint16, expected: pointer) =
  # Ignore delayed cleanup from a retired socket, even if a fresh query
  # uses both the old transaction ID and the same allocator address.
  for state in dnsStates:
    if state.active == owner:
      state.finishQuery(id, expected)
      return

proc queryCleanup(owner: QueryOwner, id: uint16, expected: pointer,
                  timer: TimerHandle): proc() {.closure.} =
  result = proc() =
    timer.cancel()
    let loop = owner.loop
    if loop == nil: return
    if loop.shouldProxyToReactor():
      loop.scheduleCallback(proc() = retireQuery(owner, id, expected))
    else:
      retireQuery(owner, id, expected)

proc startQuery(rf: CpsFuture[DnsResponse], name: string, qtype: uint16,
                ns: Nameserver, timer: TimerHandle) =
  if rf.finished:
    timer.cancel()
    return
  let loop = getEventLoop()
  let state = dnsState(loop)
  try:
    let txId = state.nextTxId()
    let query = buildQuery(name, qtype, txId)
    if ns.family == AF_INET6:
      if state.sock6 == nil: state.sock6 = state.openSocket(AF_INET6)
    else:
      if state.sock4 == nil: state.sock4 = state.openSocket(AF_INET)
    let sock = if ns.family == AF_INET6: state.sock6 else: state.sock4
    if state.active == nil: state.active = QueryOwner(loop: loop)
    state.pending[txId] = rf
    rf.addCallbackOn(default(RuntimeHandle),
                     queryCleanup(state.active, txId, cast[pointer](rf), timer))
    if not rf.finished:
      discard sock.trySendToAddr(query, ns.address, ns.port, ns.family)
  except CatchableError as err:
    timer.cancel()
    rf.fail(newException(DnsError, err.msg))

proc queryExpiry(response: CpsFuture[DnsResponse]): proc() {.closure.} =
  result = proc() =
    response.fail(newException(TimeoutError, "DNS query timed out"))

proc queryNameserver(name: string, qtype: uint16, ns: Nameserver,
                     timeoutMs: int): CpsFuture[DnsResponse] =
  ## Pending tables and selector registrations only belong to the reactor.
  let response = newCpsFuture[DnsResponse]()
  response.pinFutureRuntime()
  let loop = getEventLoop()
  let proxy = loop.shouldProxyToReactor()
  if proxy: response.ensureShared()
  # The response arbitrates timeout, cancellation and reply itself. Keeping
  # just one cleanup callback also avoids a cycle through a timeout wrapper
  # when a worker stops before the request can complete.
  let timer = loop.registerTimer(timeoutMs, queryExpiry(response))
  if proxy:
    loop.scheduleCallback(proc() = startQuery(response, name, qtype, ns, timer))
  else:
    startQuery(response, name, qtype, ns, timer)
  response

# ============================================================
# CPS async resolution
# ============================================================

proc startScoped(response: CpsFuture[DnsResponse], name: string, qtype: uint16,
                 ns: Nameserver, factory: DnsSocketFactory, timer: TimerHandle) =
  if response.finished:
    timer.cancel()
    return
  try:
    let loop = getEventLoop()
    let id = dnsState(loop).nextTxId()
    let data = buildQuery(name, qtype, id)
    let sock = factory(ns.family)
    response.addCallbackOn(default(RuntimeHandle), proc() =
      timer.cancel()
      if loop.shouldProxyToReactor():
        loop.scheduleCallback(proc() = sock.close())
      else:
        sock.close()
    )
    if response.finished: return
    sock.onRecv(MaxUdpSize + 512,
      proc(payload: string, srcAddr: Sockaddr_storage, length: SockLen) =
        if response.finished: return
        let sender = parseSenderAddress(RawDatagram(srcAddr: srcAddr, addrLen: length))
        if sender[1] != ns.port or sender[0] != ns.address: return
        var reply = parseResponse(payload)
        if reply.id == id: response.completeOwned(move(reply))
    )
    if not sock.trySendToAddr(data, ns.address, ns.port, ns.family):
      response.fail(newException(DnsError, "Bound DNS send failed"))
  except CatchableError as err:
    timer.cancel()
    response.fail(newException(DnsError, err.msg))

proc queryScoped(name: string, qtype: uint16, ns: Nameserver,
                 timeoutMs: int, factory: DnsSocketFactory): CpsFuture[DnsResponse] =
  # Scoped requests never reuse a wildcard resolver socket or its cache.
  let response = newCpsFuture[DnsResponse]()
  response.pinFutureRuntime()
  let loop = getEventLoop()
  let proxy = loop.shouldProxyToReactor()
  if proxy: response.ensureShared()
  let timer = loop.registerTimer(timeoutMs, queryExpiry(response))
  if proxy:
    loop.scheduleCallback(proc() = startScoped(response, name, qtype, ns, factory, timer))
  else:
    startScoped(response, name, qtype, ns, factory, timer)
  response

proc dnsQuery(name: string, qtype: uint16, factory: DnsSocketFactory = nil):
              CpsFuture[DnsResponse] {.cps.} =
  ## Query DNS with retry across nameservers and exponential backoff.
  var nameservers: seq[Nameserver]
  if factory == nil:
    nameservers = getNameservers()
  else:
    let scoped = DnsState()
    scoped.loadNameservers(allowFallback = false)
    nameservers = move(scoped.nameservers)
  var retry = 0
  while retry < MaxRetries:
    let timeoutMs: int = BaseTimeoutMs * (1 shl retry)
    var nsIdx = 0
    while nsIdx < nameservers.len:
      try:
        let request: CpsFuture[DnsResponse] = if factory == nil:
          queryNameserver(name, qtype, nameservers[nsIdx], timeoutMs)
        else:
          queryScoped(name, qtype, nameservers[nsIdx], timeoutMs, factory)
        defer: request.cancel()
        var resp: DnsResponse = await request
        if resp.rcode == 0 or resp.rcode == 3:
          return move(resp)
        # Server error — try next nameserver
      except TimeoutError:
        discard
      except DnsError:
        discard
      nsIdx += 1
    retry += 1
  raise newException(DnsError,
    "DNS resolution failed for '" & name & "': all nameservers timed out")

proc resolveWithCname(name: string, qtype: uint16, factory: DnsSocketFactory = nil):
                       CpsFuture[seq[string]] {.cps.} =
  ## Resolve a name, following CNAME chains with cycle detection.
  var current: string = name
  var depth = 0
  var visited: seq[string]
  while depth < MaxCnameDepth:
    if current in visited:
      raise newException(DnsError, "CNAME cycle for '" & current & "'")
    visited.add(current)

    let request: CpsFuture[DnsResponse] = dnsQuery(current, qtype, factory)
    defer: request.cancel()
    var resp: DnsResponse = await request
    if resp.rcode == 3:
      raise newException(DnsError, "NXDOMAIN: '" & current & "'")

    var addresses: seq[string]
    var cname: string = ""
    var rrIdx = 0
    while rrIdx < resp.answers.len:
      var rr: DnsRR = move(resp.answers[rrIdx])
      if rr.rrtype == qtype and rr.rrclass == ClassIN:
        try:
          if qtype == TypeA:
            addresses.add(parseIpv4(rr.rdata))
          elif qtype == TypeAAAA:
            addresses.add(parseIpv6(rr.rdata))
        except CatchableError:
          discard
      elif rr.rrtype == TypeCNAME and rr.rrclass == ClassIN:
        cname = move(rr.rdata)
      rrIdx += 1

    if addresses.len > 0:
      return move(addresses)
    elif cname.len > 0:
      current = move(cname)
    else:
      raise newException(DnsError, "No addresses for '" & current & "'")
    depth += 1
  raise newException(DnsError, "CNAME chain too deep for '" & name & "'")

when UseSystemFallback:
  proc finishSystemQuery(owner: QueryOwner, key: pointer) =
    for state in dnsStates:
      let entry = state.systemPending.getOrDefault(key)
      if entry != nil and entry.owner == owner:
        state.systemPending.del(key)
        entry.close()
        return

  proc systemCleanup(owner: QueryOwner, key: pointer): proc() {.closure.} =
    result = proc() =
      let loop = owner.loop
      if loop == nil: return
      if loop.shouldProxyToReactor():
        loop.scheduleCallback(proc() = finishSystemQuery(owner, key))
      else:
        finishSystemQuery(owner, key)

  proc systemExpiry(entry: SystemLookup): proc() {.closure.} =
    result = proc() =
      finishSystemQuery(entry.owner, cast[pointer](entry.future))
      entry.future.fail(newException(TimeoutError, "System DNS query timed out"))

  proc startSystemQuery(fut: CpsFuture[seq[string]], name: string, family: Domain) =
    if fut.finished: return
    let loop = getEventLoop()
    let key = cast[pointer](fut)
    let owner = QueryOwner(loop: loop)
    let entry = SystemLookup(owner: owner, future: fut, name: name, family: family, fd: -1)
    dnsState(loop).systemPending[key] = entry
    entry.timer = loop.registerTimer(10000, systemExpiry(entry))
    fut.addCallbackOn(default(RuntimeHandle), systemCleanup(owner, key))
    if not fut.finished: entry.start()

  proc systemResolve(name: string, family: Domain): CpsFuture[seq[string]] =
    let fut = newCpsFuture[seq[string]]()
    fut.pinFutureRuntime()
    let loop = getEventLoop()
    if loop.shouldProxyToReactor():
      fut.ensureShared()
      loop.scheduleCallback(proc() = startSystemQuery(fut, name, family))
    else:
      startSystemQuery(fut, name, family)
    fut

  proc resolveWithFallback(host: string, family: Domain,
                           wire: CpsFuture[seq[string]]): CpsFuture[seq[string]] {.cps.} =
    # Only switch on a stall. Authoritative DNS errors, explicit cancellation
    # and resolver resets must never trigger a second request.
    let generation = dnsState(getEventLoop()).resetCount
    let quick = withTimeout(wire, 200)
    defer: quick.cancel()
    try:
      let answers = await quick
      return answers
    except TimeoutError:
      discard
    # Reset can run after the timer fires but before this step is dispatched.
    if dnsState(getEventLoop()).resetCount != generation:
      raise newException(CancellationError, "DNS resolver reset")
    let native = systemResolve(host, family)
    defer: native.cancel()
    let addrs = await native
    return addrs

proc resolveScoped*(host: string, family: Domain, factory: DnsSocketFactory): CpsFuture[seq[string]] =
  ## Use only configured resolvers via the supplied socket binding, including
  ## CNAME follow-ups. No wildcard, system API or public fallback requests.
  if factory == nil:
    return failedFuture[seq[string]](newException(DnsError, "Missing DNS socket factory"))
  if isIpAddress(host): return completedFutureOwned(@[host])
  var hosts = checkHostsFile(host, family)
  if hosts.len > 0: return completedFutureOwned(move(hosts))
  resolveWithCname(host, if family == AF_INET6: TypeAAAA else: TypeA, factory)

proc asyncResolve*(host: string, port: Port = Port(0),
                   family: Domain = AF_INET): CpsFuture[seq[string]] =
  ## Resolve a hostname asynchronously without caching.
  if isIpAddress(host):
    return completedFutureOwned(@[host])
  var hostsResult = checkHostsFile(host, family)
  if hostsResult.len > 0:
    return completedFutureOwned(move(hostsResult))
  let qtype: uint16 = if family == AF_INET6: TypeAAAA else: TypeA
  let wire = resolveWithCname(host, qtype)
  when UseSystemFallback:
    return resolveWithFallback(host, family, wire)
  else:
    return wire

proc resolve*(host: string, port: Port = Port(0),
              family: Domain = AF_INET): CpsFuture[seq[string]] {.cps.} =
  ## Resolve a hostname asynchronously with caching.
  if isIpAddress(host):
    return @[host]
  let cache: DnsCache = getDnsCache()
  var cached: seq[string] = cacheLookup(cache, host, family)
  if cached.len > 0:
    return move(cached)
  let request: CpsFuture[seq[string]] = asyncResolve(host, port, family)
  defer: request.cancel()
  var addrs: seq[string] = await request
  if getDnsCache() == cache:
    # The cache keeps an independent snapshot across later queries.
    cacheStore(cache, host, family, addrs)
  return move(addrs)
