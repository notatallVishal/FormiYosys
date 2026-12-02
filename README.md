# Formiyosys

Formiyosys compiles supported SystemVerilog assertions into controller RTL, with optional Yosys netlist generation and PPA selection. The runtime pipeline is implemented in Zig and has no Python dependency. Some tests use Python.

Build from the repository root with Zig 0.17. Java and Verilator must be on `PATH`; incremental strategy verification also needs `javac`. Place `spectra-cli.jar` in the repository root or pass `--jar PATH`. Yosys is needed for `--yosys` and `--ppa`.

```sh
zig build

# SVA -> Spectra -> inferred RTL, written to ./frys-out.
./zig-out/bin/formiyosys examples/counter.sva --reset sync-high

# Also produce a Yosys netlist.
./zig-out/bin/formiyosys examples/counter.sva --reset sync-high --yosys

# Search controller choices and Yosys mappings, then publish the best result.
./zig-out/bin/formiyosys examples/counter.sva --reset sync-high --ppa \
  --ppa-candidates 24 --ppa-objective area
```

Full-SVA parsing and project resolution are the default; there is no frontend selector. For projects with multiple module definitions, provide `--top`. Select a child interface with `--instance` and add source files with repeatable `--source` options:

```sh
./zig-out/bin/formiyosys examples/full_sva/reducible_bind.sv \
  --top system_top --instance system_top.u_device --reset sync-high --yosys
```

Includes and macros automatically trigger preprocessing. `--include-dir DIR` and `--define NAME[=VALUE]` are repeatable. `frontend_report.json` records source inventory and selected hierarchy; `projected.sva` records the reduced contract, and `preprocessed.sv` is retained when preprocessing runs. The selected module definition supplies the output module name (`device` in the example).

Parsing a construct does not establish its GR(1) semantics. The compiler preserves the existing bounds and ownership checks, rejects unsupported reductions, and never discards an obligation to make synthesis succeed. Full-language declaration/bind expansion and the verified single-module reductions feed the same inference and mapping pipeline.

Inference is enabled by default. Use `--no-infer-datapath` to emit the unoptimized FSM. Reset timing/polarity is explicit: `sync-high`, `sync-low`, `async-high`, or `async-low`; `--reset-name` overrides `rst`/`rst_n`.

Every run checks the existing output directory for an incremental strategy. A prior controller is reused only after the Java verifier proves that it satisfies the current contract; a missing, incompatible, corrupt, or inconclusive strategy triggers fresh synthesis. Prior RTL templates are reused and revalidated too. All conversion, inference, lint, and requested mapping still run. Successful runs replace the previous output; failed runs leave it intact. A nonempty directory without a controller manifest is refused.

The default directory is `./frys-out`. `-o DIR` selects another output and incremental cache directory; `--incremental-from DIR` explicitly selects a different prior run.

Outputs include `MODULE.sv`, the Spectra contract and SVA metadata, controller BDDs, an independent controller audit, `inference_report.json`, `controller_manifest.json`, `incremental_report.json`, and `synthesis.log`. `--yosys` adds `MODULE.netlist.v`, `MODULE.netlist.json`, `synthesis.ys`, and `mapping.log`. `--ppa` also retains all inference/mapping candidates and writes `ppa_report.json` with the winner and Pareto frontier. PPA measures generic cell count and logic depth; physical area, delay, and power remain unmeasured.

`--ppa-candidates` accepts 1–128 mappings, `--ppa-seed` controls reproducible seeded choices, and `--ppa-objective` accepts `area` or `depth`. `--yosys-no-fsm` preserves the generated binary encoding with `--yosys`; PPA chooses its own mappings. `--timeout SECONDS` sets the deadline for each external command (default 60). Run `./zig-out/bin/formiyosys --help` for all options.

```sh
zig build test
python3 test/test_main_cli.py
python3 test/test_full_pipeline.py
```

ZLS 0.17 reads `zls.json` and runs `zig build check` on save. `zig build lint` enforces the file/type/function documentation conventions adapted from `~/.ai/style.md`; `zig run tools/style.zig -- src/main.zig` additionally reports advisory line-length, naming, tabs, and hexadecimal-grouping diagnostics. Existing public identifiers are retained. Zig's fixed four-space formatter is disabled on save in the editor to preserve two-space editing.

Zig comments use `//!` for file headers and `///` for declaration docs, with `@file`, `@brief`, `@type`, `@param`, `@return`, and `@error` tags. Generate and serve the API docs with:

```sh
zig build docs
python3 -m http.server 8000 --bind 127.0.0.1 --directory zig-out/docs
# Open http://localhost:8000/ ; in Neovim, K shows declaration documentation.
```

See [the implemented-feature checklist and remaining work](FEATURES.md).

