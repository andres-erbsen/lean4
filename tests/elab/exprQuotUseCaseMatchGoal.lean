import Lean

/-!
# Porting Rocq `match goal` tactics with `expr` quotations

Each tactic below is a small, self-contained port of a classic Ltac `match goal` idiom, written
with `` `(expr| ...) `` patterns over hypotheses and targets:

- `chain_mp`: two-hypothesis modus ponens via nested `firstHyp` with `except` and a `$P` pin;
- `split_ands`: `forHyp` + `note` / `clear`, building projections with term templates;
- `clear_refl`: non-linear `?a = $a` patterns plus wildcards;
- `inst_forall t`: higher-order `∀ x, ?P x` patterns, instantiated by beta-reduction;
- `close_by_let`: `localHypDecls` and a local `[+$x]` unfold item for `let`-bound locals;
- `try_hyps`: backtracking `firstHyp` + `solve1` whose arms mutate the goal before failing.
-/

namespace MatchGoalTactics
open Lean Meta Elab Tactic MainGoal

/-- `chain_mp`: from `h₁ : P` and `h₂ : P → Q`, close `⊢ Q` (newest hypotheses first). -/
elab "chain_mp" : tactic =>
  firstHyp fun h₁ P =>
    firstHyp (except := [h₁]) fun h₂ ty₂ => do
      -- `$P` pins the antecedent to the type of the first hypothesis.
      let `(expr/reducible| $P → _) := ty₂ | failure
      exact (mkApp h₂ h₁)

example (p q r : Prop) : q → p → (p → q → r) → (q → r) → r := by
  intros
  chain_mp

/-- `split_ands`: replace every hypothesis `h : a ∧ b` by its two projections. -/
elab "split_ands" : tactic =>
  forHyp fun h ty => do
    if let `(?a ∧ ?b) := ty then
      -- Term templates: splices are checked against `a ∧ b` and instances are resolved statically.
      discard <| note `(expr| And.left ($h : $a ∧ $b)) `left a
      discard <| note `(expr| And.right ($h : $a ∧ $b)) `right b
      clear h

example (p q r : Prop) (h : p ∧ q) (h' : q ∧ r) : r ∧ p := by
  split_ands
  exact ⟨by assumption, by assumption⟩

/-- `clear_refl`: drop trivial equations `h : a = a` (the second `$a` is a non-linear pin). -/
elab "clear_refl" : tactic =>
  forHyp fun h ty => do
    if let `((?a : _) = $a) := ty then
      let _ := a
      clear h

example (n : Nat) : n = n → n + 1 = n + 1 → n = 0 → n = 0 := by
  intro h₁ h₂ h₃
  clear_refl
  fail_if_success exact h₁
  fail_if_success exact h₂
  exact h₃

/-- `inst_forall t`: for every `h : ∀ x : Nat, P x`, add `h t : P t` (beta-reduced). -/
elab "inst_forall " t:term : tactic => do
  let t ← withMainContext <| Term.elabTerm t (mkConst ``Nat)
  forHyp fun h ty => do
    if let `(∀ x : Nat, ?P x) := ty then
      -- `?P` is captured as a lambda `fun x => ...`; `headBeta` instantiates it with `t`.
      discard <| note (mkApp h t) `inst (mkApp P t).headBeta

example (f : Nat → Nat) (hf : ∀ x : Nat, f x = x + 1) : f 2 = 3 := by
  inst_forall 2
  assumption

/-- `close_by_let`: close `⊢ a = b` when `b` matches `a` after unfolding one `let` local. -/
elab "close_by_let" : tactic => withMainContext do
  let `((?a : _) = ?b) ← getMainTarget | throwError "close_by_let: not an equation"
  for case (x, _, some _) in (← localHypDecls (reverse := true)) do
    -- `[+$x]` lets the structural matcher unfold exactly the local definition `x`.
    if let `(expr/structural[+$x]| $a) := b then
      refl
      return
  throwError "close_by_let: no `let` local makes both sides agree"

example (n : Nat) : let k := n + 1; k = n + 1 := by
  intro k
  close_by_let

/--
`try_hyps`: newest-first backtracking over implications `h : A → B`. Each arm applies `h`
(mutating the goal) and then insists the new goal is closed by `assumption`; `firstHyp`
rolls a failing arm back atomically before trying the next hypothesis, like Rocq's `match goal`.
-/
elab "try_hyps" : tactic =>
  firstHyp fun h ty => do
    let `(expr/reducible| ?_ → _) := ty | failure
    solve1 (do apply h; assumption)

-- `hqr` is tried first and its `apply` leaves the unprovable goal `q`, so it is rolled back.
example (p q r : Prop) : p → (p → r) → (q → r) → r := by
  intros
  try_hyps

end MatchGoalTactics
