/-
Copyright (c) 2026 Andres Erbsen. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Andres Erbsen
-/
module

prelude
public import Lean.Elab.Tactic.Goals
public import Lean.Elab.Tactic.FirstHyp
public import Lean.Elab.Tactic.ElabTerm
public import Lean.Meta.Tactic.Apply
public import Lean.Meta.Tactic.Contradiction
public import Lean.Meta.Tactic.Replace
public import Lean.Meta.Tactic.Rewrite
public import Lean.Meta.Tactic.Simp.Main
import Lean.Meta.Tactic.Assumption
import Lean.Meta.Tactic.Cases
import Lean.Meta.Tactic.Clear
import Lean.Meta.Tactic.Injection
import Lean.Meta.Tactic.Intro
import Lean.Meta.Tactic.Refl
import Lean.Meta.Tactic.Revert
import Lean.Meta.Tactic.Rfl
import Lean.Meta.Tactic.Subst
import Lean.Meta.Tactic.Symm

public section

namespace Lean.Elab.Tactic.MainGoal
open Meta

/--
Result of a hypothesis-replacing primitive (`replaceHyp`, `rwHyp`, `symmHyp`) that may
re-introduce dependent hypotheses. `hyp` is the new hypothesis handle and `subst` maps any
re-introduced free variables to their new handles in the resulting goal.
-/
structure HypUpdate where
  /-- Handle to the updated hypothesis in the resulting main goal. -/
  hyp : Expr
  /-- Substitution mapping invalidated free-variable handles to their replacements. -/
  subst : FVarSubst
  deriving Inhabited

/-- Information passed to each branch callback of `casesWith`. -/
structure CasesBranch where
  /-- Constructor name for this branch (`.anonymous` for sparse catch-all branches). -/
  ctorName : Name
  /-- Handles for the constructor fields introduced in this branch. -/
  fields : Array Expr
  /-- Substitution mapping free variables invalidated by `cases` in this branch. -/
  subst : FVarSubst
  deriving Inhabited

/--
Resolves `h` to an `FVarId` in the current main goal's local context, throwing a clear tactic
error if `h` is not a free variable or is not present in the main goal's context.
-/
private def ensureMainHypFVarId (op : Name) (h : Expr) : TacticM FVarId := do
  let g ← getMainGoal
  let .fvar fvarId := h.consumeMData
    | throwTacticEx op g m!"expected hypothesis (free variable), got{indentExpr h}"
  let lctx := (← g.getDecl).lctx
  unless lctx.contains fvarId do
    throwTacticEx op g
      m!"unknown free variable `{mkFVar fvarId}` \
        (stale hypothesis `{fvarId.name}` is not in the goal's local context)"
  return fvarId

private def ensureNoStaleFVars (op : Name) (g : MVarId) (e : Expr) : MetaM Unit := do
  if let some fv ← findStaleFVar? g e then
    throwTacticEx op g
      m!"expression contains free variable `{mkFVar fv}` (`{fv.name}`) \
        which is not in the goal's local context"