Specifications are defined in `assume` and `assert` statements. The full frontend is always enabled. It parses the source project, resolves declarations and binds, and synthesizes only when it establishes a semantics-preserving GR(1) representation. Unsupported reductions fail before controller synthesis. The following reductions are implemented:

* Scalar `bit`/`logic` ports and module-local `wire`, `bit`, and `logic` signals; unsigned packed vectors with literal widths from 1 through 8. Local signals remain internal in generated RTL.
* Explicit `assume property` and `assert property`, sampled at `@(posedge clk)`; initial constraints using `initial assume (...)` and `initial assert (...)`.
* Boolean and bitwise expressions (`!`, `~`, `&&`, `||`, `&`, `|`, `^`), addition/subtraction (`+`, `-`), equality/inequality, and relational comparisons (`<`, `<=`, `>`, `>=`).
* Sized binary, decimal, and hexadecimal literals, unsized decimal literals, and constant bit/part selects. Arithmetic follows SystemVerilog expression-width rules.
* Overlapping and non-overlapping implication: `a |-> p` and `a |=> p`.
* Next-cycle properties: `nexttime p`, `s_nexttime p`, and fixed-count forms such as `nexttime [2] p`.
* Global properties: `always p`, bounded `always [n:m] p`, and lower-bounded `always [n:$] p`.
* Eventual properties: `s_eventually p`, bounded `s_eventually [n:m] p`, and lower-bounded `s_eventually [n:$] p`.
* Strong and weak until: `p s_until q` and `p until q`, with Boolean/past-time operands.
* Sampled-value functions: `$past`, `$rose`, `$fell`, `$stable`, `$changed`, and `$sampled`. History requires `bit` operands with defined zero-valued prehistory.
* Sequence delays: `##n`, `##[n:m]`, and `##[n:$]` in supported antecedent or strong-response positions.
* Finite sequence composition: `or`, `and`, `intersect`, `within`, `throughout`, and `first_match(...)`; `strong(...)`/`weak(...)` for supported finite sequences.
* Positive finite consecutive repetition (`[*n]`, `[*n:m]`) and non-consecutive repetition (`[=n]`, `[=n:m]`) as direct Boolean antecedents.
* Nonrecursive, parameterless named `sequence` and `property` declarations; optional `(* safety *)` and `(* justice *)` classification attributes.
* Existing history-helper registers: constant scalar initialization and one unconditional `always_ff @(posedge clk)` update per helper. General procedural blocks and user-defined function translation still require an execution model.

Only verified GR(1) templates and operator placements are accepted; arbitrary nesting is rejected early. Assumptions constrain inputs and deterministic input history, not system-owned outputs or locals. Temporal/repetition bounds are limited to 8. RTL extraction accepts up to 64 total encoded controller bits, including auxiliary state. Models through 12 bits use enumeration and the existing template inference; larger models use symbolic function extraction, currently for Boolean controller domains and the default `low` choice. Packed source vectors are supported through their Boolean lowering.

These then get parsed into Spectra language, which is the main synthesis tool used for this minimal product. Spectra's outputs are BDDs and state machines, which then need to be transformed into SystemVerilog.
This new SystemVerilog gets turned into netlist via Yosys.

Datapath inference is implemented in `src/rtl_inference.zig` and called once by
`src/spectra_to_sv.zig` during conversion (`--optimize counter`). It precedes optional
PPA evaluation. Original packed widths and bit groups are passed into this
single inference pass as hints and recorded in controller audits. The frontend
also exports a typed expression/dependency graph as `MODULE.sva.json`, preserving
arithmetic and temporal operators before Boolean lowering. Inference receives
that graph and the selected Spectra controller together. `resolveSpatial` maps
source words to controller bits and preserves widths and ownership.
`resolveTemporal` records fixed offsets and delay windows, including whether the
target belongs to the design or environment. These relationships are included
in the audit; a loose window is not automatically fixed to one delay:

```text
SVA → expression graph ────┐
  └→ Spectra controller ────┴→ rtl_inference → RTL → PPA mapping/selection
```

```sh
# Inference alone: no Yosys or PPA search.
./zig-out/bin/formiyosys examples/counter.sva \
  -o build/counter-inferred --reset sync-high

# Prepare inferred RTL candidates first, then evaluate/select them.
./zig-out/bin/formiyosys examples/counter.sva \
  -o build/counter-ppa --reset sync-high --ppa
```

`inference_report.json` records state reduction and recognized structure without
area measurements. `ppa_report.json` separately records mapping measurements
and the selected inferred candidate. Inference currently recognizes strict
unconditional counter cycles, verified scalar delay lines, register networks
with residual control, and packed-word arithmetic datapaths. PPA uses generic
cell-count/depth proxies, with physical timing and power unmeasured. See [the stage description](reports/ppa-selection.md).

