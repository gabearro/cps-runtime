## Run the real request and renewal paths against an ephemeral loopback socket.
## Construct the manager directly so no interface or gateway lookup runs.
include cps/io/nat
import cps/io/timeouts

proc checkIdle() =
  let loop = getEventLoop()
  discard loop.poll()
  doAssert loop.userIoHandleCount == 0 and not loop.hasWork()

proc fixture(): UdpSocket =
  result = newUdpSocket()
  result.bindAddr("127.0.0.1", 0)

proc manager(server: UdpSocket, protocol = npNatPmp): NatManager =
  NatManager(protocol: protocol, gatewayIp: "127.0.0.1", localIp: "127.0.0.1",
             gatewayAddr: parseGatewayAddr("127.0.0.1"), gatewayPort: server.localPort())

proc receive(server: UdpSocket): Datagram =
  runCps(withTimeout(server.recvFrom(512), 1_000))

proc pmpResponse(server: UdpSocket, packet: Datagram, lifetime: uint32,
                 assigned = 0'u16, resultCode = 0'u16) =
  doAssert packet.data.len == 12 and packet.data[0] == '\0'
  var response = newString(16)
  response[1] = char(packet.data[1].byte + 128)
  putU16BE(response, 2, resultCode)
  putU32BE(response, 4, 1)
  putU16BE(response, 8, getU16BE(packet.data, 4))
  putU16BE(response, 10, if assigned == 0: getU16BE(packet.data, 6) else: assigned)
  putU32BE(response, 12, lifetime)
  doAssert server.trySendToAddr(response, "127.0.0.1", packet.port)

proc checkStopped(mgr: NatManager, stopping: CpsVoidFuture) =
  runCps(withTimeout(stopping, 1_000))
  stopping.read()
  doAssert mgr.isShuttingDown and mgr.sock == nil
  doAssert mgr.renewalDone == nil and mgr.mappings.len == 0
  doAssert mgr.pendingAdds.len == 0
  doAssert mgr.pendingPmp.len == 0 and mgr.pendingPcp.len == 0

proc testWakeRenewal() =
  let mgr = NatManager()
  let abandoned = mgr.startRenewal()
  abandoned.cancel()
  doAssert mgr.renewalDone == nil
  checkIdle()
  let running = mgr.startRenewal()
  doAssert not running.finished
  mgr.checkStopped(mgr.shutdown())
  doAssert running.finished and not running.hasError
  checkIdle()
  echo "PASS: shutdown interrupts a 30-second renewal wait"

proc testPendingRequests() =
  let server = fixture()
  let mgr = manager(server)
  let packet = natPmpBuildExternalAddrRequest()
  let first = natPmpRequest(mgr, packet, NatPmpOpExternalAddr, 0)
  discard receive(server)
  let duplicate = natPmpRequest(mgr, packet, NatPmpOpExternalAddr, 0)
  doAssert duplicate.finished and duplicate.hasError and not first.finished
  first.cancel()
  doAssert mgr.pendingPmp.len == 0

  # Reusing the key must work after cancelling, and shutdown must settle
  # all outstanding responses even when the gateway never answers.
  let retry = natPmpRequest(mgr, packet, NatPmpOpExternalAddr, 0)
  let nonce = default(array[12, byte])
  let map = pcpBuildMapRequest(mgr.localIp, mpTcp, 6881, 6881, 60, nonce)
  let pcp = pcpRequest(mgr, map, nonce)
  discard receive(server)
  discard receive(server)
  doAssert mgr.pendingPmp.len == 1 and mgr.pendingPcp.len == 1
  mgr.checkStopped(mgr.shutdown())
  doAssert retry.finished and retry.hasError and pcp.finished and pcp.hasError
  let late = natPmpRequest(mgr, packet, NatPmpOpExternalAddr, 0)
  doAssert late.finished and late.hasError and mgr.sock == nil
  server.close()
  checkIdle()
  echo "PASS: cancellation releases request keys and shutdown wakes both protocols"