/--
Closes the current main goal with `e` (evaluated in the main goal's local context via `ExprArg`).

If `check` is `true`, verifies `isDefEq (← inferType e) target` under
`withAssignableSyntheticOpaque`. Unless `allowMVars` is `true`, rejects expressions containing
unassigned metavariables after type-checking. Uses `checkedAssignMain` to report stale variables.
-/
def exact {α : Type} [ExprArg TacticM α] (e : α) (check : Bool := true)
    (allowMVars : Bool := false) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    g.checkNotAssigned `exact
    let e ← instantiateMVars (← ExprArg.run (m := TacticM) e)
    ensureNoStaleFVars `exact g e
    if check then
      let target ← g.getType
      let eType ← inferType e
      unless ← withAssignableSyntheticOpaque <| isDefEq eType target do
        Term.throwTypeMismatchError none target eType e
    let e ← instantiateMVars e
    unless allowMVars do
      if e.hasExprMVar then
        throwTacticEx `exact g m!"resulting expression contains metavariables{indentExpr e}"
    g.checkNotAssigned `exact
    checkedAssignMain `exact g e
    replaceMainGoal []

/--
Runs `k` in the main goal's local context, synthesizes pending synthetic metavariables, checks
that its result has the main goal's target type under `withAssignableSyntheticOpaque`, assigns the
main goal, and replaces it with the unassigned metavariables created by `k` in creation order,
tagging untagged goals under the parent tag.

Unless `allowNatural` is `true`, throws if `k` leaves unassigned natural metavariables.
-/
def refine (k : TacticM Expr) (allowNatural : Bool := false) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    g.checkNotAssigned `refine
    let tag ← g.getTag
    let target ← g.getType
    let (val, newMVars) ← collectFreshMVars do
      let val ←
        if allowNatural then
          withTheReader Term.Context
            (fun ctx => { ctx with holesAsSyntheticOpaque := true }) <|
            withAssignableSyntheticOpaque k
        else
          k
      Term.synthesizeSyntheticMVarsNoPostponing
      let val ← instantiateMVars val
      g.checkNotAssigned `refine
      ensureNoStaleFVars `refine g val
      let valType ← inferType val
      unless ← withAssignableSyntheticOpaque <| isDefEq valType target do
        Term.throwTypeMismatchError none target valType val
      instantiateMVars val
    let newMVars ← newMVars.filterM fun m => return !(← m.isAssigned)
    let newMVars ← newMVars.filterM fun m => return !(← Term.isLetRecAuxMVar m)
    unless allowNatural do
      let naturalMVars ← newMVars.filterM fun m => return (← m.getKind).isNatural
      unless naturalMVars.isEmpty do
        throwTacticEx `refine g
          m!"don't know how to synthesize placeholder in{indentExpr val}"
    checkedAssignMain `refine g val
    let newGoals := newMVars.toList
    tagUntaggedGoals tag `refine newGoals
    replaceMainGoal newGoals

/--
Applies `e` (evaluated in the main goal's local context via `ExprArg`) to the current main goal
via `MVarId.apply`, synthesizes synthetic metavariables without postponing, and replaces the main
goal with the resulting subgoals.
-/
def apply {α : Type} [ExprArg TacticM α] (e : α) (cfg : ApplyConfig := {}) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    let e ← instantiateMVars (← ExprArg.run (m := TacticM) e)
    ensureNoStaleFVars `apply g e
    let gs ← g.apply e cfg (term? := some m!"`{e}`")
    Term.synthesizeSyntheticMVarsNoPostponing
    replaceMainGoal gs

/--
Applies the constant `declName` instantiated with fresh universe level metavariables to the
current main goal via `apply`.
-/
def applyDecl (declName : Name) (cfg : ApplyConfig := {}) : TacticM Unit :=
  apply (mkConstWithFreshMVarLevels declName) cfg

/--
Introduces one binder from the current main goal using `name` (`_` produces a hygienic name) and
returns the new hypothesis as an `.fvar` expression valid in the resulting goal.
-/
def intro (name : Name := `_) : TacticM Expr := do
  commitTacticIfNoEx <| liftMetaTacticAux fun g => do
    let (fv, g') ← g.intro name
    return (mkFVar fv, [g'])

/--
Introduces `n` binders from the current main goal using `names` (excess binders get hygienic
names) and returns the new hypotheses as `.fvar` expressions.
-/
def introN (n : Nat) (names : List Name := []) : TacticM (Array Expr) := do
  commitTacticIfNoEx <| liftMetaTacticAux fun g => do
    let (fvs, g') ← g.introN n names
    return (fvs.map mkFVar, [g'])

/--
Introduces as many binders from the current main goal as possible without unfolding definitions,
and returns the new hypotheses as `.fvar` expressions.
-/
def intros : TacticM (Array Expr) := do
  commitTacticIfNoEx <| liftMetaTacticAux fun g => do
    let (fvs, g') ← g.intros
    return (fvs.map mkFVar, [g'])

/--
Introduces one binder using `name`, enters the new main goal's local context, and runs `k h`.
-/
def withIntro (k : Expr → TacticM α) (name : Name := `_) : TacticM α := do
  let h ← intro name
  withMainContext (k h)

/--
Introduces `n` binders using `names`, enters the new main goal's local context, and runs `k hs`.
-/
def withIntroN (n : Nat) (k : Array Expr → TacticM α) (names : List Name := []) : TacticM α := do
  let hs ← introN n names
  withMainContext (k hs)

/--
Introduces all available binders without unfolding definitions, enters the new main goal's local
context, and runs `k hs`.
-/
def withIntros (k : Array Expr → TacticM α) : TacticM α := do
  let hs ← intros
  withMainContext (k hs)

/--
Reverts the hypotheses `hs` (together with any forward dependencies) in the current main goal,
returning the total number of reverted declarations. The reverted handles are invalidated.
-/
def revert (hs : Array Expr) (preserveOrder : Bool := false) : TacticM Nat := do
  commitTacticIfNoEx do
    let _ ← getMainGoal
    let fvs ← hs.mapM (ensureMainHypFVarId `revert)
    liftMetaTacticAux fun g => do
      let (reverted, g') ← g.revert fvs (preserveOrder := preserveOrder)
      return (reverted.size, [g'])

/--
Asserts and introduces a local hypothesis `name : type := val` in the current main goal (with `val`
evaluated in the main goal's local context via `ExprArg`) and returns its `.fvar` handle. When
`name` is `.anonymous` or `` `_ ``, a fresh inaccessible name is chosen. If `type?` is `some t`,
checks `isDefEq (← inferType val) t`.
-/
def note {α : Type} [ExprArg TacticM α] (val : α) (name : Name := .anonymous)
    (type? : Option Expr := none) : TacticM Expr := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    g.checkNotAssigned `note
    let val ← instantiateMVars (← ExprArg.run (m := TacticM) val)
    ensureNoStaleFVars `note g val
    unless ← occursCheck g val do
      throwTacticEx `note g
        m!"occurs check failed: expression{indentExpr val}\ncontains the goal `{mkMVar g}`"
    let valType ← inferType val
    let type ← match type? with
      | some t =>
        let t ← instantiateMVars t
        ensureNoStaleFVars `note g t
        unless ← occursCheck g t do
          throwTacticEx `note g
            m!"occurs check failed: type{indentExpr t}\ncontains the goal `{mkMVar g}`"
        unless ← withAssignableSyntheticOpaque <| isDefEq valType t do
          Term.throwTypeMismatchError none t valType val
        pure t
      | none => pure valType
    let hypName ← if name.isAnonymous || name == `_ then mkFreshUserName `h else pure name
    let (fv, g') ← g.note hypName val (some type)
    replaceMainGoal [g']
    return mkFVar fv

/--
Asserts and introduces `name : type := val` via `note`, enters the new main goal's local context,
and runs `k h`.
-/
def withNote {α β : Type} [ExprArg TacticM β] (val : β) (k : Expr → TacticM α)
    (name : Name := .anonymous) (type? : Option Expr := none) : TacticM α := do
  let h ← note val name type?
  withMainContext (k h)

/--
Proves `type` (evaluated in the main goal's local context via `ExprArg`) by running `tac` on a
fresh auxiliary goal without modifying the outer goal list, throwing if any subgoal remains
unsolved, and returns the instantiated proof term.
-/
def proveBy {α : Type} [ExprArg TacticM α] (type : α) (tac : TacticM Unit) : TacticM Expr := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    let type ← instantiateMVars (← ExprArg.run (m := TacticM) type)
    ensureNoStaleFVars `proveBy g type
    let mvar ← mkFreshExprSyntheticOpaqueMVar type
    let ((), remaining) ← onGoal mvar.mvarId! tac
    unless remaining.isEmpty do
      throwTacticEx `proveBy mvar.mvarId!
        m!"unsolved goals remaining\n{goalsToMessageData remaining}"
    unless ← mvar.mvarId!.isAssigned do
      throwTacticEx `proveBy mvar.mvarId! "auxiliary goal was not assigned"
    instantiateMVars mvar

/--
Erases hypothesis `h` from the current main goal's local context, throwing if `h` is not in the
context or has forward dependencies.
-/
def clear (h : Expr) : TacticM Unit := do
  commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `clear h
    liftMetaTactic fun g => return [← g.clear fv]

/--
Attempts to erase hypothesis `h` from the current main goal's local context, returning `true` if
`h` was removed or `false` if forward dependencies prevented clearing it.
-/
def tryClear (h : Expr) : TacticM Bool := do
  commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `tryClear h
    liftMetaTacticAux fun g => do
      let g' ← g.tryClear fv
      return (g' != g, [g'])

/--
Replaces hypothesis `h` with `proof` (evaluated in the main goal's local context via `ExprArg`)
under the same user name via `MVarId.replace`, checking `isDefEq (← inferType proof) t` when
`type?` is `some t`. Returns the new hypothesis handle and the substitution for any re-introduced
dependent hypotheses.
-/
def replaceHyp {α : Type} [ExprArg TacticM α] (h : Expr) (proof : α)
    (type? : Option Expr := none) : TacticM HypUpdate := do
  commitTacticIfNoEx <| withMainContext do
    let fv ← ensureMainHypFVarId `replaceHyp h
    let g ← getMainGoal
    let proof ← instantiateMVars (← ExprArg.run (m := TacticM) proof)
    ensureNoStaleFVars `replaceHyp g proof
    let proofType ← inferType proof
    let type ← match type? with
      | some t =>
        let t ← instantiateMVars t
        ensureNoStaleFVars `replaceHyp g t
        unless ← withAssignableSyntheticOpaque <| isDefEq proofType t do
          Term.throwTypeMismatchError none t proofType proof
        pure t
      | none => pure proofType
    let res ← g.replace fv proof (some type)
    replaceMainGoal [res.mvarId]
    return { hyp := mkFVar res.fvarId, subst := res.subst }

/--
Performs case analysis on hypothesis `h` via `MVarId.cases`, replacing the main goal with the
resulting constructor subgoals in order.
-/
def cases (h : Expr) : TacticM Unit := do
  commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `cases h
    liftMetaTactic fun g => do
      let subgoals ← g.cases fv
      return subgoals.map (·.mvarId) |>.toList

/--
Performs case analysis on hypothesis `h` via `MVarId.cases` and runs `k branch` focused on each
resulting constructor subgoal in its own local context, skipping subgoals already solved by an
earlier branch and restoring any remaining goals on failure.
-/
def casesWith (h : Expr) (k : CasesBranch → TacticM Unit) : TacticM Unit := do
  let _ :: outerGs ← getUnsolvedGoals | throwNoGoalsToBeSolved
  let subgoals ← commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `casesWith h
    let g ← getMainGoal
    let subgoals ← g.withContext <| g.cases fv
    setGoals (subgoals.toList.map (·.mvarId) ++ outerGs)
    return subgoals
  let mut acc : Array MVarId := #[]
  let mut rest := subgoals.toList
  while !rest.isEmpty do
    let sg :: tail := rest | break
    rest := tail
    unless ← sg.mvarId.isAssigned do
      setGoals [sg.mvarId]
      let accSnap := acc
      discard <| MonadFinally.tryFinally'
        (sg.mvarId.withContext <| k {
          ctorName := sg.ctorName.getD .anonymous
          fields := sg.fields
          subst := sg.subst
        })
        fun
          | some () => pure ()
          | none => do
            let curr ← getUnsolvedGoals
            let rem ← tail.map (·.mvarId) |>.filterM fun m => not <$> m.isAssigned
            setGoals (accSnap.toList ++ curr ++ rem ++ outerGs)
      for g' in (← getUnsolvedGoals) do
        acc := acc.push g'
  setGoals (acc.toList ++ outerGs)

/--
Substitutes the equality or local variable `h` in the current main goal via `Lean.Meta.subst`.
-/
def subst (h : Expr) : TacticM Unit := do
  commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `subst h
    liftMetaTactic fun g => return [← Meta.subst g fv]

/--
Substitutes the equality (or homogeneous `HEq`) hypothesis `h` in the current main goal,
returning the resulting `FVarSubst`. If `symm?` is `some symm`, directs the substitution via
`substCore`; otherwise uses `Lean.Meta.substEq`.
-/
def substEq (h : Expr) (symm? : Option Bool := none) : TacticM FVarSubst := do
  commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `substEq h
    liftMetaTacticAux fun g => do
      let (subst, g') ← match symm? with
        | none => Meta.substEq g fv
        | some symm =>
          let (fv, g) ← Meta.heqToEq g fv
          Meta.substCore g fv (symm := symm) (tryToSkip := true)
      return (subst, [g'])

/--
Repeatedly eliminates equality hypotheses of the form `x = t` or `t = x` in the current main goal
via `Lean.Meta.substVars`.
-/
def substVars : TacticM Unit := do
  commitTacticIfNoEx do
    liftMetaTactic fun g => return [← Meta.substVars g]

/--
Applies `Lean.Meta.injection` to hypothesis `h` using optional binder `names`. Returns `none` if
the goal was closed by contradiction, or `some eqs` containing the newly introduced equations.
-/
def injection (h : Expr) (names : List Name := []) : TacticM (Option (Array Expr)) := do
  commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `injection h
    liftMetaTacticAux fun g => do
      match ← Meta.injection g fv names with
      | .solved => return (none, [])
      | .subgoal g' newEqs _ => return (some (newEqs.map mkFVar), [g'])

