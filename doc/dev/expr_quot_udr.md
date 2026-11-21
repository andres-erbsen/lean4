# Design Decisions Made by the User: Quasi-Quoted `Expr` Patterns & Goal-Implicit Tactic API

This document records the design decisions explicitly made, selected, or confirmed by the user across
the four-branch Lean 4 prototype stack below. Each entry states the concrete design question and
alternatives weighed, the user's decision faithfully represented, and where the decision appears in
the committed code. Superseded intermediate ideas are removed from the main sections and briefly
summarized at the end for traceability.

## Committed Branch Map

All branches are stacked on Lean 4 `master` (`80799ea6ae`):

| Branch | Base | Scope |
|---|---|---|
| `expr-quot` (PR #1) | `master` | Core quasi-quoted `Expr` matching and term building (`` `(expr[rel]| ...) `` and bare `` `(p) `` on `Expr`), `ExprPatternCore`/`ExprPattern`, `for case`, `firstHyp`, `subterms`/`subtermsUnderBinders`/`matchDiscriminants`, `/sym` + `DiscrTree` indexing, inline `/structural` fast path, diagnostics, and core docs/tests. |
| `expr-quot-tactic-ergonomics` (PR #2) | `expr-quot` | Focused programmatic tactic combinators (`whileGoals`, `andThenSubgoals`), `GrindTacticM` (`sym =>`) helpers, opt-in `Sym.Simp.simpExistsEq`, Part 2 of `tests/elab/exprQuotTutorial.lean`, and Rocq/separation-logic showcase tests. |
| `expr-quot-stdlib` (PR #3) | `expr-quot-tactic-ergonomics` | `stage0` snapshot update followed by stdlib adoptions in `Omega`, `PartialFixpoint`, `Grind` (`Cutsat`/`CommRing`/`Homomorphism`), `Cbv`, and `Rewrites`. |
| `expr-quot-goal-api` (PR #4) | `expr-quot-tactic-ergonomics` | `MVarId`-free goal-implicit tactic layer (`MonadGoals`, `ExprArg`, opt-in `Lean.Elab.Tactic.MainGoal` and `Lean.Elab.Tactic.Grind.MainGoal`), stage0 parser-constant resolver fix, ported showcases, and [tactic_main_goal.md](tactic_main_goal.md). |

Key committed design docs: [expr_quot.md](expr_quot.md), [tactic_main_goal.md](tactic_main_goal.md),
[expr_quot_adr.md](expr_quot_adr.md), and [index.md](index.md).

---

## 1. Surface Syntax & Pattern Semantics

### 1.1 Explicit `Expr` Quotation Delimiter (`` `(expr[rel]| ...) ``)
- **Question / Trade-off:** How should quasi-quoted `Expr` patterns and term templates be written so
  they stay clearly distinct from Lean's existing `Syntax` quotations (`` `(term| ...) ``,
  `` `(tactic| ...) ``, `` `(...) ``)?
- **User's Decision:** Adopt `` `(expr| ...) `` as the explicit `Expr` quotation syntax, with an
  optional relation suffix `` `(expr[/engine][[items]][ ±flag...]| ...) `` defaulting to syntactic
  matching. Leave Lean's existing `Syntax` quotations unchanged.
- **Committed Code:** `expr-quot` — `src/Lean/Parser/Term.lean` (`Parser.Term.exprQuot`),
  `src/Lean/Elab/ExprQuot.lean`, [expr_quot_adr.md](expr_quot_adr.md) (ADR-001).

### 1.2 Bare `` `(p) `` Pattern Promotion on `Expr` Discriminants
- **Question / Trade-off:** When matching a value whose expected type is `Expr` (for example in
  `match e with` or `match (modulo := rel) e with`), must users always write `` `(expr| p) ``, or
  can bare `` `(p) `` promote automatically to an `Expr` pattern?
- **User's Decision:** Allow bare `` `(p) `` in pattern position whenever the matched discriminant
  has type `Expr` (including under `match (modulo := rel)`), while keeping `Syntax`/`TSyntax`
  matches and explicit `` `(term| ...) `` completely unaffected. Update applicable examples and
  showcases to use bare `` `(p) `` where it improves readability.
- **Committed Code:** `expr-quot` — `src/Lean/Elab/Match.lean`, `src/Lean/Elab/BuiltinDo/Match.lean`,
  `tests/elab/exprQuotBareMatch.lean`; adopted across `tests/elab/exprQuot*.lean` and
  `expr-quot-stdlib`.

### 1.3 Variable Roles: `?x` Binds, `$x` Pins/Splices, `_` Is Wildcard
- **Question / Trade-off:** Lean `Syntax` quotations and the external `Qq` library use `$x` to bind
  pattern variables, whereas Lean terms use `?x` for metavariable holes. Which convention should
  `Expr` quotations adopt?
- **User's Decision:** Follow Lean term conventions:
  - `?x` binds a pattern unknown when matching (and creates a hole when building); it never captures
    variables bound inside the pattern itself.
  - `$x` splices or pins an existing meta-level `Expr` (or an earlier pattern binder) both when
    matching and when building.
  - `_` and unresolved implicit arguments act as unnamed wildcards in patterns.
- **Committed Code:** `expr-quot` — `src/Lean/Elab/ExprQuot.lean`, [expr_quot.md](expr_quot.md).

### 1.4 Higher-Order Miller Patterns (`?P x`) & Explicit Non-Linearity
- **Question / Trade-off:** How should higher-order pattern variables (capturing a body
  parameterized over pattern-bound binders) and repeated pattern variables be written? Alternatives
  considered were: (A) Lean-native `?P x y` for Miller patterns + silent non-linear repeated `?x`;
  (B) `?P x y` for Miller patterns + rejecting repeated `?x`; (C) Rocq-style `@?P x`; and
  (D) Beluga-style `?P[x, y]`.
- **User's Decision:** Choose option (B): `?P x y` (where `x y` are distinct variables bound inside
  the pattern) is a higher-order Miller pattern (`?P := fun x y => ...`), `?f ?a` remains
  first-order application, `@?` is dropped, and repeating `?x` is a compile-time error so
  non-linearity must be written explicitly with a pin (e.g. `?x + $x`).
- **Committed Code:** `expr-quot` — `src/Lean/Elab/ExprQuot.lean` (`elabExprQuotHoleApp`,
  duplicate-binder check), `tests/elab/exprQuotMatch.lean`, `tests/elab/exprQuotDiag.lean`.

### 1.5 Bounded Outer Eta-Reduction in Structural Higher-Order Capture
- **Question / Trade-off:** When matching `` `(expr| fun (x : ?α) => ?P x) `` under `/structural`
  (where the `eta` flag is `false`), should `?P` eta-reduce the outer synthetic binder
  `fun x => f x` to `f`, or always preserve the wrapper lambda `fun x => f x`?
- **User's Decision:** Apply bounded outer eta-reduction
  (`mkLambdaFVars args wrapped (etaReduce := true)`) while keeping full `.eta` reduction gated on
  `ctx.flags.eta`. This keeps non-linear follow-up uses such as `$P 0` working under `-beta` and
  aligns with Lean's `Meta.isDefEq` Miller unifier; code that needs exact binder-name preservation
  matches `.lam`/`.letE` directly.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean` (`structAssign`),
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-009), `tests/elab/exprQuotReifyPhoas.lean`,
  `tests/elab/exprQuotReifyNamed.lean`.

### 1.6 Native `match` / `do` Integration & `for case` Refutable Loops
- **Question / Trade-off:** Should `Expr` matching live in a dedicated `match goal` / `pmatch` DSL,
  or integrate directly into Lean's ordinary `match` and `do` loops? And how should refutable
  iteration over candidate hypotheses/subterms be spelled?
- **User's Decision:**
  - Integrate `` `(expr| ...) `` anywhere inside ordinary Lean patterns (nested inside
    tuples/constructors and across multiple discriminants), compiling pattern fall-through via join
    points without duplicating arm bodies so `return`/`continue`/`break` work normally in `do`
    blocks.
  - Add the cleanest, most concise refutable `for` syntax that integrates straightforwardly into
    `do` notation (`for case pat in xs do ...`, usable with any refutable pattern, not only `Expr`
    quotations).
- **Committed Code:** `expr-quot` — `src/Lean/Elab/Match.lean`, `src/Lean/Elab/BuiltinDo/Match.lean`,
  `src/Lean/Elab/Do.lean`, `src/Lean/Elab/BuiltinDo/For.lean`, [expr_quot_adr.md](expr_quot_adr.md)
  (ADR-001, ADR-002).

### 1.7 No Built-In Multi-Hypothesis Join Sugar
- **Question / Trade-off:** Should core v1 add Rocq-style multi-hypothesis `match goal` join syntax
  (e.g. matching `H : ?P → ?Q` and `H' : ?P` in one clause) or a `firstHypPair` combinator?
- **User's Decision:** Keep multi-hypothesis join sugar and `firstHypPair` out of core v1; express
  multi-hypothesis rules via nested `for case` / `firstHyp` calls using `except := [h]` to enforce
  distinctness.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean` (`localHypTypes`),
  `src/Lean/Elab/Tactic/FirstHyp.lean`, [expr_quot_adr.md](expr_quot_adr.md) (ADR-003).

### 1.8 Shared Relation Header (`match (modulo := rel)`)
- **Question / Trade-off:** Writing the same relation suffix on every arm of a multi-arm `match`
  (e.g. `/reducible` or `/sym`) is repetitive. Should `match` support a shared relation header?
- **User's Decision:** Support `match (modulo := rel) e with` so all quotation arms share `rel`
  (with any explicit `/...` on an individual arm overriding it), paired with bare `` `(p) ``
  promotion so arms remain concise.
- **Committed Code:** `expr-quot` — `src/Lean/Parser/Term.lean`, `src/Lean/Elab/Match.lean`,
  `src/Lean/Elab/BuiltinDo/Match.lean`, `tests/elab/exprQuotMatch.lean`.

### 1.9 Exhaustiveness & `match h : e` Equality Proofs
- **Question / Trade-off:**
  1. Because quotation patterns can always fail at runtime, should a `match` without a catch-all arm
     raise a runtime error (as in `Qq`) or a compile-time non-exhaustiveness error (as in standard
     Lean `match`)?
  2. For `match h : e with`, an `Expr` quotation holds only up to the matching relation (ignoring
     `mdata`, assigned metavariables, unfolding), so `e = pattern` is generally false as a
     meta-level `Expr` equality. Should `h :` be rejected everywhere or allowed when wrapping outer
     constructors?
- **User's Decision:**
  - **Exhaustiveness:** Require a catch-all arm (`_` or a variable) at compile time, matching
    standard Lean `match` (`if let`, `let ... | alt`, and `for case` already have fallbacks).
  - **`match h : e`:** Do whatever is least likely to cause issues or surprising errors for users:
    reject `match h : e` when a top-level quotation pattern sits directly on discriminant `e` (with
    a clear diagnostic pointing to `mkEqRefl` for object-level equality), while allowing
    `match h : xs` when ordinary outer constructors wrap quotation slots (e.g. `some `(p)`,
    `` `(p) :: rest `` for structural recursion or invariant proofs).
- **Committed Code:** `expr-quot` — `src/Lean/Elab/Match.lean` (`checkNoEqProofOnQuotDiscrs`,
  `isTopLevelExprQuotPat`), [expr_quot_adr.md](expr_quot_adr.md) (ADR-002),
  `tests/elab/exprQuotDiag.lean`.

### 1.10 Explicit v1 Syntax Boundaries (Kept Out of Core Syntax)
- **Question / Trade-off:** Should v1 add specialized syntax for variadic runtime application spines
  (`$f ..` / `?g ..`), constructor-head binders, a `+assign` flag that mutates caller metavariables,
  or a carrier-alias flag?
- **User's Decision:** Keep all four out of v1 syntax, reject unsupported `?g ..` / `$g ..` at
  compile time (while keeping constant `f ..` working), and document the idiomatic Lean alternatives
  in [expr_quot.md](expr_quot.md).
- **Committed Code:** `expr-quot` — `src/Lean/Elab/ExprQuot.lean` (`ensureNoEllipsisInHoleArgs`),
  [expr_quot.md](expr_quot.md), [expr_quot_adr.md](expr_quot_adr.md) (ADR-012),
  `tests/elab/exprQuotGrillMeRegressions.lean`.

---

## 2. Matching Engines, Flags, `[items]`, & `/sym`

### 2.1 Truly Syntactic Default (Proof Irrelevance Only) & Opt-In Instance Tolerance
- **Question / Trade-off:** Should the default syntactic matcher compare `[instImplicit]` arguments
  by definitional equality at `instances` transparency (as `Sym` does) to tolerate alternate Mathlib
  instance paths, or compare everything structurally?
- **User's Decision:** The syntactic default must be truly syntactic, except proofs may be ignored
  by proof irrelevance (alongside transparent bookkeeping: `mdata` and assigned metavariables).
  Provide explicit opt-in levels for instance tolerance: `+inst` (compare only `[instImplicit]`
  arguments at `instances` transparency while keeping everything else syntactic) and the
  `/instances` engine (full `isDefEq` at `instances` transparency).
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean`,
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-004).

### 2.2 Unified Relation Grammar: Engines, Signed `[items]`, & Signed `±flags`
- **Question / Trade-off:** How should engines (`structural`, `reducible`, `instances`, `defeq`,
  `sym`), per-constant/local-def unfolding lists, and reduction flags (`beta`, `zeta`, `proj`,
  `eta`, `inst`) compose in the relation header? Should `zetaDelta` be a separate flag from `zeta`,
  and should an `all` transparency mode exist?
- **User's Decision:** Adopt `` `(expr[/engine][[items]][ ±flag...]| p) ``:
  - **Engines:** omitted = `structural`; `reducible`, `instances`, `defeq` (`Meta.isDefEq` at that
    base transparency); `sym` (`Sym` matcher). Drop `all`.
  - **`[items]`:** per-item signed list (`[wrap, -foo, my_simps, $x, -$y]`) of constants, simp sets,
    or local definitions to unfold lazily; reject non-unfoldable constants (theorems, constructors,
    axioms) at compile time.
  - **Flags:** `±inst`, `±beta`, `±zeta`, `±proj`, `±eta` with engine-dependent defaults (all off
    under `/structural`; `beta`/`zeta`/`proj`/`eta` on under `isDefEq` engines matching
    `Meta.Config`). Unify term `let`s and local definitions under `±zeta` (with fine-grained
    `[±$x]` overrides instead of a separate `zetaDelta` flag).
- **Committed Code:** `expr-quot` — `src/Lean/Parser/Term.lean`, `src/Lean/Elab/ExprQuot.lean`
  (`validateUnfoldableConst`), `src/Lean/Meta/ExprPatternCore.lean` (`ExprMatchRel`),
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-004, ADR-011).

