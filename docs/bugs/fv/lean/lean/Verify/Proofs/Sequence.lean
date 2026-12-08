/-
Proofs of the contracts in Sequence.

go2lean made this file. `go2lean gen` adds a proof for each new
function; it does not change the proofs that are here.
-/
import Verify.Gen.Sequence

open Go2Lean Std.WP

namespace Verify.Sequence

theorem abs64.correct : abs64.spec := by
  intro x
  go_verify [abs64]
go_spec abs64.correct

theorem Expand.correct : Expand.spec := by
  intro start «end» count hasEnd hasCount
  go_verify [Expand]
go_spec Expand.correct

end Verify.Sequence
