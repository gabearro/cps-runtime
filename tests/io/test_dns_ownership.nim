## Private resolver fixture. Use ephemeral loopback ports so no system DNS
## configuration, public nameserver, or privileged port is needed.
include cps/io/dns
import cps/io/timeouts
import cps/mt
import std/[atomics, monotimes]

const TestHost = "backend.example.test"

proc fixture(): UdpSocket =
  result = newUdpSocket()
  result.bindAddr("127.0.0.1", 0)

proc nameserver(server: UdpSocket): Nameserver =
  Nameserver(address: "127.0.0.1", family: AF_INET, port: server.localPort())

proc answer(server: UdpSocket, packet: Datagram, lastOctet: int) =
  var data = packet.data
  data[2] = '\x81'
  data[3] = '\x80'
  data[7] = '\x01'
  data.add("\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x1e\x00\x04\x7f\x00\x00")
  data.add(char(lastOctet))
  doAssert server.trySendToAddr(data, "127.0.0.1", packet.port)

proc receive(server: UdpSocket): Datagram =
  runCps(withTimeout(server.recvFrom(512), 1000))

proc checkIdle() =
  let loop = getEventLoop()
  let state = dnsState(loop)
  doAssert state.pending.len == 0
  doAssert state.sock4 == nil and state.sock6 == nil and state.active == nil
  doAssert loop.userIoHandleCount() == 0

proc testMultipleLoops() =
  let server = fixture()
  defer: server.close()
  let a = newCurrentThreadRuntime()
  let b = newCurrentThreadRuntime()
  var first, second: CpsFuture[seq[string]]
  withRuntime(a.toHandle()):
    let state = dnsState(getEventLoop())
    state.rng = initXorShift32(1)
    state.nameservers = @[server.nameserver()]
    cacheStore(getDnsCache(), TestHost, AF_INET, @["127.0.0.99"])
    first = resolveWithCname(TestHost, TypeA)
  let packetA = receive(server)
  withRuntime(b.toHandle()):
    let state = dnsState(getEventLoop())
    state.rng = initXorShift32(1)
    state.nameservers = @[server.nameserver()]
    doAssert cacheLookup(getDnsCache(), TestHost, AF_INET).len == 0
    second = resolveWithCname(TestHost, TypeA)
  let packetB = receive(server)
  doAssert packetA.data == packetB.data  # Force an identical transaction ID.
  doAssert packetA.port != packetB.port
  answer(server, packetB, 2)
  withRuntime(b.toHandle()):
    doAssert runCps(second) == @["127.0.0.2"]
    resetDnsResolver()
    checkIdle()
  doAssert not first.finished
  answer(server, packetA, 1)
  withRuntime(a.toHandle()):
    doAssert runCps(first) == @["127.0.0.1"]
    doAssert cacheLookup(getDnsCache(), TestHost, AF_INET) == @["127.0.0.99"]
    resetDnsResolver()
    checkIdle()
  echo "PASS: independent DNS sockets, IDs, resets and caches on two runtimes"

proc testResetDuringCleanup() =
  let server = fixture()
  defer: server.close()
  let ns = server.nameserver()
  let state = dnsState(getEventLoop())
  var replacement: CpsFuture[DnsResponse]
  state.rng = initXorShift32(42)
  let first = queryNameserver(TestHost, TypeA, ns, 1000)
  let second = queryNameserver(TestHost, TypeA, ns, 1000)
  let old = receive(server)
  discard receive(server)
  first.addCallback(proc() =
    state.rng = initXorShift32(42)
    replacement = queryNameserver(TestHost, TypeA, ns, 1000))
  resetDnsResolver()
  doAssert first.hasError and second.hasError
  doAssert replacement != nil and not replacement.finished
  let fresh = receive(server)
  doAssert fresh.data == old.data
  answer(server, fresh, 3)
  doAssert parseIpv4(runCps(replacement).answers[0].rdata) == "127.0.0.3"
  checkIdle()
  echo "PASS: reset detaches pending queries before reentrant cancellation"

proc testCancellation() =
  let server = fixture()
  defer: server.close()
  let state = dnsState(getEventLoop())
  state.nameservers = @[server.nameserver()]
  let active = resolveWithCname(TestHost, TypeA)
  doAssert state.pending.len == 1
  active.cancel()
  checkIdle()
  # Never read the system hosts file or let a fallback timer run.
  state.hostsLoaded = true
  let publicRequest = resolve(TestHost)
  doAssert state.pending.len == 1
  publicRequest.cancel()
  checkIdle()
  let timed = queryNameserver(TestHost, TypeA, server.nameserver(), 0)
  getEventLoop().poll()
  doAssert timed.hasError and timed.getError() of TimeoutError
  checkIdle()
  let early = newCpsFuture[DnsResponse]()
  early.cancel()
  startQuery(early, TestHost, TypeA, server.nameserver(), default(TimerHandle))
  checkIdle()
  resetDnsResolver()
  echo "PASS: cancellation and timeout retire pending DNS queries and sockets"