proc testShortLease() =
  let server = fixture()
  let mgr = manager(server)
  let adding = mgr.addMapping(mpTcp, 6881, 6881)
  server.pmpResponse(server.receive(), 1)
  let mapping = runCps(withTimeout(adding, 1_000))
  doAssert mapping.isActive and mgr.renewalDelayMs(false) <= 501
  let running = mgr.startRenewal()
  let packet = server.receive()
  doAssert getU32BE(packet.data, 8) == 1
  let response = mgr.pendingPmp[pmpPcpKey(NatPmpOpMapTcp, 6881)]
  server.pmpResponse(packet, 120)
  discard runCps(withTimeout(response, 1_000))
  doAssert mapping.lifetime == 120 and mapping.isActive

  let stopping = mgr.shutdown()
  let again = mgr.shutdown()
  let deletion = server.receive()
  doAssert getU32BE(deletion.data, 8) == 0
  server.pmpResponse(deletion, 0)
  mgr.checkStopped(stopping)
  doAssert mgr.shutdownError.len == 0
  doAssert again.finished and not again.hasError and running.finished
  doAssert not mapping.isActive
  server.close()
  checkIdle()
  echo "PASS: short leases renew before expiry and concurrent shutdown deletes once"

proc testQueuedGrant() =
  for cancelCaller in [false, true]:
    let server = fixture()
    let mgr = manager(server)
    let adding = mgr.addMapping(mpTcp, 6881)
    let request = server.receive()
    var stopping: CpsVoidFuture
    if cancelCaller:
      adding.cancel()
      # The ordinary retry deadline (250 ms) falls between the shutdown
      # request and a grant arriving within its 150 ms grace period.
      discard getEventLoop().registerTimer(180, proc() = stopping = mgr.shutdown())
      discard getEventLoop().registerTimer(270, proc() = server.pmpResponse(request, 120, 16881))
    else:
      # The gateway installed the rule, but the client has yet to read its reply.
      server.pmpResponse(request, 120, 16881)
      doAssert mgr.mappings.len == 0
      stopping = mgr.shutdown()
    let deletion = server.receive()
    doAssert stopping != nil and not stopping.finished
    doAssert getU16BE(deletion.data, 4) == 6881 and getU32BE(deletion.data, 8) == 0
    doAssert mgr.mappings.len == 1 and mgr.mappings[0].externalPort == 16881
    let lease = mgr.mappings[0]
    server.pmpResponse(deletion, 0)
    mgr.checkStopped(stopping)
    doAssert adding.finished and adding.isCancelled == cancelCaller
    doAssert not lease.isActive and mgr.shutdownError.len == 0
    server.close()
    checkIdle()
  echo "PASS: shutdown removes a queued grant even after the caller cancels"

proc testUnconfirmedGrant() =
  let server = fixture()
  let mgr = manager(server)
  let adding = mgr.addMapping(mpUdp, 6881)
  discard server.receive()
  mgr.checkStopped(mgr.shutdown())
  doAssert adding.finished and adding.hasError and mgr.shutdownError.len > 0
  server.close()
  checkIdle()
  echo "PASS: shutdown bounds an unanswered add and reports its uncertain outcome"

proc testRejectedRemoval() =
  let innerSocket = fixture()
  let outerSocket = fixture()
  let inner = manager(innerSocket)
  let outer = manager(outerSocket)
  inner.outerMgr = outer
  let adding = inner.addMapping(mpTcp, 6881)
  innerSocket.pmpResponse(innerSocket.receive(), 120, 16881)
  outerSocket.pmpResponse(outerSocket.receive(), 120, 26881)
  let local = runCps(withTimeout(adding, 1_000))
  let upstream = outer.mappings[0]
  let stopping = inner.shutdown()
  outerSocket.pmpResponse(outerSocket.receive(), 0, resultCode = 2)
  innerSocket.pmpResponse(innerSocket.receive(), 0, resultCode = 2)
  inner.checkStopped(stopping)
  doAssert not local.isActive and not upstream.isActive
  doAssert "TCP port 26881" in outer.shutdownError
  doAssert outer.shutdownError in inner.shutdownError and "TCP port 16881" in inner.shutdownError
  let detail = inner.shutdownError
  inner.checkStopped(inner.shutdown())
  doAssert inner.shutdownError == detail
  innerSocket.close()
  outerSocket.close()
  checkIdle()
  echo "PASS: upstream and local deletion failures survive repeated shutdown"

