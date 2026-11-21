import Lean

/-!
Tests for `Lean.Elab.Tactic.MainGoal` primitives and scoped combinators.
-/

namespace TacticMainGoalTest

open Lean Meta Elab Tactic MainGoal

private def hasSubstr (s pat : String) : Bool :=
  (s.splitOn pat).length > 1

/-! ## 1. `intro`, `introN`, `intros`, `withIntro*`, `revert`, `exact`, `assumption`, `refl` -/

elab "mg_intro_exact" : tactic => do
  let h ← intro `h
  exact h

example (P : Prop) : P → P := by
  mg_intro_exact

elab "mg_withIntro_ergonomics" : tactic => do
  withIntro fun x => do
    withIntro fun h => do
      -- `expr` quotation works directly in `exact` / `proveBy` without `withMainContext`
      let pf ← proveBy `(expr| $x = $x) refl
      exact `(expr| And.intro $h $pf)

example : ∀ n : Nat, n = 0 → n = 0 ∧ n = n := by
  mg_withIntro_ergonomics

elab "mg_withIntroN_withIntros" : tactic => do
  withIntroN 2 (names := [`a, `b]) fun hs => do
    withIntros fun more => do
      exact `(expr| And.intro $(hs[0]!) $(more[0]!))

example (P Q R : Prop) : P → Q → R → P ∧ R := by
  mg_withIntroN_withIntros

