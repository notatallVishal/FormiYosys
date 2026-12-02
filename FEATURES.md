# Feature checklist

Checked items are implemented. Language features below mean supported forms in
our bounded subset, not arbitrary nesting or complete SystemVerilog support.

## Implemented: full frontend and verified GR(1) reduction

- [x] Strict standard-SVA subset implemented in Zig.
- [x] Explicit `assume property` / `assert property` classification.
- [x] Initial, safety, and justice constraints with early rejection of unsupported reductions.
- [x] Scalar ports and module-local signals; unsigned packed vectors of 1–8 bits.
- [x] Boolean/bitwise expressions, addition/subtraction, equality, and comparisons.
- [x] Sized literals, constant bit/part selects, and SystemVerilog expression sizing.
- [x] Overlapping/non-overlapping implication: `|->` and `|=>`.
- [x] Next-cycle properties: `nexttime`, `s_nexttime`, and fixed-count forms.
- [x] Supported global/eventual properties, including bounded and lower-bounded forms.
- [x] Strong/weak until and supported sampled-value functions (`$past`, `$rose`, `$fell`, `$stable`, `$changed`, `$sampled`).
- [x] Fixed, bounded, and lower-bounded sequence delays: `##n`, `##[n:m]`, `##[n:$]`.
- [x] Supported finite sequence composition: `or`, `and`, `intersect`, `within`, `throughout`, `first_match`, `strong`, `weak`.
- [x] Supported finite consecutive and nonconsecutive repetition.
- [x] Nonrecursive parameterless named properties/sequences.
- [x] Restricted procedural history-register helpers; broader procedural translation stays outside the established execution model.
- [x] Typed SVA expression/dependency graph and packed-width/group metadata export.

## Implemented: reactive synthesis and RTL

