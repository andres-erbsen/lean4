/-
Copyright (c) 2026 Lean FRO, LLC. All Rights Reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module
prelude
public import Lean.Elab.Tactic.Grind.Sym
import Lean.Meta.Tactic.Rewrite
import Lean.Meta.Tactic.Replace
import Lean.Elab.SyntheticMVars
namespace Lean.Elab.Tactic.Grind
open Meta Lean.Meta.Grind

def rwTargetCore (eq : Expr) (symm : Bool) (mvarCounterSaved : Nat)
    (allowMVars : Bool) (cfg : Rewrite.Config) : GrindTacticM Unit := commitGrindIfNoEx do
  let goal ← getMainGoal
  goal.withContext do
    ensureNoStaleFVars `rwTarget goal.mvarId eq
    unless (← occursCheck goal.mvarId eq) do
      throwError "Occurs check failed: Expression{indentExpr eq}\n\
        contains the goal {Expr.mvar goal.mvarId}"
    /-
    The target is in `sym` normal form (e.g., reducible constants have been unfolded), but the
    given equation is not. We unfold reducible constants in its statement so that `kabstract`
    key-matching can find occurrences of the lhs in the target, and the rhs requires less
    normalization after the rewrite.
    -/
    let heqType ← instantiateMVars (← inferType eq)
    let heqType' ← Sym.unfoldReducible heqType
    let heq ← if isSameExpr heqType heqType' then pure eq else mkExpectedTypeHint eq heqType'
    let r ← goal.mvarId.rewrite (← goal.mvarId.getType) heq symm (config := cfg)
    let mctx ← getMCtx
    let mvarIds := r.mvarIds.filter fun mvarId =>
      (mctx.getDecl mvarId |>.index) >= mvarCounterSaved
    let eNew ← liftSymM <| Sym.preprocessExpr r.eNew
    unless allowMVars do
      if eNew.hasExprMVar then
        throwError "`rw` failed, resulting target contains metavariables{indentExpr eNew}"
    let mvarId ← goal.mvarId.replaceTargetEq eNew r.eqProof
    let mvarIds ← mvarIds.filterM fun mvarId => return !(← mvarId.isAssigned)
    let sideGoals ← mvarIds.mapM fun mvarId => do
      let mvarId ← reshareSubgoal mvarId
      return { goal with mvarId }
    replaceMainGoal ({ goal with mvarId } :: sideGoals)

namespace MainGoal

/--
Rewrites the target of the main goal using `eq` (evaluated in the main goal's local context via
`ExprArg`, in reverse if `symm` is `true`), and re-establishes the `sym` invariants (reducible
constants unfolded, maximal sharing) on the resulting target and any premise side goals. Rejects
unassigned metavariables in the resulting target unless `allowMVars` is `true`.
-/
public def rwTarget [Tactic.ExprArg GrindTacticM α] (eq : α) (symm : Bool := false)
    (allowMVars : Bool := false) (cfg : Rewrite.Config := {}) : GrindTacticM Unit :=
  commitGrindIfNoEx do
    let goal ← getMainGoal
    let mvarCounterSaved := (← getMCtx).mvarCounter
    let heq ← goal.withContext do instantiateMVars (← Tactic.ExprArg.run eq)
    rwTargetCore heq symm mvarCounterSaved allowMVars cfg

end MainGoal

def rwTargetStx (symm : Bool) (term : Syntax) : GrindTacticM Unit := do
  let goal ← getMainGoal
  goal.withContext do
    let mvarCounterSaved := (← getMCtx).mvarCounter
    Term.withSynthesize do
      let heq ← Term.elabTerm term none true
      if heq.hasSyntheticSorry then
        throwAbortTactic
      withRef term <| rwTargetCore heq symm mvarCounterSaved false {}

namespace MainGoal

/--
Closes the main goal if its target is `True` or a reflexive `Eq`/`Iff`/`HEq`.
Since the target is maximally shared, reflexivity is detected using pointer equality.
Returns `true` if the goal was closed.
-/
public def tryTrivialClose : GrindTacticM Bool := do
  let goal ← getMainGoal
  goal.withContext do
    let target ← goal.mvarId.getType
    if target.isTrue then
      goal.mvarId.assign (mkConst ``True.intro)
      replaceMainGoal []
      return true
    let close (proof : Expr) : GrindTacticM Bool := do
      goal.mvarId.assign proof
      replaceMainGoal []
      return true
    match_expr target with
    | Eq α lhs rhs =>
      if isSameExpr lhs rhs then
        return ← close <| mkApp2 (mkConst ``Eq.refl [← getLevel α]) α lhs
    | Iff lhs rhs =>
      if isSameExpr lhs rhs then
        return ← close <| mkApp (mkConst ``Iff.refl) lhs
    | HEq α lhs β rhs =>
      if isSameExpr α β && isSameExpr lhs rhs then
        return ← close <| mkApp2 (mkConst ``HEq.refl [← getLevel α]) α lhs
    | _ => pure ()
    return false

end MainGoal

@[builtin_grind_tactic Parser.Tactic.Grind.symRw] def evalSymRw : GrindTactic := fun stx => do
  ensureSym
  let `(grind| rw%$tk $s:rwRuleSeq) := stx | throwUnsupportedSyntax
  let lbrak := s.raw[0]
  let rules := s.raw[1]
  -- show initial state up to (incl.) `[`
  withTacticInfoContext (mkNullNode #[tk, lbrak]) (pure ())
  for rule in rules.getSepArgs do
    withTacticInfoContext rule do
      withRef rule do
        let symm := !rule[0].isNone
        let term := rule[1]
        rwTargetStx symm term
  discard MainGoal.tryTrivialClose

end Lean.Elab.Tactic.Grind