elab "mg_introN_revert_roundtrip" : tactic => do
  let hs ← introN 3 [`a, `b, `c]
  let n ← revert hs (preserveOrder := true)
  unless n == 3 do
    throwError "expected 3 reverted hypotheses, got {n}"
  let hs' ← introN n
  exact hs'[1]!

example (P Q R : Prop) : P → Q → R → Q := by
  mg_introN_revert_roundtrip

elab "mg_revert_deps" : tactic => do
  let hs ← intros
  -- `hs[0]` is `n : Nat`, `hs[1]` is `h : n = 0`; reverting `#[hs[0]]` also reverts `hs[1]`
  let count ← revert #[hs[0]!]
  unless count == 2 do
    throwError "expected 2 reverted declarations (with dependency), got {count}"
  let _ ← introN count
  assumption

example : ∀ (n : Nat), n = 0 → n = 0 := by
  mg_revert_deps

/-! ## 2. `refl` (`Eq`, `@[refl]` relation, `HEq`) -/

def MyRel (x y : Nat) : Prop := x = y

@[refl] theorem myRel_refl (x : Nat) : MyRel x x := rfl

elab "mg_refl" : tactic => refl

example (x : Nat) : x + 0 = x := by mg_refl
example (x : Nat) : MyRel x x := by mg_refl
example (α : Type) (x : α) : HEq x x := by mg_refl

/-! ## 3. `exact` checks (type mismatch, mvars, R2a re-instantiation, stale fvar) -/

elab "mg_exact_checks" : tactic => do
  let _h ← intro `h
  -- Wrong type rejected
  let wrongOk ← tryCommit do exact (mkConst ``True.intro)
  if wrongOk then
    throwError "exact unexpectedly accepted wrong type"
  -- Leftover metavariables rejected unless `allowMVars := true`
  let m ← withMainContext <| mkFreshExprMVar (some (mkConst ``Nat))
  let mvarErr ← tryCommit do exact (mkApp2 (mkConst ``Eq.refl [1]) (mkConst ``Nat) m)
  if mvarErr then
    throwError "exact unexpectedly accepted unassigned metavariable"
  let p ← intro `p
  exact p

example (P Q : Prop) : P → Q → Q := by
  mg_exact_checks

-- R2a regression: natural mvar assigned by `isDefEq` inside `exact` must be allowed
elab "mg_exact_r2a" : tactic => do
  let mTy ← withMainContext <| mkFreshExprMVar (some (mkSort 1))
  exact (mkApp2 (mkConst ``Eq.refl [1]) mTy (mkNatLit 1))

example : 1 = 1 := by
  mg_exact_r2a

elab "mg_exact_allow_mvars" : tactic => do
  let m ← withMainContext <| mkFreshExprMVar (some (mkConst ``Nat))
  let eqProof := mkApp2 (mkConst ``Eq.refl [1]) (mkConst ``Nat) m
  exact eqProof (allowMVars := true)

example : ∃ n : Nat, n = n := by
  constructor
  mg_exact_allow_mvars
  exact 0

elab "mg_stale_diagnostics" : tactic => do
  let _hp ← intro `hp
  let h ← intro `h
  clear h
  -- Stale handle to `clear` names the stale fvar
  let clearMsg ← Tactic.tryCatch
    (do clear h; pure "")
    (fun ex => ex.toMessageData.toString)
  unless hasSubstr clearMsg h.fvarId!.name.toString do
    throwError "clear stale diagnostic did not name fvar {h.fvarId!.name}: {clearMsg}"
  -- Stale handle to `exact` (both `check := true` and `check := false`) names the stale fvar
  let exactMsg1 ← Tactic.tryCatch
    (do exact h; pure "")
    (fun ex => ex.toMessageData.toString)
  unless hasSubstr exactMsg1 h.fvarId!.name.toString do
    throwError "exact (check := true) stale diagnostic did not name fvar: {exactMsg1}"
  let exactMsg2 ← Tactic.tryCatch
    (do exact h (check := false); pure "")
    (fun ex => ex.toMessageData.toString)
  unless hasSubstr exactMsg2 h.fvarId!.name.toString do
    throwError "exact (check := false) stale diagnostic did not name fvar: {exactMsg2}"
  -- Non-fvar passed to `clear` throws readable error instead of panicking
  let nonFVarMsg ← Tactic.tryCatch
    (do clear (mkConst ``True.intro); pure "")
    (fun ex => ex.toMessageData.toString)
  unless hasSubstr nonFVarMsg "expected hypothesis" do
    throwError "unexpected non-fvar diagnostic: {nonFVarMsg}"
  assumption

example (P : Prop) : P → P → P := by
  mg_stale_diagnostics

/-! ## 4. `refine` (thunk context, hole order, tags, pre-existing mvars, `allowNatural`) -/

elab "mg_refine_tagged" : tactic => do
  let ha ← intro `ha
  let hb ← intro `hb
  -- Pre-existing unassigned metavariable must NOT be turned into a goal by `refine`
  let preMVar ← withMainContext <| mkFreshExprMVar (some (mkConst ``Nat))
  let `(expr| (?a ∧ ?b) ∧ True) ← getMainTarget | throwError "unexpected target"
  refine `(expr| And.intro (And.intro ?left ?right : $a ∧ $b) ((fun _ : Nat => True.intro) $preMVar))
  let gs ← getUnsolvedGoals
  let tags ← gs.mapM (·.getTag)
  unless tags == [`left, `right] do
    throwError "expected tags [`left, `right], got {tags}"
  if ← preMVar.mvarId!.isAssigned then
    throwError "expected preMVar to remain unassigned after refine"
  exact ha
  exact hb
  preMVar.mvarId!.assign (mkNatLit 0)

example (A B : Prop) : A → B → (A ∧ B) ∧ True := by
  mg_refine_tagged

elab "mg_refine_untagged" : tactic => do
  let ha ← intro `ha
  let hb ← intro `hb
  let `(expr| ?a ∧ ?b) ← getMainTarget | throwError "unexpected target"
  refine `(expr| (And.intro ?_ ?_ : $a ∧ $b))
  let gs ← getUnsolvedGoals
  unless gs.length == 2 do
    throwError "expected 2 untagged goals, got {gs.length}"
  let tags ← gs.mapM (·.getTag)
  unless tags[0]! != tags[1]! && !tags[0]!.isAnonymous && !tags[1]!.isAnonymous do
    throwError "expected distinct non-anonymous refine tags, got {tags}"
  exact ha
  exact hb

example (A B : Prop) : A → B → A ∧ B := by
  mg_refine_untagged

elab "mg_refine_natural" : tactic => do
  -- Reject unassigned natural mvar when `allowNatural := false`
  let natRejected ← tryCommit do
    refine (allowNatural := false) do
      let m ← mkFreshExprMVar (some (mkConst ``True))
      return m
  if natRejected then
    throwError "refine unexpectedly accepted unassigned natural mvar"
  -- Allow unassigned natural mvar when `allowNatural := true`
  refine (allowNatural := true) do
    mkAppM ``And.intro #[← mkFreshExprMVar (some (mkConst ``True)), mkConst ``True.intro]
  constructor

example : True ∧ True := by
  mg_refine_natural

/-! ## 5. `apply`, `applyDecl`, `constructor`, `left`, `right`, `exfalso`, `contradiction` -/

elab "mg_apply_and_ctors" : tactic => do
  let hp ← intro `hp
  constructor
  focus do
    left
    apply hp
  applyDecl ``Eq.symm
  refl

example (P Q : Prop) (a : Nat) : P → (P ∨ Q) ∧ a = a := by
  mg_apply_and_ctors

elab "mg_exfalso_contradiction" : tactic => do
  let _h ← intro `h
  exfalso
  contradiction

example (P : Prop) : False → P := by
  mg_exfalso_contradiction

/-! ## 6. `note`, `withNote`, `clear`, `tryClear`, `proveBy`, abort rollback -/

elab "mg_note_clear_proveBy" : tactic => do
  withIntro fun x => do
    withIntro fun h => do
      let outerBefore ← getUnsolvedGoals
      let auxPf ← proveBy `(expr| $x = 1 + 0) do
        exact h
      let outerAfter ← getUnsolvedGoals
      unless outerBefore == outerAfter do
        throwError "proveBy mutated outer goal list"
      let incompleteOk ← tryCommit do
        discard <| proveBy (mkConst ``True) (pure ())
      if incompleteOk then
        throwError "proveBy unexpectedly succeeded with unsolved goal"
      let h1 ← note auxPf `h1
      if ← tryClear x then
        throwError "tryClear unexpectedly cleared variable with forward dependencies"
      unless ← tryClear h do
        throwError "tryClear failed on non-dependent hypothesis"
      withNote `(expr| $h1) (name := `_) fun h2 => do
        let decl ← withMainContext <| h2.fvarId!.getDecl
        if decl.userName == `_ || decl.userName.isAnonymous then
          throwError "note with `_` kept literal/anonymous userName: {decl.userName}"
        exact h2

example : ∀ x : Nat, x = 1 + 0 → x = 1 := by
  mg_note_clear_proveBy

-- Verify `commitTacticIfNoEx` preserves `abortTacticExceptionId` error messages in `proveBy`/`refine`
elab "mg_abort_msg_preserved" : tactic => do
  let mctxBefore ← getMCtx
  let goalsBefore ← getUnsolvedGoals
  let msgsBefore ← Core.getMessageLog
  let checkAbort (act : TacticM Unit) (label : String) : TacticM Unit := do
    let threwAbort ← Tactic.tryCatch
      (do act; pure false)
      (fun ex => pure (isAbortTacticException ex))
    unless threwAbort do
      throwError "{label}: expected abort tactic exception"
    unless (← getMCtx).mvarCounter == mctxBefore.mvarCounter do
      throwError "{label}: MCtx leaked across abort"
    unless (← getUnsolvedGoals) == goalsBefore do
      throwError "{label}: goals leaked across abort"
    let newMsgs := (← Core.getMessageLog).toArray.extract msgsBefore.toArray.size
    let strs ← newMsgs.mapM (·.data.toString)
    unless strs.any (hasSubstr · "boom_abort_msg") do
      throwError "{label}: abort message lost from message log"
    Core.setMessageLog msgsBefore
  checkAbort (discard <| proveBy (mkConst ``True) do
    let _ ← withMainContext <| mkFreshExprMVar (some (mkConst ``Nat))
    logError "boom_abort_msg"
    throwAbortTactic) "proveBy"
  checkAbort (refine do
    let _ ← mkFreshExprMVar (some (mkConst ``Nat))
    logError "boom_abort_msg"
    throwAbortTactic) "refine"
  exact (mkConst ``True.intro)

example : True := by
  mg_abort_msg_preserved

/-! ## 7. `replaceHyp`, `change`, `changeHyp`, `replaceTargetEq`, `rwTarget`, `rwHyp` -/

elab "mg_replaceHyp_subst" : tactic => do
  let _ ← introN 2 [`a, `b]
  let h1 ← intro `h1
  let h2 ← intro `h2
  let upd ← replaceHyp h1 (mkAppM ``Eq.symm #[h1])
  let h2' := upd.subst.apply h2
  unless ← hasHyp h2' do
    throwError "updated h2 handle should be in local context"
  rwTarget upd.hyp
  exact h2'

example : ∀ (a b : Nat) (h1 : a = b) (h2 : a = 0), b = 0 := by
  mg_replaceHyp_subst

elab "mg_replaceHyp_dep_reintro" : tactic => do
  let _n ← intro `n
  let h1 ← intro `h1 -- `h1 : n = 0`
  let h2 ← intro `h2 -- `h2 : h1 = h1` (depends on `h1`)
  let upd ← replaceHyp h1 (mkAppM ``Eq.trans #[h1, ← mkAppM ``Eq.refl #[← `(expr| 0)]])
  let h2' := upd.subst.apply h2
  unless h2' != h2 && (← hasHyp h2') do
    throwError "expected re-introduced dependent handle h2' != h2"
  clear h2'
  exact upd.hyp

