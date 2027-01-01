## A peer hands ownership of a move-only result back to a local future.
## Even a late or duplicate reply must retire exactly once on that owner.
import cps/mt
import std/[atomics, monotimes, os, times]

when not defined(cpsSharedFuturesOnly):
  const Rounds = 128
  var delivered, retired: Atomic[int]
  var releases: array[4 * Rounds, Atomic[int]]

  type
    Probe = object
      ownerThread, slot: int
    Payload = tuple[probe: Probe, text: string]

  proc `=destroy`(p: Probe) =
    if p.ownerThread != 0:
      doAssert getThreadId() == p.ownerThread
      doAssert releases[p.slot].fetchAdd(1, moAcquireRelease) == 0
      discard retired.fetchAdd(1, moRelease)

  proc `=copy`(dest: var Probe, source: Probe) {.error.}

  proc payload(ownerThread, slot: int): Payload =
    result.probe.ownerThread = ownerThread
    result.probe.slot = slot
    result.text = "result-" & $slot

  let loop = initMtRuntime(numWorkers = 2)
  let rt {.cursor.} = currentRuntime().runtime

  proc submit(index: int) =
    let owner = currentWorkerId
    let ownerThread = getThreadId()
    let first = 2 * (owner * Rounds + index)
    let target = newLocalCpsFuture[Payload]()
    doAssert target.isLocalFast
    target.addCallback(proc() =
      doAssert currentWorkerId == owner
      if index mod 3 == 2:
        doAssert target.isCancelled
      else:
        doAssert target.readBorrowed().probe.slot == first
        doAssert target.readBorrowed().text == "result-" & $first
      discard delivered.fetchAdd(1, moRelease)
    )
    if index mod 3 == 2: target.cancel()
    doAssert rt.pinnedCallbackDispatcher(1 - owner, proc() =
      doAssert getThreadId() != ownerThread
      var value = payload(ownerThread, first)
      if index mod 3 == 1: target.completeOwned(move(value))
      else: target.complete(move(value))
      target.complete(payload(ownerThread, first + 1))
    )

  for owner in 0 .. 1:
    doAssert rt.pinnedCallbackDispatcher(owner, proc() =
      for i in 0 ..< Rounds: submit(i)
    )
  let deadline = getMonoTime() + initDuration(seconds = 15)
  while (retired.load(moAcquire) < releases.len or
         delivered.load(moAcquire) < 2 * Rounds) and getMonoTime() < deadline:
    sleep(1)
  loop.shutdownMtRuntime()
  doAssert delivered.load(moAcquire) == 2 * Rounds
  doAssert retired.load(moAcquire) == releases.len
  for i in 0 ..< releases.len: doAssert releases[i].load(moAcquire) == 1
  echo "PASS: foreign completion transfers each move-only payload to its owner"