/--
Replaces the current main goal's target with `t` (evaluated in the main goal's local context via
`ExprArg`), verifying definitional equality when `check` is `true`. Preserves all handles.
-/
def change {α : Type} [ExprArg TacticM α] (t : α) (check : Bool := true) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    let t ← instantiateMVars (← ExprArg.run (m := TacticM) t)
    ensureNoStaleFVars `change g t
    replaceMainGoal [← g.change t (checkDefEq := check)]

/--
Replaces the type of hypothesis `h` with `t` (evaluated in the main goal's local context via
`ExprArg`) in place via `MVarId.replaceLocalDeclDefEq`, verifying definitional equality under
`withAssignableSyntheticOpaque` when `check` is `true`. Preserves all handles, including `h`.
-/
def changeHyp {α : Type} [ExprArg TacticM α] (h : Expr) (t : α) (check : Bool := true) :
    TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let fv ← ensureMainHypFVarId `changeHyp h
    let g ← getMainGoal
    let t ← instantiateMVars (← ExprArg.run (m := TacticM) t)
    ensureNoStaleFVars `changeHyp g t
    if check then
      let hType ← fv.getType
      unless ← withAssignableSyntheticOpaque <| isDefEq hType t do
        throwTacticEx `changeHyp g
          m!"given type{indentExpr t}\nis not definitionally equal to{indentExpr hType}"
    replaceMainGoal [← g.replaceLocalDeclDefEq fv t]

