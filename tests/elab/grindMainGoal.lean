import Lean

/-!
Tests for `Lean.Elab.Tactic.Grind.MainGoal` and the programmatic `GrindTacticM` primitives
in `Sym.lean`, `Rewrite.lean`, `DSimp.lean`, and `BuiltinTactic.lean`.
-/

open Lean Meta Elab
open Lean.Elab.Tactic.Grind MainGoal

private def assertMainMaxShared (msg : String := "") : GrindTacticM Unit := do
  for g in ← getUnsolvedGoals do
    let decl ← g.mvarId.getDecl
    liftSymM <| g.mvarId.checkMaxShared msg
    for ldecl in decl.lctx do
      unless ldecl.isImplementationDetail do
        liftSymM <| ldecl.type.checkMaxShared s!"{msg} (hyp {ldecl.userName})"
        if let some v := ldecl.value? (allowNondep := true) then
          liftSymM <| v.checkMaxShared s!"{msg} (let {ldecl.userName})"

private def expectErrContains (substr : String) (tac : GrindTacticM Unit) : GrindTacticM Unit := do
  try
    tac
    throwError "expected error containing `{substr}`, but tactic succeeded"
  catch ex =>
    let s ← ex.toMessageData.toString
    unless (s.splitOn substr).length > 1 do
      throwError "expected error containing `{substr}`, got:\n{s}"

/-! ## 1. `exact`, `refl`, `assumption`, `apply` -/

syntax (name := gExactFirst) "g_exact_first" : grind
@[grind_tactic gExactFirst] def evalGExactFirst : GrindTactic := fun _ => do
  let tgt ← getMainTarget
  firstHyp fun h ty => do
    unless ← isDefEq ty tgt do failure
    exact h

example (p q : Prop) (hp : p) (hq : q) : p := by
  sym => g_exact_first

syntax (name := gExactErrors) "g_exact_errors" : grind
@[grind_tactic gExactErrors] def evalGExactErrors : GrindTactic := fun _ => do
  -- Wrong type error
  expectErrContains "Type mismatch" do
    exact (mkConst ``True.intro)
  -- Unassigned metavariable error
  expectErrContains "contains metavariables" do
    let m ← mkFreshExprMVar (mkConst ``Nat)
    exact m (check := false)
  -- Stale free variable diagnostic with default `check := true` AND `check := false`
  let h ← intro `h
  let m ← mkFreshExprSyntheticOpaqueMVar (mkConst ``True)
  let _ ← onGoal { (← getMainGoal) with mvarId := m.mvarId! } do
    expectErrContains "not in the goal's local context" do
      exact h
    expectErrContains "not in the goal's local context" do
      exact h (check := false)
  exact h

example (p : Prop) : p → p := by
  sym => g_exact_errors

syntax (name := gExactExprArg) "g_exact_expr_arg" : grind
@[grind_tactic gExactExprArg] def evalGExactExprArg : GrindTactic := fun _ => do
  let h ← intro `h
  -- `ExprArg` evaluates `` `(expr/sym| ...) `` in the updated main context without `withMainContext`
  exact `(expr/sym| And.intro $h True.intro)

example (p : Prop) : p → p ∧ True := by
  sym => g_exact_expr_arg

syntax (name := gExactAllowMVar) "g_exact_allow_mvar" : grind
@[grind_tactic gExactAllowMVar] def evalGExactAllowMVar : GrindTactic := fun _ => do
  let m ← mkFreshExprMVar (mkConst ``Nat)
  let n ← mkFreshExprSyntheticOpaqueMVar (mkConst ``Nat)
  let _ ← onGoal { (← getMainGoal) with mvarId := n.mvarId! } do
    exact m (check := false) (allowMVars := true)
  unless ← isDefEq m (mkNatLit 0) do
    throwError "failed to instantiate witness"
  exact (mkConst ``True.intro)

example : True := by
  sym => g_exact_allow_mvar

syntax (name := gRefl) "g_refl" : grind
@[grind_tactic gRefl] def evalGRefl : GrindTactic := fun _ => refl

syntax (name := gAssumption) "g_assumption" : grind
@[grind_tactic gAssumption] def evalGAssumption : GrindTactic := fun _ => assumption

