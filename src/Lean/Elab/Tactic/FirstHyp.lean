/-
Copyright (c) 2026 Andres Erbsen. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Andres Erbsen
-/
module

prelude
public import Lean.Elab.Tactic.Goals
public import Lean.Meta.ExprPatternCore

public section

namespace Lean.Elab.Tactic
namespace MainGoal

private def firstHypCore {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (f : Expr → Expr → m α) (reverse : Bool := true) (except : List Expr := [])
    (collectErr : Bool := false) : m (Option α × Option MessageData) := do
  let g :: outerGs ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  (MonadGoals.mvarId (m := m) g).withContext do
    let hyps ← (Meta.localHypTypes (reverse := reverse) (except := except) :
      MetaM (Array (Expr × Expr)))
    let mut lastErr? : Option MessageData := none
    for (h, ty) in hyps do
      match ← MonadGoals.tryAtomic (MonadGoals.setGoals [g] *> f h ty) with
      | .ok res =>
        let remaining ← MonadGoals.getUnsolvedGoals (m := m)
        MonadGoals.setGoals (remaining ++ outerGs)
        return (some res, none)
      | .error fail =>
        if collectErr then
          if let some msg := fail.msg? then
            lastErr? := some msg
    return (none, lastErr?)

/--
Try `f h ty` on each non-implementation-detail hypothesis `(h, ty)` of the main goal and return
the first succeeding result `some r`.

Hypotheses are tried newest first by default (`reverse := true`, matching Rocq `match goal`);
pass `reverse := false` for oldest first. Free variables listed in `except` are skipped (useful
when nesting `firstHyp` calls with `except := [h1]` to match multiple distinct hypotheses), and
assigned metavariables in `ty` are instantiated before `f` is invoked inside the main goal's
local context (`withMainContext` is handled automatically).

Each arm runs via `MonadGoals.tryAtomic`, disabling tactic incrementality, `errToSorry`, and
error recovery, and rolling back state with `restoreInfo := true` on failure without admitting
`sorry` or leaking errors. Returns `none` if no hypothesis succeeds.
-/
@[specialize]
def firstHyp? {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (f : Expr → Expr → m α) (reverse : Bool := true) (except : List Expr := []) :
    m (Option α) :=
  (·.1) <$> firstHypCore f (reverse := reverse) (except := except) (collectErr := false)

/--
Like `Lean.Elab.Tactic.MainGoal.firstHyp?`, but throws `"firstHyp: no hypothesis matched"`
(appending the last non-`failure` inner error if any attempt threw one) if no hypothesis succeeds.
-/
@[specialize]
def firstHyp {m : Type → Type} {γ : Type} {α : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (f : Expr → Expr → m α) (reverse : Bool := true) (except : List Expr := []) : m α := do
  match ← firstHypCore f (reverse := reverse) (except := except) (collectErr := true) with
  | (some a, _)      => return a
  | (none, some err) => throwError "firstHyp: no hypothesis matched (last error: {err})"
  | (none, none)     => throwError "firstHyp: no hypothesis matched"

/--
Focuses the main goal and iterates over a snapshot of its non-implementation-detail hypotheses
`(h, ty)` (newest first by default, skipping free variables in `except`). Before each call,
skips hypotheses no longer present in the focused goal and stops immediately if the focused
goal was closed (never spilling onto sibling goals). If `f` splits the focused goal into
multiple subgoals, subsequent iterations continue on the new head subgoal. Each call runs in
the then-current focused goal's context with up-to-date instantiated `ty`. Restores outer
goals on exit or throw.
-/
@[specialize]
def forHyp {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m]
    [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (f : Expr → Expr → m Unit) (reverse : Bool := true) (except : List Expr := []) : m Unit := do
  let g :: outerGs ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  let hyps ← (MonadGoals.mvarId (m := m) g).withContext do
    (Meta.localHypTypes (reverse := reverse) (except := except) : MetaM (Array (Expr × Expr)))
  MonadGoals.setGoals [g]
  try
    for (h, _) in hyps do
      let gCurr :: _ ← MonadGoals.getUnsolvedGoals (m := m) | break
      let .fvar fvarId := h.consumeMData | continue
      let mvarId := MonadGoals.mvarId (m := m) gCurr
      let decl ← liftM (mvarId.getDecl : MetaM MetavarDecl)
      let some ldecl := decl.lctx.find? fvarId | continue
      if ldecl.isImplementationDetail then continue
      let ty ← liftM (instantiateMVars ldecl.type : MetaM Expr)
      mvarId.withContext (f h ty)
  finally
    let remaining ← MonadGoals.getUnsolvedGoals (m := m)
    MonadGoals.setGoals (remaining ++ outerGs)

/--
Returns all non-implementation-detail hypotheses `(hyp, type)` of the current main goal,
newest first by default (`reverse := true`), excluding free variables in `except`, with
assigned metavariables instantiated in `type`.
-/
def getMainHyps {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (reverse : Bool := true) (except : List Expr := []) : m (Array (Expr × Expr)) := do
  let g :: _ ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  (MonadGoals.mvarId (m := m) g).withContext do
    (Meta.localHypTypes (reverse := reverse) (except := except) : MetaM (Array (Expr × Expr)))

/--
Returns `true` if `h` is a free variable in the current main goal's local context, or `false`
if `h` is not a free variable or is not present in the main goal's context. Throws
`"No goals to be solved"` if there is no unsolved goal.
-/
def hasHyp {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadLiftT MetaM m]
    (h : Expr) : m Bool := do
  let g :: _ ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  match h.consumeMData with
  | .fvar fvarId =>
    let decl ← liftM ((MonadGoals.mvarId (m := m) g).getDecl : MetaM MetavarDecl)
    return decl.lctx.contains fvarId
  | _ => return false

/--
Returns the instantiated type of hypothesis `h` in the current main goal's local context.
Throws `"No goals to be solved"` if there is no unsolved goal, or a diagnostic error if `h` is
not a free variable or is not present in the main goal's local context.
-/
def getHypType {m : Type → Type} {γ : Type}
    [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (h : Expr) : m Expr := do
  let g :: _ ← MonadGoals.getUnsolvedGoals (m := m) | throwError "No goals to be solved"
  let mvarId := MonadGoals.mvarId (m := m) g
  mvarId.withContext do
    let .fvar fvarId := h.consumeMData
      | liftM (Meta.throwTacticEx `getHypType mvarId
          m!"expected hypothesis (free variable), got{indentExpr h}" : MetaM Expr)
    let lctx ← liftM (getLCtx : MetaM LocalContext)
    let some ldecl := lctx.find? fvarId
      | liftM (Meta.throwTacticEx `getHypType mvarId
          m!"unknown free variable `{mkFVar fvarId}` \
            (stale hypothesis `{fvarId.name}` is not in the goal's local context)" : MetaM Expr)
    liftM (instantiateMVars ldecl.type : MetaM Expr)

end MainGoal

export MainGoal (firstHyp? firstHyp)

end Lean.Elab.Tactic