/--
Replaces the current main goal's target with `newTarget` using equality proof
`eqProof : target = newTarget` (both evaluated in the main goal's local context via `ExprArg`).
-/
def replaceTargetEq {α β : Type} [ExprArg TacticM α] [ExprArg TacticM β]
    (newTarget : α) (eqProof : β) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    let newTarget ← instantiateMVars (← ExprArg.run (m := TacticM) newTarget)
    let eqProof ← instantiateMVars (← ExprArg.run (m := TacticM) eqProof)
    ensureNoStaleFVars `replaceTargetEq g newTarget
    ensureNoStaleFVars `replaceTargetEq g eqProof
    let target ← g.getType
    let eq ← mkEq target newTarget
    let pfType ← inferType eqProof
    unless ← withAssignableSyntheticOpaque <| isDefEq pfType eq do
      Term.throwTypeMismatchError none eq pfType eqProof
    replaceMainGoal [← g.replaceTargetEq newTarget eqProof]

private def rewriteExpr {α : Type} [ExprArg TacticM α] (op : Name) (g : MVarId) (e : Expr)
    (eq : α) (symm : Bool) (cfg : Rewrite.Config) : TacticM (RewriteResult × List MVarId) := do
  let mvarCounterSaved := (← getMCtx).mvarCounter
  let eq ← instantiateMVars (← ExprArg.run (m := TacticM) eq)
  ensureNoStaleFVars op g eq
  unless ← occursCheck g eq do
    throwTacticEx op g
      m!"occurs check failed: expression{indentExpr eq}\ncontains the goal `{mkMVar g}`"
  let r ← g.rewrite e eq symm (config := cfg)
  let mctx ← getMCtx
  let mvarIds := r.mvarIds.filter fun m => (mctx.getDecl m |>.index) >= mvarCounterSaved
  let mvarIds ← mvarIds.filterM fun m => not <$> m.isAssigned
  for m in mvarIds do
    m.withContext do
      if ← Meta.isProp (← m.getType) then
        m.setKind .syntheticOpaque
  return (r, mvarIds)

/--
Rewrites the current main goal's target using equality or iff proof `eq` (evaluated in the main
goal's local context via `ExprArg`), pushing any unsolved side conditions after the rewritten goal.
-/
def rwTarget {α : Type} [ExprArg TacticM α] (eq : α) (symm : Bool := false)
    (cfg : Rewrite.Config := {}) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    let (r, mvarIds) ← rewriteExpr `rwTarget g (← g.getType) eq symm cfg
    let g' ← g.replaceTargetEq r.eNew r.eqProof
    replaceMainGoal (g' :: mvarIds)

/--
Rewrites hypothesis `h` using equality or iff proof `eq` (evaluated in the main goal's local
context via `ExprArg`), pushing any unsolved side conditions after the resulting goal. Returns the
updated hypothesis handle and substitution for any re-introduced dependent hypotheses.
-/
def rwHyp {α : Type} [ExprArg TacticM α] (h : Expr) (eq : α) (symm : Bool := false)
    (cfg : Rewrite.Config := {}) : TacticM HypUpdate := do
  commitTacticIfNoEx <| withMainContext do
    let fv ← ensureMainHypFVarId `rwHyp h
    let g ← getMainGoal
    let (r, mvarIds) ← rewriteExpr `rwHyp g (← fv.getType) eq symm cfg
    let res ← g.replaceLocalDecl fv r.eNew r.eqProof
    replaceMainGoal (res.mvarId :: mvarIds)
    return { hyp := mkFVar res.fvarId, subst := res.subst }

/--
Closes the current main goal by reflexivity: tries `Eq.refl` (`MVarId.refl`), then `@[refl]`
lemmas (`MVarId.applyRfl`), then `HEq.refl` (`MVarId.hrefl`).
-/
def refl : TacticM Unit := do
  commitTacticIfNoEx <| liftMetaFinishingTactic fun g => do
    withAssignableSyntheticOpaque do
      try commitIfNoEx g.refl
      catch _ =>
        try commitIfNoEx g.applyRfl
        catch ex =>
          try commitIfNoEx g.hrefl
          catch _ => throw ex

/--
Closes the current main goal using a matching hypothesis from its local context, allowing
synthetic opaque metavariable assignment.
-/
def assumption : TacticM Unit := do
  commitTacticIfNoEx <| liftMetaFinishingTactic fun g => do
    withAssignableSyntheticOpaque g.assumption

/--
Closes the current main goal by contradiction via `MVarId.contradiction`.
-/
def contradiction (cfg : Contradiction.Config := {}) : TacticM Unit := do
  commitTacticIfNoEx <| liftMetaFinishingTactic fun g => g.contradiction cfg

/--
Reduces the current main goal's target to `False` via `MVarId.exfalso`.
-/
def exfalso : TacticM Unit := do
  commitTacticIfNoEx <| liftMetaTactic fun g => return [← g.exfalso]

/--
Closes the current main goal from a proof `pf : False` (evaluated in the main goal's local
context via `ExprArg`) using `False.elim`. Rejects unassigned metavariables in `pf` unless
`allowMVars` is `true`.
-/
def exfalsoWith {α : Type} [ExprArg TacticM α] (pf : α)
    (allowMVars : Bool := false) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    g.checkNotAssigned `exfalsoWith
    let pf ← instantiateMVars (← ExprArg.run (m := TacticM) pf)
    ensureNoStaleFVars `exfalsoWith g pf
    let pfType ← inferType pf
    unless ← withAssignableSyntheticOpaque <| isDefEq pfType (mkConst ``False) do
      Term.throwTypeMismatchError none (mkConst ``False) pfType pf
    let pf ← instantiateMVars pf
    unless allowMVars do
      if pf.hasExprMVar then
        throwTacticEx `exfalsoWith g
          m!"resulting expression contains metavariables{indentExpr pf}"
    g.checkNotAssigned `exfalsoWith
    let val ← mkFalseElim (← g.getType) pf
    checkedAssignMain `exfalsoWith g val
    replaceMainGoal []

/--
Closes the current main goal from `h : p` and `hn : ¬p` (or `p → False`) where `p : Prop`
using `absurd`. Rejects unassigned metavariables in `h`/`hn` unless `allowMVars` is `true`.
-/
def absurd (h hn : Expr) (allowMVars : Bool := false) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    g.checkNotAssigned `absurd
    let h ← instantiateMVars h
    let hn ← instantiateMVars hn
    ensureNoStaleFVars `absurd g h
    ensureNoStaleFVars `absurd g hn
    let p ← instantiateMVars (← inferType h)
    unless ← Meta.isProp p do
      throwTacticEx `absurd g m!"proposition expected for hypothesis type{indentExpr p}"
    let hnType ← instantiateMVars (← inferType hn)
    let some p' ← matchNot? hnType
      | throwTacticEx `absurd g
          m!"expected negation or implication to `False`, got{indentExpr hnType}"
    unless ← withAssignableSyntheticOpaque <| isDefEq p p' do
      Term.throwTypeMismatchError none p' p h
    let h ← instantiateMVars h
    let hn ← instantiateMVars hn
    unless allowMVars do
      if h.hasExprMVar then
        throwTacticEx `absurd g m!"resulting expression contains metavariables{indentExpr h}"
      if hn.hasExprMVar then
        throwTacticEx `absurd g m!"resulting expression contains metavariables{indentExpr hn}"
    g.checkNotAssigned `absurd
    let val ← mkAbsurd (← g.getType) h hn
    checkedAssignMain `absurd g val
    replaceMainGoal []

private def byCasesCore {α : Type} [ExprArg TacticM α] (op : Name) (p : α)
    (name : Name) : TacticM (ByCasesSubgoal × ByCasesSubgoal × List MVarId) := do
  let _ :: outerGs ← getUnsolvedGoals | throwNoGoalsToBeSolved
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    g.checkNotAssigned op
    let p ← instantiateMVars (← ExprArg.run (m := TacticM) p)
    ensureNoStaleFVars op g p
    unless ← occursCheck g p do
      throwTacticEx op g
        m!"occurs check failed: proposition{indentExpr p}\ncontains the goal `{mkMVar g}`"
    unless ← Meta.isProp p do
      throwTacticEx op g m!"proposition expected{indentExpr p}"
    let (posSub, negSub) ← g.byCases p name
    setGoals (posSub.mvarId :: negSub.mvarId :: outerGs)
    return (posSub, negSub, outerGs)

/--
Splits the current main proposition goal by cases on `p` (evaluated in the main goal's local
context via `ExprArg`) via `MVarId.byCases`, leaving the positive and negative subgoals with
hypothesis name `name`.
-/
def byCases {α : Type} [ExprArg TacticM α] (p : α) (name : Name := `h) : TacticM Unit :=
  discard <| byCasesCore `byCases p name

/--
Splits the current main proposition goal by cases on `p` (evaluated in the main goal's local
context via `ExprArg`), running `pos hp` focused on the positive subgoal and `neg hn` focused on
the negative subgoal (if still unsolved), restoring any remaining goals on failure.
-/
def byCasesWith {α : Type} [ExprArg TacticM α] (p : α) (pos neg : Expr → TacticM Unit)
    (name : Name := `h) : TacticM Unit := do
  let (posSub, negSub, outerGs) ← byCasesCore `byCasesWith p name
  let mut acc : Array MVarId := #[]
  let mut inSecond := false
  let mut completed := false
  try
    setGoals [posSub.mvarId]
    posSub.mvarId.withContext <| pos (mkFVar posSub.fvarId)
    for g' in (← getUnsolvedGoals) do
      acc := acc.push g'
    inSecond := true
    unless ← negSub.mvarId.isAssigned do
      setGoals [negSub.mvarId]
      negSub.mvarId.withContext <| neg (mkFVar negSub.fvarId)
      for g' in (← getUnsolvedGoals) do
        acc := acc.push g'
    completed := true
    setGoals (acc.toList ++ outerGs)
  finally
    unless completed do
      let curr ← getUnsolvedGoals
      let rem ← if !inSecond && !(← negSub.mvarId.isAssigned) then
          pure [negSub.mvarId]
        else
          pure []
      setGoals (acc.toList ++ curr ++ rem ++ outerGs)

/--
Applies symmetry (`@[symm]` lemmas) to the current main goal's target via `MVarId.applySymm`.
-/
def symm : TacticM Unit := do
  commitTacticIfNoEx <| liftMetaTactic fun g => return [← g.applySymm]

/--
Applies symmetry (`@[symm]` lemmas) to hypothesis `h` via `Expr.applySymm` and `MVarId.replace`,
returning the new hypothesis handle and substitution for any re-introduced dependent hypotheses.
-/
def symmHyp (h : Expr) : TacticM HypUpdate := do
  commitTacticIfNoEx do
    let fv ← ensureMainHypFVarId `symmHyp h
    liftMetaTacticAux fun g => do
      let h' ← (mkFVar fv).applySymm
      let res ← g.replace fv h'
      return ({ hyp := mkFVar res.fvarId, subst := res.subst }, [res.mvarId])