proc testChainedRemap() =
  let innerSocket = fixture()
  let outerSocket = fixture()
  let inner = manager(innerSocket)
  let outer = manager(outerSocket)
  inner.doubleNat = true
  inner.outerMgr = outer
  outer.externalIp = "203.0.113.42"
  let adding = inner.addMapping(mpTcp, 6881, 6881, 120)
  innerSocket.pmpResponse(innerSocket.receive(), 120, 16881)
  let first = outerSocket.receive()
  doAssert getU16BE(first.data, 4) == 16881
  outerSocket.pmpResponse(first, 120, 26881)
  let lease = runCps(withTimeout(adding, 1_000))
  let previous = outer.mappings[0]
  doAssert previous.isActive and previous.externalPort == 26881

  # A gateway reboot can replace the port as part of a normal renewal.
  lease.createdAt -= 61
  let renewal = inner.renewAllDue()
  innerSocket.pmpResponse(innerSocket.receive(), 120, 17881)
  let obsolete = outerSocket.receive()
  doAssert getU16BE(obsolete.data, 4) == 16881 and getU32BE(obsolete.data, 8) == 0
  outerSocket.pmpResponse(obsolete, 0)
  let replacement = outerSocket.receive()
  doAssert getU16BE(replacement.data, 4) == 17881 and getU16BE(replacement.data, 6) == 26881
  doAssert getU32BE(replacement.data, 8) == 120
  outerSocket.pmpResponse(replacement, 0) # Refuse the new outer grant once.
  runCps(withTimeout(renewal, 1_000))
  renewal.read()
  doAssert lease.externalPort == 17881 and lease.isActive
  doAssert not previous.isActive and outer.mappings.len == 0

  let retry = inner.renewAllDue()
  let request = outerSocket.receive()
  doAssert getU16BE(request.data, 4) == 17881
  outerSocket.pmpResponse(request, 120, 27881)
  runCps(withTimeout(retry, 1_000))
  retry.read()
  doAssert outer.mappings.len == 1 and outer.mappings[0].isActive
  doAssert outer.mappings[0].internalPort == lease.externalPort
  doAssert outer.mappings[0].externalPort == 27881
  let stopping = inner.shutdown()
  let removeOuter = outerSocket.receive()
  doAssert getU16BE(removeOuter.data, 4) == 17881 and getU32BE(removeOuter.data, 8) == 0
  outerSocket.pmpResponse(removeOuter, 0)
  let removeInner = innerSocket.receive()
  doAssert getU16BE(removeInner.data, 4) == 6881 and getU32BE(removeInner.data, 8) == 0
  innerSocket.pmpResponse(removeInner, 0)
  inner.checkStopped(stopping)
  doAssert outer.isShuttingDown and outer.mappings.len == 0 and outer.sock == nil
  innerSocket.close()
  outerSocket.close()
  checkIdle()
  echo "PASS: a new inner port retires the old upstream lease and repairs a refused remap"

proc testShutdownDuringRenewal() =
  let server = fixture()
  let mgr = manager(server, npPcp)
  let expired = NatMapping(natProto: npPcp, proto: mpUdp, internalPort: 6881,
                           externalPort: 6881, lifetime: 30, createdAt: epochTime() - 31)
  doAssert not expired.isActive
  mgr.mappings.add expired
  let running = mgr.startRenewal()
  let renewal = server.receive()
  doAssert getU32BE(renewal.data, 4) == 30
  let stopping = mgr.shutdown()
  let deletion = server.receive()
  doAssert getU32BE(deletion.data, 4) == 0
  doAssert renewal.data[24 .. 35] == deletion.data[24 .. 35]
  # Drop the response. A shutdown delete gets a bounded wait, never the
  # ordinary multi-second exponential retry schedule.
  mgr.checkStopped(stopping)
  doAssert "UDP port 6881" in mgr.shutdownError and "timed out" in mgr.shutdownError
  doAssert running.finished and not running.hasError
  server.close()
  checkIdle()
  echo "PASS: shutdown interrupts a pending PCP renewal before bounded deletion"

