/-
Copyright (c) 2026 Andres Erbsen. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Andres Erbsen
-/
module

prelude
public import Lean.Elab.Tactic.Basic

public section

namespace Lean.Elab.Tactic

private def stripMsgWrappers : MessageData → MessageData
  | .withContext _ m       => stripMsgWrappers m
  | .withNamingContext _ m => stripMsgWrappers m
  | .tagged _ m            => stripMsgWrappers m
  | m                      => m

/--
Extract an informative inner error message from a failed atomic tactic attempt, ignoring bare
`Alternative.failure` throws (`"Failed"` / `"failed"`) and non-abort internal exceptions.
-/
def extractInnerError? (ex : Exception) (msgsBefore : Nat) : CoreM (Option MessageData) := do
  if isAbortTacticException ex then
    let errs := (← Core.getMessageLog).toArray.extract msgsBefore |>.filter (·.severity == .error)
    return errs.back?.map (·.data)
  else if ex matches .internal .. then
    return none
  else
    match stripMsgWrappers ex.toMessageData with
    | .ofFormatWithInfos { fmt := .text s, .. } =>
      if s == "Failed" || s == "failed" then
        return none
      return some ex.toMessageData
    | _ =>
      let s ← ex.toMessageData.toString
      if s == "Failed" || s == "failed" then
        return none
      return some ex.toMessageData

/-- What a failed atomic attempt reports. -/
structure AttemptFailure where
  /-- The exception thrown by the failed attempt. -/
  ex   : Exception
  /-- Last informative error, read from the message log before the state is restored. -/
  msg? : Option MessageData

/-- Goal-list capability of `TacticM` (`γ := MVarId`) and `GrindTacticM` (`γ := Grind.Goal`). -/
class MonadGoals (m : Type → Type) (γ : outParam Type) where
  /-- Underlying metavariable identifier of a goal. -/
  mvarId           : γ → MVarId
  /-- Unsolved goals in order (pruning already-solved goals). -/
  getUnsolvedGoals : m (List γ)
  /-- Replaces the current goal list. -/
  setGoals         : List γ → m Unit
  /--
  Runs `x` with error recovery, `errToSorry`, and tactic incrementality disabled. If `x`
  throws, restores the saved state with `restoreInfo := true` and returns the failure.
  -/
  tryAtomic        : {α : Type} → m α → m (Except AttemptFailure α)
  /--
  Optional equality check on extra per-goal state beyond the underlying `MVarId` (e.g.,
  `Grind.Goal.nextDeclIdx` / `inconsistent`), used by `progress`. Defaults to `true`.
  -/
  goalStateEq      : γ → γ → Bool := fun _ _ => true

instance : MonadGoals TacticM MVarId where
  mvarId g := g
  getUnsolvedGoals := Tactic.getUnsolvedGoals
  setGoals := Tactic.setGoals
  tryAtomic x :=
    Term.withoutTacticIncrementality true <| Term.withoutErrToSorry <| withoutRecover do
      let s ← Tactic.saveState
      -- Use non-backtracking `Tactic.tryCatch` so `MessageLog` still holds any logged error
      -- until `s.restore` below.
      match ← Tactic.tryCatch (Except.ok <$> x) (fun ex => return Except.error ex) with
      | .ok a => return .ok a
      | .error ex =>
        let msgsBefore := s.term.meta.core.messages.unreported.size
        let msg? ← extractInnerError? ex msgsBefore
        s.restore (restoreInfo := true)
        return .error { ex, msg? }

/--
Evaluates an expression argument `a : α` inside `m` (typically inside the main goal's local
context), allowing callers to pass a plain `Expr`, a `MetaM Expr`, a `TacticM Expr`, or a
`SymM Expr` interchangeably.
-/
class ExprArg (m : Type → Type) (α : Type) where
  /-- Evaluate an expression argument in `m`. -/
  run : α → m Expr

instance (priority := high) {m : Type → Type} [Pure m] : ExprArg m Expr where
  run := pure

instance {m : Type → Type} {n : Type → Type} [MonadLiftT n m] : ExprArg m (n Expr) where
  run := liftM

/--
Runs `x` atomically: if `x` throws, rolls back `Tactic.SavedState` with `restoreInfo := true`
(preserving `Core.getMessageLog` when `isAbortTacticException ex`) and rethrows `ex`.
-/
def commitTacticIfNoEx {α : Type} (x : TacticM α) : TacticM α := do
  let s ← Tactic.saveState
  Tactic.tryCatch x fun ex => do
    if isAbortTacticException ex then
      let msgLog ← Core.getMessageLog
      s.restore (restoreInfo := true)
      Core.setMessageLog msgLog
    else
      s.restore (restoreInfo := true)
    throw ex

