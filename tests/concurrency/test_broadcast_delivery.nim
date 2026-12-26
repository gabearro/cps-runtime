## Cancellation, FIFO and ownership tests for the public fanout operations.
import std/options
import cps/runtime
import cps/concurrency/broadcast

block cancelledBroadcast:
  let bus = newBroadcast[string](3)
  let a = bus.subscribe()
  let b = bus.subscribe()
  var discarded: seq[CpsFuture[string]]
  for n in 0 ..< 37:
    let stale = a.recv()
    stale.cancel()
    discarded.add stale
  let first = a.recv()
  let second = a.recv()
  let inactive = b.recv()
  inactive.cancel()
  bus.send("A")
  doAssert first.finished and first.read() == "A" and not second.finished
  doAssert b.len == 1 and b.tryRecv().get == "A"
  bus.send("B")
  doAssert second.finished and second.read() == "B"
  doAssert b.tryRecv().get == "B"
  for stale in discarded: doAssert stale.isCancelled
  doAssert inactive.isCancelled
  bus.close()

block cancelledWatch:
  let bus = newWatch[string]("initial")
  let rx = bus.subscribe()
  doAssert rx.recv().read() == "initial"
  let stale = rx.recv()
  stale.cancel()
  bus.send("next")
  doAssert stale.isCancelled and rx.hasChanged
  doAssert rx.recv().read() == "next" and not rx.hasChanged
  for i in 0 ..< 14:
    let stale = rx.recv()
    stale.cancel()
  let first = rx.recv()
  let second = rx.recv()
  bus.send("new")
  doAssert first.finished and first.read() == "new"
  doAssert not second.finished and not rx.hasChanged
  bus.send("newer")
  doAssert second.finished and second.read() == "newer"
  bus.close()

block ownedBroadcastSnapshots:
  let bus = newBroadcast[seq[string]](2)
  let a = bus.subscribe()
  let b = bus.subscribe()
  let first = a.recv()
  let other = b.recv()
  var input = @["old"]
  var callbacks = 0
  first.addCallback(proc() =
    inc callbacks
    # All deliveries of the first publication must already be reserved.
    # This cancellation cannot turn another receiver's item into a loss.
    other.cancel()
    input[0] = "changed"
    bus.send(@["nested"])
  )
  bus.send(input)
  doAssert callbacks == 1 and input[0] == "changed"
  doAssert first.read() == @["old"] and other.read() == @["old"]
  doAssert a.tryRecv().get == @["nested"] and b.tryRecv().get == @["nested"]
  bus.close()

block ownedWatchSnapshots:
  let bus = newWatch[seq[int]](@[1])
  let a = bus.subscribe()
  let b = bus.subscribe()
  discard a.recv().read()
  discard b.recv().read()
  let first = a.recv()
  let second = b.recv()
  first.addCallback(proc() =
    second.cancel()
    bus.send(@[3])
  )
  bus.send(@[2])
  doAssert first.read() == @[2] and second.read() == @[2]
  doAssert a.hasChanged and b.hasChanged
  doAssert a.recv().read() == @[3] and b.recv().read() == @[3]
  bus.close()

block closedWatch:
  let bus = newWatch[int](17)
  let a = bus.subscribe()
  let b = bus.subscribe()
  discard a.recv().read()
  let blocked = a.recv()
  let stale = a.recv()
  stale.cancel()
  blocked.addCallback(proc() = bus.close())
  bus.close()
  doAssert blocked.finished and blocked.getError() of BroadcastClosed
  doAssert stale.isCancelled
  doAssert b.borrow() == 17 and b.recv().read() == 17
  doAssert b.recv().getError() of BroadcastClosed
  let late = bus.subscribe()
  doAssert late.recv().read() == 17
  doAssert late.recv().getError() of BroadcastClosed
  bus.close()

proc record(f: CpsFuture[int], label: int, log: ptr seq[int]) =
  f.addCallback(proc() = log[].add label)

block foreignReceiver:
  let a = newBroadcast[int]()
  let b = newBroadcast[int]()
  let gone = a.subscribe()
  a.unsubscribe(gone)
  let current = a.subscribe()
  let other = b.subscribe()
  let left = current.recv()
  let right = other.recv()
  a.unsubscribe(gone)
  a.unsubscribe(other)
  b.unsubscribe(current)
  a.unsubscribe(nil)
  doAssert not left.finished and not right.finished
  a.send(1)
  b.send(2)
  doAssert left.read() == 1 and right.read() == 2
  a.close()
  b.unsubscribe(gone)
  doAssert not other.recv().finished
  b.close()

block dropAndReenter:
  let bus = newBroadcast[int]()
  let first = bus.subscribe()
  let removed = bus.subscribe()
  let last = bus.subscribe()
  var replacement: BroadcastReceiver[int]
  var log: seq[int]
  let waiting = removed.recv()
  waiting.addCallback(proc() =
    bus.unsubscribe(removed)
    replacement = bus.subscribe()
    bus.unsubscribe(removed)
    bus.send(41)
  )
  bus.unsubscribe(removed)
  doAssert waiting.getError() of BroadcastClosed
  for r in [first, last, replacement]: doAssert r.tryRecv().get == 41
  for i, r in [first, last, replacement]:
    record(r.recv(), i, addr log)
  bus.send(42)
  doAssert log == @[0, 1, 2]
  bus.close()

block reservedThenUnsubscribed:
  let bus = newBroadcast[int]()
  let first = bus.subscribe()
  let second = bus.subscribe()
  let a = first.recv()
  let b = second.recv()
  var newcomer: BroadcastReceiver[int]
  a.addCallback(proc() =
    bus.unsubscribe(second)
    newcomer = bus.subscribe()
    bus.send(72)
  )
  bus.send(71)
  doAssert a.read() == 71 and b.read() == 71
  doAssert second.recv().getError() of BroadcastClosed
  doAssert newcomer.tryRecv().get == 72 and first.tryRecv().get == 72
  bus.close()


block ringOrder:
  for cap in [1, 2, 3, 5, 11, 16, 17, 127]:
    let bus = newBroadcast[int](cap)
    let rx = bus.subscribe()
    var expected: seq[int]
    for i in 0 ..< 1024:
      if i mod 5 == 3 and expected.len > 0:
        doAssert rx.tryRecv().get == expected[0]
        expected.delete(0)
      bus.send(i)
      expected.add i
      if expected.len > cap: expected.delete(0)
      doAssert rx.len == expected.len
    bus.close()
    for item in expected: doAssert rx.tryRecv().get == item
    doAssert rx.tryRecv().isNone and rx.recv().getError() of BroadcastClosed

echo "verified cancelled and reserved fanout, re-entry, retained values, close and ring order"
