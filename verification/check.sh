#!/usr/bin/env bash
# Needs only bash and a Lean 4 toolchain with Std. No package fetches.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
build=$(mktemp -d)
trap 'rm -rf -- "$build"' EXIT
cp "$here/lean-toolchain" "$build/"
cd "$build"
export LEAN_PATH="$build"
lean --version
fail=0
check() {
  local area=$1;shift
  local module src
  for module in "$@"; do
    src="$here/$area/$module.lean"
    test -s "$src"
    cp "$src" "$module.lean"
    echo "checking $area/$module"
    if ! lean -DwarningAsError=true -o "$module.olean" "$module.lean";then
      fail=1
    fi
  done
}
check attempt Attempt AttemptControl AttemptLinks
check batch ReadyBatch Renewals
check deep FiniteService Service
check fair Fair ServiceBound BatchBound ClassWindows
check park WakeIdeal WakeControl
check placement PausedOwner IdleHandoff IdleBatch IdleLease LeaseProgress LeaseReplay
check publication Published
check resume Resume Counterexample Observers Shutdown
check round ClientService Repeated Compare
check turn DueService Chronology PeerService
check write OrderedWrite BadAdmission Progress
if ((fail));then echo "One or more modules failed." >&2;exit 1;fi
cat >Audit.lean <<'END'
import AttemptControl
import ReadyBatch
import Renewals
import AttemptLinks
import Fair
import ServiceBound
import BatchBound
import Observers
import Shutdown
import FiniteService
import Service
import WakeControl
import PausedOwner
import IdleHandoff
import IdleBatch
import IdleLease
import LeaseProgress
import Published
import Counterexample
import Chronology
import DueService
import PeerService
import Repeated
import BadAdmission
import Progress
#print axioms PeerService.excludes_owner
#print axioms PeerService.rotation_bound
#print axioms ReadyBatch.probe_refines
#print axioms ReadyBatch.probe_hit
#print axioms ReadyBatch.reactor_bound
#print axioms ReadyBatch.quiescence
#print axioms ReadyBatch.turn_bound
#print axioms ReadyBatch.service
#print axioms ReadyBatch.displaced
#print axioms ReadyBatch.dry_probe_preserves
#print axioms Renewals.nested_order
#print axioms Renewals.restore
#print axioms Renewals.eligible
#print axioms Renewals.successful_del
#print axioms Attempt.directCancellationSticks
#print axioms Attempt.committedAlwaysWins
#print axioms AttemptLinks.liveRequestForcesCancellation
#print axioms AttemptControl.distinguishesBadRetry
#print axioms FairService.attainable
#print axioms FairService.necessary
#print axioms FairService.Batch.earliest
#print axioms FairService.Batch.paid_step
#print axioms FairService.Batch.service_by
#print axioms FairService.Batch.worst_case_lower
#print axioms FairService.Batch.worst_case_attained
#print axioms FairService.Batch.underfilled
#print axioms Shutdown.complete_before_retirement
#print axioms Shutdown.can_retire
#print axioms Shutdown.early_retires
#print axioms Shutdown.repeated_idle
#print axioms Observers.work
#print axioms Observers.exactly_once
#print axioms Observers.adding
#print axioms Observers.closing
#print axioms Observers.lower_bound
#print axioms Observers.lost_observer
#print axioms FairService.service_bound
#print axioms FairService.bypass
#print axioms FairService.no_starvation
#print axioms FairService.throughput_is_insufficient
#print axioms FiniteService.drains
#print axioms FiniteService.occupied_bound
#print axioms WakeIdeal.optimal
#print axioms WakeControl.loses_early_wake
#print axioms PausedOwner.stalled_never_enters
#print axioms IdleHandoff.exclusive
#print axioms IdleHandoff.owner_first
#print axioms IdleHandoff.replacement
#print axioms IdleHandoff.cancelled
#print axioms IdleHandoff.expired
#print axioms IdleHandoff.coverage
#print axioms IdleBatch.rearm
#print axioms IdleBatch.retry
#print axioms IdleBatch.identity
#print axioms IdleBatch.exclusive
#print axioms IdleBatch.bounds
#print axioms IdleBatch.coverage
#print axioms IdleLease.accounting
#print axioms IdleLease.exclusive
#print axioms IdleLease.held
#print axioms IdleLease.eligibility
#print axioms IdleLease.stale_return
#print axioms IdleLease.wrong_peer
#print axioms IdleLease.deferred_close
#print axioms IdleLease.fallback
#print axioms IdleLease.repeated_return
#print axioms IdleLease.no_replay
#print axioms IdleLease.owner_only_stall
#print axioms IdleLease.peer_reoffer
#print axioms IdleLease.reoffer_bound
#print axioms IdleLease.coalesced
#print axioms IdleLease.repair_during_lease
#print axioms LeaseProgress.preference
#print axioms LeaseProgress.replacement
#print axioms LeaseProgress.second
#print axioms LeaseProgress.two_visits
#print axioms LeaseProgress.eligible_only
#print axioms LeaseProgress.owner_first
#print axioms LeaseProgress.peer_first
#print axioms LeaseProgress.rotation_bound
#print axioms LeaseProgress.lost_hint
#print axioms LeaseProgress.reserve
#print axioms LeaseProgress.reconsider
#print axioms LeaseProgress.retry_wake
#print axioms LeaseProgress.retry_order
#print axioms Published.attains
#print axioms Published.published_progress
#print axioms Resume.simulation
#print axioms Resume.tight_attains_bound
#print axioms Resume.Negative.stale_steals_successor
#print axioms ClientService.repeated_minimax
#print axioms ClientService.fails_after_first
#print axioms ClientService.minimax
#print axioms ClientService.monitor
#print axioms ClientService.productiveButUnfair
#print axioms Chronology.compatible
#print axioms Chronology.paidPrefix
#print axioms DueService.boundedTurns
#print axioms OrderedWrite.sufficient_service
#print axioms OrderedWrite.ordered_trace
#print axioms BadAdmission.lost_obligation
END
lean -DwarningAsError=true Audit.lean | tee axioms.txt
if grep -E 'sorryAx|ofReduceBool|admitAx' axioms.txt;then exit 1;fi
echo 'contracts checked'

