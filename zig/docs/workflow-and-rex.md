# Zig Workflows, Offline Rehearsal & Rex Distribution

Status: **active** · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md), [architecture-and-libraries.md](architecture-and-libraries.md) and [first-workflow-slice-plan.md](first-workflow-slice-plan.md)

---

## 1. Author Experience & Core Model

A workflow in `agent-harness/zig` is **an ordinary Zig function**: write loops, branches, retries and error handling directly in Zig, state facts once into scoped context, open role-decoupled sessions owned by that scope, request prose or typed structured outputs with prompts at the call site, and run parallel branches with structured cancellation and cleanup. There is no workflow DSL, no static code extractor, no custom linter and no distributed control-plane daemon.

Workflows are parameterized at compile time over a duck-typed **driver** boundary (no runtime vtable framework), so the **exact same compiled workflow function** runs in two modes:

1. **Offline rehearsal (tests & compiled examples):** Executes the real workflow decisions and prompt rendering against deterministic scripted outcomes with zero live provider credentials or network access, saving rendered prompts, validated outputs, rejected attempts and final outcomes for inspection.
2. **Live execution:** Runs the same workflow function against native Zig sessions locally or over Phase 1 Rex detached blocks on remote hosts.

```mermaid
flowchart LR
    Workflow["Ordinary Zig Workflow Function + Role Bindings"] --> Driver["Compile-Time Duck-Typed Driver Boundary"]
    Driver --> Script["Scripted Driver (Offline Tests & Compiled Rehearsals)"]
    Driver --> Live["Live Driver (Native Zig Session or Phase 1 Rex Block)"]
    Driver --> Evidence["Observable Inspection Evidence (Prompts, Typed/Prose Outputs, Rejected Attempts, Outcomes)"]
```

**No-Wrappers Rule:** Provide crisp, composable core primitives rather than opaque tactic wrappers (such as built-in critique loops or adaptive planning wrappers).

---

## 2. Core Workflow Semantics

### 2.1 Runs, Scopes & Role Independence

- **Run separation:** A run separates its evidence/output directory from the target workspace directory, binds logical workflow roles at startup and guarantees cleanup errors remain visible without obscuring the workflow's primary outcome.
- **Workflow roles vs config roles:** Workflow roles are logical participant labels (for example, sprint planning, code review or coding) bound at run startup to a concrete route, model, effort level, target host and access level. Local CLI config roles remain separate user presets and tool filters. Workflow code never hardcodes providers, models or hosts.
- **Hierarchical scopes & deterministic identity:** Child scopes derive deterministic identities from their position in the scope tree independent of concurrent completion order, so scripted expectations and inspection artifacts remain stable under parallelism.
- **Scope-owned cleanup:** Exiting a scope automatically closes child scopes and owned sessions within a bounded timeout, even under cancellation. Lazy session handles that never dispatched a turn perform no native close work. Cleanup errors are aggregated and reported without masking a body error or silently dropping an already-accepted primary result.

### 2.2 Scoped Context & Bounded Prompts

- **Single-write & shadowing:** Setting the same context key twice in the same scope is rejected; revising a value happens by shadowing in a child scope. Sibling-local context never leaks across parallel branches.
- **Stable concurrent snapshots:** Concurrently executing child scopes observe a stable snapshot of inherited parent context rather than racing with later parent writes.
- **Explicit context selection & bounded size:** Turn calls can select an explicit subset of visible context keys so long workflows do not drown downstream prompts. Context rendering enforces an explicit size bound and fails with an actionable oversized-input error rather than silently truncating or inventing implicit file paths behind the agent's back.

### 2.3 Sessions, Prose & Typed Outputs, and Outcomes