### 2.3 Lazy Look-Through Without Automatic Substitution & Minimal `let` Re-Wrapping
- **Question / Trade-off:** In symbolic-execution goals with large shared `let` bindings, eager
  zeta-substitution causes exponential term blowup. How should `+zeta` / `+beta` / `[items]` inspect
  definitions, and what should a pattern variable capture if its matched subterm mentions a
  looked-through bound variable?
- **User's Decision:**
  - Never perform automatic eager substitution during matching: `zeta` and `delta` must *look
    through* definitions lazily rather than inlining them. Pre-normalization (`dsimp`,
    `letTelescope`, introducing `let`s into the goal/`SymM` context) remains an explicit caller step
    outside the match.
  - When a captured subterm mentions a looked-through `let`-bound variable, re-wrap it in the
    smallest closed `let` preserving sharing (e.g. `let x := v; x + 1`), **only** when a direct
    reference to the same local context variable is not already available.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean` (`rewrapLets`,
  `liftInspectedLetsGo`, `localHypDecls`), [expr_quot_adr.md](expr_quot_adr.md) (ADR-004).

### 2.4 Orthogonal `+proj` vs. `[Struct.field]`, No Implicit `$P a` Beta, & Syntactic Binder Type Discipline
- **Question / Trade-off:** Three edge-case semantics under `/structural`:
  1. Should `+proj` also unfold projection function applications `@S.field ... s`, or stay orthogonal
     to `[S.field]`?
  2. How should binder type ascriptions `(?x : T)` and `(?x : ?T)` behave under `/structural` (which
     avoids `inferType` to stay `O(|pattern|)`)?
  3. If `?P` captured a lambda `fun y => ...`, should a later pin application `$P a` beta-reduce
     implicitly under `/structural` without `+beta`?
- **User's Decision:**
  - **Projections:** Keep `+proj` (kernel `.proj` reduction) and `[Struct.field]`
    (projection-function unfolding) orthogonal; document the matrix in [expr_quot.md](expr_quot.md)
    and emit a `trace.Meta.Match.expr` hint when `@S.field` meets `.proj`.
  - **Binder type ascriptions:** Keep `/structural` purely syntactic without `inferType`: reject
    type-only binders like `(?x : ?T)` as a compile-time error under `/structural`, and emit
    `linter.exprQuot.uncheckedType` when an unenforced `(?x : T)` ascription is written under
    `/structural`.
  - **Applied `$P a`:** Keep current strict behavior and document that `+beta` (or `/reducible`) is
    required when the bound variable is not in trailing Miller position.
- **Committed Code:** `expr-quot` — `src/Lean/Elab/ExprQuot.lean`,
  `src/Lean/Meta/ExprPatternCore.lean`, [expr_quot.md](expr_quot.md),
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-011, ADR-012), `tests/elab/exprQuotDiag.lean`.

### 2.5 `/sym` Engine & Shared-Relation Indexing Included in v1 with Exact Equivalence
- **Question / Trade-off:** Should `/sym` (`SymM`/`GrindTacticM` cached pattern matching) and
  multi-arm `DiscrTree`/`Sym` indexing be deferred to v2, or shipped in v1? And when multi-arm
  `/reducible` indexing diverged from single-arm linear matching (via unification hints and
  structure-constructor `+eta`), how should equivalence be handled?
- **User's Decision:**
  - Ship both `/sym` (with per-site cached compiled `Sym.Pattern`s usable in any monad lifting
    `SymM`) and shared-relation indexing (`DiscrTree` in `MetaM`, `Sym.insertPattern` in `Sym`) in
    v1.
  - Enforce exact semantic equivalence between single-arm (linear) and multi-arm (indexed)
    `/reducible` matching: disable `unificationHints` in `withRelDefEqConfig`, mark structure
    constructors (including `()`) with `DiscrTree.mkNoindexAnnotation` when `+eta` is enabled, and
    add a debug cross-check option (`exprQuot.debug.checkIndex`).
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPattern.lean`,
  `src/Lean/Meta/ExprPatternCore.lean`, `src/Lean/Elab/Tactic/Grind/Sym.lean`,
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-005, ADR-006), `tests/elab/exprQuotSym.lean`,
  `tests/elab/exprQuotIndex.lean`.

