import Lean

/-!
# Rocq Stdlib Showcase (`Corelib.Init.Tactics` & `Program.Equality`)

Self-contained port of five classic Rocq Standard Library tactics showcasing delta-item
unfolding, `localHypDecls`, structure projection matching, `/defeq` pins, and dependent
elimination:

- `contradict H`: `[Not, Ne]` unifies `¬ A`, `A → False`, and `a ≠ b` across all four quadrants.
- `destruct_all T`: `localHypDecls` (`val? = none`) skips `let`-bindings and matches `abbrev`s.
- `simpl_subtype_proj`: `[Subtype.val]` (without `+proj`) reduces `@Subtype.val` and `.proj`.
- `simpl_heqs`: `(expr/defeq| @HEq ?α ?x $α ?y)` converts homogeneous `HEq`s via `eq_of_heq`.
- `simplify_dep_elim`: dependent elimination for `HEq`, `K`/`t = t`, `Sigma`/`PSigma`, and `block`.
-/

namespace ExprQuotUseCaseRocqStdlib

/-- Marker halting `simplify_dep_elim` at the remaining proof (`Program/Equality.v`). -/
def block {α : Sort u} (a : α) : α := a

private def simplification_heq {α : Sort u} (B : Sort v) (x y : α) (h : x = y → B) :
    x ≍ y → B :=
  fun hj => h (eq_of_heq hj)

private def simplification_K {α : Sort u} (x : α) (B : x = x → Sort v) (h : B rfl) :
    ∀ p : x = x, B p :=
  fun _ => h

section Tactics
open Lean Meta Elab Tactic MainGoal

/-! ## 1. `contradict H` (`[Not, Ne]`) -/

private def ensureFalseTarget : TacticM Unit := do
  if let `(False) ← getMainTarget then return
  applyDecl ``False.elim
  unless (← getUnsolvedGoals).length == 1 do throwError "contradict: failed"

private def negPosCore (h : Expr) : TacticM Unit := do
  ensureFalseTarget
  apply h
  unless (← getUnsolvedGoals).length == 1 do throwError "contradict: expected negation"
  clear h

private def posPosCore (h : Expr) : TacticM Unit := do
  let A ← getHypType h
  ensureFalseTarget
  discard <| revert #[h]
  -- `[Not]` drops the `Prop` constraint on `Nat → False`, so check `isProp A` before folding.
  if ← withMainContext (isProp A) then
    if let `(_ → False) ← getMainTarget then
      try_ (change `(expr| ¬ $A) (check := false))

private def saveNegCore (tac : Expr → TacticM Unit) (h : Expr) (hName : Name) : TacticM Unit := do
  let x ← intro
  tac h
  unless ← hasHyp x do throwError "contradict: premise depended on `{hName}`"
  liftMetaTactic1 fun g => return some (← g.rename x.fvarId! hName)

/--
Rocq (`Corelib/Init/Tactics.v`):
```coq
Ltac contradict H := ...
  match goal with | |- (~_) => ... | |- (_->False) => ... | |- _ => ... end ...
```
`` `(expr[Not, Ne]| ¬ _) `` unifies `¬ A`, `A → False`, and `a ≠ b` without duplicate arms.
-/
def contradictCore (hName : Name) : TacticM Unit := focus <| withMainContext do
  let some decl := (← getLCtx).findFromUserName? hName
    | throwError "contradict: unknown `{hName}`"
  let h := mkFVar decl.fvarId
  let isGoalNeg : Bool ← match ← getMainTarget with
    | `(expr[Not, Ne]| ¬ _) => pure true
    | _ => pure false
  match ← getHypType h with
  | `(expr[Not, Ne]| ¬ _) =>
    if isGoalNeg then saveNegCore negPosCore h decl.userName else negPosCore h
  | _ =>
    if ← tryCommit (do cases h; unless (← getUnsolvedGoals).isEmpty do failure) then
      return
    if isGoalNeg then saveNegCore posPosCore h decl.userName else posPosCore h

scoped elab "contradict " h:ident : tactic => contradictCore h.getId

/-! ## 2. `destruct_all T` (`localHypDecls` with `val? = none`) -/

/--
Rocq (`Corelib/Init/Tactics.v`):
```coq
Ltac destruct_all t := match goal with | x : t |- _ => destruct x; destruct_all t | _ => idtac end.
```
`for case (x, `(expr/reducible| $T), none) in ← localHypDecls` skips `let`-bindings (`val? = none`)
so `cases` never drops local definitions, while `/reducible` matches `abbrev`s.
-/
partial def destructAll (T : Expr) : TacticM Unit := focus <| withMainContext do
  for case (x, `(expr/reducible| $T), none) in ← localHypDecls do
    cases x
    allGoals (destructAll T)
    return