example (n : Nat) : n + 0 = n := by
  sym => g_refl

example (a b : Nat) (_h : a = b) : HEq a a := by
  sym => g_refl

example (p : Prop) : p ↔ p := by
  sym => g_refl

/--
error: Tactic `rfl` failed: The left-hand side
  1
is not definitionally equal to the right-hand side
  2

case grind
⊢ 1 = 2
-/
#guard_msgs in
example : 1 = 2 := by
  sym => g_refl

example (p q : Prop) (hp : p) (hq : q) : p := by
  sym => g_assumption

/--
error: Tactic `assumption` failed

case grind
p : Prop
⊢ p
-/
#guard_msgs in
example (p : Prop) : p := by
  sym => g_assumption

syntax (name := gApplyAnd) "g_apply_and" : grind
@[grind_tactic gApplyAnd] def evalGApplyAnd : GrindTactic := fun _ => do
  let _h ← intro `hp
  let `(expr/sym| ?a ∧ ?b) ← getMainTarget | throwError "expected conjunction"
  -- `ExprArg` with `SymM Expr` and stale/occurs checks
  apply `(expr/sym| @And.intro $a $b)

example (p q : Prop) (hq : q) : p → p ∧ q := by
  sym =>
    g_apply_and
    · g_assumption
    · g_assumption

/-! ## 2. `intro`, `introN`, `intros`, `withIntro`, `withIntroN`, `withIntros` -/

syntax (name := gIntroTest) "g_intro_test" : grind
@[grind_tactic gIntroTest] def evalGIntroTest : GrindTactic := fun _ => do
  let h1 ← intro `h1
  let hs ← introN 2 (internalize := true)
  let rest ← intros
  unless hs.size == 2 && rest.size == 1 do
    throwError "unexpected intro counts: hs={hs.size}, rest={rest.size}"
  exact h1

example (p q r s : Prop) : p → q → r → s → p := by
  sym => g_intro_test