### 2.6 `SymM`-Free `ExprPatternCore` Split & Zero-Allocation Inline `/structural` Fast Path
- **Question / Trade-off:** Adopting `(expr| ...)` inside core tactics like `Omega` and
  `PartialFixpoint` exposed two barriers: (1) importing `Lean.Meta.ExprPattern` pulled in the entire
  `Sym` subsystem; and (2) runtime `ExprPattern` interpretation regressed arithmetic benchmarks
  (`lia_case_splits` ~6.5%) when used in hot loops.
- **User's Decision:**
  - Split `ExprPattern` so `/structural`, `/defeq`, and term templates depend only on `SymM`-free
    `Lean.Meta.ExprPatternCore` (adding zero transitive `Sym` imports to core tactics).
  - Land zero-allocation inline `/structural` (+ optional `+inst`) fast-path code generation in
    `expr-quot` whenever stdlib adoption benchmarks regress by >3–5%.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean`,
  `src/Lean/Meta/ExprPattern.lean`, `src/Lean/Elab/ExprQuot.lean` (inline structural codegen),
  `tests/elab/exprQuotCoreOnly.lean`, `tests/elab/exprQuotMissingCoreImport.lean`.

---

## 3. Term Construction, Holes, & Typeclass Synthesis

### 3.1 Compile-Time Templates, No Term Growth, `refine`-Style Holes, & `SymM` Instantiation
- **Question / Trade-off:** How should `` `(expr| ...) `` in term-building position handle
  substitution, unresolved metavariables, splice type checking, and `SymM` hash-consing?
