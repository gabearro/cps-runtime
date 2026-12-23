## Run with nim c -r -d:release benchmarks/bench_udp_burst.nim.
## Replenish a private loopback UDP backlog and time how long a second
## descriptor waits for service. Compare total time for the same work.

import std/[monotimes, nativesockets, strutils, times]
from std/posix import pipe, read, write, close
import cps/eventloop
import cps/io/udp

proc measure(burst: int) =
  const Initial = 64
  const Total = 8192
  let packet = repeat('u', 1400)
  let loop = getEventLoop()
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.localPort()
  let sender = newUdpSocket()
  var fds: array[2, cint]
  doAssert posix.pipe(fds) == 0
  var received, servicedAt: int
  var posted, serviced: MonoTime
  var ok = true
  loop.registerRead(fds[0], proc() =
    var command: char
    let n = posix.read(fds[0], addr command, 1)
    if n != 1 or command != 'q': ok = false
    serviced = getMonoTime()
    servicedAt = received
    loop.unregister(fds[0])
  )
  proc receive(data: string, address: Sockaddr_storage, length: SockLen) =
    inc received
    if data != packet: ok = false
    if received == 1:
      var command = 'q'
      posted = getMonoTime()
      if posix.write(fds[1], addr command, 1) != 1: ok = false
    if received <= Total - Initial and not sender.trySendToAddr(packet, "127.0.0.1", port):
      ok = false

  if burst == 0: receiver.onRecv(1500, receive)
  else: receiver.onRecvBurst(1500, burst, receive)
  for i in 0 ..< Initial:
    doAssert sender.trySendToAddr(packet, "127.0.0.1", port)
  let started = getMonoTime()
  while (received < Total or servicedAt == 0) and (getMonoTime() - started).inSeconds < 5:
    discard loop.poll()
  let elapsed = (getMonoTime() - started).inMicroseconds
  receiver.close()
  sender.close()
  discard posix.close(fds[0])
  discard posix.close(fds[1])
  doAssert ok and received == Total and servicedAt > 0
  echo "burst=", burst, " packets=", received, " command_at=", servicedAt,
       " command_us=", (serviced - posted).inMicroseconds, " total_us=", elapsed

measure(0)
measure(64)
