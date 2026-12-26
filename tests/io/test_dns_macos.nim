## Run on macOS with -d:cpsDnsSystemFallback. All queries stay on localhost.
when defined(macosx) and defined(cpsDnsSystemFallback):
  include cps/io/dns
  import cps/mt

  proc assertIdle() =
    let loop = getEventLoop()
    let state = dnsState(loop)
    doAssert state.pending.len == 0 and state.systemPending.len == 0
    doAssert state.sock4 == nil and state.sock6 == nil
    doAssert loop.userIoHandleCount() == 0

  proc fixture(server: UdpSocket) =
    let state = dnsState(getEventLoop())
    state.hostsLoaded = true
    state.hosts.clear()
    state.nameservers = @[Nameserver(address: "127.0.0.1",
      family: AF_INET, port: server.localPort())]

  proc addressChanges() =
    let entry = SystemLookup(family: AF_INET)
    proc deliver(ip: string, iface, flags: uint32) =
      var sa: Sockaddr_storage
      discard fillSockaddrIp(ip, 0, AF_INET, sa)
      receiveAddress(nil, flags, iface, 0, nil, cast[ptr SockAddr](addr sa),
                     30, cast[pointer](entry))
    const addMore = 3'u32
    deliver("127.0.0.1", 1, addMore)
    deliver("127.0.0.1", 2, addMore)
    deliver("127.0.0.2", 1, addMore)
    doAssert not entry.done and entry.currentAnswers() == @["127.0.0.1", "127.0.0.2"]
    deliver("127.0.0.1", 1, 1) # Remove from only the first interface.
    doAssert entry.currentAnswers() == @["127.0.0.1", "127.0.0.2"]
    deliver("127.0.0.1", 2, 0)
    doAssert entry.done and entry.currentAnswers() == @["127.0.0.2"]
    echo "PASS: withdrawn addresses are excluded from DNS-SD results"

  proc nestedReset() =
    let loop = getEventLoop()
    let state = dnsState(loop)
    let wire = newCpsFuture[DnsResponse]()
    state.pending[1] = wire
    let native = newCpsFuture[seq[string]]()
    let entry = SystemLookup(owner: QueryOwner(loop: loop), future: native, fd: -1)
    state.systemPending[cast[pointer](native)] = entry
    entry.timer = loop.registerTimer(0, systemExpiry(entry))
    wire.addCallback(proc() = loop.poll())
    resetDnsResolver()
    doAssert native.isCancelled, "a nested poll delivered an expired lookup during reset"
    assertIdle()
    echo "PASS: reset disarms DNS-SD before notifying UDP waiters"

  proc resetBeforeFallback() =
    # Reset during timeout cancellation, before the fallback step resumes.
    let wire = newCpsFuture[seq[string]]()
    wire.addCallbackOn(default(RuntimeHandle), proc() = resetDnsResolver())
    let lookup = resolveWithFallback("localhost", AF_INET, wire)
    try:
      discard runCps(withTimeout(lookup, 2000))
      doAssert false, "an old lookup started DNS-SD after reset"
    except CancellationError:
      discard
    doAssert wire.isCancelled
    assertIdle()
    echo "PASS: a queued timeout cannot restart resolution after reset"

  proc wireFirst() =
    let server = newUdpSocket()
    defer: server.close()
    server.bindAddr("127.0.0.1", 0)
    fixture(server)
    for negative in [false, true]:
      let request = asyncResolve("localhost")
      let packet = runCps(withTimeout(server.recvFrom(512), 1000))
      var reply = packet.data
      reply[2] = '\x81'
      reply[3] = if negative: '\x83' else: '\x80'
      if not negative:
        reply[7] = '\x01'
        reply.add("\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x1e\x00\x04\x7f\x00\x00\x02")
      doAssert server.trySendToAddr(reply, "127.0.0.1", packet.port)
      if negative:
        try:
          discard runCps(request)
          doAssert false, "NXDOMAIN must not trigger the system resolver"
        except DnsError:
          discard
      else:
        doAssert runCps(request) == @["127.0.0.2"]
      assertIdle()
    resetDnsResolver()
    echo "PASS: CPS DNS answers and NXDOMAIN take precedence"

  proc cancelQueries() =
    for i in 0 ..< 20:
      let fut = systemResolve("localhost", AF_INET)
      doAssert dnsState(getEventLoop()).systemPending.len == 1
      if i mod 2 == 0: fut.cancel()
      else: resetDnsResolver()
      doAssert fut.finished and fut.hasError
      assertIdle()
    echo "PASS: native lookup cancellation, reset, and descriptor reuse"

  proc exitWithLookup() {.thread.} =
    {.cast(gcsafe).}:
      let rt = newCurrentThreadRuntime()
      withRuntime(rt.toHandle()):
        let query = systemResolve("localhost", AF_INET)
        doAssert not query.finished

  proc checkWorkerExit() =
    proc nextFreeFd(): cint =
      result = posix.open("/dev/null", O_RDONLY)
      doAssert result >= 0 and posix.close(result) == 0
    let first = nextFreeFd()
    when defined(cpsRuntimeStats):
      let before = getRuntimeStats()
    for i in 1..4:
      var worker: Thread[void]
      createThread(worker, exitWithLookup)
      joinThread(worker)
      doAssert nextFreeFd() == first
    when defined(cpsRuntimeStats):
      let after = getRuntimeStats()
      doAssert after.callbackNodesAllocated - before.callbackNodesAllocated ==
               after.callbackNodesFreed - before.callbackNodesFreed
    echo "PASS: worker exit retires native lookup and selector"

  proc stalledWire(): CpsVoidFuture {.cps.} =
    let server = newUdpSocket()
    defer: server.close()
    server.bindAddr("127.0.0.1", 0)
    fixture(server)
    let ipv4 = resolve("localhost")
    let ipv6 = asyncResolve("localhost", Port(0), AF_INET6)
    let a = await withTimeout(ipv4, 4000)
    let aaaa = await withTimeout(ipv6, 4000)
    doAssert "127.0.0.1" in a and "::1" in aaaa
    doAssert "127.0.0.1" in cacheLookup(getDnsCache(), "localhost", AF_INET)
    doAssert dnsState(getEventLoop()).systemPending.len == 0
    doAssert dnsState(getEventLoop()).pending.len == 0
    resetDnsResolver()

  proc runStalled() =
    let finished = withTimeout(stalledWire(), 6000)
    runCps(finished)
    finished.read()

  addressChanges()
  nestedReset()
  resetBeforeFallback()
  wireFirst()
  cancelQueries()
  checkWorkerExit()
  runStalled()
  assertIdle()
  echo "PASS: dual-stack DNS-SD fallback and cache on single-thread runtime"
  let runtimeLoop = initMtRuntime(numWorkers = 1, numBlockingThreads = 1)
  try:
    runStalled()
  finally:
    shutdownMtRuntime(runtimeLoop)
  echo "PASS: stalled UDP lookup recovers on one CPS worker"

  when declared(tryDeferSocketRelease):
    import std/atomics
    var workerStarted, releaseWorker, gateExpired: Atomic[bool]

    proc checkDeferredClose(capacity, expected: int) =
      let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 1,
                               maxBlockingQueue = capacity)
      var held: seq[cint]
      workerStarted.store(false)
      releaseWorker.store(false)
      gateExpired.store(false)
      try:
        # Keep the pool occupied so we can inspect ownership before close(2).
        discard spawnBlocking(proc() {.gcsafe.} =
          workerStarted.store(true)
          for i in 0 ..< 5000:
            if releaseWorker.load(): return
            sleep(1)
          gateExpired.store(true))
        for i in 0 ..< 2000:
          if workerStarted.load(): break
          sleep(1)
        doAssert workerStarted.load()
        let server = newUdpSocket()
        defer: server.close()
        server.bindAddr("127.0.0.1", 0)
        let ns = Nameserver(address: "127.0.0.1", family: AF_INET,
                            port: server.localPort())
        for i in 0 .. expected:
          let request = queryNameserver("localhost", TypeA, ns, 1000)
          let packet = runCps(withTimeout(server.recvFrom(512), 1000))
          let fd = cint(dnsState(loop).sock4.fd)
          var reply = packet.data
          reply[2] = '\x81'
          reply[3] = '\x80'
          doAssert server.trySendToAddr(reply, "127.0.0.1", packet.port)
          doAssert runCps(request).rcode == 0
          # Delivery retires the socket inside the receive callback. Even
          # while the fd is open, it must not be rearmed after that callback.
          assertIdle()
          if i < expected:
            held.add(fd)
            doAssert posix.fcntl(fd, posix.F_GETFD) >= 0
          else:
            # At either limit the caller closes the descriptor immediately.
            doAssert posix.fcntl(fd, posix.F_GETFD) == -1
        doAssert loop.socketReleaseLoad() == (expected, 0, capacity)
        doAssert not loop.tryAcquireSocketCredit(256, 256)
        doAssert not gateExpired.load()
      finally:
        releaseWorker.store(true)
        shutdownMtRuntime(loop)
      for fd in held:
        doAssert posix.fcntl(fd, posix.F_GETFD) == -1
      echo "PASS: DNS selector cleanup, bounded close admission and shutdown at ", expected

    checkDeferredClose(2, 2)
    checkDeferredClose(32, 32)