- **User's Decision:**
  - **No term growth:** Compile quotations into a compile-time `ExprTemplate` with runtime splice
    substitution and no implicit beta-reduction, preserving DAG sharing.
  - **`refine`-style hole hygiene:** Reject arbitrary unresolved metavariables by default; only
    explicit `?h`/`?_` become synthetic-opaque metavariables, while any other unresolved `_`,
    implicit argument, universe level, or instance is a compile-time error at the quotation.
  - **Splice checks & `/sym`:** Check splice types via `isDefEq` at default transparency (adjustable
    via `/...`), synthesize dependent instances at runtime, and ensure runtime instantiation under
    `` `(expr/sym| ...) `` uses `SymM` hash-consing machinery.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean` (`ExprTemplate`),
  `src/Lean/Meta/ExprPattern.lean` (`instantiateSym*`), `src/Lean/Elab/ExprQuot.lean`
  (`elabExprQuotTerm`), [expr_quot_adr.md](expr_quot_adr.md) (ADR-005, ADR-008),
  `tests/elab/exprQuotBuild.lean`.

### 3.2 Preserve Splice-Unified Instances During Template Instantiation
- **Question / Trade-off:** When building terms with typeclass instances (such as `PartialFixpoint`
  or `Order` proof rules), synthesizing `[inst]` metavariables eagerly could clobber or fail to
  resolve instances already determined by `$splice` arguments.