- **Lazy, scope-owned sessions:** Creating a session attaches it to the owning scope and defers native provider work until its first turn. A session is reachable only within its owning scope's subtree and is rejected outside that subtree or after its owner exits. **Competing concurrent turns on the same inherited session are rejected** rather than silently racing.
- **Prose and typed answers:** Every turn requests either **schema-free plain prose** (bypassing JSON decoding, schema validation and corrective turns) or a **typed Zig struct** decoded and validated locally by the project-owned JSON codec. Prompts are supplied at the call site.
- **Consistent six-state outcome model:** Sessions, CLI and workflows share one consistent outcome set: `ok`, `invalid_output`, `provider_error`, `cancelled`, `timed_out` and `uncertain`. Invalid configuration, access, tool filters or unsupported route capabilities are rejected **pre-dispatch** with zero provider work.
- **Raw-output & rejection policy (wire validation vs workflow rules):** On `ok`, raw provider bytes are discarded across results, retained events and recordings (leaving canonical typed values or requested prose). Rejected answers follow two distinct paths:
  - **Wire validation failure** (malformed JSON or struct-shape mismatch): retains rejected raw bytes and actionable codec diagnostics (byte offset, path and reason) for **every** failed attempt—including one later followed by a successful repair—and is eligible for workflow-owned bounded correction on a completed, continuable session.
  - **Workflow semantic / coverage failure** (structurally valid JSON violating a workflow rule, such as missing, duplicate or unexpected peer reviews): retains the rejected evidence plus a workflow-level explanation naming the violation and fails the review **without** automatic correction.
- **Workflow-owned bounded correction:** Only the workflow layer owns automatic corrective follow-up turns, and only on a wire-validation failure over a completed, continuable session—up to an explicit caller-visible bound. **Local codec resource errors** (such as out-of-memory or depth limits) never trigger a corrective model turn. Correction never silently repeats an unresolved original assignment.
- **Honest uncertainty:** A disconnect, timeout or cancellation after possible dispatch whose completion cannot be confirmed preserves `uncertain` and never auto-retries or triggers dependent work.
- **Steering boundary:** Library steering never silently starts a new turn and never automatically resubmits on ambiguous delivery; its receipt distinguishes landed, turn already ended, unsupported and uncertain (CLI queue fallback is permitted **only** when non-delivery is established).

### 2.4 Concurrency, Ownership & Failure Handling