example : ∀ (n : Nat) (h1 : n = 0), h1 = h1 → n = 0 := by
  mg_replaceHyp_dep_reintro

elab "mg_change_and_rw" : tactic => do
  withIntro fun x => do
    withIntro fun y => do
      let h1 ← intro `h1 -- `h1 : x + 0 = y`
      let h2 ← intro `h2 -- `h2 : y = 5`
      changeHyp h1 `(expr| $x = $y)
      unless (← hasHyp h1) && (← hasHyp h2) do
        throwError "changeHyp invalidated handles"
      change `(expr| $x + 0 = 5)
      let upd ← rwHyp h1 h2
      let pf ← proveBy `(expr| ($x + 0 = 5) = ($x = 5)) do
        rwTarget (mkConstWithFreshMVarLevels ``Nat.add_zero)
        refl
      replaceTargetEq `(expr| $x = 5) pf
      exact upd.hyp

example : ∀ (x y : Nat), x + 0 = y → y = 5 → x + 0 + 0 = 5 := by
  mg_change_and_rw

elab "mg_rwHyp_dep_reintro" : tactic => do
  let _ ← introN 2 [`x, `y]
  let h1 ← intro `h1 -- `h1 : x = y`
  let h2 ← intro `h2 -- `h2 : y = 5`
  let h3 ← intro `h3 -- `h3 : Eq.symm h1 = Eq.symm h1` (depends on `h1`)
  let upd ← rwHyp h1 h2
  let h3' := upd.subst.apply h3
  unless h3' != h3 && (← hasHyp h3') do
    throwError "expected re-introduced dependent handle h3' != h3 after rwHyp"
  clear h3'
  exact upd.hyp

example : ∀ (x y : Nat) (h1 : x = y), y = 5 → Eq.symm h1 = Eq.symm h1 → x = 5 := by
  mg_rwHyp_dep_reintro

elab "mg_rwTarget_side_cond" : tactic => do
  let _n ← intro `n
  let h ← intro `h
  rwTarget (mkConstWithFreshMVarLevels ``Nat.sub_add_cancel)
  refl
  exact h

example : ∀ n : Nat, 1 ≤ n → n - 1 + 1 = n := by
  mg_rwTarget_side_cond

-- Verify `rwTarget` captures caller-created holes via `ExprArg` while ignoring pre-existing mvars
theorem eq_add_zero_with_cond (a _b : Nat) (_hc : a = a) : a + 0 = a := Nat.add_zero a

elab "mg_rwTarget_caller_holes" : tactic => do
  withIntro fun x => do
    let preMVar ← mkFreshExprMVar (some (mkConst ``Nat))
    rwTarget `(expr| eq_add_zero_with_cond $x ?b ?hc)
    let gs ← getUnsolvedGoals
    if gs.contains preMVar.mvarId! then
      throwError "rwTarget captured pre-existing metavariable"
    unless gs.length == 3 do
      throwError "expected 3 goals (target + 2 holes), got {gs.length}"
    preMVar.mvarId!.assign (mkNatLit 0)
    refl
    exact (mkNatLit 42)
    refl

