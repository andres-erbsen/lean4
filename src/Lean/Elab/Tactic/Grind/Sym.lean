/-
Copyright (c) 2026 Lean FRO, LLC. All Rights Reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module
prelude
public import Lean.Elab.Tactic.Grind.Basic
public import Lean.Elab.Tactic.FirstHyp
public import Lean.Meta.ExprPattern
import Lean.Elab.Tactic.Grind.SimprocDSL
import Lean.Meta.Sym.Grind
import Lean.Meta.Sym.Simp.Variant
import Lean.Meta.Sym.Simp.Rewrite
import Lean.Meta.Sym.Simp.EvalGround
import Lean.Meta.Sym.Simp.Goal
import Lean.Meta.Sym.Simp.Attr
import Lean.Meta.Sym.Simp.ControlFlow
import Lean.Meta.Sym.Simp.Forall
import Lean.Meta.Tactic.Apply
import Lean.Elab.Tactic.Location
import Lean.Elab.SyntheticMVars
namespace Lean.Elab.Tactic.Grind
open Meta

/--
Low-priority `MonadSym` instance for monads lifting `GrindTacticM` (such as `GrindTacticM` itself),
declared here rather than in `Grind.Basic` to preserve `MonadLiftT MetaM GrindTacticM` resolution
via `TermElabM`.
-/
public instance (priority := low) {m : Type → Type v} [MonadLiftT GrindTacticM m] :
    Meta.MonadSym m where
  liftSym x := liftM (liftSymM x)

/-- Lifts a `Sym.SymM Expr` argument directly via `liftSymM` in `GrindTacticM` primitives. -/
public instance : Tactic.ExprArg GrindTacticM (Sym.SymM Expr) where
  run := liftSymM