```sh
./zig-out/bin/formiyosys examples/delay_pipeline.sva \
  -o build/delay-pipeline --reset sync-high
```

Here `req |-> ##4 gnt` proposes a four-stage delay line. A replacement is emitted
only if its outputs and next-state mapping match the selected controller on
all reachable states and inputs. A constant-high grant controller satisfies the
same assertion but fails that equivalence check and remains an FSM.

`src/register_inference.zig` recovers constant, copy, inversion, and conditional
hold/load updates from the selected controller. Registers whose updates depend
on each other are recovered together; unresolved state remains a smaller
controller. This also finds hidden shift-register stages and enabled pipelines.
Every reachable transition, output expression, and reset mapping is checked.

| Example | Recovered structure |
| --- | --- |
| [Two-word pipeline](examples/inferred_pipeline.sva) | Four register bits; no FSM |
| [Hidden pipeline stages](examples/inferred_hidden_pipeline.sva) | Four register bits; no FSM |
| [Hold/load register](examples/inferred_hold_load.sva) | Two register bits with enable; nonzero reset |
| [Enabled pipeline](examples/inferred_enabled_pipeline.sva) | Two shift-register bits that hold during stalls |
| [Mixed control and data](examples/inferred_mixed_control.sva) | Three recovered register bits plus a two-state controller |

```sh
./zig-out/bin/formiyosys examples/inferred_hidden_pipeline.sva \
  -o build/hidden-pipeline-demo --reset sync-high --yosys
python3 test/test_register_inference.py
```

All five examples pass RTL and mapped-netlist simulation; their generated RTL
and netlists also pass Yosys sequential-equivalence checks against references.
See [the register-inference report](reports/register-inference.md) for artifacts,
proof scope, and reproduction. This is bounded Boolean update recovery, not a
general arithmetic scheduler; incomplete input domains and unsupported update
shapes retain the existing FSM fallback.

Word-level datapath recovery is spatial inference, implemented in
`src/spatial_inference.zig` using the unsigned expression IR in `src/word_ir.zig`.
Packed groups propose word registers; exhaustive checks against the selected
controller verify their updates, outputs, state encoding, and reset. It recovers
modular addition/subtraction, bitwise updates, and conditional load/hold or
saturation with comparison outputs. The first pass requires a complete word
state cover; unsupported cases fall back to Boolean/residual-control inference.

| SVA example | Recovered word datapath |
| --- | --- |
| [Enabled counter](examples/spatial_counter.sva) | Three-bit `count + en`, reset to 2 |
| [Loadable counter](examples/spatial_load_counter.sva) | Two-bit `load ? data : count + 1` |
| [Accumulator](examples/spatial_accumulator.sva) | Three-bit `sum + data`, asynchronous active-low reset |
| [Saturating counter](examples/spatial_saturating_counter.sva) | Increment until 7, with `done` comparison |

```sh
./zig-out/bin/formiyosys examples/spatial_accumulator.sva \
  -o build/spatial-inference/spatial_accumulator --reset async-low \
  --reset-name rst_n --yosys
python3 -m unittest discover -s test -p test_spatial_inference.py
python3 test/test_spatial_equivalence.py
```

All four pass RTL/netlist simulation and Yosys sequential equivalence.
See [spatial inference results and limits](reports/spatial-inference.md).

Inference shares a bounded template cache across controller candidates and saves
it as `rtl_templates.json`. To reuse templates across runs:

```sh
./zig-out/bin/formiyosys examples/delay_pipeline.sva \
  -o build/delay-cached --reset sync-high \
  --template-cache build/rtl-templates.json
```

The cache is seeded from `src/inference_library.zig`: zero/one, copy, invert,
mux, hold/load, delay-line, and enabled delay-line templates. Templates are
parameterized by width and stage count and contain structural IR, not signal
names or controller results. Register recovery uses the primitive definitions;
the scalar-delay matcher uses the pipeline definition. `|-> ##4` / `|=> ##3`
still share the same normalized delay shape.

Every use remains checked against the current controller. Existing delay-only
cache files load and gain the starter library. Audits report `library_hits`,
`library_misses`, `library_entries`, and `library_validations` alongside the
legacy delay-cache counters. Word templates additionally report `word_hits`,
`word_misses`, `word_entries`, and `word_validations`. No result/proof cache or general LTL-equivalence
search is performed. See [the starter library and tests](reports/inference-library.md).

Validated strategy reuse automatically checks the output directory; `--incremental-from PREVIOUS_OUTPUT` overrides its source.
The original Spectra model checker checks the prior strategy against the new
contract, including justice and environment completeness. Verified strategies
skip synthesis; incompatible, invalid, missing, or inconclusive artifacts fall
back to fresh synthesis. Conversion/inference/PPA still run normally. Every run
writes `controller_manifest.json` and `incremental_report.json`.