example : ∀ x : Nat, x + 0 = x := by
  mg_rwTarget_caller_holes

/-! ## 8. `cases` and `casesWith` -/

inductive FnFam : (Nat → Nat) → Prop
  | mk : FnFam (fun x => x)

elab "mg_cases_ok" : tactic => do
  let h ← intro `h
  cases h
  exact (mkConst ``True.intro)
  exact (mkConst ``True.intro)

example (b : Bool) : b = true ∨ b = false → True := by
  mg_cases_ok

elab "mg_casesWith_test" : tactic => do
  let h ← intro `h
  casesWith h fun br => do
    match br.ctorName with
    | ``Or.inl =>
      unless br.fields.size == 1 do throwError "expected 1 field in Or.inl"
      left
      exact br.fields[0]!
    | ``Or.inr =>
      unless br.fields.size == 1 do throwError "expected 1 field in Or.inr"
      right
      exact br.fields[0]!
    | c => throwError "unexpected ctor {c}"

example (P Q : Prop) : P ∨ Q → P ∨ Q := by
  mg_casesWith_test

-- Verify `casesWith` restores remaining goals on branch throw
elab "mg_casesWith_skip_and_restore" : tactic => do
  let h ← intro `h
  refine (allowNatural := true) do
    mkAppM ``And.intro
      #[← mkFreshExprMVar (some (mkConst ``True)), mkConst ``True.intro]
  let threw ← Tactic.tryCatch
    (do
      casesWith h fun br => do
        if br.ctorName == ``Bool.false then
          exact (mkConst ``True.intro)
        else
          throwError "fail true branch"
      pure false)
    (fun _ => pure true)
  unless threw do throwError "expected casesWith to fail"
  let gs ← getUnsolvedGoals
  -- `Bool.false` closed its branch, `Bool.true` failed and must remain as the 1 unsolved goal
  unless gs.length == 1 do
    throwError "expected 1 remaining goal after casesWith branch throw, got {gs.length}"
  exact (mkConst ``True.intro)

example : ∀ _b : Bool, True ∧ True := by
  mg_casesWith_skip_and_restore

elab "mg_cases_atomic_fail" : tactic => do
  let h ← intro `h
  let mctxBefore ← getMCtx
  let caught ← Tactic.tryCatch
    (do cases h; pure false)
    (fun _ => pure true)
  unless caught do
    throwError "expected cases on FnFam to fail"
  let mctxAfter ← getMCtx
  unless mctxAfter.mvarCounter == mctxBefore.mvarCounter do
    throwError "cases leaked mvars on failure: \
      before={mctxBefore.mvarCounter}, after={mctxAfter.mvarCounter}"
  exact (mkConst ``True.intro)