case "$*" in
  "") exit 0 ;;
  --native) ;;
  *) echo "usage: bash verification/check.sh [--native]" >&2; exit 2 ;;
esac
if [[ $(uname -s) != Linux ]]; then
  echo 'The native replay suite needs Linux epoll.' >&2
  exit 2
fi
nim --version
observe() {
  local name=$1
  local stem=${name##*/}
  nim c --threads:on --mm:"${CPS_TEST_MM:-arc}" --deepcopy:on -d:release \
    -d:cpsRuntimeStats --checks:on --assertions:on --warnings:off --hints:off \
    --path:"$here/../src" --nimcache:"$build/cache" --out:"$build/$stem" "$here/$name.nim"
  if ! "$build/$stem" > "$stem.trace" 2> "$stem.log"; then
    tail -30 "$stem.log" >&2
    exit 1
  fi
}
observe placement/lease_replay
lean --run LeaseReplay.lean > expected.trace
test "$(wc -l < expected.trace)" -eq 800
diff -u expected.trace lease_replay.trace
echo 'lease decisions=800 mismatches=0'
observe round/test_client_service
if ! lean --run Compare.lean test_client_service.trace > coverage.csv; then
  awk -F, 'NR==1 || $5!=$1 || $9!=0' coverage.csv >&2
  exit 1
fi
test "$(wc -l < coverage.csv)" -eq 97
observe deep/deep_read
if ! lean --run Service.lean deep_read.trace > finite.txt; then
  cat finite.txt >&2
  exit 1
fi
tail -1 finite.txt
grep -Fxq 'trials=160 rejected=0' finite.txt
observe fair/classes
# Report the one-turn goal. Real elapsed-time limits can interrupt
# a scan. The second pass is the predeclared regression threshold.
for width in 1 4; do
  rc=0
  lean --run ClassWindows.lean classes.trace "$width" > windows.txt || rc=$?
  tail -1 windows.txt
  grep -Eq "^trials=171 width=$width missed=[0-9]+$" windows.txt
  if ((rc > 1)) || [[ $width == 4 && $rc != 0 ]]; then
    grep ' MISS ' windows.txt >&2
    exit 1
  fi
done
echo 'native replay passed'
