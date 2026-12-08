/-
Proofs of the contracts in Paging.

go2lean made this file. `go2lean gen` adds a proof for each new
function; it does not change the proofs that are here.
-/
import Verify.Gen.Paging

open Go2Lean Std.WP

namespace Verify.Paging

theorem window.correct : window.spec := by
  intro n off lim
  go_verify [window]
go_spec window.correct

theorem Page.correct : Page.spec := by
  intro live archived offset limit
  go_verify [Page]
go_spec Page.correct

theorem PageWitness.correct : PageWitness.spec := by
  intro live archived offset limit
  go_verify [PageWitness]
go_spec PageWitness.correct

theorem PageWitnessArchive.correct : PageWitnessArchive.spec := by
  intro live archived offset limit
  go_verify [PageWitnessArchive]
go_spec PageWitnessArchive.correct

end Verify.Paging
