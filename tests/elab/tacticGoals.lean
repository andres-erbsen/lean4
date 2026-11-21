import Lean

/-!
Tests for `MonadGoals`, `ExprArg`, `commitTacticIfNoEx`, `commitGrindIfNoEx`, `getHypType`, and
the generic goal-list tacticals in `Lean.Elab.Tactic.MainGoal` / `Lean.Elab.Tactic.Grind.MainGoal`
across both `TacticM` and `GrindTacticM` (`sym =>`):
- `tryCommit?`, `tryCommit`, `try_` (rollback of mvars, goals, messages, term state, info trees;
  `evalTactic` / `evalGrindTactic` under `recover := true` without `sorry` or leaked errors)
- `commitTacticIfNoEx` and `commitGrindIfNoEx` preserving `abortTacticExceptionId` messages while
  rolling back `MCtx`, goals, term state, and info trees
- `first` (atomic rollback per arm, last informative error, abort-tactic error, `failure`, empty)
- `solve1`, `allGoals`, `dispatch`, `andThenSubgoals`, `whileGoals` (context entry, sibling
  isolation, solved-goal skip, outer/remaining goal restoration on throw)
- `progress` (unchanged no-op, `intro`/`revert`, 0-goal, changed target, solved goal, mvar assign)
- `anyGoals` (atomic per-goal rollback, fail-all error)
- `repeatAll` (recursive application, failed-arm rollback, `maxIters` termination)
- `onGoal` (focus `[g]` in `g`'s context, outer goal restoration on return and on throw)
- `forHyp` (2-goal focus isolation without spilling onto sibling goals, clearing during `forHyp`,
  outer goal restoration on throw), `getMainHyps`, `hasHyp`, `getHypType`
- `ExprArg` (plain `Expr`, `MetaM Expr`, `TacticM Expr`, `GrindTacticM Expr`, non-`Expr` rejection)
- PR #2 re-exports (`firstHyp`, `firstHyp?`, `whileGoals`, `andThenSubgoals`) in `Lean.Elab.Tactic`
  and `Lean.Elab.Tactic.Grind`, plus dual-namespace usage of `MainGoal` and `Grind.MainGoal`
-/

namespace TacticGoalsTest

open Lean Meta Elab

opaque tagP : Nat → Prop
opaque tagQ : Nat → Prop

private def closeWithTrueIntroTactic : Tactic.TacticM Unit := do
  let g ← Tactic.getMainGoal
  g.assign (mkConst ``True.intro)
  Tactic.replaceMainGoal []

private def splitAndGoalTactic : Tactic.TacticM Unit := do
  let g ← Tactic.getMainGoal
  let [g1, g2] ← g.apply (mkConst ``And.intro) | throwError "expected And.intro to produce 2 goals"
  Tactic.replaceMainGoal [g1, g2]

private def closeWithTrueIntroGrind : Tactic.Grind.GrindTacticM Unit := do
  let g ← Tactic.Grind.getMainGoal
  g.mvarId.assign (mkConst ``True.intro)
  Tactic.Grind.replaceMainGoal []

/-! ## 1. `TacticM` tests (`open Lean.Elab.Tactic MainGoal`) -/

section TacticMTests
open Lean.Elab.Tactic MainGoal

section TryCommitAndRollback

/-- info: (true, true, true, true) -/
#guard_msgs in
example : True ∧ True := by
  constructor
  run_tac withEnableInfoTree true do
    let sideMVar ← mkFreshExprMVar (some (mkConst ``Nat))
    let goalsBefore ← getGoals
    let msgCountBefore := (← Core.getMessageLog).toList.length
    let infoCountBefore := (← getInfoTrees).size
    let levelNamesBefore ← Term.getLevelNames

    let ok1 ← tryCommit do
      sideMVar.mvarId!.assign (mkNatLit 7)
      let g1 ← mkFreshExprMVar (some (mkConst ``True))
      replaceMainGoal [g1.mvarId!]
      logInfo m!"leaked info"
      logWarning m!"leaked warning"
      pushInfoLeaf (.ofTermInfo {
        elaborator := `test
        stx := Syntax.missing
        lctx := ← getLCtx
        expectedType? := none
        expr := mkNatLit 7
      })
      Term.setLevelNames [`bogus]
      throwError "boom"

    let rolledBack :=
      !ok1 &&
      !(← sideMVar.mvarId!.isAssigned) &&
      (← getGoals) == goalsBefore &&
      (← Core.getMessageLog).toList.length == msgCountBefore &&
      (← getInfoTrees).size == infoCountBefore &&
      (← Term.getLevelNames) == levelNamesBefore

    let optNone : Option Nat ← tryCommit? do
      sideMVar.mvarId!.assign (mkNatLit 8)
      throwError "boom2"
    let optSome ← tryCommit? do
      closeWithTrueIntroTactic
      return 42

    let tryOk :=
      optNone.isNone &&
      optSome == some 42 &&
      !(← sideMVar.mvarId!.isAssigned) &&
      (← getUnsolvedGoals).length == 1

    try_ do
      throwError "ignored by try_"

    logInfo m!"({rolledBack}, {tryOk}, {(← Core.getMessageLog).toList.length == msgCountBefore}, \
      {(← getInfoTrees).size == infoCountBefore})"
  exact trivial

/-- info: (false, false, true, true, true) -/
#guard_msgs in
theorem recoverSafetyTryCommit (b : Bool) (hFalse : False) : True := by
  run_tac do
    let origGoal ← getMainGoal
    let msgBefore := (← Core.getMessageLog).toList.length
    let bId := mkIdent `b
    let hFalseId := mkIdent `hFalse
    let okCases ← withRecover true do
      tryCommit do
        let bTgt ← `(Lean.Parser.Tactic.elimTarget| $bId:term)
        evalTactic (← `(tactic|
          cases $bTgt with | true => exact $hFalseId | false => exact $hFalseId))
    let okIdent ← withRecover true do
      tryCommit do
        evalTactic (← `(tactic| exact nonexistentIdentForTryCommitTest))
    let proof ← instantiateMVars (mkMVar origGoal)
    let noSorry := !proof.hasSorry
    let noErrors := !(← Core.getMessageLog).hasErrors
    let sameMsgs := (← Core.getMessageLog).toList.length == msgBefore
    logInfo m!"({okCases}, {okIdent}, {noSorry}, {noErrors}, {sameMsgs})"
  exact trivial

/-- info: (true, true, true, true, true, true) -/
#guard_msgs in
example : True := by
  run_tac withEnableInfoTree true do
    let sideMVar ← mkFreshExprMVar (some (mkConst ``Nat))
    let goalsBefore ← getGoals
    let logBefore ← Core.getMessageLog
    let msgCountBefore := logBefore.toList.length
    let infoCountBefore := (← getInfoTrees).size
    let levelNamesBefore ← Term.getLevelNames

    -- Normal `throwError`: rolls back everything including `MessageLog`.
    let errRolledBack ← Tactic.tryCatch
      (commitTacticIfNoEx do
        sideMVar.mvarId!.assign (mkNatLit 3)
        logError m!"transient error"
        throwError "boom")
      (fun _ => do
        let mvarClean := !(← sideMVar.mvarId!.isAssigned)
        let msgClean := (← Core.getMessageLog).toList.length == msgCountBefore
        return mvarClean && msgClean)

    -- `abortTacticExceptionId`: rolls back state/info trees while preserving the logged error!
    let abortOk ← Tactic.tryCatch
      (commitTacticIfNoEx do
        sideMVar.mvarId!.assign (mkNatLit 4)
        let g1 ← mkFreshExprMVar (some (mkConst ``True))
        replaceMainGoal [g1.mvarId!]
        pushInfoLeaf (.ofTermInfo {
          elaborator := `test
          stx := Syntax.missing
          lctx := ← getLCtx
          expectedType? := none
          expr := mkNatLit 4
        })
        Term.setLevelNames [`bogusAbort]
        logError m!"kept abort error"
        throwAbortTactic)
      fun ex => do
        let msgs := (← Core.getMessageLog).toList.drop msgCountBefore
        let keptMsg := isAbortTacticException ex && msgs.length == 1 &&
          msgs[0]!.severity == .error
        Core.setMessageLog logBefore
        return (
          keptMsg,
          !(← sideMVar.mvarId!.isAssigned),
          (← getGoals) == goalsBefore,
          (← getInfoTrees).size == infoCountBefore,
          (← Term.getLevelNames) == levelNamesBefore)
    let (a, b, c, d, e) := abortOk
    logInfo m!"({errRolledBack}, {a}, {b}, {c}, {d}, {e})"
  exact trivial

end TryCommitAndRollback

section FirstTests

/-- info: (true, true, true) -/
#guard_msgs in
example : True := by
  run_tac withEnableInfoTree true do
    let sideMVar ← mkFreshExprMVar (some (mkConst ``Nat))
    let goalsBefore ← getGoals
    let msgBefore := (← Core.getMessageLog).toList.length
    let infoBefore := (← getInfoTrees).size
    let res ← first [
      (do
        sideMVar.mvarId!.assign (mkNatLit 1)
        let g1 ← mkFreshExprMVar (some (mkConst ``True))
        replaceMainGoal [g1.mvarId!]
        logInfo m!"stray"
        pushInfoLeaf (.ofTermInfo {
          elaborator := `test
          stx := Syntax.missing
          lctx := ← getLCtx
          expectedType? := none
          expr := mkNatLit 1
        })
        throwError "first arm failed"),
      (do
        let mvarClean := !(← sideMVar.mvarId!.isAssigned)
        let goalsClean := (← getGoals) == goalsBefore
        let msgsClean := (← Core.getMessageLog).toList.length == msgBefore
        let infoClean := (← getInfoTrees).size == infoBefore
        closeWithTrueIntroTactic
        return (mvarClean, goalsClean && msgsClean, infoClean))
    ]
    logInfo m!"({res.1}, {res.2.1}, {res.2.2})"

