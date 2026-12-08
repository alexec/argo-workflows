/-
Proofs of the contracts in Retry.

go2lean made this file. `go2lean gen` adds a proof for each new
function; it does not change the proofs that are here.
-/
import Verify.Gen.Retry

open Go2Lean Std.WP

namespace Verify.Retry

theorem SecondsToDuration.correct : SecondsToDuration.spec := by
  intro val
  go_verify [SecondsToDuration]
go_spec SecondsToDuration.correct

theorem ToInt32.correct : ToInt32.spec := by
  intro v
  go_verify [ToInt32]
go_spec ToInt32.correct

theorem RetriesLeft.correct : RetriesLeft.spec := by
  intro attempts limit
  go_verify [RetriesLeft]
go_spec RetriesLeft.correct

theorem SecondsWitness.correct : SecondsWitness.spec := by
  intro val
  go_verify [SecondsWitness]
go_spec SecondsWitness.correct

-- By hand: go_verify has no rule for Int64 -> Int32 conversion. Fix v, then
-- compute the conversion.
theorem Int32Witness.correct : Int32Witness.spec := by
  intro v
  vcgen [Int32Witness]
  all_goals
    rename_i h
    have hv : v = 4294967296 := Int64.toInt_inj.mp (by rw [h]; rfl)
    subst hv
    decide
go_spec Int32Witness.correct

-- By hand, as Int32Witness.
theorem RetriesLeftWitness.correct : RetriesLeftWitness.spec := by
  intro attempts limit
  vcgen [RetriesLeftWitness]
  all_goals
    rename_i h
    have ha : attempts = 1 := Int32.toInt_inj.mp (by rw [h.1]; rfl)
    have hl : limit = 4294967296 := Int64.toInt_inj.mp (by rw [h.2]; rfl)
    subst ha hl
    decide
go_spec RetriesLeftWitness.correct

end Verify.Retry