example : FnFam (fun x => x + 1) → True := by
  mg_cases_atomic_fail

/-! ## 9. Bare `subst`, `substEq`, `substVars`, `injection` alongside `open Lean.Meta` -/

elab "mg_subst_and_injection" : tactic => do
  let _ ← introN 2 [`x, `y]
  let h ← intro `h -- `x + 1 = y + 1`
  let eqs? ← injection h
  let some eqs := eqs? | throwError "expected subgoal from injection"
  let _ ← substEq eqs[0]! (symm? := some false)
  refl

example : ∀ x y : Nat, x + 1 = y + 1 → x = y := by
  mg_subst_and_injection

elab "mg_injection_solved" : tactic => do
  let h ← intro `h -- `0 = 1`
  let eqs? ← injection h
  if eqs?.isSome then
    throwError "expected injection on 0 = 1 to close goal"

example : 0 = 1 → False := by
  mg_injection_solved

elab "mg_subst_and_substVars" : tactic => do
  let _ ← intros
  substVars
  refl

example (a b c : Nat) (h1 : a = b) (h2 : b = c) : a = c := by
  mg_subst_and_substVars

elab "mg_subst_single" : tactic => do
  let _a ← intro `a
  let b ← intro `b
  let _h ← intro `h
  subst b
  refl

example : ∀ (a b : Nat), a = b → a = b := by
  mg_subst_single

-- Verify `Meta.subst`, `Meta.substEq`, `Meta.substVars`, `Meta.injection` also resolve unambiguously
def checkMetaOverloads (g : MVarId) (fv : FVarId) : MetaM Unit := do
  let _ ← subst g fv
  let _ ← substEq g fv
  let _ ← substVars g
  let _ ← injection g fv

/-! ## 10. T4 Primitives: `byCases`, `byCasesWith`, `exfalsoWith`, `absurd`, `symm`, `symmHyp`,
`simpMainGoal` -/

elab "mg_byCases_test" : tactic => do
  withIntro fun n => do
    byCases `(expr| $n = 0)
    -- `pos` branch: `n = 0 ⊢ n = 0 ∨ n ≠ 0`
    left
    assumption
    -- `neg` branch: `n ≠ 0 ⊢ n = 0 ∨ n ≠ 0`
    right
    assumption