/--
Returns the first free variable occurring in `e` that is not in `mvarId`'s local context,
or `none` if all free variables in `e` belong to `mvarId`'s local context.
-/
def findStaleFVar? (mvarId : MVarId) (e : Expr) : MetaM (Option FVarId) := do
  let lctx := (← mvarId.getDecl).lctx
  return e.findExt? (fun sub =>
    if !sub.hasFVar then .done
    else if let .fvar fv := sub then
      if lctx.contains fv then .done else .found
    else .visit) |>.map (·.fvarId!)

/--
Assigns `mvarId := val` using `MVarId.checkedAssign`. On failure, inspects `val` to name the
first free variable not in `mvarId`'s local context if one exists, otherwise reports a scope
or occurs-check error.
-/
def checkedAssignMain (tacName : Name) (mvarId : MVarId) (val : Expr) : MetaM Unit := do
  let val ← instantiateMVars val
  unless ← mvarId.checkedAssign val do
    if let some fv ← findStaleFVar? mvarId val then
      Meta.throwTacticEx tacName mvarId
        m!"expression contains free variable `{mkFVar fv}` (`{fv.name}`) \
          which is not in the goal's local context"
    Meta.throwTacticEx tacName mvarId
      m!"attempting to close the goal using{indentExpr val}\n\
        this is often due to an occurs-check or scope failure"

namespace MainGoal

@[inline] private def withGoalCtx {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadControlT MetaM m] (g : γ) (x : m α) : m α :=
  (MonadGoals.mvarId (m := m) g).withContext x

/--
Runs `x` atomically: disables tactic incrementality, `errToSorry`, and error recovery. If `x`
succeeds, all state changes are committed and `some a` is returned. If `x` throws, the saved
state (including metavariable assignments, goal list, message log, term state, and info trees)
is rolled back with `restoreInfo := true` and `none` is returned.
-/
@[specialize]
def tryCommit? {m : Type → Type} {γ : Type} {α : Type} [Monad m] [MonadGoals m γ]
    (x : m α) : m (Option α) := do
  match ← MonadGoals.tryAtomic x with
  | .ok a    => return some a
  | .error _ => return none

/--
Like `tryCommit?`, for `Unit`-returning tactics. Returns `true` if `x` succeeded and committed,
or `false` if `x` failed and rolled back.
-/
@[specialize]
def tryCommit {m : Type → Type} {γ : Type} [Monad m] [MonadGoals m γ]
    (x : m Unit) : m Bool := do
  return (← tryCommit? x).isSome

/--
Runs `x` atomically via `tryCommit`, discarding the result and rolling back cleanly if `x`
throws.
-/
@[specialize]
def try_ {m : Type → Type} {γ : Type} [Monad m] [MonadGoals m γ]
    (x : m Unit) : m Unit :=
  discard <| tryCommit x

/--
Tries each alternative in `xs` atomically in order, returning the result of the first one that
succeeds. If all alternatives fail, rethrows the last informative error (or the last exception
if none was informative, or `"first: no alternatives"` if `xs` is empty).
-/
@[specialize]
def first {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadError m]
    (xs : List (m α)) : m α := do
  let mut lastInfoFail? : Option AttemptFailure := none
  let mut lastEx? : Option Exception := none
  for x in xs do
    match ← MonadGoals.tryAtomic x with
    | .ok a => return a
    | .error fail =>
      lastEx? := some fail.ex
      if fail.msg?.isSome then
        lastInfoFail? := some fail
  match lastInfoFail? with
  | some fail =>
    if isAbortTacticException fail.ex then
      if let some msg := fail.msg? then
        throwError msg
    throw fail.ex
  | none =>
    match lastEx? with
    | some ex => throw ex
    | none    => throwError "first: no alternatives"

/--
Focuses the main goal (entering its local context) and runs `x`, throwing an error unless `x`
leaves no unsolved subgoals from that goal. Restores remaining outer goals if `x` throws; wrap
in `tryCommit` or `try_` if full state rollback is desired.
-/
@[specialize]
def solve1 {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m] [MonadControlT MetaM m]
    (x : m α) : m α := do
  let g :: gs ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  MonadGoals.setGoals [g]
  let (a, ()) ← MonadFinally.tryFinally' (withGoalCtx g x) fun
    | some _ => pure ()
    | none => do
      let remaining ← MonadGoals.getUnsolvedGoals (m := m)
      MonadGoals.setGoals (remaining ++ gs)
  let remaining ← MonadGoals.getUnsolvedGoals (m := m)
  unless remaining.isEmpty do
    MonadGoals.setGoals (remaining ++ gs)
    throwError "solve1: {remaining.length} unsolved goal(s) remain"
  MonadGoals.setGoals gs
  return a