/--
error: second informative
-/
#guard_msgs in
example : True := by
  run_tac first [
    throwError "first informative",
    throwError "second informative",
    (failure : TacticM Unit)
  ]

/--
error: Failed
-/
#guard_msgs in
example : True := by
  run_tac first [(failure : TacticM Unit), (failure : TacticM Unit)]

/--
error: first: no alternatives
-/
#guard_msgs in
example : True := by
  run_tac first ([] : List (TacticM Unit))

/-- info: true -/
#guard_msgs in
run_meta do
  let ok ← Term.TermElabM.run' do
    let g ← mkFreshExprMVar (some (mkConst ``False))
    try
      discard <| Tactic.run g.mvarId! do
        withRecover true do
          first [
            evalTactic (← `(tactic| exact unknownIdentForFirstTest)),
            (failure : TacticM Unit)
          ]
      pure false
    catch ex =>
      let s ← ex.toMessageData.toString
      pure (s.contains "Unknown identifier `unknownIdentForFirstTest")
  logInfo m!"{ok}"

end FirstTests

section Solve1Tests

/-- info: (true, true) -/
#guard_msgs in
example : (tagP 1 → True) ∧ True := by
  constructor
  intro h1
  -- Executed without outer `withMainContext`; sibling goal must be invisible inside `solve1`.
  run_tac do
    let res ← solve1 do
      let isolated := (← getGoals).length == 1
      let hasH1 := ((← getLCtx).findFromUserName? `h1).isSome
      closeWithTrueIntroTactic
      return (isolated, hasH1)
    logInfo m!"{res}"
  exact trivial

/--
error: solve1: 2 unsolved goal(s) remain
-/
#guard_msgs in
example : True ∧ True := by
  run_tac solve1 splitAndGoalTactic

/--
error: No goals to be solved
-/
#guard_msgs in
example : True := by
  exact trivial
  run_tac solve1 (pure ())

end Solve1Tests

section ProgressTests

/--
error: progress: failed to make progress
-/
#guard_msgs in
example : True := by
  run_tac progress (pure ())

/--
error: progress: failed to make progress
-/
#guard_msgs in
example : True → True := by
  run_tac progress do
    evalTactic (← `(tactic| intro h; revert h))

/--
error: progress: failed to make progress
-/
#guard_msgs in
example : True := by
  exact trivial
  run_tac progress (pure ())

/-- info: true -/
#guard_msgs in
example : True → True := by
  run_tac do
    -- Changing goal via `intro` succeeds under `progress`.
    progress (evalTactic (← `(tactic| intro h)))
    -- Assigning an mvar in the target succeeds under `progress`.
    let m ← mkFreshExprMVar (some (mkSort Level.zero))
    let g2 ← mkFreshExprMVar (some m)
    pushGoal g2.mvarId!
    progress (m.mvarId!.assign (mkConst ``True))
    allGoals closeWithTrueIntroTactic
    logInfo m!"true"

end ProgressTests

section AllAndAnyGoalsTests

/-- info: [(true, true), (true, true)] -/
#guard_msgs in
example : (tagP 1 → True) ∧ (tagQ 2 → True) := by
  refine ⟨fun hP => ?_, fun hQ => ?_⟩
  -- No outer `withMainContext`; each branch sees its own local context and 1 goal.
  run_tac do
    let seen ← IO.mkRef #[]
    allGoals do
      let isolated := (← getGoals).length == 1
      let lctx ← getLCtx
      let hasExpected :=
        if (← getMainTarget) == mkConst ``True then
          (lctx.findFromUserName? `hP).isSome || (lctx.findFromUserName? `hQ).isSome
        else false
      seen.modify (·.push (isolated, hasExpected))
      closeWithTrueIntroTactic
    logInfo m!"{(← seen.get).toList}"

/-- info: true -/
#guard_msgs in
example : True ∧ True := by
  constructor
  run_tac do
    let gs ← getUnsolvedGoals
    let g2 := gs[1]!
    let ran ← IO.mkRef 0
    allGoals do
      ran.modify (· + 1)
      closeWithTrueIntroTactic
      g2.assign (mkConst ``True.intro)
    logInfo m!"{(← ran.get) == 1 && (← getUnsolvedGoals).isEmpty}"

/-- info: (true, true) -/
#guard_msgs in
example (hP : tagP 1) : tagP 1 ∧ True := by
  constructor
  run_tac do
    let msgBefore := (← Core.getMessageLog).toList.length
    anyGoals do
      let target ← getMainTarget
      if target != mkConst ``True then
        logInfo m!"leaked from failing goal"
        throwError "not True"
      closeWithTrueIntroTactic
    let ok :=
      (← getUnsolvedGoals).length == 1 &&
      (← Core.getMessageLog).toList.length == msgBefore
    logInfo m!"({ok}, true)"
  exact hP

/--
error: anyGoals: failed on all goals (last error: nope)
-/
#guard_msgs in
example : True ∧ True := by
  constructor
  run_tac anyGoals (throwError "nope")

/--
error: anyGoals: failed on all goals
-/
#guard_msgs in
example : True := by
  exact trivial
  run_tac anyGoals (pure ())

end AllAndAnyGoalsTests

section DispatchAndThenWhileRepeatTests

/-- info: (true, true, true) -/
#guard_msgs in
example (hOuter : tagP 0) : True ∧ (tagP 1 → True) ∧ (tagQ 2 → True) := by
  constructor
  · exact trivial
  run_tac do
    let checks ← IO.mkRef #[]
    dispatch splitAndGoalTactic [
      (do
        let isolated := (← getGoals).length == 1
        let hasOuter := ((← getLCtx).findFromUserName? `hOuter).isSome
        evalTactic (← `(tactic| intro $(mkIdent `hP):ident))
        let hasP ← withMainContext do return ((← getLCtx).findFromUserName? `hP).isSome
        checks.modify (·.push (isolated && hasOuter && hasP))
        closeWithTrueIntroTactic),
      (do
        let isolated := (← getGoals).length == 1
        let hasOuter := ((← getLCtx).findFromUserName? `hOuter).isSome
        evalTactic (← `(tactic| intro $(mkIdent `hQ):ident))
        let hasQ ← withMainContext do return ((← getLCtx).findFromUserName? `hQ).isSome
        checks.modify (·.push (isolated && hasOuter && hasQ))
        closeWithTrueIntroTactic)
    ]
    let xs ← checks.get
    logInfo m!"({xs[0]!}, {xs[1]!}, {(← getUnsolvedGoals).isEmpty})"

/--
error: dispatch: expected 3 subgoal(s), got 2
-/
#guard_msgs in
example : True ∧ True := by
  run_tac dispatch splitAndGoalTactic [pure (), pure (), pure ()]

/-- info: (true, true) -/
#guard_msgs in
example : (tagP 1 → True) ∧ (tagQ 2 → True) ∧ True := by
  run_tac do
    let firstCount ← IO.mkRef 0
    let restCount ← IO.mkRef 0
    andThenSubgoals splitAndGoalTactic
      (do
        firstCount.modify (· + 1)
        evalTactic (← `(tactic| intro hP))
        closeWithTrueIntroTactic)
      (do
        restCount.modify (· + 1)
        whileGoals do
          let isolated := (← getGoals).length == 1
          unless isolated do throwError "not isolated"
          match ← getMainTarget with
          | `(expr/structural| _ ∧ _) => splitAndGoalTactic
          | `(expr/structural| _ → _) =>
            let (_, g') ← (← getMainGoal).intro1P
            replaceMainGoal [g']
          | _ => closeWithTrueIntroTactic)
    logInfo m!"({(← firstCount.get) == 1}, {(← restCount.get) == 1})"

/-- info: (true, true) -/
#guard_msgs in
example (hP : tagP 1) : True ∧ (True ∧ tagP 1) := by
  run_tac do
    repeatAll do
      match ← getMainTarget with
      | `(expr/structural| _ ∧ _) => splitAndGoalTactic
      | `(expr/structural| True) => closeWithTrueIntroTactic
      | _ => throwError "not True"
    -- Test `maxIters` fuel bound with an always-succeeding no-op tactic.
    let calls ← IO.mkRef 0
    repeatAll (do calls.modify (· + 1)) (maxIters := 5)
    logInfo m!"({(← getUnsolvedGoals).length == 1}, {(← calls.get) == 5})"
  exact hP

end DispatchAndThenWhileRepeatTests

section OuterGoalRestorationOnThrow

/-- info: (true, true, true, true, true, true) -/
#guard_msgs in
example (h : tagP 1) : (True ∧ True) ∧ (True ∧ True) := by
  constructor
  run_tac do
    -- `solve1`: throws while outer sibling goal remains -> outer goal is restored.
    let gs0 ← getUnsolvedGoals
    let okSolve1 ← Tactic.tryCatch
      (solve1 (throwError "fail solve1" : TacticM Bool))
      (fun _ => return (← getUnsolvedGoals) == gs0)

    -- `allGoals`: splits goal 1 into 2, throws on goal 2 -> keeps subgoals + goal 2.
    let okAll ← Tactic.tryCatch
      (do
        allGoals do
          let g ← getMainGoal
          let andT := mkApp2 (mkConst ``And) (mkConst ``True) (mkConst ``True)
          if (← getMainTarget) == andT then
            splitAndGoalTactic
            throwError "fail allGoals"
          else
            g.assign (mkConst ``True.intro)
        return false)
      fun _ => do
        let gs ← getUnsolvedGoals
        return gs.length == 3
    -- Note: `splitAndGoalTactic` assigned `gs0[0]`; check the 3 remaining goals:
    let okDispatch ← tryCommit? do
      let gs ← getUnsolvedGoals
      let okD ← Tactic.tryCatch
        (do dispatch (pure ()) [throwError "fail dispatch"]; return false)
        (fun _ => return (← getUnsolvedGoals) == gs)
      let okAnd ← Tactic.tryCatch
        (do andThenSubgoals (pure ()) (throwError "fail andThen"); return false)
        (fun _ => return (← getUnsolvedGoals) == gs)
      let okWhile ← Tactic.tryCatch
        (do whileGoals (throwError "fail while"); return false)
        (fun _ => return (← getUnsolvedGoals) == gs)
      return (okD, okAnd, okWhile)
    let okForHyp ← Tactic.tryCatch
      (do forHyp (fun _ _ => throwError "fail forHyp"); return false)
      (fun _ => return (← getUnsolvedGoals).length == 3)
    let (okD, okAnd, okWhile) := okDispatch.get!
    logInfo m!"({okSolve1}, {okAll}, {okD}, {okAnd}, {okWhile}, {okForHyp})"
    whileGoals (first [splitAndGoalTactic, closeWithTrueIntroTactic])

end OuterGoalRestorationOnThrow

section OnGoalTests

/-- info: (true, true, true) -/
#guard_msgs in
example : True ∧ (tagP 1 → True) := by
  constructor
  · exact trivial
  run_tac do
    let outerBefore ← getUnsolvedGoals
    let aux ← mkFreshExprMVar (some (mkConst ``True))
    let (res, rem) ← onGoal aux.mvarId! do
      let isolated := (← getGoals) == [aux.mvarId!]
      closeWithTrueIntroTactic
      return isolated
    let restoredOk := (← getUnsolvedGoals) == outerBefore
    let threwRestored ←
      try
        let aux2 ← mkFreshExprMVar (some (mkConst ``True))
        discard <| onGoal aux2.mvarId! (throwError "fail inside onGoal" : TacticM Unit)
        pure false
      catch _ =>
        pure ((← getUnsolvedGoals) == outerBefore)
    logInfo m!"({res && rem.isEmpty}, {restoredOk}, {threwRestored})"
    allGoals do
      let (_, g') ← (← getMainGoal).intro1P
      replaceMainGoal [g']
      closeWithTrueIntroTactic

end OnGoalTests

section FirstForHypAndGetHypTypeTests

/-- info: (true, true, true, true, true) -/
#guard_msgs in
example (h1 : tagP 1) (h2 : tagP 2) (h3 : tagQ 3) : True := by
  run_tac do
    let hypsRev ← getMainHyps
    let hypsFwd ← getMainHyps (reverse := false)
    let orderOk :=
      hypsRev.map (·.2) ==
        #[mkApp (mkConst ``tagQ) (mkNatLit 3),
          mkApp (mkConst ``tagP) (mkNatLit 2),
          mkApp (mkConst ``tagP) (mkNatLit 1)] &&
      hypsFwd.map (·.2) ==
        #[mkApp (mkConst ``tagP) (mkNatLit 1),
          mkApp (mkConst ``tagP) (mkNatLit 2),
          mkApp (mkConst ``tagQ) (mkNatLit 3)]
    let hasH1 ← hasHyp hypsFwd[0]!.1
    let notHyp ← hasHyp (mkConst ``True)
    let tyH1 ← getHypType hypsFwd[0]!.1
    let hypTyOk := tyH1 == mkApp (mkConst ``tagP) (mkNatLit 1)

    -- Clear `h1` while `forHyp` is iterating; `forHyp` must skip `h1` when its turn arrives.
    let visited ← IO.mkRef #[]
    forHyp fun h ty => do
      visited.modify (·.push ty)
      if ty == mkApp (mkConst ``tagQ) (mkNatLit 3) then
        let g' ← (← getMainGoal).clear hypsFwd[0]!.1.fvarId!
        replaceMainGoal [g']
        let stillHasH1 ← hasHyp hypsFwd[0]!.1
        if stillHasH1 then throwError "h1 should be cleared"
    let staleThrew ←
      try
        discard <| getHypType hypsFwd[0]!.1
        pure false
      catch ex =>
        let s ← ex.toMessageData.toString
        pure (s.contains "stale hypothesis")
    let skippedCleared :=
      (← visited.get) ==
        #[mkApp (mkConst ``tagQ) (mkNatLit 3), mkApp (mkConst ``tagP) (mkNatLit 2)]

    -- `forHyp` stops cleanly when a body closes the goal.
    forHyp fun _ _ => closeWithTrueIntroTactic
    let stoppedOnClose := (← getUnsolvedGoals).isEmpty
    logInfo m!"({orderOk}, {hasH1 && !notHyp}, {hypTyOk && staleThrew}, \
      {skippedCleared}, {stoppedOnClose})"

/-- info: (true, true) -/
#guard_msgs in
example : (tagP 1 → True) ∧ (tagQ 2 → True) := by
  refine ⟨fun h1 => ?_, fun h2 => ?_⟩
  -- P1-2 regression: closing goal 1 inside `forHyp` must NOT spill into goal 2!
  run_tac do
    let count ← IO.mkRef 0
    forHyp fun _ _ => do
      count.modify (· + 1)
      closeWithTrueIntroTactic
    let isolated := (← count.get) == 1 && (← getUnsolvedGoals).length == 1
    -- Goal 2 still has `h2 : tagQ 2`, and `getHypType` validates non-fvar error.
    let nonFVarThrew ←
      try
        discard <| getHypType (mkConst ``True)
        pure false
      catch ex =>
        pure ((← ex.toMessageData.toString).contains "expected hypothesis")
    closeWithTrueIntroTactic
    logInfo m!"({isolated}, {nonFVarThrew})"

/--
error: No goals to be solved
-/
#guard_msgs in
example (h : Nat) : True := by
  exact trivial
  run_tac discard <| hasHyp (mkConst ``True)

/--
error: No goals to be solved
-/
#guard_msgs in
example (h : Nat) : True := by
  exact trivial
  run_tac discard <| getHypType (mkConst ``True)

end FirstForHypAndGetHypTypeTests

section ExprArgTests

private def testExprArgTactic {α : Type} [ExprArg TacticM α] (a : α) : TacticM Expr :=
  withMainContext <| ExprArg.run a

/--
error: failed to synthesize instance of type class
  ExprArg TacticM Nat

Hint: Type class instance resolution failures can be inspected with the `set_option trace.Meta.synthInstance true` command.
-/
#guard_msgs in
#check (testExprArgTactic (42 : Nat))

/-- info: true -/
#guard_msgs in
example (n : Nat) : True := by
  run_tac do
    let e1 ← testExprArgTactic (mkConst ``True.intro)
    let e2 ← testExprArgTactic (mkFreshExprMVar (some (mkConst ``True)) : MetaM Expr)
    let e3 ← testExprArgTactic (do
      let some d := (← getLCtx).findFromUserName? `n | throwError "missing n"
      return mkFVar d.fvarId : TacticM Expr)
    logInfo m!"{e1.isConstOf ``True.intro && e2.isMVar && e3.isFVar}"
    closeWithTrueIntroTactic

end ExprArgTests

end TacticMTests

/-! ## 2. `GrindTacticM` (`sym =>`) tests (`open Lean.Elab.Tactic.Grind MainGoal`) -/

section GrindTacticMTests
open Lean.Elab.Tactic.Grind MainGoal

scoped syntax (name := testGrindGoalsAll) "test_grind_goals_all" : grind
@[grind_tactic testGrindGoalsAll] def evalTestGrindGoalsAll : GrindTactic := fun _ =>
  withEnableInfoTree true do
    -- 1. `tryCommit` / `tryCommit?` / `try_` + rollback + `recover := true` safety
    let sideMVar ← mkFreshExprMVar (some (mkConst ``Nat))
    let goalsBefore ← getGoals
    let msgBefore := (← Core.getMessageLog).toList.length
    let infoBefore := (← getInfoTrees).size
    let levelNamesBefore ← Term.getLevelNames

    let okFail ← withReader (fun ctx => { ctx with recover := true }) do
      tryCommit do
        sideMVar.mvarId!.assign (mkNatLit 9)
        logInfo m!"grind stray info"
        pushInfoLeaf (.ofTermInfo {
          elaborator := `test
          stx := Syntax.missing
          lctx := ← getLCtx
          expectedType? := none
          expr := mkNatLit 9
        })
        Term.setLevelNames [`bogusGrind]
        evalGrindTactic (← `(grind| all_goals fail))

    let rollbackOk :=
      !okFail &&
      !(← sideMVar.mvarId!.isAssigned) &&
      (← getGoals).map (·.mvarId) == goalsBefore.map (·.mvarId) &&
      (← Core.getMessageLog).toList.length == msgBefore &&
      (← getInfoTrees).size == infoBefore &&
      (← Term.getLevelNames) == levelNamesBefore

    let optNone : Option Nat ← tryCommit? (throwError "fail")
    try_ (throwError "ignored")

    -- 2. `commitGrindIfNoEx`: `abortTacticExceptionId` preserves logged error while rolling back
    let logBefore ← Core.getMessageLog
    let abortOk ← _root_.Lean.Elab.Tactic.Grind.tryCatch
      (commitGrindIfNoEx do
        sideMVar.mvarId!.assign (mkNatLit 10)
        Term.setLevelNames [`bogusGrindAbort]
        logError m!"kept grind abort error"
        throwAbortTactic)
      (fun ex => do
        let msgs := (← Core.getMessageLog).toList.drop msgBefore
        let kept := isAbortTacticException ex && msgs.length == 1 &&
          msgs[0]!.severity == .error
        Core.setMessageLog logBefore
        let mvarClean := !(← sideMVar.mvarId!.isAssigned)
        let levelsClean := (← Term.getLevelNames) == levelNamesBefore
        return kept && mvarClean && levelsClean)

    -- 3. `getMainHyps`, `hasHyp`, `getHypType`, `forHyp`
    let hyps ← getMainHyps
    let hasFirst ← hasHyp hyps[0]!.1
    let notHyp ← hasHyp (mkConst ``True)
    let firstTy ← getHypType hyps[0]!.1
    let seenHyps ← IO.mkRef 0
    forHyp fun _ _ => seenHyps.modify (· + 1)

    -- 4. `progress` failure on no-op, success on splitting `True ∧ True`
    let progressThrew ←
      try
        progress (pure ())
        pure false
      catch _ =>
        pure true
    progress (evalGrindTactic (← `(grind| apply And.intro)))

    -- 5. `onGoal` on auxiliary goal (success and throw restoration)
    let outerBefore ← getUnsolvedGoals
    let gHead := outerBefore.head!
    let auxMVar ← mkFreshExprMVar (some (← liftSymM <| Sym.share (mkConst ``True)))
      (kind := .syntheticOpaque)
    let (onOk, onSub) ← onGoal { gHead with mvarId := auxMVar.mvarId! } do
      closeWithTrueIntroGrind
      return true
    let onGoalThrowOk ←
      try
        discard <| onGoal { gHead with mvarId := auxMVar.mvarId! }
          (throwError "inner" : GrindTacticM Unit)
        pure false
      catch _ =>
        pure ((← getUnsolvedGoals).map (·.mvarId) == outerBefore.map (·.mvarId))

    -- 6. `anyGoals` (fails on first goal, succeeds on second)
    let didFirst ← IO.mkRef false
    anyGoals do
      if !(← didFirst.get) then
        didFirst.set true
        throwError "skip first goal"
      closeWithTrueIntroGrind

    -- 7. `solve1` + `first` on remaining goal
    solve1 do
      first [
        throwError "bad alt",
        closeWithTrueIntroGrind
      ]

    let allOk :=
      rollbackOk && abortOk && optNone.isNone && hasFirst && !notHyp &&
      firstTy == hyps[0]!.2 &&
      (← seenHyps.get) == hyps.size && progressThrew &&
      onOk && onSub.isEmpty && onGoalThrowOk &&
      (← getUnsolvedGoals).isEmpty
    logInfo m!"{allOk}"

/-- info: true -/
#guard_msgs in
example : tagP 1 → tagQ 2 → True ∧ True := by
  sym =>
    intros~
    test_grind_goals_all

scoped syntax (name := testGrindForHypIsolation) "test_grind_for_hyp_isolation" : grind
@[grind_tactic testGrindForHypIsolation] def evalTestGrindForHypIsolation : GrindTactic :=
  fun _ => do
    evalGrindTactic (← `(grind| apply And.intro))
    let count ← IO.mkRef 0
    forHyp fun _ _ => do
      count.modify (· + 1)
      closeWithTrueIntroGrind
    let ok := (← count.get) == 1 && (← getUnsolvedGoals).length == 1
    -- Verify `ExprArg GrindTacticM` with `SymM Expr` too.
    let sharedTrue ← (Lean.Elab.Tactic.ExprArg.run (m := GrindTacticM)
      (Sym.share (mkConst ``True) : Sym.SymM Expr))
    logInfo m!"({ok}, {sharedTrue == mkConst ``True})"
    closeWithTrueIntroGrind

/-- info: (true, true) -/
#guard_msgs in
example (h1 : tagP 1) (h2 : tagQ 2) : True ∧ True := by
  sym =>
    test_grind_for_hyp_isolation

scoped syntax (name := testGrindLoops) "test_grind_loops" : grind
@[grind_tactic testGrindLoops] def evalTestGrindLoops : GrindTactic := fun _ => do
  -- `dispatch`, `andThenSubgoals`, `whileGoals`, `allGoals`
  dispatch (evalGrindTactic (← `(grind| apply And.intro))) [
    closeWithTrueIntroGrind,
    andThenSubgoals (evalGrindTactic (← `(grind| apply And.intro)))
      (solve1 closeWithTrueIntroGrind)
      (whileGoals do
        let isolated := (← getGoals).length == 1
        unless isolated do throwError "not isolated"
        match ← getMainTarget with
        | `(expr/structural| _ ∧ _) => evalGrindTactic (← `(grind| apply And.intro))
        | _ => closeWithTrueIntroGrind)
  ]
  allGoals closeWithTrueIntroGrind
  logInfo m!"{(← getUnsolvedGoals).isEmpty}"

/-- info: true -/
#guard_msgs in
example : True ∧ (True ∧ (True ∧ True)) := by
  sym =>
    test_grind_loops

scoped syntax (name := testGrindRepeat) "test_grind_repeat" : grind
@[grind_tactic testGrindRepeat] def evalTestGrindRepeat : GrindTactic := fun _ => do
  repeatAll do
    match ← getMainTarget with
    | `(expr/structural| _ ∧ _) => evalGrindTactic (← `(grind| apply And.intro))
    | `(expr/structural| True) => closeWithTrueIntroGrind
    | _ => throwError "stuck"
  let calls ← IO.mkRef 0
  repeatAll (do calls.modify (· + 1)) (maxIters := 4)
  logInfo m!"({(← getUnsolvedGoals).length == 1}, {(← calls.get) == 4})"

/-- info: (true, true) -/
#guard_msgs in
example (hP : tagP 1) : True ∧ (True ∧ tagP 1) := by
  sym =>
    test_grind_repeat
    finish

scoped syntax (name := testGrindSolve1Err) "test_grind_solve1_err" : grind
@[grind_tactic testGrindSolve1Err] def evalTestGrindSolve1Err : GrindTactic := fun _ => do
  solve1 (evalGrindTactic (← `(grind| apply And.intro)))

/--
error: solve1: 2 unsolved goal(s) remain
-/
#guard_msgs in
example : True ∧ True := by
  sym =>
    test_grind_solve1_err

scoped syntax (name := testGrindDispatchErr) "test_grind_dispatch_err" : grind
@[grind_tactic testGrindDispatchErr] def evalTestGrindDispatchErr : GrindTactic := fun _ => do
  dispatch (evalGrindTactic (← `(grind| apply And.intro))) [pure (), pure (), pure ()]

/--
error: dispatch: expected 3 subgoal(s), got 2
-/
#guard_msgs in
example : True ∧ True := by
  sym =>
    test_grind_dispatch_err

scoped syntax (name := testGrindFirstLastErr) "test_grind_first_last_err" : grind
@[grind_tactic testGrindFirstLastErr] def evalTestGrindFirstLastErr : GrindTactic := fun _ =>
  first [throwError "grind err 1", throwError "grind err 2", (failure : GrindTacticM Unit)]

/--
error: grind err 2
-/
#guard_msgs in
example : True := by
  sym =>
    test_grind_first_last_err

end GrindTacticMTests

/-! ## 3. PR #2 re-exports (`firstHyp`, `firstHyp?`, `whileGoals`, `andThenSubgoals`) -/

section Reexports
section TacticReexport
open Lean.Elab.Tactic

example : tagP 1 → True := by
  intro h
  run_tac do
    let ok ← firstHyp fun _ ty => return ty == mkApp (mkConst ``tagP) (mkNatLit 1)
    unless ok do throwError "unexpected"
    whileGoals closeWithTrueIntroTactic

end TacticReexport

section GrindReexport
open Lean.Elab.Tactic.Grind

scoped syntax (name := testGrindReexport) "test_grind_reexport" : grind
@[grind_tactic testGrindReexport] def evalTestGrindReexport : GrindTactic := fun _ => do
  let ok ← firstHyp fun _ ty => return ty == mkApp (mkConst ``tagP) (mkNatLit 1)
  unless ok do throwError "unexpected"
  whileGoals closeWithTrueIntroGrind

example : tagP 1 → True := by
  sym =>
    intros~
    test_grind_reexport

end GrindReexport
end Reexports

/-! ## 4. Opening both `Lean.Elab.Tactic.MainGoal` and `Lean.Elab.Tactic.Grind.MainGoal` -/

section BothNamespaces
open Lean.Elab.Tactic MainGoal
open Lean.Elab.Tactic.Grind MainGoal

private def sharedTacticM : TacticM Unit := do
  allGoals do
    try_ (throwError "ignored")
    first [throwError "nope", solve1 closeWithTrueIntroTactic]

private def sharedGrindM : GrindTacticM Unit := do
  allGoals do
    try_ (throwError "ignored")
    first [throwError "nope", solve1 closeWithTrueIntroGrind]

elab "both_tactic_m" : tactic => sharedTacticM

scoped syntax (name := bothGrindM) "both_grind_m" : grind
@[grind_tactic bothGrindM] def evalBothGrindM : GrindTactic := fun _ => sharedGrindM

example : True ∧ True := by
  constructor
  both_tactic_m

example : True ∧ True := by
  sym =>
    apply And.intro
    both_grind_m

end BothNamespaces

/-! ## 5. Audit regression tests (`firstHyp` isolation & iterative `repeatAll`) -/

section AuditRegressions
open Lean.Elab.Tactic MainGoal

-- `firstHyp` / `firstHyp?` isolate `[g]` so sibling goals are neither visible nor clobbered.
elab "test_firstHyp_isolates_siblings" : tactic => do
  let gs0 ← getUnsolvedGoals
  unless gs0.length == 2 do
    throwError "expected 2 goals, got {gs0.length}"
  let found ← firstHyp? fun h ty => do
    let gsInner ← getUnsolvedGoals
    unless gsInner.length == 1 do
      throwError "expected 1 isolated goal inside firstHyp?, got {gsInner.length}"
    if ty == mkConst ``True then
      let g ← getMainGoal
      g.assign h
      replaceMainGoal []
      return true
    else
      failure
  unless found == some true do
    throwError "expected firstHyp? to succeed"
  let gs1 ← getUnsolvedGoals
  unless gs1.length == 1 do
    throwError "expected sibling goal preserved after firstHyp?, got {gs1.length}"

example (_ : False → True) (ht : True) : True ∧ True := by
  constructor
  test_firstHyp_isolates_siblings
  exact ht

-- `repeatAll` iterates without stack recursion even for thousands of no-op steps.
elab "test_repeatAll_iterative" : tactic => do
  repeatAll (pure ()) (maxIters := 5000)
  closeWithTrueIntroTactic

example : True := by
  test_repeatAll_iterative

end AuditRegressions

end TacticGoalsTest