syntax (name := gWithIntrosTest) "g_with_intros_test" : grind
@[grind_tactic gWithIntrosTest] def evalGWithIntrosTest : GrindTactic := fun _ =>
  withIntro (name := `hp) (internalize := true) fun hp =>
    withIntroN 2 (names := [`hq, `hr]) (internalize := true) fun hs =>
      withIntros fun rest => do
        unless hs.size == 2 && rest.size == 1 do
          throwError "unexpected withIntro* counts"
        -- Ambient `LCtx` is already updated inside `withIntro*`:
        let _ ← inferType hp
        exact `(expr/sym| $hp)

example (p q r s : Prop) : p → q → r → s → p := by
  sym => g_with_intros_test

syntax (name := gIntrosZero) "g_intros_zero" : grind
@[grind_tactic gIntrosZero] def evalGIntrosZero : GrindTactic := fun _ => do
  let xs ← intros
  unless xs.isEmpty do
    throwError "expected empty array"
  refl

example : 1 = 1 := by
  sym => g_intros_zero

/-! ## 3. `refine` (hole order, tags, thunk context, pre-existing mvars, witness `.natural`) -/

syntax (name := gRefineAnd) "g_refine_and" : grind
@[grind_tactic gRefineAnd] def evalGRefineAnd : GrindTactic := fun _ => do
  let _h ← intro `hp
  refine do
    let tgt ← getMainTarget
    let `(expr/sym| ?a ∧ ?b) := tgt | throwError "not conjunction"
    `(expr/sym| (And.intro ?left ?right : $a ∧ $b))
  assertMainMaxShared "refine"
  let gs ← getUnsolvedGoals
  unless gs.length == 2 do throwError "expected 2 goals"

example (p q : Prop) (hq : q) : p → p ∧ q := by
  sym =>
    g_refine_and
    case left => g_assumption
    case right => g_assumption

syntax (name := gRefinePreexisting) "g_refine_preexisting" : grind
@[grind_tactic gRefinePreexisting] def evalGRefinePreexisting : GrindTactic := fun _ => do
  let witness ← mkFreshExprMVar (mkConst ``Nat)
  refine do
    `(expr/sym| @Exists.intro Nat (fun n => n = 0) $witness ?prf)
  assertMainMaxShared "refine witness"
  let gs ← getUnsolvedGoals
  unless gs.length == 1 do
    throwError "expected 1 goal, got {gs.length}"
  liftMetaTactic fun g => do
    unless ← isDefEq witness (mkNatLit 0) do
      throwError "failed to assign witness"
    return [g]
  refl

example : ∃ n : Nat, n = 0 := by
  sym => g_refine_preexisting

syntax (name := gRefineNatural) "g_refine_natural" : grind
@[grind_tactic gRefineNatural] def evalGRefineNatural : GrindTactic := fun _ => do
  expectErrContains "placeholder" do
    refine do
      mkFreshExprMVar (← getMainTarget) .natural
  -- Non-`Prop` natural witness metavariable retains `.natural` kind
  refine (allowNatural := true) do
    let w ← mkFreshExprMVar (mkConst ``Nat) .natural
    `(expr/sym| @Exists.intro Nat (fun _ => True) $w True.intro)
  assertMainMaxShared "refine natural witness"
  let g := (← getMainGoal).mvarId
  unless (← g.getKind).isNatural do
    throwError "expected non-Prop witness metavariable to preserve .natural kind"
  exact (mkNatLit 0)

example : ∃ _n : Nat, True := by
  sym => g_refine_natural

/-! ## 4. `note`, `withNote`, `internalize`, `internalizeAll`, `finish`, `tryCommit finish` -/

syntax (name := gNoteTest) "g_note_test" : grind
@[grind_tactic gNoteTest] def evalGNoteTest : GrindTactic := fun _ => do
  let h1 ← intro `h1 (internalize := false)
  let h2 ← note h1 (name := `_) (internalize := false)
  assertMainMaxShared "note"
  unless ← hasHyp h2 do
    throwError "expected h2 in context"
  let idxBefore := (← getMainGoal).nextDeclIdx
  let closed ← tryCommit finish
  if closed then
    throwError "expected `finish` to fail before internalization"
  unless (← getMainGoal).nextDeclIdx == idxBefore do
    throwError "expected `tryCommit finish` to restore goal state"
  internalize 1
  internalizeAll
  finish

example (p : Prop) : p → p := by
  sym => g_note_test

syntax (name := gWithNoteTest) "g_with_note_test" : grind
@[grind_tactic gWithNoteTest] def evalGWithNoteTest : GrindTactic := fun _ => do
  let `(expr/sym| ?t → _) ← getMainTarget | throwError "expected implication"
  let h ← intro `h (internalize := false)
  withNote `(expr/sym| $h) (fun h' => do
    assertMainMaxShared "withNote"
    unless ← hasHyp h' do
      throwError "new hypothesis missing"
    let _ ← inferType h'
    finish) (type? := some t) (internalize := true)

example (p : Prop) : p → p := by
  sym => g_with_note_test

/-! ## 5. `proveBy` (shares main goal's E-graph facts & preserves outer goals) -/

syntax (name := gProveByEGraph) "g_proveBy_egraph" : grind
@[grind_tactic gProveByEGraph] def evalGProveByEGraph : GrindTactic := fun _ => do
  let x ← intro `x
  let y ← intro `y
  let _ ← intro `hxy (internalize := true)
  -- No `withMainContext` needed: `proveBy` and `note` accept `ExprArg`!
  let pf ← proveBy `(expr/sym| $x + 1 = $y + 1) finish
  let hEq ← note pf (name := `hSucc) (internalize := true)
  unless ← hasHyp hEq do
    throwError "expected hSucc"
  finish

example : ∀ x y : Nat, x = y → x + 1 = y + 1 := by
  sym => g_proveBy_egraph

syntax (name := gProveByIncomplete) "g_proveBy_incomplete" : grind
@[grind_tactic gProveByIncomplete] def evalGProveByIncomplete : GrindTactic := fun _ => do
  discard <| proveBy (mkConst ``False) (pure ())

/--
error: Tactic `proveBy` failed: auxiliary goal has unsolved subgoals
⊢ False

⊢ False
-/
#guard_msgs in
example : True := by
  sym => g_proveBy_incomplete

/-! ## 6. `change`, `replaceTargetEq`, `exfalso`, `exfalsoWith`, `absurd`, `rwTarget`, `byContra` -/

syntax (name := gChangeTest) "g_change_test" : grind
@[grind_tactic gChangeTest] def evalGChangeTest : GrindTactic := fun _ => do
  expectErrContains "not definitionally equal" do
    change (mkConst ``False)
  change `(expr| 1 + 1 = 2)
  assertMainMaxShared "change"
  refl

example : 2 = 2 := by
  sym => g_change_test

syntax (name := gReplaceTargetEq) "g_replace_target_eq" : grind
@[grind_tactic gReplaceTargetEq] def evalGReplaceTargetEq : GrindTactic := fun _ => do
  let h ← intro `h
  let hf ← intro `hf
  replaceTargetEq `(expr| False) h
  assertMainMaxShared "replaceTargetEq"
  exfalso
  assertMainMaxShared "exfalso"
  exact hf

example (p : Prop) : p = False → False → p := by
  sym => g_replace_target_eq

syntax (name := gExfalsoWithTest) "g_exfalsoWith_test" : grind
@[grind_tactic gExfalsoWithTest] def evalGExfalsoWithTest : GrindTactic := fun _ => do
  let h ← intro `hFalse
  expectErrContains "Type mismatch" do
    exfalsoWith (mkConst ``True.intro)
  exfalsoWith `(expr/sym| $h)

example (p : Prop) : False → p := by
  sym => g_exfalsoWith_test

syntax (name := gAbsurdTest) "g_absurd_test" : grind
@[grind_tactic gAbsurdTest] def evalGAbsurdTest : GrindTactic := fun _ => do
  let hp ← intro `hp
  let hnp ← intro `hnp
  let hother ← intro `hother
  expectErrContains "Type mismatch" do
    absurd hp hother
  absurd hp hnp

example (p q r : Prop) : p → (p → False) → q → r := by
  sym => g_absurd_test

axiom polyCondEq {α : Type u} (x y : α) : x = x → x = y

syntax (name := gRwTargetPoly) "g_rwTarget_poly" : grind
@[grind_tactic gRwTargetPoly] def evalGRwTargetPoly : GrindTactic := fun _ => do
  let a ← intro `a
  let b ← intro `b
  let hrefl ← intro `hrefl
  rwTarget `(expr/sym| @polyCondEq Nat $a $b)
  assertMainMaxShared "rwTarget poly side goal"
  let gs ← getUnsolvedGoals
  unless gs.length == 2 do
    throwError "expected 2 goals, got {gs.length}"
  unless ← tryTrivialClose do
    throwError "expected tryTrivialClose to close `b = b`"
  let sideGoal := (← getMainGoal).mvarId
  unless (← sideGoal.getKind).isSyntheticOpaque do
    throwError "expected Prop side goal of rwTarget to be .syntheticOpaque"
  exact hrefl

example : ∀ a b : Nat, a = a → a = b := by
  sym => g_rwTarget_poly

syntax (name := gRwTargetCfgAndMVars) "g_rwTarget_cfg_mvars" : grind
@[grind_tactic gRwTargetCfgAndMVars] def evalGRwTargetCfgAndMVars : GrindTactic := fun _ => do
  let heq ← intro `heq
  -- Rewriting only the first occurrence (`occs := .pos [1]`) leaves `b = a`
  rwTarget heq (cfg := { occs := .pos [1] })
  assertMainMaxShared "rwTarget cfg"
  rwTarget heq (symm := true)
  unless ← tryTrivialClose do
    throwError "expected tryTrivialClose"

example (a b : Nat) : a = b → a = b := by
  sym => g_rwTarget_cfg_mvars

syntax (name := gRwTargetAllowMVars) "g_rwTarget_allow_mvars" : grind
@[grind_tactic gRwTargetAllowMVars] def evalGRwTargetAllowMVars : GrindTactic := fun _ => do
  let h ← intro `h
  expectErrContains "resulting target contains metavariables" do
    rwTarget h
  rwTarget h (allowMVars := true)
  assertMainMaxShared "rwTarget allowMVars"
  let gs ← getUnsolvedGoals
  unless gs.length == 2 do
    throwError "expected 2 goals, got {gs.length}"
  unless ← isDefEq (← getMainTarget) (mkConst ``True) do
    throwError "expected target unified with True"
  exact (mkConst ``True.intro)

example (p : Prop) : (∀ y : Prop, p = y) → p := by
  sym => g_rwTarget_allow_mvars

opaque symP : Nat → Prop
opaque symQ : Nat → Prop
axiom symPQ : ∀ x, symP x → symQ x

syntax (name := gByContraTest) "g_byContra_test" : grind
@[grind_tactic gByContraTest] def evalGByContraTest : GrindTactic := fun _ => do
  let h ← intro `hp (internalize := true)
  withByContra fun hnot => do
    assertMainMaxShared "byContra"
    unless ← hasHyp h do throwError "expected hp"
    unless ← hasHyp hnot do throwError "expected negated hyp"
    expectErrContains "already `False`" do
      discard byContra
    finish

example (x : Nat) : symP x → symQ x := by
  sym [symPQ] => g_byContra_test

/-! ## 7. `dsimpMainGoal` + R5 regression (`intro hp; dsimpMainGoal; exact hp`) -/

def myWrap (p : Prop) : Prop := p

syntax (name := gDSimpTest) "g_dsimp_test" : grind
@[grind_tactic gDSimpTest] def evalGDSimpTest : GrindTactic := fun _ => do
  if ← tryTrivialClose then throwError "expected (1, 2).1 = 1 not to be trivially reflexive"
  let methods : Sym.DSimp.Methods := { pre := Sym.DSimp.dsimpProj }
  let closed1 ← dsimpMainGoal methods (cacheKey? := some `testDSimp)
  if closed1 then throwError "expected not closed"
  assertMainMaxShared "dsimp"
  let closed2 ← dsimpMainGoal methods (cacheKey? := some `testDSimp)
  if closed2 then throwError "expected no progress"
  unless ← tryTrivialClose do throwError "expected `1 = 1` after dsimpProj"

example : (1, 2).1 = 1 := by
  sym => g_dsimp_test

syntax (name := gDSimpTrue) "g_dsimp_true" : grind
@[grind_tactic gDSimpTrue] def evalGDSimpTrue : GrindTactic := fun _ => do
  let methods : Sym.DSimp.Methods := { pre := Sym.DSimp.unfold (NameSet.ofList [``myWrap]) }
  let closed ← dsimpMainGoal methods
  unless closed do
    throwError "expected dsimpMainGoal to close `myWrap True`"

example : myWrap True := by
  sym => g_dsimp_true

-- R5 regression: `dsimpMainGoal` preserves hypotheses introduced right before it without
-- `withMainContext`, and keeps the resulting goal maximally shared.
syntax (name := gDSimpPreservesLCtx) "g_dsimp_preserves_lctx" : grind
@[grind_tactic gDSimpPreservesLCtx] def evalGDSimpPreservesLCtx : GrindTactic := fun _ => do
  let hp ← intro `hp (internalize := true)
  let methods : Sym.DSimp.Methods := { pre := Sym.DSimp.unfold (NameSet.ofList [``myWrap]) }
  let closed ← dsimpMainGoal methods
  if closed then throwError "expected subgoal `p`, not closed"
  assertMainMaxShared "R5 dsimp preserves lctx"
  exact hp

example (p : Prop) : p → myWrap p := by
  sym => g_dsimp_preserves_lctx

/-! ## 8. Guarded Lifter: R3a, R3b, Rollback, and `commitGrindIfNoEx` Abort Messages -/

syntax (name := gBadClearLast) "g_bad_clear_last" : grind
@[grind_tactic gBadClearLast] def evalGBadClearLast : GrindTactic := fun _ => do
  let h ← intro `hp (internalize := true)
  liftMetaTactic fun g => return [← g.clear h.fvarId!]

/--
error: cannot remove or modify hypotheses in `sym =>` mode (local context shrank from 4 to 3 declarations)
-/
#guard_msgs in
example (p q : Prop) : p → q → q := by
  sym => g_bad_clear_last

syntax (name := gBadClearMiddle) "g_bad_clear_middle" : grind
@[grind_tactic gBadClearMiddle] def evalGBadClearMiddle : GrindTactic := fun _ => do
  let _hp ← intro `hp (internalize := true)
  let hq ← intro `hq (internalize := true)
  let _hr ← intro `hr (internalize := true)
  liftMetaTactic fun g => return [← g.clear hq.fvarId!]

/--
error: cannot remove or modify hypotheses in `sym =>` mode (hypothesis `hq` was cleared)
-/
#guard_msgs in
example (p q r : Prop) : p → q → r → r := by
  sym => g_bad_clear_middle

syntax (name := gBadRevert) "g_bad_revert" : grind
@[grind_tactic gBadRevert] def evalGBadRevert : GrindTactic := fun _ => do
  let h ← intro `hp (internalize := true)
  liftMetaTactic fun g => return [(← g.revert #[h.fvarId!]).2]

/--
error: cannot remove or modify hypotheses in `sym =>` mode (local context shrank from 3 to 2 declarations)
-/
#guard_msgs in
example (p : Prop) : p → p := by
  sym => g_bad_revert

-- Verify rollback: when a destructive `liftMetaTactic` fails inside `tryCommit`, state is restored
-- intact and `finish` still proves the goal.
syntax (name := gBadClearRollback) "g_bad_clear_rollback" : grind
@[grind_tactic gBadClearRollback] def evalGBadClearRollback : GrindTactic := fun _ => do
  let h ← intro `hp (internalize := true)
  let ok ← tryCommit <| liftMetaTactic fun g => return [← g.clear h.fvarId!]
  if ok then throwError "expected lifter to reject clear"
  unless ← hasHyp h do throwError "expected hp to still exist after rollback"
  assertMainMaxShared "after rollback"
  finish

example (p : Prop) : p → p := by
  sym => g_bad_clear_rollback

-- R3a regression: clearing in the middle followed by introducing is rejected WITHOUT `sym.debug`.
syntax (name := gBadClearMiddleThenIntro) "g_bad_clear_middle_then_intro" : grind
@[grind_tactic gBadClearMiddleThenIntro] def evalGBadClearMiddleThenIntro : GrindTactic :=
  fun _ => do
    let _hp ← intro `hp (internalize := true)
    let hq ← intro `hq (internalize := true)
    let _hr ← intro `hr (internalize := true)
    liftMetaTactic fun g => do
      let g ← g.clear hq.fvarId!
      let (_, g) ← g.intro `hs
      return [g]

/--
error: cannot remove or modify hypotheses in `sym =>` mode (hypothesis `hq` was cleared)
-/
#guard_msgs in
example (p q r s : Prop) : p → q → r → s → r := by
  sym => g_bad_clear_middle_then_intro

-- R3b regression: newly appended hypotheses added through `liftMetaTactic` have their types
-- (and `let`-values) re-shared so `checkMaxShared` passes on every hypothesis in `LCtx`.
syntax (name := gLifterResharesNewHyps) "g_lifter_reshares_new_hyps" : grind
@[grind_tactic gLifterResharesNewHyps] def evalGLifterResharesNewHyps : GrindTactic :=
  fun _ => do
    liftMetaTactic fun g => do
      -- Construct an unshared type `True ∧ True`
      let unsharedTy := mkApp2 (mkConst ``And) (mkConst ``True) (mkConst ``True)
      let unsharedPf := mkApp4 (mkConst ``And.intro) (mkConst ``True) (mkConst ``True)
        (mkConst ``True.intro) (mkConst ``True.intro)
      let (_, g) ← (← g.assert `hNew unsharedTy unsharedPf).intro1
      return [g]
    assertMainMaxShared "R3b new hyp"
    exact (mkConst ``True.intro)

example : True := by
  sym => g_lifter_reshares_new_hyps

-- `commitGrindIfNoEx` preserves `abortTacticExceptionId` error messages in the log while rolling
-- back state.
syntax (name := gCommitAbortPreservesMsg) "g_commit_abort_msg" : grind
@[grind_tactic gCommitAbortPreservesMsg] def evalGCommitAbortPreservesMsg : GrindTactic :=
  fun _ => do
    discard <| commitGrindIfNoEx (α := Unit) do
      let _ ← intro `hp
      logError "preserved abort error"
      throwAbortTactic

/--
error: preserved abort error
-/
#guard_msgs in
example (p : Prop) : p → p := by
  sym => g_commit_abort_msg

/-! ## 9. Dual-namespace & PR #2 compatibility checks -/

section PR2Compat
open Lean.Elab.Tactic.Grind

syntax (name := gPR2Compat) "g_pr2_compat" : grind
@[grind_tactic gPR2Compat] def evalGPR2Compat : GrindTactic := fun _ => do
  whileGoals do
    if ← assumption? then return
    if ← refl? then return
    if ← simpMainGoal {} then return
    andThenSubgoals (applyDecl ``And.intro)
      (firstHyp fun h _ => MainGoal.exact h)
      (discard <| firstHyp? fun h _ => MainGoal.exact h)

example (p : Prop) (hp : p) : p ∧ p := by
  sym => g_pr2_compat

end PR2Compat

section BothNamespaces
open Lean.Elab.Tactic MainGoal Lean.Elab.Tactic.Grind Lean.Elab.Tactic.Grind.MainGoal

def grindHelper : GrindTacticM Unit := do
  whileGoals do
    headBetaMainGoal
    first [
      exact (mkConst ``True.intro),
      apply (mkConst ``And.intro),
      discard <| intro (internalize := true),
      finish
    ]

syntax (name := gBothNs) "g_both_ns" : grind
@[grind_tactic gBothNs] def evalGBothNs : GrindTactic := fun _ => grindHelper

example (p : Prop) : p → True ∧ p := by
  sym => g_both_ns

end BothNamespaces

/-! ## 10. Audit regressions (`withIntroN`, `absurd`, `assumption?`, `.natural`, `have`, `progress`) -/

section AuditRegressions
open Lean.Elab.Tactic.Grind MainGoal

-- 1. `withIntroN 0` with non-empty `names` introduces 0 binders; `_` in `names` stays hygienic;
--    failing `withIntroN` rolls back atomically with no partial intro leak.
syntax (name := gAuditIntroN) "g_audit_introN" : grind
@[grind_tactic gAuditIntroN] def evalGAuditIntroN : GrindTactic := fun _ => do
  withIntroN 0 (names := [`unused1, `unused2]) fun hs => do
    unless hs.isEmpty do throwError "expected 0 intros"
    let ty ← getMainTarget
    unless ty.isForall do throwError "withIntroN 0 should not have introduced binders"
  -- Failing `withIntroN 3` on a 2-binder goal must not leak partial intros.
  let targetBefore ← getMainTarget
  let ok ← tryCommit (withIntroN 3 (names := [`a, `b]) fun _ => pure ())
  if ok then throwError "expected withIntroN 3 to fail on 2-binder goal"
  let targetAfter ← getMainTarget
  unless targetBefore == targetAfter do
    throwError "withIntroN leaked partial intros on failure"
  -- `_` in `names` uses a fresh binder-derived name, not literal `_`.
  withIntroN 2 (names := [`_, `hp]) fun hs => do
    unless hs.size == 2 do throwError "expected 2 intros"
    let decl0 ← hs[0]!.fvarId!.getDecl
    if decl0.userName == `_ then
      throwError "expected hygienic name for `_`, got literal `_`"
    exact hs[1]!

example (p q : Prop) : q → p → p := by
  sym => g_audit_introN

-- 2. `Grind.MainGoal.absurd` rejects non-`Prop` hypothesis & `exfalsoWith` rejects mvars.
syntax (name := gAuditAbsurdNonProp) "g_audit_absurd_nonprop" : grind
@[grind_tactic gAuditAbsurdNonProp] def evalGAuditAbsurdNonProp : GrindTactic := fun _ => do
  withIntroN 2 (names := [`n, `hfn]) fun hs => do
    let ok ← tryCommit (absurd hs[0]! hs[1]!)
    if ok then throwError "expected absurd to reject non-Prop hypothesis"
    let m ← mkFreshExprMVar (some (mkConst ``False))
    let ok2 ← tryCommit (exfalsoWith m)
    if ok2 then throwError "expected exfalsoWith to reject metavariable"
    exact (mkApp hs[1]! hs[0]!)

example : Nat → (Nat → False) → False := by
  sym => g_audit_absurd_nonprop

-- 3. `Grind.MainGoal.assumption` works with `.syntheticOpaque` target metavariables after `refine`.
syntax (name := gAuditAssumptionSynthOpaque) "g_audit_assumption_synth_opaque" : grind
@[grind_tactic gAuditAssumptionSynthOpaque] def evalGAuditAssumptionSynthOpaque : GrindTactic := fun _ => do
  withIntro fun hp => do
    let mQ ← mkFreshExprSyntheticOpaqueMVar (mkSort 0)
    let mPf ← mkFreshExprSyntheticOpaqueMVar mQ
    let goal ← getMainGoal
    let ((), rem) ← onGoal { goal with mvarId := mPf.mvarId! } assumption
    unless rem.isEmpty do
      throwError "expected assumption to close syntheticOpaque target metavariable"
    unless ← mQ.mvarId!.isAssigned do
      throwError "expected assumption to assign syntheticOpaque metavariable ?Q"
    exact hp

example (p : Prop) : p → p := by
  sym => g_audit_assumption_synth_opaque

-- 4. `reshareSubgoal` & `dsimpMainGoal` preserve `.natural` kind on data-witness goals with
--    reducible alias types.
@[reducible] def MyNatAlias := Nat

syntax (name := gAuditReshareNatural) "g_audit_reshare_natural" : grind
@[grind_tactic gAuditReshareNatural] def evalGAuditReshareNatural : GrindTactic := fun _ => do
  let m ← withMainContext <| mkFreshExprMVar (some (mkConst ``MyNatAlias)) .natural `w
  let m' ← reshareSubgoal m.mvarId!
  unless (← m'.getKind).isNatural do
    throwError "reshareSubgoal clobbered .natural data witness to syntheticOpaque"
  m'.assign (mkNatLit 0)
  refl

example : (0 : Nat) = 0 := by
  sym => g_audit_reshare_natural

-- 5. `checkHoleFreeExtension` catches modifying a non-dependent `have` value in the local context.
syntax (name := gAuditHaveMutation) "g_audit_have_mutation" : grind
@[grind_tactic gAuditHaveMutation] def evalGAuditHaveMutation : GrindTactic := fun _ => do
  let ok ← tryCommit <| liftMetaTactic fun g => do
    let decl ← g.getDecl
    let some hdecl := decl.lctx.findFromUserName? `hv | throwError "missing hv"
    let lctx' := decl.lctx.modifyLocalDecl hdecl.fvarId fun _ =>
      .ldecl hdecl.index hdecl.fvarId hdecl.userName hdecl.type (mkNatLit 1) true hdecl.kind
    let mNew ← mkFreshExprMVarAt lctx' decl.localInstances decl.type .syntheticOpaque decl.userName
    g.assign mNew
    return [mNew.mvarId!]
  if ok then
    throwError "checkHoleFreeExtension failed to reject non-dependent `have` value mutation"
  refl

example : (0 : Nat) = 0 := by
  have hv : Nat := 0
  sym => g_audit_have_mutation

-- 6. `Grind.MainGoal.note` runs `occursCheck` on `type?`, and `progress internalize` succeeds.
syntax (name := gAuditNoteAndProgress) "g_audit_note_and_progress" : grind
@[grind_tactic gAuditNoteAndProgress] def evalGAuditNoteAndProgress : GrindTactic := fun _ => do
  withIntro (internalize := false) fun h => do
    progress (internalize 1)
    let okNoProg ← tryCommit (progress (internalize 1))
    if okNoProg then throwError "expected progress (internalize 1) to fail when nothing pending"
    let g := (← getMainGoal).mvarId
    let okCycle ← tryCommit (discard <| note (mkConst ``True.intro) (type? := some (mkMVar g)))
    if okCycle then throwError "expected note to reject occursCheck failure on type?"
    exact h

example (p : Prop) : p → p := by
  sym => g_audit_note_and_progress

end AuditRegressions