scoped elab "destruct_all " t:term : tactic => withMainContext do
  destructAll (← Term.elabType t)

/-! ## 3. `simpl_subtype_proj` (`[Subtype.val]` without `+proj`) -/

/--
Rocq (`Program/Tactics.v`): `simpl proj1_sig in *`.
`[Subtype.val]` (without `+proj`, which collapses the pattern to `?x`) matches `@Subtype.val`
and kernel `.proj ``Subtype 0`; `.proj ``Subtype 1` handles theorem `Subtype.property`.
-/
def simplSubtypeProjIn (e : Expr) : MetaM Expr := do
  Meta.transform (← instantiateMVars e) (post := fun cur => do
    match cur with
    | `(expr/structural [Subtype.val]| Subtype.val (Subtype.mk ?x _)) => return .visit x
    | `(expr/structural| Subtype.property (Subtype.mk _ ?p)) => return .visit p
    | .proj ``Subtype 1 inner =>
      if let `(expr/structural| Subtype.mk _ ?p) := inner then return .visit p
      return .continue
    | _ => return .continue)

def simplSubtypeProj : TacticM Unit := progress <| withMainContext do
  let t ← getMainTarget
  let t' ← simplSubtypeProjIn t
  if t' != t then change t' (check := false)
  forHyp fun h ty => do
    let ty' ← simplSubtypeProjIn ty
    if ty' != ty then changeHyp h ty' (check := false)

scoped elab "simpl_subtype_proj" : tactic => simplSubtypeProj

/-! ## 4. `simpl_heqs` (`/defeq` `@HEq ?α ?x $α ?y`) -/

/--
Rocq (`Program/Equality.v`):
```coq
Ltac simpl_JMeq := repeat match goal with | [ H : @JMeq ?x ?X ?y ?Y |- _ ] => ... end.
```
`` `(expr/defeq| @HEq ?α ?x $α ?y) `` converts only homogeneous `HEq`s via `eq_of_heq`.
-/
def simplOneHEq : TacticM Unit := firstHyp fun h => fun
  | `(expr/defeq| @HEq ?α ?x $α ?y) => do
    let _ := (α, x, y)
    let hName ← h.fvarId!.getUserName
    discard <| note (mkAppM ``eq_of_heq #[h]) hName
    clear h
  | _ => failure

scoped elab "simpl_heqs" : tactic => repeatAll simplOneHEq

/-! ## 5. `simplify_dep_elim` (`Program/Equality.v`) -/

private def introInjectAndRevert : TacticM Unit := do
  let h ← intro
  if let some newEqs ← injection h then
    discard <| revert newEqs

/--
Rocq (`Program/Equality.v`):
```coq
Ltac simplify_one_dep_elim_term c := match c with
  | @JMeq _ _ _ _ -> _ => ... | ?t = ?t -> _ => ... | block ?T => fail 1 | forall x, _ => ... end.
```
`` `(expr/reducible| ∀ _ : (?t : _) = $t, _) `` matches both non-dependent `t = t → B` and
dependent `∀ p : t = t, B p`, dispatching deletion vs `simplification_K`.
-/
def simplifyOneDepElim : TacticM Unit := withMainContext do
  let tgt ← getMainTarget
  match tgt with
  | `(expr/reducible| block _) => throwError "simplify_one_dep_elim: reached block"
  | `(expr/defeq| @HEq ?α ?x $α ?y → _) =>
    let _ := (α, x, y); applyDecl ``simplification_heq
  | `(expr/reducible| ∀ _ : (?t : _) = $t, _) =>
    let _ := t
    if !tgt.bindingBody!.hasLooseBVars then
      let h ← intro
      clear h
    else applyDecl ``simplification_K
  | `(expr/reducible| @Sigma.mk _ _ _ _ = @Sigma.mk _ _ _ _ → _)
  | `(expr/reducible| @PSigma.mk _ _ _ _ = @PSigma.mk _ _ _ _ → _) => introInjectAndRevert
  | `(expr/reducible| (?x : _) = (?y : _) → _) =>
    let trySubst : TacticM Unit := do
      unless (x.isFVar && !y.hasAnyFVar (· == x.fvarId!)) ||
          (y.isFVar && !x.hasAnyFVar (· == y.fvarId!)) do failure
      let h ← intro
      subst h
    let tryDiscrim : TacticM Unit := do
      let _ ← intro
      contradiction { emptyType := false }
    first [trySubst, introInjectAndRevert, tryDiscrim, discard intro]
  | `(expr/reducible| ∀ _, _) => discard intro
  | _ => throwError "simplify_one_dep_elim: no match"

scoped elab "simplify_dep_elim" : tactic => repeatAll simplifyOneDepElim

end Tactics

/-! ## Showcase Proofs & Negative Tests -/

theorem contradict_neg_neg_ne (x y z : Nat) (h : x ≠ y) (hz : y = z → x = y) : y ≠ z := by
  contradict h; exact hz h
theorem contradict_pos_neg_unfolded (P Q : Prop) (h : P) (hn : Q → ¬ P) : Q → False := by
  contradict h; exact hn h
theorem contradict_zero_eq_one (Q : Prop) (h : 0 = 1) : Q := by contradict h
theorem contradict_nonprop (Q : Prop) (h : Nat) (hn : Nat → False) : Q := by
  contradict h; exact hn

abbrev Flag := Bool
theorem destruct_all_abbrev_skips_let (a b : Flag) :
    let k : Bool := true; (a && (b || k)) = a := by
  intro k; destruct_all Bool
  all_goals have hk : k = true := rfl; simp [hk]

theorem simpl_subtype_proj_both (x : Nat) (hx : x > 0) :
    (⟨x, hx⟩ : {n : Nat // n > 0}).val + 1 = x + 1 := by
  unfold Subtype.val; simpl_subtype_proj
  fail_if_success simpl_subtype_proj
  rfl

theorem simpl_heqs_after_subst {α : Type} {P : α → Type} (a b : α) (pa : P a) (pb : P b)
    (hEq : a = b) (hHeq : pa ≍ pb) : (⟨a, pa⟩ : Sigma P) = ⟨b, pb⟩ := by
  simpl_heqs
  fail_if_success (have : pa = pb := ‹_›; exact this)
  subst hEq; simpl_heqs; subst hHeq; rfl

inductive Vec (α : Type) : Nat → Type where
  | nil : Vec α 0 | cons : α → Vec α n → Vec α (n + 1)

theorem dep_elim_vec {α : Type} {n : Nat} (a b : α) (va vb : Vec α n) :
    (⟨n + 1, Vec.cons a va⟩ : (m : Nat) × Vec α m) = ⟨n + 1, Vec.cons b vb⟩ →
    a = b ∧ va = vb := by
  simplify_dep_elim; exact ⟨rfl, rfl⟩

theorem dep_elim_K_and_block (x : Nat) (Q : x = x → Prop) (hq : Q rfl) :
    ∀ p : x = x, block (Q p) := by
  simplify_dep_elim; exact hq

theorem dep_elim_discrim (n : Nat) : (0 : Nat) = 1 → n = n + 1 := by simplify_dep_elim

end ExprQuotUseCaseRocqStdlib