- **User's Decision:** Skip `synthInstance` when a `$splice` already unified an `[inst]`
  metavariable, and perform trial unification for reachable pending `[inst]` metavariables before
  falling back to `synthInstance`.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean`
  (`checkSpliceTypeWithPendingTCs`), [expr_quot_adr.md](expr_quot_adr.md) (ADR-008),
  `tests/elab/exprQuotBuild.lean`.

---

## 4. Diagnostics, Linters, & Bug-Fix Policies

### 4.1 Diagnostics Suite (`#check_pattern`, Trace Class, Linters, & UX Polish)
- **Question / Trade-off:** Because elaborated patterns can silently carry defaulted numerals, fixed
  instances, or reducible expressions that collapse pattern variables, what diagnostics should ship
  in v1? Specifically, for patterns that reduce under their own relation, should runtime matching
  change or should a linter warn?
- **User's Decision:**
  - Ship `#check_pattern`, `trace.Meta.Match.expr`, compile-time errors for convention slips
    (repeated `?x`, out-of-scope `$x`, `?x` inside `Syntax` quotations, `?g ..`, non-unfoldable
    `[items]`, `(?x : ?T)` under `/structural`), and linters `linter.exprQuot.numeralDefaulting`,
    `linter.exprQuot.syntaxHole`, and `linter.exprQuot.uncheckedType`.
  - **Collapsed patterns:** Add `linter.exprQuot.collapsedPattern` only; leave runtime matching
    unchanged.
  - **UX polish in `expr-quot`:** Use `lambdaBoundedTelescope` for projection pretty-printing,
    ignore object-level quotation binders in `unusedVariables`, emit actionable hints for
    under-determined templates, and preserve the last inner callback error in `firstHyp`.
- **Committed Code:** `expr-quot` — `src/Lean/Elab/ExprQuotCommand.lean`,
  `src/Lean/Elab/ExprQuot.lean`, `src/Lean/Elab/Tactic/FirstHyp.lean`,
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-008, ADR-011, ADR-012), `tests/elab/exprQuotDiag.lean`.

