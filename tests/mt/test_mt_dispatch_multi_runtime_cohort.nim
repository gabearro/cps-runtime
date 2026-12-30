## One detached observer cohort can target several runtimes. Admission is per
## target runtime, while every observer for that runtime shares the result.
## Build with -d:cpsDispatchBorrowProbe.
import std/[atomics, os]
import cps/mt
from cps/runtime import dispatchBorrowProbeTarget,
  dispatchBorrowProbeSecondTarget, dispatchBorrowProbeEntered,
  dispatchBorrowProbeClosing, dispatchBorrowProbeRelease,
  dispatchBorrowProbeClean

var sourcePtr: pointer
var ownerA, ownerB: Atomic[int]
var callbacksA, callbacksB, wrongOwner, publisherClean: Atomic[int]

proc observerA() =
  discard callbacksA.fetchAdd(1, moAcquireRelease)
  if getThreadId() != ownerA.load(moAcquire):
    discard wrongOwner.fetchAdd(1, moAcquireRelease)

proc observerB() =
  discard callbacksB.fetchAdd(1, moAcquireRelease)
  if getThreadId() != ownerB.load(moAcquire):
    discard wrongOwner.fetchAdd(1, moAcquireRelease)

proc registerA(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    ownerA.store(getThreadId(), moRelease)
    cast[CpsVoidFuture](sourcePtr).addCallback(observerA)

proc registerB(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    ownerB.store(getThreadId(), moRelease)
    cast[CpsVoidFuture](sourcePtr).addCallback(observerB)

proc publish(raw: pointer) {.thread.} =
  {.cast(gcsafe).}:
    cast[CpsVoidFuture](raw).complete()
    if dispatchBorrowProbeClean():
      publisherClean.store(1, moRelease)

proc stopRuntime(raw: pointer) {.thread.} =
  {.cast(gcsafe).}:
    shutdownMtRuntime(cast[CpsRuntime](raw))

proc releaseAtBothCloses(_: pointer) {.thread.} =
  while dispatchBorrowProbeEntered.load(moAcquire) == 0:
    sleep(0)
  while dispatchBorrowProbeClosing.load(moAcquire) != 3:
    sleep(0)
  dispatchBorrowProbeRelease.store(1, moRelease)

let source = newCpsVoidFuture()
source.ensureShared()
source.ownerRuntime = nil
GC_ref(source)
sourcePtr = cast[pointer](source)

let a = newMultiThreadRuntime(numWorkers = 1)
let b = newMultiThreadRuntime(numWorkers = 1)
# Registration order and detached-stack order are both A,B,A.
a.startMtIoShards(registerA, 1)
b.startMtIoShards(registerB, 1)
a.startMtIoShards(registerA, 1)

dispatchBorrowProbeTarget.store(cast[pointer](a), moRelease)
dispatchBorrowProbeSecondTarget.store(cast[pointer](b), moRelease)
dispatchBorrowProbeEntered.store(0, moRelease)
dispatchBorrowProbeClosing.store(0, moRelease)
dispatchBorrowProbeRelease.store(0, moRelease)

var producer: Thread[pointer]
var stopA, stopB: Thread[pointer]
var releaser: Thread[pointer]
createThread(producer, publish, sourcePtr)
while dispatchBorrowProbeEntered.load(moAcquire) == 0:
  sleep(0)
createThread(releaser, releaseAtBothCloses, nil)
createThread(stopA, stopRuntime, cast[pointer](a))
createThread(stopB, stopRuntime, cast[pointer](b))
joinThread(producer)
joinThread(stopA)
joinThread(stopB)
joinThread(releaser)

doAssert dispatchBorrowProbeClosing.load(moAcquire) == 3
doAssert callbacksA.load(moAcquire) == 2
doAssert callbacksB.load(moAcquire) == 1
doAssert wrongOwner.load(moAcquire) == 0
doAssert publisherClean.load(moAcquire) == 1,
  "nested dispatcher activation was not restored after reverse release"
# The diagnostic source root remains because its allocation owner is gone.
echo "PASS: alternating runtime cohort shared admission per target"
