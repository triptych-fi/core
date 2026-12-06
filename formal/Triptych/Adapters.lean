import Mathlib.Logic.Function.Basic
import Triptych.Market

/-!
# Sets with several adapters

A position id names the adapter it was opened through (`PositionId`), and a borrow against a position is refused
while that adapter is paused (`TriptychMarketManager.borrow`).
-/

namespace Triptych

def ADAPTER_SHIFT : Nat := 248

/-- `PositionId.MAX_ADAPTERS`: an index fills the id's top byte. -/
def MAX_ADAPTERS : Nat := 2 ^ 8

/-- `PositionId.toId`: the adapter's index in the top byte, its count below. `<<` drops what passes 256 bits. -/
def positionId (index count : Nat) : Nat := (index <<< ADAPTER_SHIFT) % U256 ||| count

/-- `PositionId.adapterIndex`. -/
def adapterIndex (id : Nat) : Nat := id >>> ADAPTER_SHIFT

/-- `PositionId.number`: the id's count under its adapter. -/
def number (id : Nat) : Nat := id &&& (2 ^ ADAPTER_SHIFT - 1)

/-- The ids `TriptychPositionManager.open` makes, each open naming its adapter's index and getting the next count
there, and the counts after. `toId` is given so mutants can replace it. -/
def openIds (toId : Nat → Nat → Nat) (counts : Nat → Nat) : List Nat → List Nat × (Nat → Nat)
  | [] => ([], counts)
  | a :: rest =>
    let r := openIds toId (Function.update counts a (counts a + 1)) rest
    (toId a (counts a + 1) :: r.1, r.2)

/-- A borrow against position `id` in a market of its set (`TriptychMarketManager.borrow`): it reverts while the
adapter `adapterOf id` is paused, then books the debt (`addDebt`). `paused` is the risk config's, per adapter index.
`adapterOf` is `adapterIndex` in Triptych (`TriptychPositionManager.adapterOf`); it is an argument so `Spec` can state
the property of any choice and `Mutants` can show the statement rejects a wrong one. -/
def adapterBorrow (adapterOf : Nat → Nat) (paused : Nat → Bool) (m : Market) (id assets fee supplyShares : Nat) :
    Option (Nat × Nat × Market) := do
  require (paused (adapterOf id) = false)
  addDebt m assets fee supplyShares

end Triptych
