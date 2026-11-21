/-
Copyright (c) 2026 Lean FRO, LLC. All Rights Reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura, Andres Erbsen
-/
module
prelude
public import Lean.Elab.Tactic.Grind.Sym
import Lean.Meta.Tactic.Apply
import Lean.Meta.Tactic.Assert
import Lean.Meta.Tactic.Refl
import Lean.Meta.Tactic.Rfl
import Lean.Meta.Tactic.Replace
import Lean.Meta.Sym.Apply
import Lean.Meta.Sym.Util
import Lean.Elab.Tactic.ElabTerm
public section
namespace Lean.Elab.Tactic.Grind.MainGoal
open Meta
open Tactic (ExprArg findStaleFVar? checkedAssignMain tagUntaggedGoals)

@[inline] private def isSameLCtx (a b : LocalContext) : Bool :=
  unsafe ptrEq a.decls b.decls

private def checkHoleFreeExtension (oldLCtx newLCtx : LocalContext) : MetaM Unit := do
  if isSameLCtx oldLCtx newLCtx then
    return
  let oldSize := oldLCtx.decls.size
  let newSize := newLCtx.decls.size
  if newSize < oldSize then
    throwError "cannot remove or modify hypotheses in `sym =>` mode \
      (local context shrank from {oldSize} to {newSize} declarations)"
  for i in [0 : oldSize] do
    let some dOld := oldLCtx.decls[i]!
      | throwError "invalid `sym =>` local context: unexpected hole at index {i}"
    let some dNew := newLCtx.decls[i]!
      | throwError "cannot remove or modify hypotheses in `sym =>` mode \
          (hypothesis `{dOld.userName}` was cleared)"
    unless dOld.fvarId == dNew.fvarId do
      throwError "cannot remove or modify hypotheses in `sym =>` mode \
        (hypothesis `{dOld.userName}` at index {i} was replaced or reverted)"
    unless Sym.isSameExpr dOld.type dNew.type do
      throwError "cannot modify hypothesis `{dOld.userName}` in `sym =>` mode"
    unless dOld.isLet (allowNondep := true) == dNew.isLet (allowNondep := true) &&
        dOld.isLet (allowNondep := false) == dNew.isLet (allowNondep := false) do
      throwError "cannot modify hypothesis `{dOld.userName}` in `sym =>` mode"
    match dOld.value? (allowNondep := true), dNew.value? (allowNondep := true) with
    | some v1, some v2 =>
      unless Sym.isSameExpr v1 v2 do
        throwError "cannot modify let-declaration `{dOld.userName}` in `sym =>` mode"
    | none, none => pure ()
    | _, _ =>
      throwError "cannot modify hypothesis `{dOld.userName}` in `sym =>` mode"
  for i in [oldSize : newSize] do
    unless newLCtx.decls[i]!.isSome do
      throwError "invalid `sym =>` local context: unexpected hole at new index {i}"

