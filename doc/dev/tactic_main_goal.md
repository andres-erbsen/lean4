# Goal-Implicit Tactic Programming (`Tactic.MainGoal` & `Grind.MainGoal`)

`Lean.Elab.Tactic.MainGoal` and `Lean.Elab.Tactic.Grind.MainGoal` provide an `MVarId`-free,
goal-implicit tactic programming layer for `TacticM` and `GrindTacticM` (`sym =>`). They bridge
Lean's low-level `MVarId` / `FVarId` metaprogramming API and `` `(expr| ...) `` pattern matching
(see [expr_quot.md](expr_quot.md) and [expr_quot_adr.md](expr_quot_adr.md)), letting tactic authors
write concise multi-step automation without manual goal-list plumbing, context switching, or
boilerplate backtracking wrappers.

## 1. Motivation: Why an `MVarId`-Free Layer?

Lean's `MVarId` API in `Lean.Meta` (`MVarId.intro`, `MVarId.apply`, `MVarId.cases`,
`MVarId.replace`, etc.) is designed for pure `MetaM` library functions: every operation takes an
explicit `mvarId : MVarId` and returns new `MVarId`s and `FVarId`s. That explicitness is ideal for
reusable `MetaM` building blocks, where hidden mutable goal-list state would hinder composition.

In multi-step tactic implementations (`TacticM` and `GrindTacticM`), however, there is almost always
a single implicit "main goal" at the head of the goal stack—just as in Rocq's `Ltac` or OCaml's
`Proofview.Goal` / `Tacticals` / `EConstr` API in Rocq plugins. Using raw `MVarId`s directly in
tactic scripts and custom `@[grind_tactic]` elaborators caused five recurring pain points across real
tactic ports:

1. **Manual `getMainGoal` / `replaceMainGoal` plumbing**: almost every step repeated
   `let g ← getMainGoal`, `let g' ← g.op ...`, `replaceMainGoal [g']`, or `liftMetaTactic`.
2. **Copy-pasted tacticals with subtle rollback bugs**: tactic files repeatedly reinvented
   `tryCommit`, `allGoals`, `repeatAll`, and `applyc`—often omitting `withoutRecover`,
   `withoutErrToSorry`, `restoreInfo := true` (leaking hover `InfoTree`s from failed branches), or
   `Core.checkSystem` cancellation checks.
3. **`.fvarId!` / `.withContext` ceremony**: `` `(expr| ...) `` pattern matches bind hypothesis
   handles as `Expr` (`.fvar fvarId`), forcing callers back into `.fvarId!`, `mkFVar`, and repeated
   `(← getMainGoal).withContext` wrappers.
4. **Stale `LocalContext` footguns after `intro` / `note`**: in `TacticM` and `GrindTacticM`,
   `LocalContext` lives in the `Meta.Context` reader rather than mutable state, so eager arguments
   like ``exact (← `(expr| ... $h))`` or `mkAppM` right after `let h ← intro` evaluate in the
   caller's pre-`intro` context and fail with `"unknown free variable"`.
5. **Subtle `Sym` / `Grind.Goal` invariant traps in `sym =>` mode**: calling `MVarId.clear`,
   `MVarId.revert`, or `MVarId.replace` inside `GrindTacticM` breaks `Sym.MaxFVar` and
   `Grind.Goal.nextDeclIdx` positional invariants, while building subgoals or rewriting targets
   without `Sym.preprocessExpr` breaks maximal term sharing.

### Before / After: `TacticM`

Before (manual `MVarId` threading, `withMainContext`, `mvar.mvarId!`, and `MVarId.cases`):

```lean
open Lean Meta Elab Tactic

elab "split_sum_or_prove" : tactic => do
  let g ← getMainGoal
  let found? ← g.firstHyp? fun h ty => do
    match ty with
    | `(Sum _ _) =>
      let subgoals ← g.cases h.fvarId!
      let mut remaining : Array MVarId := #[]
      for sg in subgoals do
        unless ← sg.mvarId.isAssigned do
          let ok ← sg.mvarId.withContext do
            tryCommit <| ...
          if !ok then
            remaining := remaining.push sg.mvarId
      replaceMainGoal remaining.toList
      return true
    | `(False) =>
      g.withContext do
        let aux ← mkFreshExprSyntheticOpaqueMVar (mkConst ``False)
        aux.mvarId!.assign h
        g.assign (← mkFalseElim (← g.getType) aux)
        replaceMainGoal []
        return true
    | _ => failure
  unless found?.isSome do throwError "no Sum or False hypothesis"
```

After (`open Lean Meta Elab Tactic MainGoal` using `firstHyp`, `casesWith`, `proveBy`,
`exfalsoWith`, and `try_`):

```lean
open Lean Meta Elab Tactic MainGoal

elab "split_sum_or_prove" : tactic =>
  firstHyp fun h ty => do
    match ty with
    | `(Sum _ _) =>
      casesWith h fun branch =>
        try_ (exact branch.fields[0]!)
    | `(False) =>
      let pf ← proveBy `(expr| False) (exact h)
      exfalsoWith pf
    | _ => failure
```

### Before / After: `GrindTacticM` (`sym =>`)

Before (manual goal-list slicing, `evalGrindTactic`, `headBeta`, and manual `mkFreshExprSyntheticOpaqueMVar`):

```lean
open Lean Meta Elab Tactic.Grind

