## Included by io/dns.nim for an opt-in fallback on macOS. The system DNS
## service exposes a descriptor, so a lookup needs no thread or polling.
## Only DNSServiceProcessResult may read its socket. Release the service
## after that call returns, never from inside its C callback.

type
  DnsServiceRef {.importc: "DNSServiceRef", header: "<dns_sd.h>".} = pointer
  DnsServiceReply {.importc: "DNSServiceGetAddrInfoReply", header: "<dns_sd.h>".} = pointer
  SystemLookup = ref object
    owner: QueryOwner
    future: CpsFuture[seq[string]]
    name: string
    family: Domain
    service: DnsServiceRef
    fd: int
    timer: TimerHandle
    records: seq[tuple[ip: string, iface: uint32]]
    error: int32
    done: bool

proc getServiceAddress(service: ptr DnsServiceRef, flags, iface, protocol: uint32,
                       host: cstring, reply: DnsServiceReply, context: pointer): int32
    {.importc: "DNSServiceGetAddrInfo", header: "<dns_sd.h>".}
proc serviceSocket(service: DnsServiceRef): cint
    {.importc: "DNSServiceRefSockFD", header: "<dns_sd.h>".}
proc processReply(service: DnsServiceRef): int32
    {.importc: "DNSServiceProcessResult", header: "<dns_sd.h>".}
proc releaseService(service: DnsServiceRef)
    {.importc: "DNSServiceRefDeallocate", header: "<dns_sd.h>".}

proc receiveAddress(service: DnsServiceRef, flags, iface: uint32, error: int32,
                    host: cstring, address: ptr SockAddr, ttl: uint32,
                    ctx: pointer) {.cdecl.} =
  # The query table keeps this reference alive until processReply returns.
  let entry {.cursor.} = cast[SystemLookup](ctx)
  const moreComing = 1'u32
  const add = 2'u32
  if error != 0:
    entry.error = error
    entry.done = true
    return
  if address != nil and
      cast[ptr Sockaddr_in](address).sin_family == entry.family.TSa_Family:
    let size = if entry.family == AF_INET6: sizeof(Sockaddr_in6) else: sizeof(Sockaddr_in)
    let ip = extractEndpoint(address, size.SockLen)[0]
    if ip.len > 0:
      # DNS-SD can withdraw an answer later in the same batch. The same
      # address on a second interface remains usable.
      let index = entry.records.find((ip, iface))
      if (flags and add) != 0:
        if index < 0: entry.records.add((ip, iface))
      elif index >= 0:
        entry.records.delete(index)
  entry.done = (flags and moreComing) == 0

proc currentAnswers(entry: SystemLookup): seq[string] =
  for record in entry.records:
    if record.ip notin result: result.add(record.ip)

proc close(entry: SystemLookup) =
  entry.timer.cancel()
  if entry.fd >= 0:
    entry.owner.loop.unregister(entry.fd)
    entry.fd = -1
  if entry.service != nil:
    releaseService(entry.service)
    entry.service = nil
  entry.owner.loop = nil

proc watchService(entry: SystemLookup) =
  entry.owner.loop.registerRead(entry.fd, proc() =
    if entry.service == nil or entry.future.finished: return
    entry.owner.loop.disarm(entry.fd)
    let status = processReply(entry.service)
    if status != 0: entry.error = status
    if entry.error != 0 or entry.done:
      # The awaiting continuation may immediately start another query or
      # even destroy this runtime. Retire the descriptor before waking it.
      finishSystemQuery(entry.owner, cast[pointer](entry.future))
      if entry.records.len > 0:
        entry.future.complete(entry.currentAnswers())
      else:
        entry.future.fail(newException(DnsError,
          "No addresses for '" & entry.name & "' (DNS-SD " & $entry.error & ")"))
    else:
      entry.watchService()
  )

proc start(entry: SystemLookup) =
  let protocol = if entry.family == AF_INET6: 2'u32 else: 1'u32
  let status = getServiceAddress(addr entry.service, 0, 0, protocol,
    entry.name.cstring, cast[DnsServiceReply](receiveAddress), cast[pointer](entry))
  if status != 0:
    entry.service = nil
    finishSystemQuery(entry.owner, cast[pointer](entry.future))
    entry.future.fail(newException(DnsError,
      "DNS-SD lookup failed for '" & entry.name & "' (" & $status & ")"))
    return
  entry.fd = int(serviceSocket(entry.service))
  if entry.fd < 0:
    finishSystemQuery(entry.owner, cast[pointer](entry.future))
    entry.future.fail(newException(DnsError, "DNS-SD did not return a socket"))
    return
  entry.watchService()