private structure GoalSnapshot where
  mvarId     : MVarId
  declType   : Expr
  lctx       : LocalContext
  hasAnyMVar : Bool
  target     : Expr
  hyps       : Array (Expr × Option Expr)

@[inline] private def exprEqFast (a b : Expr) : Bool :=
  (unsafe ptrEq a b) || a == b

private def optExprEqFast : Option Expr → Option Expr → Bool
  | none,   none   => true
  | some a, some b => exprEqFast a b
  | _,      _      => false

private def snapshotGoal (mvarId : MVarId) : MetaM GoalSnapshot := do
  let decl ← mvarId.getDecl
  let mut hasAnyMVar := decl.type.hasMVar
  let target ← instantiateMVars decl.type
  let mut hyps : Array (Expr × Option Expr) := #[]
  for ldecl in decl.lctx do
    unless ldecl.isImplementationDetail do
      if ldecl.type.hasMVar then hasAnyMVar := true
      let ty ← instantiateMVars ldecl.type
      let val? ← match ldecl.value? (allowNondep := false) with
        | some v =>
          if v.hasMVar then hasAnyMVar := true
          pure (some (← instantiateMVars v))
        | none => pure none
      hyps := hyps.push (ty, val?)
  return { mvarId, declType := decl.type, lctx := decl.lctx, hasAnyMVar, target, hyps }

private def goalUnchanged (snap : GoalSnapshot) (mvAfter : MVarId) : MetaM Bool := do
  let declAfter ← mvAfter.getDecl
  if snap.mvarId == mvAfter && !snap.hasAnyMVar &&
      (unsafe ptrEq snap.declType declAfter.type) && (unsafe ptrEq snap.lctx declAfter.lctx) then
    return true
  let targetAfter ← instantiateMVars declAfter.type
  unless exprEqFast snap.target targetAfter do
    return false
  let mut idx := 0
  for ldecl in declAfter.lctx do
    unless ldecl.isImplementationDetail do
      let some (snapTy, snapVal?) := snap.hyps[idx]? | return false
      let tyAfter ← instantiateMVars ldecl.type
      unless exprEqFast snapTy tyAfter do
        return false
      let valAfter? ← match ldecl.value? (allowNondep := false) with
        | some v => pure (some (← instantiateMVars v))
        | none   => pure none
      unless optExprEqFast snapVal? valAfter? do
        return false
      idx := idx + 1
  return idx == snap.hyps.size

/--
Runs `x` and throws if the unsolved goals afterward equal those before: same count, matching
per-goal extra state (`MonadGoals.goalStateEq`, e.g. `Grind.Goal` internalization state), and
pairwise equal instantiated target and non-implementation-detail hypotheses (types and dependent
`let`-values; non-dependent `have` values and binder user-names / `BinderInfo` via `Expr.eqv`
are ignored). Compares `MVarId`s and pointers first (`O(#goals)` when unchanged and
metavariable-free, `O(goals + hyps)` otherwise). Does not roll back on failure.
-/
@[specialize]
def progress {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadLiftT MetaM m]
    (x : m α) : m α := do
  let gsBefore ← MonadGoals.getUnsolvedGoals (m := m)
  let snapBefore ← liftM (gsBefore.mapM fun g =>
    snapshotGoal (MonadGoals.mvarId (m := m) g) : MetaM (List GoalSnapshot))
  let a ← x
  let gsAfter ← MonadGoals.getUnsolvedGoals (m := m)
  if gsAfter.length == snapBefore.length then
    let unchanged ← liftM (((gsBefore.zip snapBefore).zip gsAfter).allM
      fun ((gBefore, snap), gAfter) => do
        if !MonadGoals.goalStateEq (m := m) gBefore gAfter then
          return false
        goalUnchanged snap (MonadGoals.mvarId (m := m) gAfter) : MetaM Bool)
    if unchanged then
      throwError "progress: failed to make progress"
  return a