when not UseSystemFallback:
  proc testPublicCache() =
    let server = fixture()
    defer: server.close()
    let state = dnsState(getEventLoop())
    state.hostsLoaded = true
    state.nameservers = @[server.nameserver()]
    let request = resolve(TestHost)
    answer(server, receive(server), 4)
    doAssert runCps(request) == @["127.0.0.4"]
    let cached = resolve(TestHost)
    doAssert cached.finished and cached.read() == @["127.0.0.4"]
    resetDnsResolver()
    doAssert cacheLookup(getDnsCache(), TestHost, AF_INET).len == 0
    checkIdle()
    echo "PASS: public resolve caches the local response and reset clears it"

when defined(posix):
  proc exitWithQuery(port: int) {.thread.} =
    {.cast(gcsafe).}:
      let rt = newCurrentThreadRuntime()
      withRuntime(rt.toHandle()):
        let ns = Nameserver(address: "127.0.0.1", family: AF_INET, port: port)
        let pending = queryNameserver(TestHost, TypeA, ns, 10000)
        doAssert not pending.finished

  proc testWorkerExit() =
    let server = fixture()
    defer: server.close()
    proc nextFreeFd(): cint =
      let fd = posix.open("/dev/null", O_RDONLY)
      doAssert fd >= 0
      doAssert posix.close(fd) == 0
      fd
    let firstFree = nextFreeFd()
    when defined(cpsRuntimeStats):
      let before = getRuntimeStats()
    var worker: Thread[int]
    createThread(worker, exitWithQuery, server.localPort())
    joinThread(worker)
    doAssert nextFreeFd() == firstFree
    when defined(cpsRuntimeStats):
      let after = getRuntimeStats()
      doAssert after.callbackNodesAllocated - before.callbackNodesAllocated ==
               after.callbackNodesFreed - before.callbackNodesFreed
    echo "PASS: worker exit retires DNS socket and selector with an outstanding query"

const WorkerCount = 4
var completed: Atomic[int]

proc setupWorker(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let server = fixture()
    let state = dnsState(getEventLoop())
    state.rng = initXorShift32(1)
    state.nameservers = @[server.nameserver()]
    cacheStore(getDnsCache(), TestHost, AF_INET, @[$worker])
    let request = resolveWithCname(TestHost, TypeA)
    let packet = server.recvFrom(512)
    packet.addCallback(proc() =
      answer(server, packet.read(), worker + 1)
      server.close())
    request.addCallback(proc() =
      if currentWorkerId == worker and not request.hasError and
         cacheLookup(getDnsCache(), TestHost, AF_INET) == @[$worker] and
         request.read() == @["127.0.0." & $(worker + 1)]:
        checkIdle()
        discard completed.fetchOr(1 shl worker, moAcquireRelease))

proc testWorkers() =
  let loop = initMtRuntime(numWorkers = WorkerCount)
  defer: shutdownMtRuntime(loop)
  currentRuntime().runtime.startMtIoShards(setupWorker)
  let deadline = getMonoTime() + initDuration(seconds = 3)
  const AllWorkers = (1 shl WorkerCount) - 1
  while completed.load(moAcquire) != AllWorkers and getMonoTime() < deadline:
    sleep(1)
  doAssert completed.load(moAcquire) == AllWorkers
  echo "PASS: concurrent DNS resolution on four worker-owned reactors"
  when compileOption("gc", "atomicArc"):
    let server = fixture()
    defer: server.close()
    let request = queryNameserver(TestHost, TypeA, server.nameserver(), 1000)
    let cancelled = spawnBlocking(proc(): bool {.gcsafe.} =
      {.cast(gcsafe).}:
        request.cancel()
        return request.isCancelled)
    doAssert runCps(cancelled)
    loop.poll()
    checkIdle()
    echo "PASS: cancellation on a blocking worker retires the reactor's pending query"

testMultipleLoops()
testResetDuringCleanup()
testCancellation()
when not UseSystemFallback:
  testPublicCache()
when defined(posix):
  testWorkerExit()
testWorkers()