/--
Default `MonadSym` instance picking `Sym.SymM` when the target monad is undetermined (e.g.,
inside `ExprArg` arguments such as ``exact `(expr/sym| ...)``).
-/
@[default_instance]
public instance : Meta.MonadSym Sym.SymM where
  liftSym := id

/--
Throws a `throwTacticEx` diagnostic if `e` contains any free variable not present in `g`'s
local context.
-/
public def ensureNoStaleFVars (op : Name) (g : MVarId) (e : Expr) : MetaM Unit := do
  if let some fv ← Tactic.findStaleFVar? g e then
    throwTacticEx op g
      m!"expression contains free variable `{mkFVar fv}` (`{fv.name}`) \
        which is not in the goal's local context"

/--
Re-establishes `Sym` maximal sharing on `mvarId`'s target (via `Sym.preprocessExpr`), updating
`mvarId` in place with `setType` when `target'` is structurally equal to the instantiated
target or allocating a replacement metavariable otherwise. Sets metavariable kind to
`.syntheticOpaque` when the target is a proposition, preserving `.natural` for data witness
metavariables.
-/
public def reshareSubgoal (mvarId : MVarId) : GrindTacticM MVarId := do
  let rawTarget ← mvarId.getType
  let instTarget ← instantiateMVars rawTarget
  let target' ← liftSymM <| Sym.preprocessExpr instTarget
  let isPropTarget ← mvarId.withContext (Meta.isProp target')
  let mvarId ←
    if Sym.isSameExpr rawTarget target' then
      pure mvarId
    else if Expr.equal instTarget target' then
      mvarId.setType target'
      pure mvarId
    else
      let mvarDecl ← mvarId.getDecl
      let kind := if isPropTarget then .syntheticOpaque else mvarDecl.kind
      let mvarNew ← mkFreshExprMVarAt mvarDecl.lctx mvarDecl.localInstances
        target' kind mvarDecl.userName
      let newVal ← mvarId.withContext <| mkExpectedTypeHint mvarNew instTarget
      mvarId.assign newVal
      pure mvarNew.mvarId!
  if isPropTarget then
    mvarId.setKind .syntheticOpaque
  return mvarId

namespace MainGoal

export _root_.Lean.Elab.Tactic.MainGoal (
  tryCommit? tryCommit try_ first solve1 progress allGoals anyGoals dispatch
  andThenSubgoals whileGoals repeatAll onGoal
  firstHyp? firstHyp forHyp getMainHyps hasHyp getHypType
)

/--
Introduces one binder from the main goal using `name` (inaccessible binder-derived name when `_`
or `.anonymous`), optionally internalizing pending hypotheses into the `grind` state, and
returns the introduced hypothesis as an `Expr`.
-/
public def intro (name : Name := `_) (internalize : Bool := false) : GrindTacticM Expr := do
  let hygienic := tactic.hygienic.get (← getOptions)
  let goal ← getMainGoal
  let res ← liftSymM do
    if name == `_ || name.isAnonymous then
      Grind.Goal.introN goal 1 hygienic
    else
      Grind.Goal.intros goal #[name] hygienic
  match res with
  | .goal xs goal =>
    let some fvarId := xs[0]? | throwError "`intro` failed"
    let goal ← if internalize then liftGrindM <| Grind.Goal.internalizeAll goal else pure goal
    replaceMainGoal [goal]
    liftSymM <| Sym.share (mkFVar fvarId)
  | .failed => throwError "`intro` failed, no binders to introduce"

/--
Introduces `n` binders from the main goal, optionally internalizing pending hypotheses into the
`grind` state, and returns the introduced hypotheses as `Expr`s.
-/
public def introN (n : Nat) (internalize : Bool := false) : GrindTacticM (Array Expr) := do
  let hygienic := tactic.hygienic.get (← getOptions)
  let goal ← getMainGoal
  match (← liftSymM <| Grind.Goal.introN goal n hygienic) with
  | .goal xs goal =>
    let goal ← if internalize then liftGrindM <| Grind.Goal.internalizeAll goal else pure goal
    replaceMainGoal [goal]
    liftSymM <| xs.mapM fun fvarId => Sym.share (mkFVar fvarId)
  | .failed => throwError "`introN` failed, fewer than {n} binders to introduce"

/--
Introduces all leading binders from the main goal, optionally internalizing pending hypotheses
into the `grind` state, and returns the introduced hypotheses as `Expr`s.
-/
public def intros (internalize : Bool := false) : GrindTacticM (Array Expr) := do
  let hygienic := tactic.hygienic.get (← getOptions)
  let goal ← getMainGoal
  match (← liftSymM <| Grind.Goal.intros goal #[] hygienic) with
  | .goal xs goal =>
    let goal ← if internalize then liftGrindM <| Grind.Goal.internalizeAll goal else pure goal
    replaceMainGoal [goal]
    liftSymM <| xs.mapM fun fvarId => Sym.share (mkFVar fvarId)
  | .failed =>
    if internalize then
      let goal ← liftGrindM <| Grind.Goal.internalizeAll goal
      replaceMainGoal [goal]
    return #[]

def introNWithNames (n : Nat) (names : List Name) (internalize : Bool) :
    GrindTacticM (Array Expr) := commitGrindIfNoEx do
  if n == 0 then
    return #[]
  if names.isEmpty then
    return ← introN n (internalize := internalize)
  let hygienic := tactic.hygienic.get (← getOptions)
  let mut goal ← getMainGoal
  let mut fvars : Array FVarId := #[]
  let mut rem := names
  for _ in [0 : n] do
    let name := rem.headD `_
    rem := rem.tailD []
    let res ← liftSymM do
      if name == `_ || name.isAnonymous then
        Grind.Goal.introN goal 1 hygienic
      else
        Grind.Goal.intros goal #[name] hygienic
    match res with
    | .goal xs goal' =>
      fvars := fvars ++ xs
      goal := goal'
    | .failed =>
      throwError "`introN` failed, fewer than {n} binders to introduce"
  if internalize then
    goal ← liftGrindM <| Grind.Goal.internalizeAll goal
  replaceMainGoal [goal]
  liftSymM <| fvars.mapM fun fvarId => Sym.share (mkFVar fvarId)

/--
Introduces one binder via `intro` and executes `k` in the resulting main goal's local context
with the introduced hypothesis.
-/
public def withIntro (k : Expr → GrindTacticM α) (name : Name := `_)
    (internalize : Bool := false) : GrindTacticM α := do
  let h ← intro name (internalize := internalize)
  withMainContext (k h)

/--
Introduces `n` binders (using optional `names`, with remaining binders named hygienically) and
executes `k` in the resulting main goal's local context with the introduced hypotheses.
-/
public def withIntroN (n : Nat) (k : Array Expr → GrindTacticM α) (names : List Name := [])
    (internalize : Bool := false) : GrindTacticM α := do
  let hs ← introNWithNames n names internalize
  withMainContext (k hs)

/--
Introduces all leading binders via `intros` and executes `k` in the resulting main goal's local
context with the introduced hypotheses.
-/
public def withIntros (k : Array Expr → GrindTacticM α) (internalize : Bool := false) :
    GrindTacticM α := do
  let hs ← intros (internalize := internalize)
  withMainContext (k hs)

end MainGoal

def evalIntroCore (internalize : Bool) (ids : TSyntaxArray `Lean.binderIdent) : GrindTacticM Unit := do
  ensureSym
  if ids.isEmpty then
    discard <| MainGoal.intro (internalize := internalize)
    return
  let hygienic := tactic.hygienic.get (← getOptions)
  let goal ← getMainGoal
  let names ← ids.mapM fun id => match id with
    | `(binderIdent| $name:ident) => pure name.getId
    | `(binderIdent| $_) => mkFreshBinderNameForTactic `h
  let goal ← match (← liftSymM <| Grind.Goal.intros goal names hygienic) with
    | .goal _ goal => pure goal
    | .failed => throwError "`intro` failed"
  let goal ← if internalize then liftGrindM <| Grind.Goal.internalizeAll goal else pure goal
  replaceMainGoal [goal]

@[builtin_grind_tactic Parser.Tactic.Grind.symIntro] def evalSymIntro : GrindTactic := fun stx => do
  -- syntax: "intro" ("(" &"internalize" " := " (&"true" <|> &"false") ")")? binderIdent*
  match stx with
  | `(grind| intro $ids:binderIdent*) => evalIntroCore true ids
  | `(grind| intro (internalize := false) $ids:binderIdent*) => evalIntroCore false ids
  | `(grind| intro (internalize := true) $ids:binderIdent*) => evalIntroCore true ids
  | _ => throwUnsupportedSyntax

def evalIntrosCore (internalize : Bool) : GrindTacticM Unit := do
  ensureSym
  let xs ← MainGoal.intros internalize
  if xs.isEmpty then
    throwError "`intros` failed"

@[builtin_grind_tactic Parser.Tactic.Grind.symIntros] def evalSymIntros : GrindTactic := fun stx => do
  match stx with
  | `(grind| intros) => evalIntrosCore true
  | `(grind| intros (internalize := false)) => evalIntrosCore false
  | `(grind| intros (internalize := true)) => evalIntrosCore true
  | _ => throwUnsupportedSyntax

/-- Returns the instantiated target type of the main goal. -/
public def getMainTarget : GrindTacticM Expr := do
  instantiateMVars (← (← getMainGoal).mvarId.getType)

/-- Head-beta-reduces the target of the main goal if it is a head-beta redex, preserving
maximally shared representation via `Sym.share`. -/
public def headBetaMainGoal : GrindTacticM Unit := do
  let goal ← getMainGoal
  let ty ← instantiateMVars (← goal.mvarId.getType)
  if ty.isHeadBetaTarget then
    let mvarId ← goal.mvarId.replaceTargetDefEq (← liftSymM (Sym.share ty.headBeta))
    replaceMainGoal [{ goal with mvarId }]

/-- Get or create a `BackwardRule` for a declaration, using the name cache. -/
public def getOrCreateBackwardRule (declName : Name) : GrindTacticM Sym.BackwardRule := do
  if let some rule := (← get).cache.backwardRuleName.find? declName then
    return rule
  let rule ← Sym.mkBackwardRuleFromDecl declName
  modify fun s => { s with cache.backwardRuleName := s.cache.backwardRuleName.insert declName rule }
  return rule

/--
Get or create a `BackwardRule` for a term. An identifier that is not shadowed by a local
declaration of the main goal and resolves to a global constant uses the name cache
(`getOrCreateBackwardRule`); any other term is elaborated in the main goal's context and cached by
syntax position.
-/
public def getOrCreateBackwardRuleFromTerm (term : Syntax) : GrindTacticM Sym.BackwardRule :=
  withMainContext do
  if let `($id:ident) := term then
    if ((← getLCtx).findFromUserName? id.getId).isNone then
      if let some declName ← observing? (realizeGlobalConstNoOverloadWithInfo id) then
        return ← getOrCreateBackwardRule declName
  let startPos := term.getPos?.map (·.byteIdx) |>.getD 0
  let endPos := term.getTailPos?.map (·.byteIdx) |>.getD 0
  let pos := (startPos, endPos)
  if let some rule := (← get).cache.backwardRuleSyntax.find? pos then
    return rule
  let e ← Term.elabTerm term none
  Term.synthesizeSyntheticMVars (postpone := .no)
  let rule ← Sym.mkBackwardRuleFromExpr (← instantiateMVars e)
  modify fun s => { s with cache.backwardRuleSyntax := s.cache.backwardRuleSyntax.insert pos rule }
  return rule

/-- Applies a `Sym.BackwardRule` to the main goal, replacing it with the resulting subgoals. -/
public def applyBackwardRule (rule : Sym.BackwardRule) : GrindTacticM Unit := do
  let goal ← getMainGoal
  match (← liftSymM <| Grind.Goal.apply goal rule) with
  | .goals subgoals => replaceMainGoal subgoals
  | .failed => throwError "`apply` failed, rule is not applicable"

/-- Applies a cached `Sym.BackwardRule` built from declaration `declName` to the main goal. -/
public def applyDecl (declName : Name) : GrindTacticM Unit := do
  applyBackwardRule (← getOrCreateBackwardRule declName)

namespace MainGoal

/-- Attempts to close the main goal by reflexivity (`Eq.refl`). Returns `true` on success. -/
public def refl? : GrindTacticM Bool := do
  let goal ← getMainGoal
  let rule ← getOrCreateBackwardRule ``Eq.refl
  let res ← observing? do
    match (← liftSymM <| Grind.Goal.apply goal rule) with
    | .goals [] => replaceMainGoal []
    | _ => failure
  return res.isSome

/--
Attempts to close the main goal using a matching hypothesis in the local context (searching
newest to oldest via `isDefEq`). Returns `true` on success.
-/
public def assumption? : GrindTacticM Bool := do
  let goal ← getMainGoal
  if ← withAssignableSyntheticOpaque goal.assumption then
    replaceMainGoal []
    return true
  return false

end MainGoal

@[builtin_grind_tactic Parser.Tactic.Grind.symApply] def evalSymApply : GrindTactic := fun stx => do
  ensureSym
  let `(grind| apply $term:term) := stx | throwUnsupportedSyntax
  applyBackwardRule (← getOrCreateBackwardRuleFromTerm term)

namespace MainGoal

/--
Internalizes the next `num` pending hypotheses from the main goal's local context into the
`grind` state.
-/
public def internalize (num : Nat := 1) : GrindTacticM Unit := do
  let goal ← getMainGoal
  let goal ← liftGrindM <| Grind.Goal.internalize goal num
  replaceMainGoal [goal]

/--
Internalizes all pending hypotheses from the main goal's local context into the `grind` state.
-/
public def internalizeAll : GrindTacticM Unit := do
  let goal ← getMainGoal
  let goal ← liftGrindM <| Grind.Goal.internalizeAll goal
  replaceMainGoal [goal]

/--
Applies proof by contradiction to the main goal (applying `exfalso` first if the target is not a
proposition), introduces the negated hypothesis via `Sym.introN`, internalizes it into the `grind`
state, and returns the introduced hypothesis as an `Expr`.
-/
public def byContra : GrindTacticM Expr := commitGrindIfNoEx do
  let goal ← getMainGoal
  let mvarId ← goal.mvarId.withContext do
    let target ← goal.mvarId.getType
    if target.isFalse then
      throwError "`by_contra` failed, target is already `False`"
    -- If target is not a proposition, apply exfalso first
    let mvarId ← if (← isProp target) then pure goal.mvarId else goal.mvarId.exfalso
    let some mvarId ← mvarId.byContra?
      | throwError "`by_contra` failed"
    return mvarId
  let mvarId ← reshareSubgoal mvarId
  let hygienic := tactic.hygienic.get (← getOptions)
  match (← liftSymM <| Grind.Goal.introN { goal with mvarId } 1 hygienic) with
  | .goal xs goal =>
    let some fvarId := xs[0]? | throwError "`by_contra` failed"
    -- Internalize the negated hypothesis so the E-graph can detect contradictions
    let goal ← liftGrindM <| Grind.Goal.internalizeAll goal
    replaceMainGoal [goal]
    liftSymM <| Sym.share (mkFVar fvarId)
  | .failed => throwError "`by_contra` failed"

/--
Applies `byContra` to the main goal and executes `k` in the resulting main goal's local context
with the introduced negated hypothesis.
-/
public def withByContra (k : Expr → GrindTacticM α) : GrindTacticM α := do
  let h ← byContra
  withMainContext (k h)

end MainGoal

@[builtin_grind_tactic Parser.Tactic.Grind.symInternalize]
def evalSymInternalize : GrindTactic := fun stx => do
  ensureSym
  let num := if stx[1].isNone then 1 else stx[1][0].toNat
  MainGoal.internalize num

@[builtin_grind_tactic Parser.Tactic.Grind.symInternalizeAll]
def evalSymInternalizeAll : GrindTactic := fun _ => do
  ensureSym
  MainGoal.internalizeAll

@[builtin_grind_tactic Parser.Tactic.Grind.symByContra]
def evalSymByContra : GrindTactic := fun _ => do
  ensureSym
  discard MainGoal.byContra

section
open Sym.Simp

def trivialSimproc : Simproc := fun _ =>
  return .rfl

def elabOptSimproc (stx? : Option Syntax) : GrindTacticM Simproc := do
  let some stx := stx? | return trivialSimproc
  elabSymSimproc stx

def elabOptDischarger (stx? : Option Syntax) : GrindTacticM Discharger := do
  let some stx := stx? | return dischargeNone
  elabSymDischarger stx

def resolveExtraTheorems (ids? :  Option (Array (TSyntax `ident))) : GrindTacticM (Array ExtraTheorem × Array Theorem) := do
  let some ids := ids? | return (#[], #[])
  let mut extras := #[]
  let mut thms := #[]
  let lctx ← getLCtx
  for id in ids do
    if let some decl := lctx.findFromUserName? id.getId then
      extras := extras.push <| .fvar decl.fvarId
      thms := thms.push (← mkTheoremFromExpr decl.toExpr)
    else
      let declName ← realizeGlobalConstNoOverload id
      extras := extras.push <| .const declName
      thms := thms ++ (← mkTheoremsFromDecl declName)
  return (extras, thms)

/-- Appends the extra theorems `extraThms` to `post`, discharging their side conditions with `d`. -/
def addExtraTheorems (post : Simproc) (extraThms : Array Theorem) (d : Discharger := dischargeNone) : GrindTacticM Simproc := do
  if extraThms.isEmpty then return post
  let mut thms : Theorems := {}
  for thm in extraThms do
    thms := thms.insert thm
  return post >> thms.rewrite d

/--
Methods of the default `Sym.simp` variant. The discharger `d` is used for the side conditions
of the `sym_simp` theorems and of the extra theorems `extraThms`.
-/
def mkSimpDefaultMethods (extraThms : Array Theorem) (d : Discharger) : GrindTacticM Sym.Simp.Methods := do
  let thms ← getSymSimpTheorems
  let pre := simpControl >> simpArrowTelescope
  let post ← addExtraTheorems (evalGround >> thms.rewrite d) extraThms d
  return { pre, post }

/--
`grind` configuration of the default `Sym.simp` discharger. Side conditions are proved from the
internalized context and a single round of E-matching with few instances. A failing attempt
redoes the whole search, since the `grind` state is discarded after each attempt, so the search
is kept small.
-/
def defaultDischargerConfig (cfg : Lean.Grind.Config) : Lean.Grind.Config :=
  { cfg with ematch := 1, gen := 1, genLocal := 1, instances := 20 }

/--
Creates the discharger of the default `Sym.simp` variant: `grind` on `goal` with
`defaultDischargerConfig`. See `Grind.Goal.mkSymSimpDischarger`.
-/
def mkDefaultDischarger (goal : Meta.Grind.Goal) : Meta.Grind.GrindM Discharger :=
  withTheReader Meta.Grind.Context (fun ctx => { ctx with config := defaultDischargerConfig ctx.config })
    goal.mkSymSimpDischarger

def elabSimpVariant (variantName : Name) (extraThms : Array Theorem) : GrindTacticM (Sym.Simp.Methods × Sym.Simp.Config) := do
  if variantName.isAnonymous then
    let d ← liftGrindM <| mkDefaultDischarger (← getMainGoal)
    return (← mkSimpDefaultMethods extraThms d, {})
  let some v := getSymSimpVariant? (← getEnv) variantName
    | throwError "unknown Sym.simp variant `{variantName}`"
  let pre ← elabOptSimproc v.pre?
  let post ← addExtraTheorems (← elabOptSimproc v.post?) extraThms (← elabOptDischarger v.discharger?)
  return ({ pre, post}, v.config)

/--
Simplifies `goal`'s target with `methods` and `config`. Returns `none` if `goal` was closed, or
`some goal'` (equal to `goal` if no progress was made).

When `cacheKey?` is `some k`, the `Sym.Simp.State` stored in `State.cache.simpState` under the key
`{ variant := k, extras := #[] }` is reused and the updated state is stored back. This key space is
shared with `sym => simp`, which uses the variant name (or `.anonymous` for the default variant) as
`variant`, so `k` must not be `.anonymous` or the name of a `Sym.simp` variant, and must uniquely
identify the pair `(methods, config)`: reusing `k` with different methods or configuration would
reuse cache entries computed by a different simplifier.
-/
public def simpGoal (goal : Meta.Grind.Goal) (methods : Sym.Simp.Methods)
    (config : Sym.Simp.Config := {}) (cacheKey? : Option Name := none) :
    GrindTacticM (Option Meta.Grind.Goal) := do
  let simpState : Sym.Simp.State ← match cacheKey? with
    | some k =>
      let key : SimpCacheKey := { variant := k, extras := #[] }
      pure <| (← get).cache.simpState[key]?.getD {}
    | none => pure {}
  let (r, simpState) ← liftSymM <| goal.withContext do
    Sym.Simp.SimpM.run (methods := methods) (config := config) (s := simpState) do
      (← Sym.Simp.simp (← goal.mvarId.getType)).toSimpGoalResult goal.mvarId
  if let some k := cacheKey? then
    let key : SimpCacheKey := { variant := k, extras := #[] }
    modify fun s => { s with cache.simpState := s.cache.simpState.insert key simpState }
  match r with
  | .closed => return none
  | .noProgress => return some goal
  | .goal mvarId => return some { goal with mvarId }

namespace MainGoal

/--
Simplifies the main goal's target with `methods` and `config` (optionally threading a persistent
cache under `cacheKey?`), updating the main goal. Returns `true` if the main goal was closed.
-/
public def simpMainGoal (methods : Sym.Simp.Methods) (config : Sym.Simp.Config := {})
    (cacheKey? : Option Name := none) : GrindTacticM Bool := do
  let goal ← getMainGoal
  match ← simpGoal goal methods config cacheKey? with
  | none => replaceMainGoal []; return true
  | some goal' =>
    if goal'.mvarId != goal.mvarId then
      replaceMainGoal [goal']
    return false

end MainGoal

export MainGoal (
  firstHyp? firstHyp whileGoals andThenSubgoals refl? assumption? simpMainGoal
)

@[builtin_grind_tactic Parser.Tactic.Grind.symSimp] def evalSymSimp : GrindTactic := fun stx => withMainContext do
  ensureSym
  let `(grind| simp $[$variantId?]? $[[ $[$extraIds],* ]]?) := stx | throwUnsupportedSyntax
  -- Resolve variant
  let variantName := variantId?.map (·.getId) |>.getD .anonymous
  -- Resolve extra theorems (local hypotheses first, then global constants)
  let (extras, thms) ← resolveExtraTheorems extraIds
  -- Cache lookup/creation
  let cacheKey : SimpCacheKey := { variant := variantName, extras }
  let simpState := (← get).cache.simpState[cacheKey]?.getD {}
  let (methods, config) ← elabSimpVariant variantName thms
  let goal ← getMainGoal
  let (simpResult, simpState) ← liftGrindM <| goal.withContext do
    Sym.Simp.SimpM.run (Sym.Simp.simp (← goal.mvarId.getType)) methods config simpState
  -- Save updated cache
  modify fun s => { s with cache.simpState := s.cache.simpState.insert cacheKey simpState }
  -- Apply result to goal
  match (← liftGrindM <| Sym.Simp.Result.toSimpGoalResult simpResult goal.mvarId) with
  | .closed => replaceMainGoal []
  | .goal mvarId => replaceMainGoal [{ goal with mvarId }]
  | .noProgress => throwError "`Sym.simp` made no progress"

end

end Lean.Elab.Tactic.Grind