example : ∀ n : Nat, n = 0 ∨ n ≠ 0 := by
  mg_byCases_test

elab "mg_byCasesWith_and_absurd" : tactic => do
  withIntro fun P => do
    withIntro fun hnp => do
      byCasesWith `(expr| $P)
        (fun hp => absurd hp hnp)
        (fun hn => exact hn)

example : ∀ P : Prop, (P → False) → ¬P := by
  mg_byCasesWith_and_absurd

elab "mg_byCasesWith_restore" : tactic => do
  withIntro fun P => do
    let threw ← Tactic.tryCatch
      (do
        byCasesWith `(expr| $P)
          (fun _hp => throwError "fail pos")
          (fun hn => exact hn)
        pure false)
      (fun _ => pure true)
    unless threw do throwError "expected byCasesWith to fail"
    let gs ← getUnsolvedGoals
    unless gs.length == 2 do
      throwError "expected 2 remaining goals after byCasesWith failure, got {gs.length}"
    left
    assumption
    right
    assumption

example : ∀ P : Prop, P ∨ ¬P := by
  mg_byCasesWith_restore

elab "mg_exfalsoWith_test" : tactic => do
  withIntro fun h => exfalsoWith `(expr| $h)

example (P : Prop) : False → P := by
  mg_exfalsoWith_test

elab "mg_symm_and_symmHyp" : tactic => do
  let _ ← introN 2 [`a, `b]
  let h1 ← intro `h1 -- `h1 : a = b`
  let h2 ← intro `h2 -- `h2 : h1 = h1` (depends on `h1`)
  let upd ← symmHyp h1
  let h2' := upd.subst.apply h2
  unless h2' != h2 && (← hasHyp h2') do
    throwError "expected re-introduced dependent handle h2' != h2 after symmHyp"
  clear h2'
  symm
  exact upd.hyp

example : ∀ (a b : Nat) (h1 : a = b), h1 = h1 → a = b := by
  mg_symm_and_symmHyp

elab "mg_simpMainGoal_branches" : tactic => do
  let ctx ← Simp.Context.mkDefault
  let closed ← simpMainGoal ctx (atHyps := true)
  if closed then
    throwError "expected simpMainGoal to return false when subgoal remains"
  assumption

example (P : Nat → Prop) (x : Nat) (h : P (x + 0)) : P (0 + x) := by
  mg_simpMainGoal_branches

elab "mg_simpMainGoal_close" : tactic => do
  let ctx ← Simp.Context.mkDefault
  let closed ← simpMainGoal ctx
  unless closed do
    throwError "expected simpMainGoal to return true when closing goal"

example (x : Nat) : x + 0 = 0 + x := by
  mg_simpMainGoal_close

/-! ## 11. `firstHyp` backtracking & `"No goals to be solved"` -/

elab "mg_firstHyp_backtrack" : tactic => do
  firstHyp fun h _ => do
    cases h
    contradiction

example (n : Nat) (h1 : n = n) (h2 : False) : 0 = 1 := by
  mg_firstHyp_backtrack

example : True := by
  run_tac do
    exact (mkConst ``True.intro)
    let msg ← Tactic.tryCatch
      (do refl; pure "")
      (fun ex => ex.toMessageData.toString)
    unless hasSubstr msg "No goals to be solved" do
      throwError "expected 'No goals to be solved', got: {msg}"

/-! ## 12. Audit regressions (`absurd` `isProp` check & `exfalsoWith`/`absurd` mvar guard) -/

example (n : Nat) (hn : Nat → False) : False := by
  run_tac do
    let h ← withMainContext <| pure (mkFVar (((← getLCtx).findFromUserName? `n).get!.fvarId))
    let hfn ← withMainContext <| pure (mkFVar (((← getLCtx).findFromUserName? `hn).get!.fvarId))
    let msg ← Tactic.tryCatch
      (do absurd h hfn; pure "")
      (fun ex => ex.toMessageData.toString)
    unless hasSubstr msg "proposition expected" do
      throwError "expected non-Prop absurd rejection, got: {msg}"
    exact (mkApp hfn h)

example (hf : False) : True := by
  run_tac do
    let m ← withMainContext <| mkFreshExprMVar (some (mkConst ``False))
    let msg ← Tactic.tryCatch
      (do exfalsoWith m; pure "")
      (fun ex => ex.toMessageData.toString)
    unless hasSubstr msg "metavariables" do
      throwError "expected exfalsoWith mvar rejection, got: {msg}"
    let hfv := (← (← getMainGoal).getDecl).lctx.findFromUserName? `hf |>.get!.fvarId
    exfalsoWith (mkFVar hfv)

example (p : Prop) (hp : p) (hnp : ¬p) : True := by
  run_tac do
    let m ← withMainContext <| mkFreshExprMVar (some (mkFVar
      ((← (← getMainGoal).getDecl).lctx.findFromUserName? `p |>.get!.fvarId)))
    let hnpv := (← (← getMainGoal).getDecl).lctx.findFromUserName? `hnp |>.get!.fvarId
    let msg ← Tactic.tryCatch
      (do absurd m (mkFVar hnpv); pure "")
      (fun ex => ex.toMessageData.toString)
    unless hasSubstr msg "metavariables" do
      throwError "expected absurd mvar rejection, got: {msg}"
    let hpv := (← (← getMainGoal).getDecl).lctx.findFromUserName? `hp |>.get!.fvarId
    absurd (mkFVar hpv) (mkFVar hnpv)

end TacticMainGoalTest
