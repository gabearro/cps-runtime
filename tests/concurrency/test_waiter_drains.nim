import std/options
import cps/runtime
import cps/concurrency/[channels, sync, taskgroup]

proc checkOrder[T](waiters: seq[CpsFuture[T]], error: typedesc) =
  for i, f in waiters:
    doAssert f.finished
    if i mod 4 == 2: doAssert f.isCancelled
    else: doAssert f.getError() of error

proc checkOrder(waiters: seq[CpsVoidFuture], error: typedesc) =
  for i, f in waiters:
    doAssert f.finished
    if i mod 4 == 2: doAssert f.isCancelled
    else: doAssert f.getError() of error

proc observe(f: CpsVoidFuture, order: ptr seq[int], idx: int) =
  f.addCallback(proc() = order[].add idx)

block senders:
  let data = newAsyncChannel[seq[string]](1)
  doAssert data.trySend(@["kept"])
  var waiting: seq[CpsVoidFuture]
  var order: seq[int]
  var expected: seq[int]
  for i in 0 ..< 385:
    let f = data.send(@["blocked", $i])
    if i mod 4 == 2:
      f.cancel()
    else:
      expected.add i
      observe(f, addr order, i)
    waiting.add f
  waiting[0].addCallback(proc() =
    data.close()
    doAssert data.isClosed and not data.trySend(@["x"])
  )
  data.close()
  doAssert order == expected
  checkOrder(waiting, ChannelClosed)
  doAssert data.tryRecv().get == @["kept"] and data.tryRecv().isNone

block receivers:
  for size in [0, 1, 5]:
    let data = if size == 0: newAsyncChannel[int]() else: newAsyncChannel[int](size)
    var waiting: seq[CpsFuture[int]]
    for i in 0 ..< 301:
      let f = data.recv()
      if i mod 4 == 2: f.cancel()
      waiting.add f
    waiting[0].addCallback(proc() =
      doAssert data.isClosed and data.tryRecv().isNone
      data.close()
    )
    data.close()
    checkOrder(waiting, ChannelClosed)

block permits:
  let m = newAsyncMutex()
  let s = newAsyncSemaphore(1)
  let e = newAsyncEvent()
  doAssert m.tryLock() and s.tryAcquire()
  var mq, sq, eq: seq[CpsVoidFuture]
  for i in 0 ..< 193:
    mq.add m.lock()
    sq.add s.acquire()
    eq.add e.wait()
    if i mod 4 == 2:
      mq[^1].cancel()
      sq[^1].cancel()
      eq[^1].cancel()
  mq[0].addCallback(proc() = m.close())
  sq[0].addCallback(proc() = s.close())
  eq[0].addCallback(proc() = e.close())
  m.close()
  s.close()
  e.close()
  checkOrder(mq, SyncClosed)
  checkOrder(sq, SyncClosed)
  checkOrder(eq, SyncClosed)
  m.unlock()
  s.release()
  doAssert not m.tryLock() and not s.tryAcquire()

block taskGroups:
  let group = newTaskGroup()
  var active: seq[CpsVoidFuture]
  for i in 0 ..< 257:
    let job = newCpsVoidFuture()
    active.add job
    group.spawn(job)
  for i in 0 ..< 256: active[i].complete()
  doAssert group.activeCount == 1
  var done: seq[CpsVoidFuture]
  for i in 0 ..< 129: done.add(group.wait())
  let child = newCpsVoidFuture()
  var next: CpsVoidFuture
  done[0].addCallback(proc() =
    group.spawn(child)
    next = group.wait()
  )
  group.cancelAll()
  doAssert active[^1].isCancelled
  for waiter in done: doAssert waiter.finished and not waiter.hasError
  doAssert not child.finished and next != nil and not next.finished
  child.complete()
  doAssert next.finished and not next.hasError and group.activeCount == 0
  group.cancelAll()
  doAssert group.wait().finished

echo "verified FIFO drain, nested close, cancellation and reentrant group waits"