```sh
./zig-out/bin/formiyosys examples/incremental_base.sva \
  -o build/inc-base --reset sync-high
./zig-out/bin/formiyosys examples/incremental_relaxed.sva \
  -o build/inc-relaxed --reset sync-high --incremental-from build/inc-base
```

This currently requires matching BDD domains/order and no generated model
auxiliaries. It revalidates an existing strategy rather than incrementally
updating winning regions. See [reuse behavior, limits, and tests](reports/incremental-synthesis.md).

Measured Spectra runtime and BDD-size comparisons for fixed delays, loose windows,
and explicit alternatives are in [the delay runtime report](reports/spectra-delay-runtime.md).

Language references: [IEEE 1800-2017, public copy](https://fpga.mit.edu/6205/_static/F25/documentation/1800-2017.pdf),
[Spectra language paper](https://link.springer.com/article/10.1007/s10270-021-00868-z),
[Spectra CLI](https://github.com/SpectraSynthesizer/spectra-cli).

[Serial sequence detector](examples/sequence_detector.sva) specifies exactly when
the last eight samples equal `8'b11100010` (MSB first), using `$past` and Boolean
equality. It permits arbitrary input traffic and requires `detected` to be low
on nonmatches. The Mealy output includes the current sample; synchronous reset
discards partial matches. Zero-valued prehistory prevents startup matches.

```sh
./zig-out/bin/formiyosys examples/sequence_detector.sva \
  -o build/sequence-detector --reset sync-high --yosys
python3 test/test_sequence_detector.py
```

With default inference enabled, this produces an eight-state FSM (three state
bits), reduced from 257 controller states. `inference_report.json` records
`encoding: "fsm"` and `optimized_state_count: 8`; `mapping.log` independently
records Yosys FSM extraction and one-hot recoding. The regression checks that
evidence and simulates both RTL and mapped netlist against a shift-history
reference over all 4,096 twelve-bit streams, continuous traffic, and resets
after every proper pattern prefix.

[Programmable detector](examples/programmable_sequence_detector.sva) loads an
arbitrary eight-bit `pattern_in` when `load` is sampled high. Loading clears the
eight-bit sample window and fill counter; subsequent cycles shift in `serial`
MSB first. `detected` compares the captured window with the stored pattern only
after eight samples, preventing false matches on startup or after reload.
Matches can overlap, including consecutive matches for all-zero/all-one patterns.

```sh
./zig-out/bin/formiyosys examples/programmable_sequence_detector.sva \
  -o build/programmable-sequence-detector --reset sync-high --yosys
python3 test/test_programmable_sequence_detector.py
```

The exported model contains 64 encoded bits: 10 environment bits, 21 design
bits, 32 past-time auxiliaries, and one synthesis auxiliary. The symbolic path
extracts next-state/output functions directly from its BDDs, preserving the
backend's variable ordering and avoiding valuation/state enumeration. A separate
certificate check substitutes those functions into the original initial and
transition relations and verifies that they satisfy each relation on its full
environment domain. Invalid or circular functions are rejected. Extraction and
certificate checking each use a default BDD budget of 500,000 nodes per manager.
Use `--symbolic-node-budget N` to change both budgets for a run. External-command
log capture permits 64 MiB to accommodate the verbose Java backend.

`inference_report.json` records `encoding: "symbolic_register_network"`, with
state counts `null` because states were not enumerated. The audit records
`model_bits: 64` and `enumeration_performed: false`, together with the symbolic
certificate. Yosys extracts no FSM and maps this example to 30 flip-flops. Both
RTL and mapped netlist pass all 256 patterns against all 256 eight-bit windows,
continuously changing the unloaded pattern input, overlapping `10101010`
matches, consecutive all-zero matches, reloads during partial matches, and reset.

The source describes 16 pattern/window data bits plus a four-bit saturating
fill counter. The larger-model path currently emits Boolean register functions
and retains temporal/controller bookkeeping; it does **not** yet recover that
ideal 20-register word-level datapath. The measured result is 30 flip-flops and
no enumerated control FSM. Small-model word/register template inference remains
available through the enumeration path.

The symbolic path can also schedule fixed-latency feed-forward logic across
register stages. Exact delays from 2 through 8 in the source propose a schedule.
The scheduler checks that the selected controller's observed outputs are zero
through startup and then depend only on the input sample at that fixed offset.
It splits the recovered Boolean logic by depth and registers values that cross
stage boundaries. The audit records `encoding: "scheduled_pipeline"` and
`pipeline_stages`. Designs that fail the equivalence check or exceed the BDD
budget for scheduling keep their original controller encoding.
