## A cancelled sender's last payload can call back into the same channel.
## Exercise a real worker's spinlock and a long FIFO of cancelled sends.
import std/options
import cps/mt
import cps/concurrency/channels

type
  Item = object
    observer: ptr Observer
  Observer = object
    channel: AsyncChannel[Item]
    released, beforeRefill: int

proc `=destroy`(item: Item) =
  if item.observer != nil:
    inc item.observer.released
    # len() takes the channel lock. Releasing inside claimSender would
    # deadlock here or expose a partially serviced queue.
    if item.observer.channel.len != 1:
      inc item.observer.beforeRefill

proc `=copy`(dest: var Item, source: Item) {.error.}

proc checkReentry() =
  const count = 4096
  for useTry in [false, true]:
    var observed = Observer(channel: newAsyncChannel[Item](1))
    doAssert observed.channel.trySend(Item())
    for i in 0 ..< count:
      let stale = observed.channel.send(Item(observer: addr observed))
      stale.cancel()
      doAssert stale.isCancelled
    let active = observed.channel.send(Item())
    doAssert observed.released == 0 and not active.finished
    if useTry:
      doAssert observed.channel.tryRecv().isSome
    else:
      doAssert observed.channel.recv().finished
    doAssert active.finished and not active.hasError
    doAssert observed.released == count and observed.beforeRefill == 0
    doAssert observed.channel.tryRecv().isSome and observed.channel.isEmpty
    observed.channel.close()

proc onWorker(worker: int) {.gcsafe.} =
  # Future dispatch permits arbitrary callbacks. This fixture registers
  # none and creates and releases every value on this one worker.
  {.cast(gcsafe).}:
    checkReentry()

let rt = newMultiThreadRuntime(numWorkers = 1, pinWorkers = false)
rt.startMtIoShards(onWorker)
rt.shutdownMtRuntime()
echo "verified iterative cancellation cleanup outside the channel lock"