proc testStaleDeletion() =
  # A zero-lifetime NAT-PMP request names the internal port only. A
  # reassigned lease must not be deleted on the strength of the old port.
  for scenario in ["expired", "reboot", "expired before reboot", "renewing"]:
    let server = fixture()
    let mgr = manager(server)
    let adding = mgr.addMapping(mpTcp, 6881)
    server.pmpResponse(server.receive(), 120, 16881)
    let lease = runCps(withTimeout(adding, 1_000))
    if scenario != "reboot": lease.createdAt -= 121
    if scenario in ["reboot", "expired before reboot"]: mgr.checkPmpEpoch(0)
    if scenario == "renewing":
      discard mgr.startRenewal()
      let renewal = server.receive()
      doAssert getU32BE(renewal.data, 8) == 120
    doAssert not lease.isActive
    let extra = server.recvFrom(512)
    mgr.checkStopped(mgr.shutdown())
    doAssert not extra.finished, "Unexpected delete after " & scenario
    extra.cancel()
    if scenario in ["reboot", "renewing"]:
      doAssert "TCP port 16881" in mgr.shutdownError
    else:
      doAssert mgr.shutdownError.len == 0
    server.close()
    checkIdle()
  echo "PASS: stale NAT-PMP leases stay untouched and unconfirmed renewals are reported"

proc testPermanentLease() =
  let mgr = NatManager()
  let mapping = NatMapping(natProto: npUpnpIgd, proto: mpTcp, internalPort: 6881,
                           externalPort: 6881, lifetime: 0, createdAt: epochTime())
  mgr.mappings.add mapping
  doAssert mapping.isActive and mgr.renewalDelayMs(false) == 30_000
  mapping.natProto = npPcp
  doAssert not mapping.isActive
  echo "PASS: only a permanent UPnP lease stays active with zero lifetime"

proc testGrantIdentity() =
  let mgr = NatManager(protocol: npPcp)
  let nonce = default(array[12, byte])
  var response = pcpBuildMapRequest("127.0.0.1", mpTcp, 6881, 6971, 120, nonce)
  response[1] = char(0x81)
  let address = ipv4MappedIpv6("100.64.1.2")
  copyMem(addr response[44], unsafeAddr address[0], address.len)
  for offset in [0, 1, 3, 4, 24, 36, 40, 42]:
    var wrong = response
    case offset
    of 4: putU32BE(wrong, 4, 0)
    of 42: putU16BE(wrong, 42, 0)
    else: wrong[offset] = char(wrong[offset].byte xor 1)
    doAssertRaises(NatError):
      discard validatePcpGrant(mgr, wrong, mpTcp, 6881, nonce)
    doAssert mgr.externalIp.len == 0 and not mgr.doubleNat
  let grant = validatePcpGrant(mgr, response, mpTcp, 6881, nonce)
  doAssert grant.externalPort == 6971 and mgr.doubleNat and mgr.externalIp == "100.64.1.2"

  mgr.protocol = npNatPmp
  var pmp = newString(16)
  pmp[1] = char(130)
  putU16BE(pmp, 8, 6881)
  putU16BE(pmp, 10, 6971)
  putU32BE(pmp, 12, 120)
  for offset in [0, 1, 3, 8, 10, 12]:
    var wrong = pmp
    case offset
    of 10: putU16BE(wrong, 10, 0)
    of 12: putU32BE(wrong, 12, 0)
    else: wrong[offset] = char(wrong[offset].byte xor 1)
    doAssertRaises(NatError):
      discard validatePmpGrant(mgr, wrong, mpTcp, 6881)
  doAssert validatePmpGrant(mgr, pmp, mpTcp, 6881).externalPort == 6971
  echo "PASS: mismatched NAT-PMP and PCP grants are rejected before publication"

testWakeRenewal()
testPendingRequests()
testShortLease()
testQueuedGrant()
testUnconfirmedGrant()
testRejectedRemoval()
testChainedRemap()
testShutdownDuringRenewal()
testStaleDeletion()
testPermanentLease()
testGrantIdentity()