private def reshareSubgoalWithLCtx (oldSize : Nat) (mvarId : MVarId) :
    GrindTacticM MVarId := do
  let mvarDecl ← mvarId.getDecl
  let newLCtx := mvarDecl.lctx
  let newSize := newLCtx.decls.size
  if newSize <= oldSize then
    return ← reshareSubgoal mvarId
  let mut lctx := newLCtx
  let mut changed := false
  for i in [oldSize : newSize] do
    let some decl := newLCtx.decls[i]! | continue
    match decl with
    | .cdecl idx fv userName type bi kind =>
      let type' ← liftSymM <| Sym.preprocessExpr type
      unless Sym.isSameExpr type type' do
        lctx := lctx.modifyLocalDecl fv fun _ => .cdecl idx fv userName type' bi kind
        changed := true
    | .ldecl idx fv userName type val nondep kind =>
      let type' ← liftSymM <| Sym.preprocessExpr type
      let val' ← liftSymM <| Sym.preprocessExpr val
      unless Sym.isSameExpr type type' && Sym.isSameExpr val val' do
        lctx := lctx.modifyLocalDecl fv fun _ =>
          .ldecl idx fv userName type' val' nondep kind
        changed := true
  if !changed then
    return ← reshareSubgoal mvarId
  let target' ← liftSymM <| Sym.preprocessExpr (← instantiateMVars mvarDecl.type)
  let kind ← if ← withLCtx lctx mvarDecl.localInstances (Meta.isProp target') then
    pure .syntheticOpaque
  else
    pure mvarDecl.kind
  let mvarNew ← mkFreshExprMVarAt lctx mvarDecl.localInstances target' kind mvarDecl.userName
  mvarId.assign mvarNew
  return mvarNew.mvarId!

private def wrapMetaSubgoals (goal : Meta.Grind.Goal) (oldLCtx : LocalContext)
    (mvarIds : List MVarId) : GrindTacticM (List Meta.Grind.Goal) := do
  let mvarIds ← mvarIds.filterM fun mvarId => return !(← mvarId.isAssigned)
  let oldSize := oldLCtx.decls.size
  mvarIds.mapM fun mvarId => do
    let newLCtx := (← mvarId.getDecl).lctx
    checkHoleFreeExtension oldLCtx newLCtx
    let mvarId ← reshareSubgoalWithLCtx oldSize mvarId
    return { goal with mvarId }

private def ensureMainHypFVarId (op : Name) (h : Expr) : GrindTacticM FVarId := do
  let g := (← getMainGoal).mvarId
  let .fvar fvarId := h.consumeMData
    | throwTacticEx op g m!"expected hypothesis (free variable), got{indentExpr h}"
  let lctx := (← g.getDecl).lctx
  unless lctx.contains fvarId do
    throwTacticEx op g
      m!"unknown free variable `{mkFVar fvarId}` \
        (stale hypothesis `{fvarId.name}` is not in the goal's local context)"
  return fvarId

/--
Runs a `MetaM` step on the main goal and re-wraps the resulting goals with the main goal's
`grind` state. Each new goal's local context must be a hole-free extension of the main goal's
local context; newly appended declarations and targets are re-shared via `Sym.preprocessExpr`.
Rolls back and throws on any context violation or exception.
-/
def liftMetaTacticAux (tac : MVarId → MetaM (α × List MVarId)) : GrindTacticM α :=
  commitGrindIfNoEx do
    let goal ← getMainGoal
    let oldLCtx := (← goal.mvarId.getDecl).lctx
    let (a, mvarIds) ← goal.mvarId.withContext <| tac goal.mvarId
    let subgoals ← wrapMetaSubgoals goal oldLCtx mvarIds
    replaceMainGoal subgoals
    return a

/--
Runs a `MetaM` tactic on the main goal and re-wraps the resulting goals with the main goal's
`grind` state, enforcing hole-free local context extension and re-sharing appended declarations
and targets.
-/
def liftMetaTactic (tac : MVarId → MetaM (List MVarId)) : GrindTacticM Unit :=
  liftMetaTacticAux fun mvarId => return ((), ← tac mvarId)

/--
Runs a finishing `MetaM` tactic on the main goal, enforcing that the goal is closed and rolling
back on failure.
-/
def liftMetaFinishingTactic (tac : MVarId → MetaM Unit) : GrindTacticM Unit :=
  liftMetaTactic fun mvarId => do
    tac mvarId
    unless ← mvarId.isAssigned do
      throwTacticEx `liftMetaFinishingTactic mvarId "tactic failed to close the goal"
    return []

/--
Closes the main goal with `e` (evaluated in the main goal's local context via `ExprArg`).

If `check` is `true`, checks pointer equality of types first and falls back to `isDefEq` under
`withAssignableSyntheticOpaque`. Rejects unassigned metavariables unless `allowMVars` is `true`,
and uses `checkedAssign` with a stale-free-variable diagnostic on failure.
-/
def exact [ExprArg GrindTacticM α] (e : α) (check : Bool := true)
    (allowMVars : Bool := false) : GrindTacticM Unit := commitGrindIfNoEx do
  let goal ← getMainGoal
  let g := goal.mvarId
  g.withContext do
    g.checkNotAssigned `exact
    let e ← instantiateMVars (← ExprArg.run e)
    ensureNoStaleFVars `exact g e
    if check then
      let target ← g.getType
      let eType ← inferType e
      unless Sym.isSameExpr eType target do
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
Closes the main goal by reflexivity (`Eq.refl`, `@[refl]` lemmas, or `HEq.refl`), throwing on
failure.
-/
def refl : GrindTacticM Unit := do
  if ← refl? then return
  liftMetaFinishingTactic fun g =>
    withAssignableSyntheticOpaque do
      try commitIfNoEx g.refl
      catch _ =>
        try commitIfNoEx g.applyRfl
        catch ex =>
          try commitIfNoEx g.hrefl
          catch _ => throw ex

/--
Closes the main goal using a hypothesis in the local context whose type is definitionally equal
to the target (`Goal.assumption` / `MVarId.assumptionCore`, searching newest to oldest via
`isDefEq`), throwing on failure.
-/
def assumption : GrindTacticM Unit := commitGrindIfNoEx do
  if ← assumption? then return
  let goal ← getMainGoal
  throwTacticEx `assumption goal.mvarId

/--
Runs `k` in the main goal's local context, checks that its result has the main goal's target type
(trying pointer equality first, then `isDefEq` under `withAssignableSyntheticOpaque`), assigns the
main goal, and replaces it with the unassigned metavariables created by `k` in creation order,
tagging untagged goals and re-sharing targets.

Unless `allowNatural` is `true`, throws if `k` leaves unassigned natural metavariables.
-/
def refine (k : GrindTacticM Expr) (allowNatural : Bool := false) : GrindTacticM Unit :=
  commitGrindIfNoEx do
    let goal ← getMainGoal
    let g := goal.mvarId
    g.withContext do
      g.checkNotAssigned `refine
      let tag ← g.getTag
      let oldLCtx := (← g.getDecl).lctx
      let target ← g.getType
      let (val, newMVars) ← Tactic.collectFreshMVars do
        let val ←
          if allowNatural then
            withTheReader Term.Context
              (fun ctx => { ctx with holesAsSyntheticOpaque := true }) <|
              withAssignableSyntheticOpaque k
          else
            k
        Term.synthesizeSyntheticMVarsNoPostponing
        let val ← instantiateMVars val
        ensureNoStaleFVars `refine g val
        let valType ← inferType val
        unless Sym.isSameExpr valType target do
          unless ← withAssignableSyntheticOpaque <| isDefEq valType target do
            Term.throwTypeMismatchError none target valType val
        instantiateMVars val
      g.checkNotAssigned `refine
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
      let subgoals ← wrapMetaSubgoals goal oldLCtx newGoals
      replaceMainGoal subgoals

/--
Applies proof term or lemma `e` (evaluated in the main goal's local context via `ExprArg`)
backward to the main goal using `Sym.mkBackwardRuleFromExpr` and `applyBackwardRule`.
-/
def apply [ExprArg GrindTacticM α] (e : α) : GrindTacticM Unit := commitGrindIfNoEx do
  let goal ← getMainGoal
  let g := goal.mvarId
  let rule ← g.withContext do
    g.checkNotAssigned `apply
    let e ← instantiateMVars (← ExprArg.run e)
    ensureNoStaleFVars `apply g e
    unless ← occursCheck g e do
      throwTacticEx `apply g
        m!"occurs check failed: expression{indentExpr e}\ncontains the goal `{mkMVar g}`"
    Sym.mkBackwardRuleFromExpr e
  applyBackwardRule rule

/--
Asserts and introduces a hypothesis `name : type := val` in the main goal (evaluating `val` in
the main goal's local context via `ExprArg`, re-sharing `type` first, and optionally
internalizing into the `grind` state), returning the new hypothesis handle. When `name` is
`.anonymous` or `` `_ ``, a fresh inaccessible name is chosen. If `type?` is `some t`, checks
`isDefEq (← inferType val) t`.
-/
def note [ExprArg GrindTacticM α] (val : α) (name : Name := .anonymous)
    (type? : Option Expr := none) (internalize : Bool := false) : GrindTacticM Expr :=
  commitGrindIfNoEx do
    let goal ← getMainGoal
    let g := goal.mvarId
    let (mvarId, introName) ← g.withContext do
      let val ← instantiateMVars (← ExprArg.run val)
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
          unless Sym.isSameExpr valType t do
            unless ← withAssignableSyntheticOpaque <| isDefEq valType t do
              Term.throwTypeMismatchError none t valType val
          pure t
        | none => pure valType
      let type ← liftSymM <| Sym.preprocessExpr type
      let introName ← if name.isAnonymous || name == `_ then mkFreshUserName `h else pure name
      let mvarId ← g.assert introName type val
      return (mvarId, introName)
    replaceMainGoal [{ goal with mvarId }]
    intro introName (internalize := internalize)

/--
Asserts and introduces a hypothesis via `note` and runs `k` in the resulting main goal's local
context with the new hypothesis handle.
-/
def withNote [ExprArg GrindTacticM β] (val : β) (k : Expr → GrindTacticM α)
    (name : Name := .anonymous) (type? : Option Expr := none)
    (internalize : Bool := false) : GrindTacticM α := do
  let h ← note val name type? internalize
  withMainContext (k h)

/--
Proves `type` (evaluated in the main goal's local context via `ExprArg`) on a fresh auxiliary
goal that shares the main goal's `grind` state via `onGoal`, throwing if any subgoal remains
unsolved, and returns the instantiated proof term.
-/
def proveBy [ExprArg GrindTacticM α] (type : α) (tac : GrindTacticM Unit) :
    GrindTacticM Expr := commitGrindIfNoEx do
  let goal ← getMainGoal
  let g := goal.mvarId
  let mvar ← g.withContext do
    let type ← instantiateMVars (← ExprArg.run type)
    ensureNoStaleFVars `proveBy g type
    let type ← liftSymM <| Sym.preprocessExpr type
    mkFreshExprSyntheticOpaqueMVar type
  let auxGoal : Meta.Grind.Goal := { goal with mvarId := mvar.mvarId! }
  let ((), remaining) ← onGoal auxGoal tac
  unless remaining.isEmpty do
    throwTacticEx `proveBy mvar.mvarId!
      m!"auxiliary goal has unsolved subgoals\n{goalsToMessageData (remaining.map (·.mvarId))}"
  unless ← mvar.mvarId!.isAssigned do
    throwTacticEx `proveBy mvar.mvarId! "auxiliary goal was not assigned"
  instantiateMVars mvar

private def changeCore (t : Expr) (check : Bool) : GrindTacticM Unit :=
  liftMetaTactic fun mvarId => do
    ensureNoStaleFVars `change mvarId t
    return [← mvarId.change t (checkDefEq := check)]

/--
Replaces the main goal's target with `t` (evaluated in the main goal's local context via
`ExprArg` and re-shared to preserve `Sym` invariants). If `check` is `true`, verifies `isDefEq`
against the current target.
-/
def change [ExprArg GrindTacticM α] (t : α) (check : Bool := true) : GrindTacticM Unit :=
  commitGrindIfNoEx do
    let t ← withMainContext do instantiateMVars (← ExprArg.run t)
    changeCore t check

private def replaceTargetEqCore (t pf : Expr) : GrindTacticM Unit :=
  liftMetaTactic fun mvarId => do
    ensureNoStaleFVars `replaceTargetEq mvarId t
    ensureNoStaleFVars `replaceTargetEq mvarId pf
    let target ← mvarId.getType
    let eq ← mkEq target t
    let pfType ← inferType pf
    unless Sym.isSameExpr pfType eq do
      unless ← withAssignableSyntheticOpaque <| isDefEq pfType eq do
        Term.throwTypeMismatchError none eq pfType pf
    return [← mvarId.replaceTargetEq t pf]

/--
Replaces the main goal's target with `t` using equality proof `pf : target = t` (both evaluated
in the main goal's local context via `ExprArg`), re-sharing `t` to preserve `Sym` invariants.
-/
def replaceTargetEq [ExprArg GrindTacticM α] [ExprArg GrindTacticM β]
    (t : α) (pf : β) : GrindTacticM Unit :=
  commitGrindIfNoEx do
    let (t, pf) ← withMainContext do
      return (← instantiateMVars (← ExprArg.run t), ← instantiateMVars (← ExprArg.run pf))
    replaceTargetEqCore t pf

/--
Replaces the main goal's target with `False` via `False.elim`, re-sharing `False` to preserve
`Sym` invariants.
-/
def exfalso : GrindTacticM Unit :=
  liftMetaTactic fun mvarId => return [← mvarId.exfalso]

/--
Closes the main goal from a proof `pf` of `False` (evaluated in the main goal's local context
via `ExprArg`) using `False.elim`. Rejects unassigned metavariables in `pf` unless `allowMVars`
is `true`.
-/
def exfalsoWith [ExprArg GrindTacticM α] (pf : α)
    (allowMVars : Bool := false) : GrindTacticM Unit := commitGrindIfNoEx do
  let goal ← getMainGoal
  let g := goal.mvarId
  g.withContext do
    g.checkNotAssigned `exfalsoWith
    let pf ← instantiateMVars (← ExprArg.run pf)
    ensureNoStaleFVars `exfalsoWith g pf
    let pfType ← inferType pf
    unless Sym.isSameExpr pfType (mkConst ``False) do
      unless ← withAssignableSyntheticOpaque <| isDefEq pfType (mkConst ``False) do
        Term.throwTypeMismatchError none (mkConst ``False) pfType pf
    let pf ← instantiateMVars pf
    unless allowMVars do
      if pf.hasExprMVar then
        throwTacticEx `exfalsoWith g
          m!"resulting expression contains metavariables{indentExpr pf}"
    g.checkNotAssigned `exfalsoWith
    let target ← g.getType
    let val ← mkFalseElim target pf
    checkedAssignMain `exfalsoWith g val
    replaceMainGoal []

/--
Closes the main goal from two contradictory hypotheses `h : p` and `hn : ¬p` (or `p → False`)
where `p : Prop`.
-/
def absurd (h hn : Expr) : GrindTacticM Unit := commitGrindIfNoEx do
  let fvH ← ensureMainHypFVarId `absurd h
  let fvHn ← ensureMainHypFVarId `absurd hn
  let goal ← getMainGoal
  let g := goal.mvarId
  g.withContext do
    g.checkNotAssigned `absurd
    let hType ← instantiateMVars (← fvH.getType)
    unless ← Meta.isProp hType do
      throwTacticEx `absurd g m!"proposition expected for hypothesis type{indentExpr hType}"
    let hnType ← instantiateMVars (← fvHn.getType)
    let expected := mkNot hType
    unless Sym.isSameExpr hnType expected do
      unless ← withAssignableSyntheticOpaque <| isDefEq hnType expected do
        Term.throwTypeMismatchError none expected hnType (mkFVar fvHn)
    g.checkNotAssigned `absurd
    let target ← g.getType
    let val ← mkAbsurd target (mkFVar fvH) (mkFVar fvHn)
    checkedAssignMain `absurd g val
    replaceMainGoal []

end Lean.Elab.Tactic.Grind.MainGoal