### 4.2 Macro Pre-Expansion Fix & Annotated Silent-Correctness Regressions
- **Question / Trade-off:** Four silent-correctness bugs were found during prototype auditing:
  (1) `structAssign`'s escape check rejected wildcards inside higher-order patterns like
  `(expr| ∀ x, ?P x → _)` by not excluding the wildcard's own args; (2) macro pre-expansion expanded
  `if c then t else e` inside pattern quotations and silently dropped `c`; (3) `?g ..` / `$g ..`
  silently dropped `..` and matched everything; (4) non-unfoldable constants in `[items]` were
  silently accepted.
- **User's Decision:** Fix all four in `expr-quot` (stopping macro pre-expansion inside `exprQuot`
  syntax nodes across `Match.lean` and `PatternVar.lean` so `match`, `if let`, `for case`, and
  `#check_pattern` stay consistent), and commit regression tests annotated with descriptions of the
  old broken behavior.
- **Committed Code:** `expr-quot` — `src/Lean/Elab/Match.lean`, `src/Lean/Elab/PatternVar.lean`,
  `src/Lean/Elab/ExprQuot.lean`, `src/Lean/Meta/ExprPatternCore.lean`,
  `tests/elab/exprQuotGrillMeRegressions.lean`.

### 4.3 Code-Review Fix Policy (Fix Lean Bugs; Skip Google-Internal `mdformat`)
- **Question / Trade-off:** Automated review of `expr-quot` flagged two Lean bugs in
  `ExprPatternCore.lean` (universe-polymorphic closed proofs not indexed as `.star` in
  `structuralPatKeysGo`, and a redundant `isDefEq` retry in `matchDefEq?` for `[+$x] -zeta`) plus
  three style warnings from Google's internal `mdformat` tool on `doc/dev/*.md`.
- **User's Decision:** Fix both Lean bugs with regression tests in `expr-quot`, and skip
  Google-internal `mdformat` on upstream Lean 4 markdown documentation.
- **Committed Code:** `expr-quot` (`cc1ec30ee7`) — `src/Lean/Meta/ExprPatternCore.lean`,
  `tests/elab/exprQuotIndex.lean`.

---

## 5. Goal/Subterm Streams & Goal-Implicit Tactic API (`TacticM` / `GrindTacticM`)

### 5.1 Core Context & Subterm Streams (`localHypTypes`, `localHypDecls`, `subterms`, `subtermsUnderBinders`, `matchDiscriminants`, `ExprContext`)
- **Question / Trade-off:** What core sources should replace Rocq's `context[...]` and hypothesis
  scanning? Should subterm iteration remain closed-only (`subterms`) in v1, or also descend under
  binders?
- **User's Decision:**
  - Include `localHypTypes`, `localHypDecls` (exposing `let` values), closed-only `subterms`, and
    `matchDiscriminants`, each paired with `ExprContext` supporting `fill` (deferring
    proof-producing `change`/`rewrite` methods on `ExprContext` since `conv` / `rwTarget` cover
    them).
  - Add binder-descending iteration in `expr-quot` as a separate monadic `subtermsUnderBinders`
    yielding `(sub, ctx) : Expr × ExprContext` in the extended `LocalContext` (with
    `ctx.binders : Array Expr` and automatic free-variable re-abstraction in `ctx.fill`), keeping
    pure `subterms` untouched.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean`,
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-003, ADR-010), `tests/elab/exprQuotMatch.lean`.

### 5.2 Backtracking Hypothesis Search (`firstHyp` / `MVarId.firstHyp`)
- **Question / Trade-off:** Should Lean provide a built-in backtracking hypothesis-search helper
  analogous to Rocq's `match goal` hypothesis iteration (with atomic rollback on arm failure)?
- **User's Decision:** Add `MVarId.firstHyp?`/`MVarId.firstHyp` (`MetaM`) and
  `firstHyp?`/`firstHyp` (`TacticM`, later generalized over `MonadGoals` in PR #4) with newest-first
  default (`reverse := true`), `except`, and atomic `SavedState` rollback, and use it across demos
  and ports where appropriate.
- **Committed Code:** `expr-quot` — `src/Lean/Meta/ExprPatternCore.lean`,
  `src/Lean/Elab/Tactic/FirstHyp.lean`, [expr_quot_adr.md](expr_quot_adr.md) (ADR-003); generalized
  in `expr-quot-goal-api`.

### 5.3 Focused PR #2 Tactic Ergonomics Scope (No Unrelated Global Tactics)
- **Question / Trade-off:** While porting symbolic-execution tactics, several candidate global
  helpers emerged: `whileGoals`, `andThenSubgoals`, `GrindTacticM` `Sym` helpers, keyed
  `simpMainGoal`, opt-in `Sym.Simp.simpExistsEq`, plus `unfoldTargetArg`/`unfoldMainArg`,
  `seqSubgoals` (`<;> [...]`), and `contradictionLocalDecl`. Which belong in core?
- **User's Decision:** Keep only the focused, upstreamable combinators in
  `expr-quot-tactic-ergonomics` (`whileGoals` focusing the head goal and calling `Core.checkSystem`
  each iteration, `andThenSubgoals`, `GrindTacticM` `Sym` helpers, keyed `simpMainGoal`, and opt-in
  `Sym.Simp.simpExistsEq`). Drop `unfoldTargetArg`/`unfoldMainArg`, `seqSubgoals`, and
  `contradictionLocalDecl`: ad-hoc helpers inside a single test file are fine, but undo all
  unrelated global feature additions.
- **Committed Code:** `expr-quot-tactic-ergonomics` — `src/Lean/Elab/Tactic/Basic.lean`,
  `src/Lean/Elab/Tactic/Grind/Sym.lean`, `src/Lean/Meta/Sym/Simp/ExistsEq.lean`,
  [expr_quot_adr.md](expr_quot_adr.md) (ADR-013, ADR-014).

### 5.4 `MVarId`-Free Goal-Implicit Tactic API (`Tactic.MainGoal` & `Grind.MainGoal`)
- **Question / Trade-off:** Even with `` `(expr| ...) `` and `firstHyp`/`whileGoals`, multi-step
  `TacticM` and `GrindTacticM` code still spent many lines threading `MVarId`s (`getMainGoal`,
  `replaceMainGoal`, `.fvarId!`, `.withContext`). Should we add a coherent, `MVarId`-free
  goal-implicit layer in a new stacked PR, port the showcases to it, and document/motivate it?