/--
Simplifies the current main goal's target—and when `atHyps` is `true`, all non-implementation-detail
hypotheses—using `ctx` and `simprocs` via `Meta.simpTarget` / `Meta.simpGoal`. Returns `true` if
the goal was closed, or `false` if a simplified subgoal remains.
-/
def simpMainGoal (ctx : Simp.Context) (simprocs : Simp.SimprocsArray := #[])
    (atHyps : Bool := false) : TacticM Bool := do
  commitTacticIfNoEx <| withMainContext do
    let g ← getMainGoal
    if atHyps then
      let mut fvarIds := #[]
      for ldecl in (← getLCtx) do
        unless ldecl.isImplementationDetail do
          fvarIds := fvarIds.push ldecl.fvarId
      let res ← Meta.simpGoal g ctx simprocs (simplifyTarget := true) (fvarIdsToSimp := fvarIds)
      match res.1 with
      | none =>
        replaceMainGoal []
        return true
      | some (_, g') =>
        replaceMainGoal [g']
        return false
    else
      match (← Meta.simpTarget g ctx simprocs).1 with
      | none =>
        replaceMainGoal []
        return true
      | some g' =>
        replaceMainGoal [g']
        return false

/--
Applies the first matching constructor to the current main goal via `MVarId.constructor` and
synthesizes synthetic metavariables without postponing.
-/
def constructor (cfg : ApplyConfig := {}) : TacticM Unit := do
  commitTacticIfNoEx <| withMainContext do
    let gs ← (← getMainGoal).constructor cfg
    Term.synthesizeSyntheticMVarsNoPostponing
    replaceMainGoal gs

/--
Applies the first constructor of a two-constructor inductive target via `MVarId.nthConstructor`.
-/
def left : TacticM Unit := do
  commitTacticIfNoEx <| liftMetaTactic fun g => g.nthConstructor `left 0 (some 2)

/--
Applies the second constructor of a two-constructor inductive target via `MVarId.nthConstructor`.
-/
def right : TacticM Unit := do
  commitTacticIfNoEx <| liftMetaTactic fun g => g.nthConstructor `right 1 (some 2)

end Lean.Elab.Tactic.MainGoal