partial def stepManual (evalM postM : Sym.Simp.Methods) : GrindTacticM Unit := do
  let goal :: rest ← getUnsolvedGoals | return
  setGoals [goal]
  let ty := (← instantiateMVars (← goal.mvarId.getType)).headBeta
  match (modulo := sym) ty with
  | `(Exec .skip _ _) => evalGrindTactic (← `(grind| apply Exec.skip))
  | `(Exec (.add _) _ _) =>
    evalGrindTactic (← `(grind| apply Exec.add))
    -- Manually simplify subgoal 0, close with refl?, and skip solved `?m` subgoals...
  | `(Exec ?p ?n ?post) =>
    goal.mvarId.withContext do
      let (p', pf) := ...
      let p' ← liftSymM (Sym.share p')
      let g ← mkFreshExprSyntheticOpaqueMVar (← `(expr/sym| Exec $p' $n $post))
      goal.mvarId.assign (mkAppN (mkConst ``Exec.congr_prog) #[p, p', n, post, pf, g])
      replaceMainGoal [{ goal with mvarId := g.mvarId! }]
  | `(∀ _, _) => evalGrindTactic (← `(grind| intro))
  | _ => ...
  let subgoals ← getUnsolvedGoals
  setGoals (subgoals ++ rest)
  stepManual evalM postM
```

After (`open Lean Meta Elab Tactic.Grind MainGoal` using `whileGoals`, `headBetaMainGoal`,
`andThenSubgoals`, `applyDecl`, `intro`, `refine`, and `finish`):

```lean
open Lean Meta Elab Tactic.Grind MainGoal

def stepExecSym (evalM postM : Sym.Simp.Methods)
    (unfoldProg : Expr → GrindTacticM (Expr × Expr)) : GrindTacticM Unit := do
  let side : GrindTacticM Unit := do
    if ← simpMainGoal evalM (cacheKey? := `execEval) then return
    if ← refl? then return
    if ← assumption? then return
    throwError "cannot discharge side condition"
  whileGoals do
    headBetaMainGoal
    match (modulo := sym) ← getMainTarget with
    | `(Exec .skip _ _)    => applyDecl ``Exec.skip
    | `(Exec (.add _) _ _) => andThenSubgoals (applyDecl ``Exec.add) side
    | `(Exec ?p ?n ?post)  =>
      let (p', pf) ← unfoldProg p
      refine `(expr/sym| @Exec.congr_prog $p $p' $n $post $pf ?_)
    | `(∀ _, _)            => discard intro
    | _ =>
      unless ← simpMainGoal postM (cacheKey? := `execPost) do
        finish
```

## 2. Architecture & Opt-In Namespaces

### Hybrid Split: `MonadGoals` + Mirrored Concrete Primitives

The API uses a two-layer hybrid architecture:

1. **Shared generic control flow and hypothesis iteration (`MonadGoals`)**:
   [Goals.lean](../../src/Lean/Elab/Tactic/Goals.lean) defines a minimal capability class
   `MonadGoals (m : Type → Type) (γ : outParam Type)` (`mvarId`, `getUnsolvedGoals`, `setGoals`,
   `tryAtomic`, plus an optional defaulted `goalStateEq` hook for `progress`) with instances for
   `TacticM` (`γ := MVarId`) and `GrindTacticM` (`γ := Meta.Grind.Goal`, in
   [Basic.lean](../../src/Lean/Elab/Tactic/Grind/Basic.lean)). All goal-list tacticals
   (`tryCommit`, `first`, `solve1`, `progress`, `allGoals`, `anyGoals`, `dispatch`,
   `andThenSubgoals`, `whileGoals`, `repeatAll`, `onGoal`) and hypothesis utilities (`firstHyp`,
   `firstHyp?`, `forHyp`, `getMainHyps`, `hasHyp`, `getHypType`) are `@[specialize]`d once over
   `MonadGoals`, eliminating drift between `TacticM` and `GrindTacticM`.
2. **Mirrored concrete primitives (`Tactic.MainGoal` vs. `Grind.MainGoal`)**:
   Goal-creating, goal-transforming, and goal-closing primitives are concrete definitions in
   `Lean.Elab.Tactic.MainGoal` and `Lean.Elab.Tactic.Grind.MainGoal`. Keeping them monomorphic
   rather than behind a single `MonadMainGoal` typeclass lets `Grind.MainGoal` expose `Sym`-native
   parameters (`internalize : Bool := false`, `BackwardRule`, `dsimpMainGoal`, `tryTrivialClose`)
   without typeclass ambiguity, and lets `Tactic.MainGoal` expose context-rewriting operations
   (`clear`, `revert`, `subst`, `casesWith`) that are unsound in `sym =>`.

### Why Opt-In `MainGoal` Sub-Namespaces?

The new vocabulary lives in opt-in sub-namespaces (`open Lean Meta Elab Tactic MainGoal` and
`open Lean Meta Elab Tactic.Grind MainGoal`) rather than flat in `Lean.Elab.Tactic` /
`Lean.Elab.Tactic.Grind` for four concrete reasons:

- **Avoids Mathlib `allGoals` clashes**: `Mathlib.Tactic.Core` defines `Lean.Elab.Tactic.allGoals`
  with error-recovery/`admit` semantics, whereas `MainGoal.allGoals` fails fast and restores
  outer/sibling goals.
- **Prevents silent `` ``exact `` / `` ``change `` capture under `open Parser.Tactic`**: core
  files inside `namespace Lean.Elab.Tactic` frequently `open Parser.Tactic` and reference `` ``exact ``
  or `` ``change ``; flat `Tactic.exact` / `Tactic.change` definitions would silently shadow the
  parser node names.
- **Eliminates stage0 `@[builtin_tactic]` attribute-key capture hazards**: under stage0 bootstrap
  builds, `Parser.isValidSyntaxNodeKind` previously accepted any `env.contains k` and
  `Elab.syntaxNodeKindOfAttrParam` searched `currNamespace` before `defaultParserNamespace`. Placing
  primitives in `MainGoal`—together with the core resolver fix (`isRegisteredSyntaxNodeKind`,
  `isParserConst`, and parser-typed stage0 fallback in
  [Extension.lean](../../src/Lean/Parser/Extension.lean), registered-first resolution in
  [Util.lean](../../src/Lean/Elab/Util.lean), and qualified builtin attributes in
  [Change.lean](../../src/Lean/Elab/Tactic/Change.lean),
  [ElabTerm.lean](../../src/Lean/Elab/Tactic/ElabTerm.lean),
  [Injection.lean](../../src/Lean/Elab/Tactic/Injection.lean), and
  [BuiltinTactic.lean](../../src/Lean/Elab/Tactic/BuiltinTactic.lean))—prevents non-parser
  definitions from capturing `@[builtin_tactic]` attribute keys.
- **Drops `protected` asymmetry**: inside `MainGoal`, `subst`, `substEq`, `substVars`, and
  `injection` do not need to be `protected` even when `open Lean Meta` is active (`Meta.subst` etc.
  remain unaffected outside `MainGoal` or via `Meta.`).

Four non-colliding combinators (`firstHyp`, `firstHyp?`, `whileGoals`, `andThenSubgoals`) are
additionally re-exported directly in `Lean.Elab.Tactic` and `Lean.Elab.Tactic.Grind` (alongside
`refl?`, `assumption?`, and `simpMainGoal` in `Lean.Elab.Tactic.Grind`) for backwards compatibility.

### Opening Both `MainGoal` Namespaces in One File

When a file writes both `TacticM` and `GrindTacticM` helpers, open both sub-namespaces together:

```lean
open Lean Meta Elab
open Lean.Elab.Tactic MainGoal
open Lean.Elab.Tactic.Grind MainGoal
```

Generic tacticals (`allGoals`, `whileGoals`, `first`, `firstHyp`, …) resolve without qualification
via `MonadGoals`, and concrete primitives (`exact`, `apply`, `intro`, `note`, …) resolve cleanly by
expected monad type (`TacticM` vs. `GrindTacticM`), or with an explicit `Tactic.MainGoal.` /
`Grind.MainGoal.` prefix when the monad is unconstrained.

### Module Map

| File | Namespace / Role |
|---|---|
| [Goals.lean](../../src/Lean/Elab/Tactic/Goals.lean) | `MonadGoals`, `AttemptFailure`, `ExprArg`, `commitTacticIfNoEx`, `findStaleFVar?`, `checkedAssignMain`, and generic tacticals in `Lean.Elab.Tactic.MainGoal` (re-exporting `whileGoals`, `andThenSubgoals` in `Lean.Elab.Tactic`). |
| [FirstHyp.lean](../../src/Lean/Elab/Tactic/FirstHyp.lean) | Generic `firstHyp?`, `firstHyp`, `forHyp`, `getMainHyps`, `hasHyp`, `getHypType` in `MainGoal` (re-exporting `firstHyp?`, `firstHyp` in `Lean.Elab.Tactic`). |
| [MainGoal.lean](../../src/Lean/Elab/Tactic/MainGoal.lean) | Concrete `TacticM` primitives (`HypUpdate`, `CasesBranch`, `exact`, `refine`, `apply`, `intro*`, `withIntro*`, `cases*`, `byCases*`, `subst*`, `injection`, `rw*`, `simpMainGoal`, etc.). |
| [BuiltinTactic.lean](../../src/Lean/Elab/Tactic/BuiltinTactic.lean) | Core built-ins (`assumption`, `contradiction`, `revert`, `clear`, `substVars`, `left`, `right`) delegating to `MainGoal.*`. |
| [Grind/Basic.lean](../../src/Lean/Elab/Tactic/Grind/Basic.lean) | `MonadGoals GrindTacticM Goal`, `commitGrindIfNoEx`, `getMainGoal`, `replaceMainGoal`, `liftSymM`. |
| [Grind/Sym.lean](../../src/Lean/Elab/Tactic/Grind/Sym.lean) | Low-priority `MonadSym`, `ExprArg GrindTacticM (Sym.SymM Expr)`, `@[default_instance] MonadSym Sym.SymM`, `reshareSubgoal`, re-export of `MonadGoals` tacticals into `Grind.MainGoal`, `intro*`, `withIntro*`, `byContra`, `withByContra`, `internalize*`, `refl?`, `assumption?`, `simpMainGoal`, plus `Grind` helpers (`getMainTarget`, `headBetaMainGoal`, `applyDecl`, `applyBackwardRule`, `getOrCreateBackwardRule*`, `simpGoal`). |
| [Grind/MainGoal.lean](../../src/Lean/Elab/Tactic/Grind/MainGoal.lean) | Guarded append-only lifter (`liftMetaTacticAux`, `liftMetaTactic`, `liftMetaFinishingTactic`) and `Grind.MainGoal` primitives (`exact`, `refl`, `assumption`, `refine`, `apply`, `note`, `withNote`, `proveBy`, `change`, `replaceTargetEq`, `exfalso*`, `absurd`). |
| [Grind/Rewrite.lean](../../src/Lean/Elab/Tactic/Grind/Rewrite.lean) | `Grind.MainGoal.rwTarget`, `Grind.MainGoal.tryTrivialClose`. |
| [Grind/DSimp.lean](../../src/Lean/Elab/Tactic/Grind/DSimp.lean) | `Grind.MainGoal.dsimpMainGoal` (and `evalSymDSimp` delegating to `dsimpMainGoalCore`). |
| [Grind/BuiltinTactic.lean](../../src/Lean/Elab/Tactic/Grind/BuiltinTactic.lean) | `Grind.MainGoal.finish`. |
| [tacticGoals.lean](../../tests/elab/tacticGoals.lean) | Generic `MonadGoals` tacticals, rollback, `ExprArg`, re-exports, dual-namespace tests. |
| [tacticMainGoal.lean](../../tests/elab/tacticMainGoal.lean) | Unit tests for all `Tactic.MainGoal` primitives and stale-handle diagnostics. |
| [grindMainGoal.lean](../../tests/elab/grindMainGoal.lean) | Unit tests for `Grind.MainGoal`, guarded lifter enforcement, and maximal sharing. |

## 3. Mental Model: Implicit Main Goal, `LCtx` Refreshing, `ExprArg`, and `withIntro*`

Every primitive in `Tactic.MainGoal` and `Grind.MainGoal` looks up the current main goal at call
time, enters that goal's local context, runs atomically via `commitTacticIfNoEx` /
`commitGrindIfNoEx`, and updates the goal list.

There is one essential Lean monad subtlety to keep in mind:

> [!IMPORTANT]
> `TacticM` and `GrindTacticM` store `LocalContext` in the `Meta.Context` **reader**, not in
> mutable state. A primitive like `intro`, `note`, or `byContra` replaces the main goal `MVarId` in
> state with a new goal whose `MetavarDecl.lctx` contains the new hypothesis, but it **cannot**
> mutate the caller continuation's `ReaderT` `LocalContext`.

Concretely, if you write:

```lean
let h ← intro `h
let ty ← inferType h       -- ERROR: `inferType` still sees the pre-`intro` `LCtx`!
exact (← `(expr| $h))      -- ERROR: `(← ...)` evaluates eagerly in the pre-`intro` `LCtx`!
```

both `inferType h` and the eager `(← `(expr| $h))` run *before* `exact` is called, in the stale
caller context. The `MainGoal` API provides four complementary mechanisms so this stays ergonomic
and fails loudly when misused:

### 1. `ExprArg`: Automatic Context-Aware Evaluation

Expression-taking primitives (`exact`, `apply`, `note`, `change`, `changeHyp`, `replaceTargetEq`,
`replaceHyp`, `rwTarget`, `rwHyp`, `proveBy`, `exfalsoWith`, `byCases`, `byCasesWith`) parameterize
their expression arguments over `ExprArg`:

```lean
class ExprArg (m : Type → Type) (α : Type) where
  run : α → m Expr

-- Instances:
-- 1. `(priority := high)` `ExprArg m Expr` (`pure`)
-- 2. `[MonadLiftT n m] : ExprArg m (n Expr)` (`liftM`)
-- 3. `ExprArg GrindTacticM (Sym.SymM Expr)` (`liftSymM`, in `Grind/Sym.lean`)
```

In addition, `Grind/Sym.lean` marks `instance : Meta.MonadSym Sym.SymM` as `@[default_instance]`,
so `` `(expr/sym| ...) `` defaults to `Sym.SymM Expr` rather than leaving the monad ambiguous.
Because primitives evaluate `ExprArg.run` *inside* `withMainContext`, you can drop the `(← ...)`
and pass `` `(expr| ...) ``, `` `(expr/sym| ...) ``, or `mkAppM ...` directly after `intro` or
`note`:

```lean
let h ← intro `h
exact `(expr| And.intro $h True.intro)          -- `Tactic.MainGoal`: works without `withMainContext`
exact `(expr/sym| And.intro $h True.intro)      -- `Grind.MainGoal`: works without `withMainContext`
```

In `rwTarget` and `rwHyp`, `(← getMCtx).mvarCounter` is recorded **before** `ExprArg.run`, so any
fresh metavariables created while elaborating the rewrite rule (e.g. premise holes) become
subgoals while pre-existing metavariables do not.

### 2. Why `refine (k : m Expr)` Is Thunk-Only

Unlike `exact`, `refine` takes a thunk `k : TacticM Expr` (or `k : GrindTacticM Expr`) rather than
an `[ExprArg m α]` argument. `refine` must bracket hole creation inside `collectFreshMVars` in
`withMainContext`:
- Only unassigned non-`letRecAux` metavariables newly created during `k` become subgoals (tagged
  under the parent goal's tag).
- Pre-existing witness metavariables from the caller remain out of the goal list.
- Any unassigned `.natural` metavariable created by `k` is rejected (`don't know how to synthesize
  placeholder`) unless `allowNatural := true` (which sets `holesAsSyntheticOpaque := true` during
  `k`).

Because an eager `Expr` has already allocated its metavariables before `refine` starts, a thunk is
required for sound hole tracking.

### 3. Scoped CPS Combinators (`withIntro*`, `withNote`, `withByContra`) & `getHypType`

When straight-line `MetaM` code (`inferType`, `isDefEq`, `mkAppM`) or `` `(expr| ...) `` pattern
matching needs to inspect newly introduced hypotheses, use the scoped CPS combinators (which call
`withMainContext` before invoking `k`) or `getHypType`:

- `withIntro (k : Expr → m α) (name : Name := `_) ...`
- `withIntroN (n : Nat) (k : Array Expr → m α) (names : List Name := []) ...`
- `withIntros (k : Array Expr → m α) ...`
- `withNote (val : β) (k : Expr → m α) (name : Name := .anonymous) ...`
- `Grind.MainGoal.withByContra (k : Expr → GrindTacticM α)`

> [!NOTE]
> Notice the argument order: in all `withIntro*` and `withNote` combinators, the callback `k` comes
> **before** the optional `name` / `names` / `type?` / `internalize` arguments, so you can write
> `withIntro fun h => ...` cleanly and still pass `(names := [...])` or `(internalize := true)` by
> keyword when needed.

For reading a hypothesis's type without entering `withMainContext`, `getHypType h` works in any
`MonadGoals` monad and checks that `h` is a live `.fvar` in the main goal.

### 4. Explicit Stale-Handle Diagnostics

Every primitive checks hypothesis handles and expression arguments against the main goal's
`LocalContext` using `ensureMainHypFVarId`, `findStaleFVar?`, and `checkedAssignMain`:

- Passing a cleared or other-goal hypothesis handle throws `"unknown free variable \`h\` (stale
  hypothesis \`...\` is not in the goal's local context)"`.
- Passing an expression containing a stale free variable throws `"expression contains free variable
  \`h\` (\`...\`) which is not in the goal's local context"`.

## 4. Shared Goal-List Tacticals & Hypothesis Iteration (`MonadGoals`)

### Signatures (`Goals.lean` & `FirstHyp.lean`)

```lean
-- In `Lean.Elab.Tactic` (`src/Lean/Elab/Tactic/Goals.lean`):
structure AttemptFailure where
  ex   : Exception
  msg? : Option MessageData

class MonadGoals (m : Type → Type) (γ : outParam Type) where
  mvarId           : γ → MVarId
  getUnsolvedGoals : m (List γ)
  setGoals         : List γ → m Unit
  tryAtomic        : {α : Type} → m α → m (Except AttemptFailure α)
  goalStateEq      : γ → γ → Bool := fun _ _ => true

class ExprArg (m : Type → Type) (α : Type) where
  run : α → m Expr

-- In `Lean.Elab.Tactic.MainGoal` (and re-exported in `Lean.Elab.Tactic.Grind.MainGoal`):
def tryCommit? {m γ α} [Monad m] [MonadGoals m γ] (x : m α) : m (Option α)
def tryCommit  {m γ}   [Monad m] [MonadGoals m γ] (x : m Unit) : m Bool
def try_       {m γ}   [Monad m] [MonadGoals m γ] (x : m Unit) : m Unit

def first {m γ α} [Monad m] [MonadGoals m γ] [MonadError m] (xs : List (m α)) : m α

def solve1 {m γ α} [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m]
    [MonadControlT MetaM m] (x : m α) : m α

def progress {m γ α} [Monad m] [MonadGoals m γ] [MonadError m] [MonadLiftT MetaM m]
    (x : m α) : m α

def allGoals {m γ} [Monad m] [MonadGoals m γ] [MonadFinally m] [MonadControlT MetaM m]
    (x : m Unit) : m Unit

def anyGoals {m γ} [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m]
    (x : m Unit) : m Unit

def dispatch {m γ} [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m]
    [MonadControlT MetaM m] (x : m Unit) (ks : List (m Unit)) : m Unit

def andThenSubgoals {m γ} [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m]
    [MonadControlT MetaM m] (tac first : m Unit) (rest : m Unit := pure ()) : m Unit

def whileGoals {m γ} [Monad m] [MonadGoals m γ] [MonadFinally m] [MonadControlT MetaM m]
    [MonadLiftT MetaM m] (step : m Unit) : m Unit

def repeatAll {m γ} [Monad m] [MonadGoals m γ] [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (x : m Unit) (maxIters : Nat := 100000) : m Unit

def onGoal {m γ α} [Monad m] [MonadGoals m γ] [MonadFinally m] [MonadControlT MetaM m]
    (g : γ) (x : m α) : m (α × List γ)

-- In `Lean.Elab.Tactic.MainGoal` (`FirstHyp.lean`, re-exported in `Grind.MainGoal`):
def firstHyp? {m γ α} [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m]
    [MonadLiftT MetaM m] (f : Expr → Expr → m α) (reverse : Bool := true)
    (except : List Expr := []) : m (Option α)

def firstHyp {m γ α} [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m]
    [MonadLiftT MetaM m] (f : Expr → Expr → m α) (reverse : Bool := true)
    (except : List Expr := []) : m α

def forHyp {m γ} [Monad m] [MonadGoals m γ] [MonadError m] [MonadFinally m]
    [MonadControlT MetaM m] [MonadLiftT MetaM m]
    (f : Expr → Expr → m Unit) (reverse : Bool := true) (except : List Expr := []) : m Unit

def getMainHyps {m γ} [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m]
    [MonadLiftT MetaM m] (reverse : Bool := true) (except : List Expr := []) :
    m (Array (Expr × Expr))

def hasHyp {m γ} [Monad m] [MonadGoals m γ] [MonadError m] [MonadLiftT MetaM m]
    (h : Expr) : m Bool

def getHypType {m γ} [Monad m] [MonadGoals m γ] [MonadError m] [MonadControlT MetaM m]
    [MonadLiftT MetaM m] (h : Expr) : m Expr
```

Re-exported directly in `Lean.Elab.Tactic` and `Lean.Elab.Tactic.Grind`: `firstHyp?`, `firstHyp`,
`whileGoals`, `andThenSubgoals`.

### Rollback, Error Preservation, and Exception Safety

- **`tryAtomic` vs. `tryTactic`**: `MonadGoals.tryAtomic` wraps execution in
  `Term.withoutTacticIncrementality true <| Term.withoutErrToSorry <| withoutRecover`, uses a
  non-backtracking `tryCatch` so `extractInnerError?` can inspect any newly logged error on
  `abortTacticExceptionId` before rollback, and restores saved state with `restoreInfo := true`. By
  contrast, `Tactic.tryTactic` / `Grind.tryTactic` use backtracking `tryCatchRestore` without
  disabling `recover` or `errToSorry` (and in `TacticM` without `restoreInfo := true`).
- **`commitTacticIfNoEx` / `commitGrindIfNoEx`**: all goal-mutating `MainGoal` / `Grind.MainGoal`
  primitives run inside `commitTacticIfNoEx` / `commitGrindIfNoEx`, rolling back `MCtx`, goals, term
  state, and `InfoTree`s (`restoreInfo := true`) on throw while preserving `Core.getMessageLog` when
  `isAbortTacticException ex` holds.
- **`MonadFinally` goal-list restoration**: focusing tacticals (`solve1`, `allGoals`, `dispatch`,
  `andThenSubgoals`, `whileGoals`, `forHyp`, `onGoal`, plus `Tactic.MainGoal.casesWith`) enter the
  focused goal's local context, isolate `[g]` so steps cannot see sibling goals, and restore
  outer/remaining goals if an exception is thrown.

### Semantics of Loops, Focusing, and Hypothesis Iteration

- **`first`**: tries alternatives atomically in order; if all fail, rethrows the last informative
  error (`msg?.isSome`, unwrapping `abortTacticExceptionId` to `throwError msg`), or the last
  exception, or `"first: no alternatives"`.
- **`solve1`**: focuses `[g]`, runs `x`, and throws `"solve1: <k> unsolved goal(s) remain"` if `x`
  leaves subgoals.
- **`progress`**: snapshots goal count, per-goal extra state (`MonadGoals.goalStateEq`, e.g.
  `Grind.Goal.nextDeclIdx` / `inconsistent` so `progress internalize` succeeds), instantiated
  targets, and non-implementation-detail hypotheses (checking types and dependent `let` values;
  ignoring binder user-names / `BinderInfo` via `Expr.eqv` and non-dependent `have` values). Uses
  `MVarId` and pointer-equality fast paths (`O(#goals)` when unchanged and metavariable-free).
  Throws `"progress: failed to make progress"` without rolling back state if unchanged.
- **`allGoals` / `anyGoals`**: `allGoals` fails fast on the first goal where `x` throws (restoring
  remaining goals); `anyGoals` wraps each goal in `tryAtomic`, keeping failed goals unchanged and
  succeeding iff at least one goal succeeded.
- **`dispatch`**: runs `x` focused on `[g]`, verifies exact subgoal count `subgoals.length == ks.length`,
  and runs each `k` on its corresponding subgoal while skipping subgoals already assigned by an
  earlier branch.
- **`andThenSubgoals`**: runs `tac` focused on `[g0]`, runs `first` on subgoal `0`, and runs `rest`
  on each remaining subgoal not already solved/assigned by `first` (for instance, an `?m : Nat`
  witness goal resolved while proving `n + k = ?m`).
- **`whileGoals`**: repeatedly checks `Core.checkSystem "whileGoals"`, focuses `[g]`, runs `step`,
  and prepends resulting `subgoals ++ gs` depth-first until no goals remain. `step` must eventually
  close goals or throw (wrap `step` in `progress` if unsure). In `sym =>`, call `headBetaMainGoal`
  explicitly inside `step` when head-beta reduction is needed.
- **`repeatAll`**: applies `tryCommit (withGoalCtx g x)` across all unsolved goals and recurses
  depth-first on produced subgoals up to `maxIters` (`100000`). `x` must fail once no further
  progress applies (or be wrapped in `progress`).
- **`onGoal`**: runs `x` focused on `[g]` in `g`'s context, returning `(a, subgoals)` while
  restoring the outer goal list unconditionally.
- **`firstHyp?` / `firstHyp` / `forHyp` / `getMainHyps` / `hasHyp` / `getHypType`**: default to
  `reverse := true` (newest first, matching Rocq) and skip `except : List Expr`. `firstHyp` appends
  `(last error: ...)` if any arm logged a non-`failure` error. `forHyp` focuses `[g]` on a snapshot
  of hypotheses, skips cleared handles, and stops immediately if `[g]` closes (never spilling onto
  sibling goals).

### Performance & Hot-Loop Caveat

> [!WARNING]
> `tryCommit`, `tryCommit?`, `try_`, `first`, `anyGoals`, `repeatAll`, and `firstHyp*` call
> `MonadGoals.tryAtomic`, which saves and restores the full `SavedState` on failure—including
> `Meta.State` (`isDefEq`, `whnf`, and typeclass caches).
>
> In tight multi-hundred-step loops (e.g., 500-step symbolic evaluators) where expected-to-fail
> closing checks run on every step, prefer non-restoring `Bool`-returning primitives over `try_`:
> - In `GrindTacticM`: `refl?`, `assumption?`, `tryTrivialClose`, `simpMainGoal`, `dsimpMainGoal`.
> - In `TacticM` hot loops: `MVarId.contradictionCore` or targeted syntactic/pattern checks before
>   invoking `tryCommit`.

## 5. `Tactic.MainGoal` Reference & Handle Invalidation Classes

All definitions below live in `Lean.Elab.Tactic.MainGoal` ([MainGoal.lean](../../src/Lean/Elab/Tactic/MainGoal.lean)).
Every goal-mutating primitive runs atomically inside `commitTacticIfNoEx`.

```lean
structure HypUpdate where
  hyp   : Expr
  subst : FVarSubst
  deriving Inhabited

structure CasesBranch where
  ctorName : Name
  fields   : Array Expr
  subst    : FVarSubst
  deriving Inhabited

-- Closing
def exact {α} [ExprArg TacticM α] (e : α) (check : Bool := true)
    (allowMVars : Bool := false) : TacticM Unit
def refl : TacticM Unit
def assumption : TacticM Unit
def contradiction (cfg : Contradiction.Config := {}) : TacticM Unit
def exfalsoWith {α} [ExprArg TacticM α] (pf : α) (allowMVars : Bool := false) : TacticM Unit
def absurd (h hn : Expr) (allowMVars : Bool := false) : TacticM Unit  -- `h : p`, `hn : ¬p` (`p : Prop`)

-- Target-only
def refine (k : TacticM Expr) (allowNatural : Bool := false) : TacticM Unit
def apply {α} [ExprArg TacticM α] (e : α) (cfg : ApplyConfig := {}) : TacticM Unit
def applyDecl (declName : Name) (cfg : ApplyConfig := {}) : TacticM Unit
def constructor (cfg : ApplyConfig := {}) : TacticM Unit
def left : TacticM Unit
def right : TacticM Unit
def exfalso : TacticM Unit
def symm : TacticM Unit
def change {α} [ExprArg TacticM α] (t : α) (check : Bool := true) : TacticM Unit
def replaceTargetEq {α β} [ExprArg TacticM α] [ExprArg TacticM β]
    (newTarget : α) (eqProof : β) : TacticM Unit
def rwTarget {α} [ExprArg TacticM α] (eq : α) (symm : Bool := false)
    (cfg : Rewrite.Config := {}) : TacticM Unit

-- Context-extending & auxiliary
def intro (name : Name := `_) : TacticM Expr
def introN (n : Nat) (names : List Name := []) : TacticM (Array Expr)
def intros : TacticM (Array Expr)
def withIntro (k : Expr → TacticM α) (name : Name := `_) : TacticM α
def withIntroN (n : Nat) (k : Array Expr → TacticM α) (names : List Name := []) : TacticM α
def withIntros (k : Array Expr → TacticM α) : TacticM α
def note {α} [ExprArg TacticM α] (val : α) (name : Name := .anonymous)
    (type? : Option Expr := none) : TacticM Expr
def withNote {α β} [ExprArg TacticM β] (val : β) (k : Expr → TacticM α)
    (name : Name := .anonymous) (type? : Option Expr := none) : TacticM α
def proveBy {α} [ExprArg TacticM α] (type : α) (tac : TacticM Unit) : TacticM Expr
def changeHyp {α} [ExprArg TacticM α] (h : Expr) (t : α) (check : Bool := true) : TacticM Unit

-- Context-rewriting (`TacticM` only)
def clear (h : Expr) : TacticM Unit
def tryClear (h : Expr) : TacticM Bool
def revert (hs : Array Expr) (preserveOrder : Bool := false) : TacticM Nat
def replaceHyp {α} [ExprArg TacticM α] (h : Expr) (proof : α)
    (type? : Option Expr := none) : TacticM HypUpdate
def symmHyp (h : Expr) : TacticM HypUpdate
def rwHyp {α} [ExprArg TacticM α] (h : Expr) (eq : α) (symm : Bool := false)
    (cfg : Rewrite.Config := {}) : TacticM HypUpdate
def cases (h : Expr) : TacticM Unit
def casesWith (h : Expr) (k : CasesBranch → TacticM Unit) : TacticM Unit
def byCases {α} [ExprArg TacticM α] (p : α) (name : Name := `h) : TacticM Unit
def byCasesWith {α} [ExprArg TacticM α] (p : α) (pos neg : Expr → TacticM Unit)
    (name : Name := `h) : TacticM Unit
def subst (h : Expr) : TacticM Unit
def substEq (h : Expr) (symm? : Option Bool := none) : TacticM FVarSubst
def substVars : TacticM Unit
def injection (h : Expr) (names : List Name := []) : TacticM (Option (Array Expr))
def simpMainGoal (ctx : Simp.Context) (simprocs : Simp.SimprocsArray := #[])
    (atHyps : Bool := false) : TacticM Bool
```

> [!NOTE]
> `headBetaMainGoal` is a `sym =>` helper in `Lean.Elab.Tactic.Grind` (see Section 6); in `TacticM`,
> call `change (← getMainTarget).headBeta` (inside `withMainContext`, or
> `change (Expr.headBeta <$> getMainTarget)` via `ExprArg`) when explicit head-beta reduction is
> needed.

### Handle Invalidation Classes

| Class | Primitives in `Tactic.MainGoal` | Effect on Caller Hypothesis Handles |
|---|---|---|
| **Closing** | `exact`, `refl`, `assumption`, `contradiction`, `exfalsoWith`, `absurd` | Main goal is closed. |
| **Target-only** | `apply`, `applyDecl`, `refine`, `change`, `replaceTargetEq`, `rwTarget`, `exfalso`, `symm`, `simpMainGoal (atHyps := false)`, `constructor`, `left`, `right` | All existing handles stay valid in every resulting subgoal. |
| **Context-extending** | `intro`, `introN`, `intros`, `withIntro`, `withIntroN`, `withIntros`, `note`, `withNote`, `proveBy`, `changeHyp` | All existing handles stay valid; new handles are returned. |
| **Context-rewriting** (`TacticM` only) | `clear`, `tryClear`, `revert`, `replaceHyp`, `rwHyp`, `symmHyp`, `cases`, `casesWith`, `byCases`, `byCasesWith`, `subst`, `substEq`, `substVars`, `injection`, `simpMainGoal (atHyps := true)` | Removed or re-telescoped handles are invalidated. `replaceHyp`/`rwHyp`/`symmHyp` return `HypUpdate { hyp, subst }`; `substEq` returns `FVarSubst`; `casesWith` passes `CasesBranch { ctorName, fields, subst }`. After `clear`/`revert`/`subst`/`substVars`/`injection`/`simpMainGoal (atHyps := true)`, re-match via `firstHyp`/`forHyp` or check `hasHyp`. |

## 6. `Grind.MainGoal` (`sym =>`) Reference & the Hole-Free Append-Only Invariant

### Why `sym =>` Forbids Removing or Modifying Hypotheses

Inside `sym =>` mode (`GrindTacticM`), `SymM` and `Grind.Goal` assume that every goal's
`LocalContext` is **hole-free, immutable on existing indices, and monotonically append-only**:

- `Sym.MaxFVar` / `Sym.Pattern.mayAssign` compare local declaration indices positionally assuming no
  holes.
- `Grind.Goal.nextDeclIdx` tracks the next uninternalized index in `lctx.decls`; clearing, reverting,
  or compacting earlier declarations shifts or reuses indices `< nextDeclIdx`, causing subsequent
  `intro`s to skip internalization silently or stale facts to linger in the E-graph.
- `Grind.Goal.processHypotheses` assumes `lctx.decls` contains no `none` holes.
- `Sym` operations rely on maximal term sharing across targets and hypotheses.

For this reason, `Grind.MainGoal` deliberately omits `clear`, `tryClear`, `revert`, `subst`,
`substEq`, `substVars`, `MVarId.cases`, `injection`, `replaceHyp`, and `rwHyp`.

### The Guarded Lifter (`liftMetaTacticAux`, `liftMetaTactic`, `liftMetaFinishingTactic`)

Every `MetaM`-backed step in `Grind.MainGoal` goes through `liftMetaTacticAux` (or `liftMetaTactic`
/ `liftMetaFinishingTactic`) inside `commitGrindIfNoEx`:

1. **`checkHoleFreeExtension` (unconditional)**: not gated on `sym.debug`, it rejects and rolls back
   any `MetaM` step if `lctx.decls` shrank, introduced a `none` hole, or modified any pre-existing
   declaration's `fvarId`, `isLet`, `type`, or `value?` (via `Sym.isSameExpr`).
2. **`reshareSubgoalWithLCtx` / `reshareSubgoal`**: re-shares the target and any newly appended
   local declarations (`[oldSize : newSize)`) via `Sym.preprocessExpr`—avoiding `O(|LCtx|)`
   re-traversal of existing hypotheses—uses `mvarId.setType` when structurally equal to avoid
   clobbering shared targets, and marks **only `Prop`** subgoals `.syntheticOpaque` while keeping
   `.natural` data witness metavariables assignable.

### Key `Grind.MainGoal` Semantics

- **`rwTarget` (`allowMVars` & `cfg`)**: unfolds reducible constants in `eq`'s statement so
  `kabstract` matches `sym`-normalized targets, re-shares `eNew` and premise side goals, and accepts
  `(allowMVars := true)` plus `(cfg : Rewrite.Config := {})` (used e.g. for spec-lemma rewrites
  that leave schematic metavariables in the rewritten target).
- **`dsimpMainGoal` / `simpMainGoal` / `simpGoal` and `cacheKey?`**: `dsimpMainGoalCore` builds
  replacement metavariables using `mkFreshExprMVarAt decl.lctx decl.localInstances` (preserving the
  goal's hypotheses, never the ambient `LCtx`). When `cacheKey? := some k` is passed, `simpMainGoal`
  / `simpGoal` / `dsimpMainGoal` thread `State.cache.simpState` (respectively `State.cache.dsimpState`).
  Because this key space is shared with `sym => simp` / `sym => dsimp`, `k` **must not** be
  `.anonymous`, **must not** collide with any registered `Sym.simp` / `Sym.dsimp` variant name, and
  **must uniquely identify** its `(methods, config)` pair.
- **`Grind.MainGoal.assumption` / `assumption?`**: delegates to `Goal.assumption` (`MVarId.assumptionCore`),
  searching newest-to-oldest using `isDefEq` (unlike structural `(expr/sym| ...)` pattern matching).
- **`Grind.MainGoal.absurd`**: unlike `Tactic.MainGoal.absurd`, requires both `h` and `hn` to be
  free variables in the main goal's local context (`ensureMainHypFVarId`).

### Signatures (`Grind/*.lean`)

```lean
-- In `Lean.Elab.Tactic.Grind` (`Basic.lean`, `Sym.lean`):
def getMainGoal : GrindTacticM Meta.Grind.Goal
def replaceMainGoal (goals : List Meta.Grind.Goal) : GrindTacticM Unit
def commitGrindIfNoEx {α : Type} (x : GrindTacticM α) : GrindTacticM α
def getMainTarget : GrindTacticM Expr
def headBetaMainGoal : GrindTacticM Unit
def getOrCreateBackwardRule (declName : Name) : GrindTacticM Sym.BackwardRule
def getOrCreateBackwardRuleFromTerm (term : Syntax) : GrindTacticM Sym.BackwardRule
def applyBackwardRule (rule : Sym.BackwardRule) : GrindTacticM Unit
def applyDecl (declName : Name) : GrindTacticM Unit
def simpGoal (goal : Meta.Grind.Goal) (methods : Sym.Simp.Methods)
    (config : Sym.Simp.Config := {}) (cacheKey? : Option Name := none) :
    GrindTacticM (Option Meta.Grind.Goal)

-- In `Lean.Elab.Tactic.Grind.MainGoal` (`Grind/Sym.lean`, `Grind/MainGoal.lean`,
-- `Grind/Rewrite.lean`, `Grind/DSimp.lean`, `Grind/BuiltinTactic.lean`):
def liftMetaTacticAux (tac : MVarId → MetaM (α × List MVarId)) : GrindTacticM α
def liftMetaTactic (tac : MVarId → MetaM (List MVarId)) : GrindTacticM Unit
def liftMetaFinishingTactic (tac : MVarId → MetaM Unit) : GrindTacticM Unit

def exact [ExprArg GrindTacticM α] (e : α) (check : Bool := true)
    (allowMVars : Bool := false) : GrindTacticM Unit
def refl : GrindTacticM Unit
def refl? : GrindTacticM Bool
def assumption : GrindTacticM Unit
def assumption? : GrindTacticM Bool
def tryTrivialClose : GrindTacticM Bool
def refine (k : GrindTacticM Expr) (allowNatural : Bool := false) : GrindTacticM Unit
def apply [ExprArg GrindTacticM α] (e : α) : GrindTacticM Unit
def finish : GrindTacticM Unit

def intro (name : Name := `_) (internalize : Bool := false) : GrindTacticM Expr
def introN (n : Nat) (internalize : Bool := false) : GrindTacticM (Array Expr)
def intros (internalize : Bool := false) : GrindTacticM (Array Expr)
def withIntro (k : Expr → GrindTacticM α) (name : Name := `_)
    (internalize : Bool := false) : GrindTacticM α
def withIntroN (n : Nat) (k : Array Expr → GrindTacticM α) (names : List Name := [])
    (internalize : Bool := false) : GrindTacticM α
def withIntros (k : Array Expr → GrindTacticM α) (internalize : Bool := false) : GrindTacticM α
def internalize (num : Nat := 1) : GrindTacticM Unit
def internalizeAll : GrindTacticM Unit
def byContra : GrindTacticM Expr
def withByContra (k : Expr → GrindTacticM α) : GrindTacticM α
def note [ExprArg GrindTacticM α] (val : α) (name : Name := .anonymous)
    (type? : Option Expr := none) (internalize : Bool := false) : GrindTacticM Expr
def withNote [ExprArg GrindTacticM β] (val : β) (k : Expr → GrindTacticM α)
    (name : Name := .anonymous) (type? : Option Expr := none)
    (internalize : Bool := false) : GrindTacticM α
def proveBy [ExprArg GrindTacticM α] (type : α) (tac : GrindTacticM Unit) : GrindTacticM Expr

def change [ExprArg GrindTacticM α] (t : α) (check : Bool := true) : GrindTacticM Unit
def replaceTargetEq [ExprArg GrindTacticM α] [ExprArg GrindTacticM β]
    (t : α) (pf : β) : GrindTacticM Unit
def rwTarget [ExprArg GrindTacticM α] (eq : α) (symm : Bool := false)
    (allowMVars : Bool := false) (cfg : Rewrite.Config := {}) : GrindTacticM Unit
def exfalso : GrindTacticM Unit
def exfalsoWith [ExprArg GrindTacticM α] (pf : α) (allowMVars : Bool := false) : GrindTacticM Unit
def absurd (h hn : Expr) : GrindTacticM Unit
def simpMainGoal (methods : Sym.Simp.Methods) (config : Sym.Simp.Config := {})
    (cacheKey? : Option Name := none) : GrindTacticM Bool
def dsimpMainGoal (methods : Sym.DSimp.Methods) (config : Sym.DSimp.Config := {})
    (cacheKey? : Option Name := none) : GrindTacticM Bool
```

## 7. When to Use `MainGoal` vs. `MVarId` / `MetaM`, Migration Recipes, and Impact

### Choosing the Right Layer

- **Use `MainGoal` / `Grind.MainGoal`** when writing `elab ... : tactic`, `@[grind_tactic]`, or
  tactic-level helper functions in `TacticM` / `GrindTacticM` that operate sequentially on the
  focused goal and compose with `firstHyp`, `whileGoals`, `andThenSubgoals`, and `` `(expr| ...) ``.
- **Use `MVarId` in `MetaM`** when writing reusable `MetaM` library functions (which should stay
  independent of `Tactic.State` / `Grind.State`), custom kernel proof-term builders, or tactics
  that explicitly store/reorder multiple `MVarId`s outside `TacticM` goal lists.
- **Interoperate cleanly**:
  - Run `MainGoal` automation on a specific `MVarId` or `Grind.Goal` using `onGoal`.
  - Drop down to an `MVarId` helper from `MainGoal` via `liftMetaTactic*` (which in `Grind.MainGoal`
    enforces the hole-free append-only invariant automatically) or `getMainGoal`.

### Migration Recipes

| Old `MVarId` / `Syntax` Pattern | New `MainGoal` / `Grind.MainGoal` Call |
|---|---|
| `let g ← getMainGoal; g.assign e; replaceMainGoal []` | `exact e` |
| `let g ← getMainGoal; replaceMainGoal (← g.apply e)` | `apply e` (or `applyDecl ``foo`) |
| `evalGrindTactic (← \`(grind\| apply Foo.bar))` | `applyDecl ``Foo.bar` |
| `let (fv, g') ← (← getMainGoal).intro n; replaceMainGoal [g']` | `let h ← intro n` (or `withIntro fun h => ...`) |
| `let (fv, g') ← (← getMainGoal).note n v; replaceMainGoal [g']` | `let h ← note v n` (or `withNote v fun h => ...`) |
| `let m ← mkFreshExprSyntheticOpaqueMVar t; ...` | `let pf ← proveBy t tac` (or `refine \`(expr\| ...)`) |
| `let g ← getMainGoal; replaceMainGoal [← g.replaceTargetDefEq t]` | `change t` |
| `let s ← saveState; try ... catch _ => s.restore (restoreInfo := true)` | `tryCommit ...` / `try_ ...` / `first [...]` |
| `(← getMainGoal).withContext do let r ← g.cases h.fvarId!; ...` | `casesWith h fun branch => ...` |
| `let g ← getMainGoal; let (s1, s2) ← g.byCases p; ...` | `byCasesWith p (fun hp => ...) (fun hn => ...)` |
| `let g ← getMainGoal; g.assign (← mkFalseElim (← g.getType) pf); replaceMainGoal []` | `exfalsoWith pf` |

### Empirical Boilerplate Reduction Across Ports

Porting the in-repo `exprQuot*` showcases/tutorial and two downstream tactic suites (`exprquot-ports`
and `kraken/exprquot-port`) to `MainGoal` and `Grind.MainGoal` yielded the following reductions:

| Codebase | `MVarId` | `getMainGoal` | `replaceMainGoal` | `fvarId!` | `.withContext` / `withMainContext` | Net LOC |
|---|---:|---:|---:|---:|---:|---:|
| **In-repo `tests/elab/exprQuot*.lean`** (all 30 tracked files, incl. +40 LOC tutorial) | 40 → 14 (**-65%**) | 80 → 11 (**-86%**) | 99 → 7 (**-93%**) | 64 → 23 (**-64%**) | 81 → 48 (**-41%**) | 11,771 → 11,608 (**-163**) |
| **In-repo 12 `exprQuotUseCase*.lean` only** | 34 → 5 (**-85%**) | 57 → 2 (**-96%**) | 79 → 0 (**-100%**) | 55 → 14 (**-75%**) | 69 → 37 (**-46%**) | 3,084 → 2,899 (**-185**) |
| **`exprquot-ports/Ports/*.lean`** (14 files) | 45 → 21 (**-53%**) | 50 → 1 (**-98%**) | 82 → 0 (**-100%**) | 60 → 11 (**-82%**) | 120 → 85 (**-29%**) | 8,282 → 7,882 (**-400**) |
| **`kraken/exprquot-port/Kraken/{Tactics,SeparationTactics}.lean`** (vs. `HEAD`) | 1 → 1 | 2 → 0 (**-100%**) | 0 → 0 | 0 → 0 | 3 → 4 | 741 → 636 (**-105**) |