- **User's Decision:** Prototype and ship the `MVarId`-free goal-implicit API directly on a new
  branch stacked on `expr-quot-tactic-ergonomics` (reviewing and refining the initial prototype,
  porting showcases/ports, adding a dedicated developer doc page explaining and motivating the new
  `TacticM`/`GrindTacticM` additions, and addressing review findings).
- **Committed Code:** `expr-quot-goal-api` —
  `src/Lean/Elab/Tactic/{Goals,FirstHyp,MainGoal,BuiltinTactic}.lean`,
  `src/Lean/Elab/Tactic/Grind/{Basic,Sym,MainGoal,Rewrite,DSimp,BuiltinTactic}.lean`,
  `src/Lean/Parser/Extension.lean`, `src/Lean/Elab/Util.lean`,
  `tests/elab/{tacticGoals,tacticMainGoal,grindMainGoal}.lean`,
  [tactic_main_goal.md](tactic_main_goal.md), [expr_quot_adr.md](expr_quot_adr.md) (ADR-015–018).

---

## 6. Packaging, Stdlib Adoption, Validation Corpus, & Documentation

### 6.1 Core-Branch Prototype, 4-PR Stack, `stage0` Placement, & Commit History
- **Question / Trade-off:**
  1. Should the prototype be a standalone Lake package or a branch of Lean 4 core (branched from
     `master` vs. an older nightly)?
  2. Since `expr-quot-stdlib` uses `(expr| ...)` inside `src/Lean/`, where should the
     `chore: update stage0` commit live?
  3. Should iterative commits be squashed before publishing draft PRs?
- **User's Decision:**
  - Prototype directly in the Lean 4 core repository branched from `master` (Nov 10, `80799ea6ae`),
    and bump downstream port copies to match.
  - Package work as four stacked draft PR branches (`expr-quot`, `expr-quot-tactic-ergonomics`,
    `expr-quot-stdlib`, `expr-quot-goal-api`).
  - Place `chore: update stage0` as the first commit on `expr-quot-stdlib` itself.
  - Keep existing branch commit history unsquashed for prototype/draft review.
- **Committed Code:** Branches `expr-quot`, `expr-quot-tactic-ergonomics`, `expr-quot-stdlib`,
  `expr-quot-goal-api`.

### 6.2 Stdlib Adoption Principle & Scope (`expr-quot-stdlib`)
- **Question / Trade-off:** When adopting `(expr| ...)` in Lean's own tactics (`Omega`,
  `PartialFixpoint`, `Grind`, `Cbv`, `Rewrites`), should hot-path call sites be skipped up front out
  of performance caution?
- **User's Decision:** Apply the new features wherever they simplify code or improve
  readability/maintenance (including high-signal `PartialFixpoint` sites `Main.mkMonoPProd` and
  `Induction.mkIsMeetProof`, plus `Omega`, `Grind`/`Cutsat`/`CommRing`/`Homomorphism`, `Cbv`, and
  `Rewrites`), then measure benchmarks separately and optimize pattern-matching compilation in
  `expr-quot` if regressions appear (which motivated the inline `/structural` fast path in §2.6).
- **Committed Code:** `expr-quot-stdlib` (`9ef5e5dd88`) and `expr-quot` (inline `/structural` fast
  path).

### 6.3 Validation Corpus & Idiomatic Showcase Tests
- **Question / Trade-off:** What real-world tactics and benchmarks should validate the design, and
  how should Rocq-inspired `UseCase` files be styled?