- **Structured concurrency & Promise 3:** Every parallel workflow operation enforces the [three ownership and concurrency promises](../README.md#three-promises): allocate by lifetime, communicate by value and join every started local worker before returning on every exit path (including errors and cancellation). Accepted results outlive worker and scope cleanup; late worker results produced during cancellation are drained and freed without dangling references.
- **Exhaustive collection & staged concurrency:** Exhaustive peer review (such as the sprint planner, where every assigned peer must be reviewed once and all definite critic failures are collected and attributed before blocking synthesis) must not use indiscriminate fail-fast cancellation. Start with the concurrency primitive required by the first slice; defer early-completion quorum cancellation and any second public concurrency abstraction until a real workflow demonstrates the need.
- **Command evidence (staged when needed):** When a workflow requires deterministic local command checks, command execution captures exit status and output as evidence where a nonzero exit code is normal data (only spawn, cancellation or I/O failure is an error).
- **Observer overload & recording failures:** Bounded observer queues define explicit overload behavior that never stalls workflow execution or loses terminal outcomes. A recording failure before dispatch aborts cleanly before side effects occur; a recording failure after a real provider effect surfaces visibly without hiding or replaying the completed effect.

---

## 3. Offline Rehearsal & Observable Inspection

- **Honest rehearsal boundary:** A scripted driver intercepts only operations routed through the workflow driver boundary. Because workflows are ordinary Zig functions, direct filesystem, process or network calls in workflow code are not magically sandboxed by the driver; examples keep external side effects (such as final file publication) isolated during rehearsal.
- **Deterministic scripted execution:** Scripted expectations match by stable participant/step identity and turn rather than worker completion order, fail visibly on missing, ambiguous or unused required expectations, and provide a cancellation hold gate so tests deterministically prove that cancellation waits for held workers and frees late results.
- **Compiled scenario verification:** Prove real workflows by compiling and running actual consumer binaries (starting with the sprint-planning peer-review example in [first-workflow-slice-plan.md](first-workflow-slice-plan.md)) against named offline scenarios covering happy paths, prompt isolation, repair, exhausted repair, coverage checks, multi-failure attribution, uncertainty and cancellation.
- **Minimum observable inspection contract:** Rather than freezing a speculative multi-table log schema before the first consumer exists, require every run/rehearsal inspection surface to expose:
  1. Participant and step identity (stable across completion orders);
  2. Literal rendered prompt bytes delivered to each turn;
  3. Validated typed or prose responses (with no redundant raw provider bytes on `ok`);
  4. Rejected raw output and diagnostics for every failed validation attempt;
  5. Final turn and workflow outcomes (distinguishing definite failure from `uncertain`).
  When persistent run recording lands, emit a versioned format whose exact fields are derived from the first working recorder and consumer (preserving `z-kit`'s clean JSON wire conventions: discriminator first, declaration order, optional null-key omission).

---

## 4. Distributed Execution via Rex (Phase 1)

`agent` core keeps **zero Rex dependency** (an optional, non-gating terminal status seam may report progress when running inside a Rex block). Optional Rex distribution layers strictly above the workflow boundary with zero custom remote daemon or RPC protocol. Empirical `rex 1.0.2-preview.3` (API rev 41) wire observations live separately in the non-normative [Rex API rev 41 notes](rex-api-rev41-notes.md).

**Phase 1 behavioral contract** (single explicitly targeted remote agent turn first, then remote continuation and bounded multi-host fan-out):

1. **Explicit targeting & capability check:** Require an explicit remote host target (never silently falling back to local execution) and verify remote `agent` capability/version compatibility before dispatching work.
2. **Resolved bindings, not opaque remote roles:** Pass the workflow's resolved route, model, effort and access explicitly to the remote invocation and confirm effective selection—never delegate model or permission choice to a remote host's local role table.
3. **Workspace precondition:** If the target remote workspace directory does not exist, fail cleanly before dispatch. Never auto-create an empty directory for a coding agent; provisioning or syncing the remote checkout is outside Phase 1.
4. **File-based I/O & secret hygiene:** Never place prompts, steering payloads or secrets in command arguments or remote environment overrides. Exchange prompts, schemas, steering inputs and structured results via private files, and never parse terminal scrollback for structured answers. Any remote command capture must specify an explicit capture mechanism compatible with direct non-shell invocation.
5. **Atomic result publish:** Remote turns publish a result file atomically (complete on disk or absent, never partial) carrying run/step and session identity, final outcome and validated/prose output (or rejected output + diagnostics), harvested cleanly before closing the remote block.
6. **Disconnect reconciliation & honest cancellation:** Reconcile transport drops by deterministic step label before ever considering re-dispatch. A missing remote block after a disconnect does **not** prove the step never ran—report `uncertain` and never silently replay mutating work. On cancellation, request bounded remote termination and report an unconfirmed stop honestly if the remote host is unreachable while allowing local joins to complete.
7. **Trust boundary:** Rely solely on host-local provider logins or private host-local key files inside a single-user, OS-authenticated trust domain.

---

## 5. Next Slice & Deferred Scope

### Immediate Next Workflow Slice

See [first-workflow-slice-plan.md](first-workflow-slice-plan.md) for the complete executable specification of our first significant workflow slice: **Offline Rehearsal of a Compiled Sprint-Planning Peer-Review Workflow in Pure Zig** (building cleanly alongside the parallel codec extraction and Sprint 0019 Codex CLI foundation).

### Deferred Beyond Chapter 2

The following ideas were evaluated and deliberately deferred so Chapter 2 stays lean, proven and free of speculative machinery:

- **Compiler-instrumentation coverage gates (`cov.zig` / sancov) and graph-completeness claims:** Cut from acceptance and roadmap; real compiled scenario suites assert decisions, prompts, outputs and cleanup directly.
- **Tactic & supervision layers (`PromiseLoop`, `Service`, `supervise`):** Deferred out of Chapter 2 required scope until concrete consumers justify them; zero coupling into core scope cleanup or driver operations.
- **Live tape branching (`.branch_live`) & overlay replay (`.overlay_script`):** Deferred because replaying recorded outputs does not restore workspace filesystem mutations or closed native session history; strict recorded-run replay is staged only after a real recording format stabilizes.
- **Generalized `ShapeGraph` projection & Mermaid/ASCII graph viewers:** Deferred until an actual external consumer requires a unified multi-run graph format beyond observed run records.
- **Automatic transparent context spillover, content-addressed `rex cp` dedup & context templates:** Deferred because rewriting prompt content into file paths changes tool-access and isolation semantics; start with explicit bounded context and add deliberate file attachments when needed.
- **General predicate script matchers, early-completion quorum & secondary concurrency wrappers:** Start with deterministic step-identity matching, a hold gate and the exhaustive parallel abstraction needed by the first slice; earn early-completion quorum cancellation, additional matchers or secondary wrappers from real workflow demand.
- **Rex operational control plane:** Defer orchestrator-in-block pointer files (`attach`/`status`/`wait`/`cancel`), automated `gc` sweeps, socket forwarding and host bootstrap automation until Phase 1 remote turns are proven.
