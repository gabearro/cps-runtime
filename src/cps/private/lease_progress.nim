## Native, advisory observations for an opt-in group. The reactor is the
## sole writer of the published word. Peers serialize the other fields
## with the existing lane lock. None of these fields grants socket access.
import std/atomics

type
  ReactorProgress* = object
    published: Atomic[uint64]
    previous: uint64
    spent: int
  SpareTurn* = object
    # Nonzero only when the first claim found stable excess demand.
    anchor: uint64
    extra: bool
    stop*: bool
  Admission* = enum
    preferOwner, confirmedWait, excessWork

const
  SelectedMask = 127'u64
  Executing = 128'u64
  EpochShift = 8

proc publish*(progress: ptr ReactorProgress, batch: uint64, outstanding: int,
              executing: bool) {.inline.} =
  ## Include the current token in the outstanding count. A saved suffix
  ## is still outstanding when dispatch yields to the scheduler.
  assert outstanding >= 0 and outstanding <= int(SelectedMask)
  let state = (batch shl EpochShift) or outstanding.uint64 or
              (if executing: Executing else: 0'u64)
  progress.published.store(state, moRelease)

proc resetProgress*(p: var ReactorProgress) =
  ## The lane can be reattached only after the previous reactor detached.
  p.previous = 0
  p.spent = 0
  p.published.store(0, moRelease)

proc snapshot*(p: var ReactorProgress): uint64 {.inline.} =
  ## A stale observation affects preference only. The full enrollment and
  ## wait version are checked separately, including across epoch wrap.
  p.published.load(moAcquire)

func adaptive*(turn: SpareTurn): bool {.inline.} =
  ## Only a corroborated selected backlog can extend a progress-aware turn.
  turn.anchor != 0

func surplus(spent: int, state: uint64): bool {.inline.} =
  # Reserve one selected entry for the owner. Every successful peer
  # debits this batch, including another helper's independent turn.
  int(state and SelectedMask) > spent + 1

proc stillExcess*(p: var ReactorProgress, turn: SpareTurn, state: uint64): bool {.inline.} =
  ## Recheck before taking another one-shot hint.
  not turn.extra or (turn.anchor != 0 and p.previous == turn.anchor and
    surplus(p.spent, turn.anchor) and state == turn.anchor)

proc consider*(p: var ReactorProgress, turn: var SpareTurn, witnessed: bool,
               state: uint64): Admission {.inline.} =
  ## The first observation on each spare turn can corroborate an earlier
  ## one. Repeated probes inside that same turn cannot establish demand.
  if turn.extra:
    if turn.anchor == state and state == p.previous and surplus(p.spent, state):
      return excessWork
    return preferOwner
  if p.previous shr EpochShift != state shr EpochShift:
    p.spent = 0
  let stable = state == p.previous
  p.previous = state
  if stable and surplus(p.spent, state):
    turn.anchor = state
    return excessWork
  # Progress on other descriptors must never renew this preference.
  # An idle-looking or unpublished worker can also have stopped.
  if witnessed: confirmedWait else: preferOwner

proc debit*(p: var ReactorProgress, turn: var SpareTurn, state: uint64) {.inline.} =
  ## Called exactly once for each successful claim under the source lock.
  ## Debit only up to the published depth, even on a very long owner pause.
  if p.spent < int(SelectedMask): inc p.spent
  turn.extra = true
  turn.stop = turn.anchor == 0 or state != turn.anchor or not surplus(p.spent, state)