- **User's Decision:**
  - Validate against external ports of CPDT (*Certified Programming with Dependent Types* — `Match`
    and `MoreDep`), `BigStep`/`BigStepSym`, generalized object-language `add_sub_cancel` (without
    hardcoding benchmark shape), and the fixed-shape parts of Kraken's `kstep` symbolic-execution
    loop (leaving Kraken's open, attribute-extensible spec-lemma dispatch as hand-written
    `insertPattern`/`getMatch`).
  - Commit self-contained, idiomatic showcase tests covering higher-order PHOAS and
    named-representation reification (`tests/elab/exprQuotReify{Phoas,Named}.lean`), generalized
    `add_sub_cancel` (`tests/elab/exprQuotAddSubCancel.lean`), and 7 Rocq/separation-logic suites
    (`exprQuotUseCase{Stdpp,StructTact,FSetDec,SepLogic,SfAuto,Frap,RocqStdlib}.lean`) with concise
    Rocq `Ltac` comparisons in docstrings.
  - Use new features in `UseCase` tests only where genuinely helpful, not merely to exercise every
    feature.
- **Committed Code:** `tests/elab/exprQuot*.lean` across `expr-quot`, `expr-quot-tactic-ergonomics`,
  and `expr-quot-goal-api`.

### 6.4 Documentation Split, Runnable Literate Tutorial, & `MainGoal` Dev Doc
- **Question / Trade-off:** How should developer documentation and runnable tutorials be structured
  across branches?
- **User's Decision:**
  - Keep Architectural Decision Records ([expr_quot_adr.md](expr_quot_adr.md)) separate from
    user-facing syntax/usage documentation ([expr_quot.md](expr_quot.md)), link both from
    [index.md](index.md), and include concise Rocq comparisons where genuinely helpful.
  - Commit a runnable literate tutorial (`tests/elab/exprQuotTutorial.lean`) split cleanly across
    `expr-quot` (core patterns, relations, templates, sources, diagnostics) and
    `expr-quot-tactic-ergonomics` (combinators, `sym =>`, Rocq comparisons), updated in
    `expr-quot-goal-api` for `MainGoal`.
  - Add a dedicated developer doc page ([tactic_main_goal.md](tactic_main_goal.md)) explaining and
    motivating the `TacticM`/`GrindTacticM` goal-implicit additions, and commit this User Design
    Decisions Report (`doc/dev/expr_quot_udr.md`) alongside the ADR in a dedicated final commit.
- **Committed Code:** `doc/dev/{index,expr_quot,expr_quot_adr,expr_quot_udr,tactic_main_goal}.md`,
  `tests/elab/exprQuotTutorial.lean`.

### 6.5 Core PR Quality Bar
- **Question / Trade-off:** How close to upstream Lean 4 PR standards should the prototype code be?
- **User's Decision:** Target upstream Lean core PR quality (core naming conventions, docstrings,
  focused tests in `tests/elab/`, no needless `partial`, no new `sorry` or `unsafe`, developer
  design notes in `doc/dev/`), without running upstream RFC or release-notes processes yet.
- **Committed Code:** Enforced across all four branches (`src/Lean/`, `tests/elab/`, `doc/dev/`).

---

## Superseded Decisions (Traceability Only)

- **Standalone `MatchGoal` / `pmatch` / `match_goal` DSL:** Early exploration of a separate Lake
  package with bespoke `match reverse goal`, labeled `break`/`continue`, and `|?` backtracking was
  superseded by prototyping directly in Lean 4 core with native `match` / `for case` integration
  (§1.6), `firstHyp` (§5.2), and `whileGoals` (§5.3).
- **Deferring `/sym` and `DiscrTree`/`Sym` indexing to v2:** The initial recommendation to ship
  MetaM-only unindexed matching in v1 was overridden by the user to include `/sym` and
  shared-relation indexing in v1 (§2.5).
- **Separate `/inst` mode, `+zetaDelta` flag, and `all` transparency mode:** Simplified during
  relation-grammar refinement into the `+inst` flag, unified `±zeta` (with `[±$x]` per-variable
  list overrides), and removal of `all` (§2.1, §2.2).
- **Unconditional rejection vs. universal acceptance of `match h :` on quotation matches:** Settled
  on rejecting top-level `match h : e` while permitting outer ordinary constructors wrapping
  quotation slots (§1.9).
- **PR #2 `unfoldTargetArg`/`unfoldMainArg`, `seqSubgoals` (`<;> [...]`), and
  `contradictionLocalDecl`:** Reverted from `expr-quot-tactic-ergonomics` to prevent unrelated
  global tactic additions (§5.3).
- **PR #2-only `tests/elab/exprQuotTutorial.lean`:** Immediately reconsidered in favor of
  introducing Part 1 on `expr-quot` and extending it with Part 2 on `expr-quot-tactic-ergonomics`
  (§6.4).
- **Keeping `stage0/` untouched on `expr-quot-stdlib`:** Overridden to include
  `chore: update stage0` as the first commit on `expr-quot-stdlib` so the branch builds standalone
  (§6.1).
