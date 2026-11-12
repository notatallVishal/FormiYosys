# Formal Synthesis of GR(1) SystemVerilog Assertions (MVP)

This end-to-end toolchain produces netlists from SystemVerilog Assertion specification. In it's current state, it's a proof of concept, primarily coded up in Codex.

Specifications are defined in `assume` and `assert` statements. The MVP supports the following verified GR(1) templates and constructs:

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
* Existing history-helper registers: constant scalar initialization and one unconditional `always_ff @(posedge clk)` update per helper. General procedural blocks and user-defined function translation remain outside the MVP.

Only verified GR(1) templates and operator placements are accepted; arbitrary nesting is rejected early. Assumptions constrain inputs and deterministic input history, not system-owned outputs or locals. Temporal/repetition bounds are limited to 8, and RTL extraction supports at most 12 total encoded controller bits, including auxiliary state.

These then get parsed into Spectra language, which is the main synthesis tool used for this minimal product. Spectra's outputs are BDDs and state machines, which then need to be transformed into SystemVerilog.
This new SystemVerilog gets turned into netlist via Yosys.

Language references: [IEEE 1800-2017, public copy](https://fpga.mit.edu/6205/_static/F25/documentation/1800-2017.pdf),
[Spectra language paper](https://link.springer.com/article/10.1007/s10270-021-00868-z),
[Spectra CLI](https://github.com/SpectraSynthesizer/spectra-cli).