- [x] SVA → Spectra → original Java GR(1) synthesis → SystemVerilog flow.
- [x] Realizability failure detection and static BDD controller extraction.
- [x] Zig BDD-to-RTL converter with deterministic low/high, toggle-preference, and seeded choices.
- [x] Explicit combinational output/next-state logic and clocked state registers.
- [x] Mandatory first-line `` `default_nettype none `` and readable signal names.
- [x] Explicit synchronous/asynchronous and active-high/active-low reset options.
- [x] Packed RTL ports, internal signals, and one-bit Boolean expressions.
- [x] Classification of the selected interface as Moore or Mealy.
- [x] Reachable-state minimization and deterministic quotient auditing.

## Implemented: datapath inference in Zig

- [x] One inference stage before optional PPA evaluation.
- [x] Spatial signal grouping, widths, and ownership resolution.
- [x] Temporal relationship extraction for fixed offsets and loose delay windows.
- [x] Verified cycle-to-counter recognition.
- [x] Verified fixed-delay/shift-register reconstruction.
- [x] Boolean constant/copy/inversion and conditional hold/load recovery.
- [x] Recovery of hidden pipeline stages and enabled/stalled pipelines.
- [x] Recovery of Boolean register networks with residual FSM control.
- [x] Word-level spatial inference using unsigned arithmetic/bitwise expression IR.
- [x] Word counters, accumulators, conditional load/hold, and saturating updates with comparison outputs.
- [x] Exact reachable-state/input checks of accepted updates, outputs, encodings, and reset correspondence.
- [x] Conservative fallback when a proposed structure cannot be verified or exceeds search bounds.

## Implemented: structure library and caching

- [x] Canonical primitive, mux, hold/load, delay-line, and enabled-delay-line templates.
- [x] Parameterized word-operation templates.
- [x] Bounded persistent template cache with versioning, canonical-payload validation, and legacy loading.
- [x] Per-instance revalidation and cache hit/miss/validation reporting.
- [x] Duplicate RTL/mapping measurement reuse during PPA search.

## Implemented: logic synthesis and PPA exploration

- [x] Unified native Zig CLI (`formiyosys`), with inference enabled by default and optional `--yosys` / `--ppa`.
- [x] Default `./frys-out` output directory with automatic verified strategy reuse and safe replacement after success.
- [x] RTL → mapped generic netlist generation.
- [x] Multiple deterministic implementations sampled from Spectra's exported strategy.
- [x] Yosys automatic FSM processing versus preserving generated binary encoding.
- [x] Generic cell count, sequential-cell count, and combinational depth metrics.
- [x] Area-proxy or depth-proxy ranking with reproducible candidate budgets/seeds.
- [x] Pareto-frontier reporting, candidate artifacts, and selected-design publication.
- [x] Explicitly unmeasured physical area, delay, and power fields.

## Implemented: validated incremental reuse

- [x] `--incremental-from` for reusing an earlier symbolic strategy.
- [x] New-contract checking with original Spectra APIs, including justice and environment completeness.
- [x] Whole-strategy validation before new deterministic extraction.
- [x] Artifact/engine integrity manifests and conservative BDD domain/order/ownership checks.
- [x] Fresh synthesis fallback for failed, incompatible, missing, corrupt, or inconclusive prior results.
- [x] Reuse reports and normal downstream conversion/inference/PPA integration.

## Implemented: default full-language syntax and project resolution

- [x] Independent native Zig assertion syntax inventory with JSON/source-location output.
- [x] Static module/checker hierarchy traversal and supported `bind` resolution.
- [x] Preprocessing through Verilator, including macro/include settings.
- [x] Supported bound-port projection, declaration expansion, and additional constructive GR(1) reductions.
- [x] Explicit diagnostics for unsupported elaboration or unmodeled implementation semantics.

This experimental frontend is not a complete IEEE 1800 parser/elaborator.

## Implemented: validation and examples

- [x] Verilator compilation/lint and behavioral simulation of generated RTL.
- [x] Mapped-netlist simulation and Yosys sequential-equivalence checks for datapath examples.
- [x] Independent controller/quotient/inference certificate checks.
- [x] Negative tests for invalid structures, cache corruption, and incremental fallback.
- [x] Counter, response, arbitration, internal-net, pipeline, hold/load, mixed-control, and word-datapath examples.
- [x] Spectra delay/window runtime and BDD-size benchmark scripts and reports.
- [x] Source tools in `src/`; testing scripts in `test/`.

## Next: improve the current bounded engine

- [ ] Recover packed-word datapaths alongside residual FSM control, instead of requiring a complete word-state cover.
- [ ] Identify connected register partitions and multiple interacting datapath/control components.
- [ ] Propose arithmetic candidates directly from the typed source graph, then verify against controller behavior.
- [ ] Expand word operations: shifts, slices/concatenations, signed arithmetic, wider words, and multiplication where tractable.
- [ ] Replace or supplement explicit controller enumeration to scale beyond the current 12 encoded-bit bound.
- [ ] Support incremental validation across compatible auxiliary-state/layout changes.
- [ ] Reuse a valid deterministic implementation even when the entire prior permissive strategy fails the new contract.
- [ ] Cache unchanged frontend, inference, and logic-synthesis artifacts with complete dependency keys.
- [ ] Add differential/property-based tests across frontend lowering, controller extraction, and inferred RTL.

## Next: architecture and scheduling

- [ ] Connect arithmetic dependencies to temporal obligations in a shared architecture IR.
- [ ] Model loose windows without committing prematurely to one latency.
- [ ] Define transaction semantics for overlapping requests, throughput, stalls, and input availability.
- [ ] Schedule arithmetic into stages under explicit latency/throughput constraints.
- [ ] Explore resource sharing versus duplicated arithmetic units.
- [ ] Validate scheduled implementations directly against the specification, allowing different legal behaviors.

## Next: PPA and broader search

- [ ] Technology-library mapping for cell area and characterized timing.
- [ ] Timing constraints and static timing analysis, followed by optional physical implementation.
- [ ] Switching-activity collection and library-backed power estimation.
- [ ] Cost accounting for clocks, registers, combinational glitches, and workload variation.
- [ ] Compare microarchitecture alternatives as well as deterministic controller choices.
- [ ] Search beyond one exported strategy when it restricts otherwise legal cheaper implementations.
- [ ] Maintain a Pareto set over area, delay, power, latency, and throughput.

## Further work / shelved

- [ ] General module-scoped function and procedural-block normalization into assertions.
- [ ] General type checking, generate elaboration, package/import lookup, and complete SVA frontend conformance.
- [ ] Broader constructive temporal-to-GR(1) reductions with explicit proof boundaries.
- [ ] Incremental GR(1) winning-region/fixed-point updates rather than full strategy rechecking.
- [ ] Native Zig Spectra port — shelved.

## Ideas to prioritize

1. **Words plus residual control:** extend the working spatial pass to handle an enabled accumulator controlled by a separate mode FSM. This closes a current limitation without requiring scheduling.
2. **Architecture candidates:** generate counter, pipeline, and shared-unit alternatives from one dependency graph. Validate each before PPA measurement.
3. **Constraint-aware latency search:** try legal placements within `##[n:m]`, measure them, and retain a Pareto set. Maximum delay is not automatically minimum cost.
4. **Implementation-first incremental checks:** validate the previous selected implementation before testing the whole symbolic strategy, increasing reuse opportunities.
5. **A reproducible target backend:** choose one cell library plus timing/workload settings so PPA comparisons have concrete meaning.
6. **A benchmark ladder:** keep small, medium, and deliberately oversized cases to track correctness, inferred structures, runtime, and scalability independently.
