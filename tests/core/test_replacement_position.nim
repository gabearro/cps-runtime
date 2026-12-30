## A fresh socket must not inherit the queue position of an unregistered
## socket merely because the operating system reused its descriptor number.
import cps/eventloop
from cps/eventloop {.all.} as testLoop import NativeSockets

when NativeSockets and defined(linux):
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close,
    dup2

  type Pair = array[2, cint]

  proc openPair(): Pair =
    doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, result) == 0
    for fd in result:
      setBlocking(SocketHandle(fd), false)

  proc send(fd: cint, value: char) =
    var b = value
    doAssert write(fd, addr b, 1) == 1

  proc receive(fd: cint, expected: char) =
    var b: char
    doAssert read(fd, addr b, 1) == 1 and b == expected

  let loop = newEventLoop()
  var old = openPair()
  var fresh = openPair()
  let peer = openPair()
  var order: seq[int]

  proc oldReady() = doAssert false, "retired registration ran"
  proc freshReady() =
    receive(old[0], 'f')
    order.add(1)
    loop.unregister(old[0].int)
  proc peerReady() =
    receive(peer[0], 'p')
    order.add(2)
    loop.unregister(peer[0].int)

  # Initial registration plus two identical reassertions creates one renewed
  # queue identity. The old socket receives the older position.
  for _ in 0 .. 2: loop.registerRead(old[0].int, oldReady)
  for _ in 0 .. 2: loop.registerRead(peer[0].int, peerReady)

  # End the old registration, replace its numeric descriptor with a distinct
  # socket, and create a fresh logical registration at that number.
  loop.unregister(old[0].int)
  doAssert dup2(fresh[0], old[0]) == old[0]
  discard close(fresh[0])
  fresh[0] = -1
  loop.registerRead(old[0].int, freshReady)

  send(fresh[1], 'f')
  send(peer[1], 'p')
  for _ in 0 .. 2:
    if order.len == 2: break
    discard loop.poll()

  # The peer was continuously owed service before the fresh registration.
  # qGate207 currently produces @[1, 2] by carrying queueId across unregister.
  doAssert order == @[2, 1],
    "fresh descriptor reuse inherited an older socket's queue position: " & $order

  loop.unregister(old[0].int)
  loop.unregister(peer[0].int)
  for fd in [old[0], old[1], fresh[1], peer[0], peer[1]]:
    if fd >= 0: discard close(fd)

  # Recovery also resets position when the application replaced the native
  # resource before removing the old watch. A failed native removal cannot
  # establish one logical registration replacement.
  let implicitLoop = newEventLoop()
  var implicitOld = openPair()
  var implicitFresh = openPair()
  let implicitPeer = openPair()
  var implicitOrder: seq[int]
  proc implicitOldReady() = doAssert false, "retired implicit watch ran"
  proc implicitFreshReady() =
    receive(implicitOld[0], 'i')
    implicitOrder.add(1)
    implicitLoop.unregister(implicitOld[0].int)
  proc implicitPeerReady() =
    receive(implicitPeer[0], 'q')
    implicitOrder.add(2)
    implicitLoop.unregister(implicitPeer[0].int)
  for _ in 0 .. 2:
    implicitLoop.registerRead(implicitOld[0].int, implicitOldReady)
  for _ in 0 .. 2:
    implicitLoop.registerRead(implicitPeer[0].int, implicitPeerReady)
  doAssert dup2(implicitFresh[0], implicitOld[0]) == implicitOld[0]
  discard close(implicitFresh[0])
  implicitFresh[0] = -1
  implicitLoop.registerRead(implicitOld[0].int, implicitFreshReady)
  send(implicitFresh[1], 'i')
  send(implicitPeer[1], 'q')
  for _ in 0 .. 2:
    if implicitOrder.len == 2: break
    discard implicitLoop.poll()
  doAssert implicitOrder == @[2, 1],
    "implicit descriptor reuse inherited an old queue position: " &
      $implicitOrder
  implicitLoop.unregister(implicitOld[0].int)
  implicitLoop.unregister(implicitPeer[0].int)
  for fd in [implicitOld[0], implicitOld[1], implicitFresh[1],
             implicitPeer[0], implicitPeer[1]]:
    if fd >= 0: discard close(fd)

  # A replacement made as one event-loop operation keeps the old logical
  # obligation. This covers callback replacement on the same live socket
  # without making an unrelated later registration inherit its position.
  let replacementLoop = newEventLoop()
  let stable = openPair()
  let laterPeer = openPair()
  var replacementOrder: seq[int]
  proc initialReady() = doAssert false, "superseded callback ran"
  proc replacementReady() =
    receive(stable[0], 's')
    replacementOrder.add(1)
    replacementLoop.unregister(stable[0].int)
  proc laterPeerReady() =
    receive(laterPeer[0], 'l')
    replacementOrder.add(2)
    replacementLoop.unregister(laterPeer[0].int)
  for _ in 0 .. 2: replacementLoop.registerRead(stable[0].int, initialReady)
  for _ in 0 .. 2: replacementLoop.registerRead(laterPeer[0].int, laterPeerReady)
  replacementLoop.registerRead(stable[0].int, replacementReady)
  send(stable[1], 's')
  send(laterPeer[1], 'l')
  for _ in 0 .. 2:
    if replacementOrder.len == 2: break
    discard replacementLoop.poll()
  doAssert replacementOrder == @[1, 2],
    "logical replacement lost its owed queue position: " & $replacementOrder
  replacementLoop.unregister(stable[0].int)
  replacementLoop.unregister(laterPeer[0].int)
  for fd in [stable[0], stable[1], laterPeer[0], laterPeer[1]]:
    discard close(fd)

  echo "PASS: fresh reuse resets order and logical replacement preserves it"
else:
  echo "SKIP: native Linux socket selector required"