/--
Runs `x` focused on each unsolved goal in order (entering that goal's context), collecting
the resulting subgoals. Fails fast on the first error, restoring remaining outer/sibling
goals on exception.
-/
@[specialize]
def allGoals {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadFinally m] [MonadControlT MetaM m]
    (x : m Unit) : m Unit := do
  let gs ← MonadGoals.getUnsolvedGoals (m := m)
  let mut acc : Array γ := #[]
  let mut rest := gs
  while !rest.isEmpty do
    let g :: tail := rest | break
    rest := tail
    MonadGoals.setGoals [g]
    unless (← MonadGoals.getUnsolvedGoals (m := m)).isEmpty do
      let accSnap := acc
      discard <| MonadFinally.tryFinally' (withGoalCtx g x) fun
        | some () => pure ()
        | none => do
          let curr ← MonadGoals.getUnsolvedGoals (m := m)
          MonadGoals.setGoals (accSnap.toList ++ curr ++ tail)
      for g' in (← MonadGoals.getUnsolvedGoals (m := m)) do
        acc := acc.push g'
  MonadGoals.setGoals acc.toList

/--
Runs `x` atomically on each unsolved goal in order (focused in that goal's context). A goal
where `x` fails is rolled back and kept unsolved. Succeeds iff `x` succeeded on at least one
goal.
-/
@[specialize]
def anyGoals {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m]
    (x : m Unit) : m Unit := do
  let gs ← MonadGoals.getUnsolvedGoals (m := m)
  let mut acc : Array γ := #[]
  let mut succeeded := false
  let mut lastMsg? : Option MessageData := none
  for g in gs do
    MonadGoals.setGoals [g]
    unless (← MonadGoals.getUnsolvedGoals (m := m)).isEmpty do
      match ← MonadGoals.tryAtomic (withGoalCtx g x) with
      | .ok () =>
        succeeded := true
        for g' in (← MonadGoals.getUnsolvedGoals (m := m)) do
          acc := acc.push g'
      | .error fail =>
        if let some msg := fail.msg? then
          lastMsg? := some msg
        acc := acc.push g
  unless succeeded do
    MonadGoals.setGoals gs
    match lastMsg? with
    | some msg => throwError "anyGoals: failed on all goals (last error: {msg})"
    | none     => throwError "anyGoals: failed on all goals"
  MonadGoals.setGoals acc.toList

/--
Focuses the main goal (entering its local context) and runs `x`, checks that the number of
resulting unsolved subgoals equals `ks.length`, and runs each `k` in `ks` focused on the
corresponding subgoal (in its context), skipping subgoals already solved by an earlier branch.
Restores remaining outer/sibling goals on exception.
-/
@[specialize]
def dispatch {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m] [MonadControlT MetaM m]
    (x : m Unit) (ks : List (m Unit)) : m Unit := do
  let g :: gs ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  MonadGoals.setGoals [g]
  discard <| MonadFinally.tryFinally' (withGoalCtx g x) fun
    | some () => pure ()
    | none => do
      let curr ← MonadGoals.getUnsolvedGoals (m := m)
      MonadGoals.setGoals (curr ++ gs)
  let subgoals ← MonadGoals.getUnsolvedGoals (m := m)
  unless subgoals.length == ks.length do
    MonadGoals.setGoals (subgoals ++ gs)
    throwError "dispatch: expected {ks.length} subgoal(s), got {subgoals.length}"
  let mut acc : Array γ := #[]
  let mut pairs := subgoals.zip ks
  let mut rest := subgoals
  while !pairs.isEmpty do
    let (sg, k) :: tail := pairs | break
    pairs := tail
    let restTail := rest.tail!
    rest := restTail
    MonadGoals.setGoals [sg]
    unless (← MonadGoals.getUnsolvedGoals (m := m)).isEmpty do
      let accSnap := acc
      discard <| MonadFinally.tryFinally' (withGoalCtx sg k) fun
        | some () => pure ()
        | none => do
          let curr ← MonadGoals.getUnsolvedGoals (m := m)
          MonadGoals.setGoals (accSnap.toList ++ curr ++ restTail ++ gs)
      for g' in (← MonadGoals.getUnsolvedGoals (m := m)) do
        acc := acc.push g'
  MonadGoals.setGoals (acc.toList ++ gs)

/--
Focuses the main goal (entering its local context), runs `tac`, then runs `first` focused on
the first resulting subgoal (in its context) and `rest` focused on each remaining one (in its
context, skipping subgoals already solved by `first` or earlier branches). The resulting
unsolved goals replace the main goal, in order. Restores remaining outer/sibling goals on
exception.
-/
@[specialize]
def andThenSubgoals {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m] [MonadControlT MetaM m]
    (tac first : m Unit) (rest : m Unit := pure ()) : m Unit := do
  let g0 :: outerGs ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  MonadGoals.setGoals [g0]
  discard <| MonadFinally.tryFinally' (withGoalCtx g0 tac) fun
    | some () => pure ()
    | none => do
      let curr ← MonadGoals.getUnsolvedGoals (m := m)
      MonadGoals.setGoals (curr ++ outerGs)
  let g :: gs ← MonadGoals.getUnsolvedGoals (m := m) | do
    MonadGoals.setGoals outerGs
    return
  MonadGoals.setGoals [g]
  discard <| MonadFinally.tryFinally' (withGoalCtx g first) fun
    | some () => pure ()
    | none => do
      let curr ← MonadGoals.getUnsolvedGoals (m := m)
      MonadGoals.setGoals (curr ++ gs ++ outerGs)
  let mut acc := (← MonadGoals.getUnsolvedGoals (m := m)).toArray
  let mut remaining := gs
  while !remaining.isEmpty do
    let sg :: tail := remaining | break
    remaining := tail
    MonadGoals.setGoals [sg]
    unless (← MonadGoals.getUnsolvedGoals (m := m)).isEmpty do
      let accSnap := acc
      discard <| MonadFinally.tryFinally' (withGoalCtx sg rest) fun
        | some () => pure ()
        | none => do
          let curr ← MonadGoals.getUnsolvedGoals (m := m)
          MonadGoals.setGoals (accSnap.toList ++ curr ++ tail ++ outerGs)
      for g' in (← MonadGoals.getUnsolvedGoals (m := m)) do
        acc := acc.push g'
  MonadGoals.setGoals (acc.toList ++ outerGs)

/--
Runs `step` repeatedly until no unsolved goals remain. Each iteration checks for cancellation,
focuses only the head goal (entering its local context) so `step` cannot observe sibling goals,
and prepends any resulting subgoals ahead of the remaining siblings before repeating. Restores
remaining sibling goals on exception.

Note: `step` must eventually close goals or fail; a `step` that succeeds without making
progress will loop until `Core.checkSystem` hits `maxHeartbeats` (wrap `step` in `progress`
if unsure).
-/
@[specialize]
def whileGoals {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadFinally m] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (step : m Unit) : m Unit := do
  while true do
    let g :: gs ← MonadGoals.getUnsolvedGoals (m := m) | break
    liftM (Core.checkSystem "whileGoals" : MetaM Unit)
    MonadGoals.setGoals [g]
    try
      withGoalCtx g step
    finally
      let subgoals ← MonadGoals.getUnsolvedGoals (m := m)
      MonadGoals.setGoals (subgoals ++ gs)

/--
Applies `x` repeatedly across all unsolved goals: for each goal (focused in its context), if
`tryCommit x` succeeds, continues depth-first on the produced subgoals; otherwise keeps the goal.
Checks `Core.checkSystem` and stops after `maxIters` successful steps without throwing.

Note: `x` must fail once no further progress applies (or be wrapped in `progress`), otherwise
an always-succeeding no-op `x` will run `maxIters` steps before stopping.
-/
@[specialize]
def repeatAll {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (x : m Unit) (maxIters : Nat := 100000) : m Unit := do
  let mut pending ← MonadGoals.getUnsolvedGoals (m := m)
  let mut fuel := maxIters
  let mut acc : Array γ := #[]
  while !pending.isEmpty do
    if fuel == 0 then
      acc := acc ++ pending.toArray
      break
    let g :: gs := pending | break
    MonadGoals.setGoals [g]
    if (← MonadGoals.getUnsolvedGoals (m := m)).isEmpty then
      pending := gs
    else
      liftM (Core.checkSystem "repeatAll" : MetaM Unit)
      if ← tryCommit (withGoalCtx g x) then
        let subgoals ← MonadGoals.getUnsolvedGoals (m := m)
        pending := subgoals ++ gs
        fuel := fuel - 1
      else
        acc := acc.push g
        pending := gs
  MonadGoals.setGoals acc.toList

/--
Runs `x` focused on `[g]` inside `g`'s local context, returning `(a, subgoals)` where
`subgoals` are the unsolved goals remaining from `g`. Restores the outer goal list even if `x`
throws.
-/
@[specialize]
def onGoal {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadFinally m] [MonadControlT MetaM m]
    (g : γ) (x : m α) : m (α × List γ) := do
  let outerGs ← MonadGoals.getUnsolvedGoals (m := m)
  try
    MonadGoals.setGoals [g]
    let a ← withGoalCtx g x
    let subgoals ← MonadGoals.getUnsolvedGoals (m := m)
    return (a, subgoals)
  finally
    MonadGoals.setGoals outerGs

end MainGoal

export MainGoal (whileGoals andThenSubgoals)

end Lean.Elab.Tactic
