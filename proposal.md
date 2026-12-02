>[!idea] SystemVerilog Assertions to Spectra
>**Summary**: For this project, I propose a SystemVerilog synthesis tool that takes a subset of SystemVerilog Assertions (SVA) compatible with GR(1) synthesis and generates synthesizable RTL. The tool will first translate SVA into Linear Temporal Logic (LTL), then convert supported LTL properties into GR(1) specifications, potentially using auxiliary state variables for more complex temporal properties. These specifications will be transpiled into Spectra's input language and fed into the Spectra synthesizer, which checks realizability and generates a correct-by-construction finite-state controller. Finally, the resulting FSM will be translated into synthesizable SystemVerilog with explicit state registers, combinational next-state logic, and output logic. The goal is to allow hardware designers to describe desired behavior through formal assertions rather than manually implementing the corresponding control logic.
>
>*Research assisted with GPT-6*
# Background 
## SystemVerilog Assertions 

SystemVerilog Assertions (SVA) are a formal specification mechanism used along side the hardware description language SystemVerilog. They allow engineers to express requirements about hardware behavior, including relationships between signals across clock cycles.

SVA is primarily used in simulation and formal verification, where assertions check whether a hardware implementation satisfies its specification. This proposal instead uses those assertions as the input to hardware synthesis.

SVA supports two principal types of assertions:
- **Immediate assertions:** Check a Boolean condition at a particular execution point.
- **Concurrent assertions:** Express temporal relationships between signals, typically sampled at clock edges. ==🔴 These are the assertions that are important to synthesis. ==

For example:
```systemverilog
// A grant must correspond to a request.
assert property (@(posedge clk) gnt |-> req);

// A request must receive a grant next cycle.
assert property (@(posedge clk) req |=> gnt);
```

The operators `|->` and `|=>` describe overlapping and non-overlapping implications, respectively. For simple Boolean operands, they correspond to same-cycle and next-cycle requirements. These examples can be translated to LTL as:
$$\mathcal{G}(\texttt{gnt}\rightarrow \texttt{req})$$
$$\mathcal{G}(\texttt{req}\rightarrow X\texttt{gnt})$$

SVA additionally supports richer temporal properties, including bounded eventuality, unbounded eventuality, and until operators.

For example:

```systemverilog
// Grant must occur within 2–5 cycles of a request.
assert property (@(posedge clk)
    req |-> s_eventually [2:5] gnt);

// Every request must eventually receive a grant.
assert property (@(posedge clk)
    req |-> s_eventually gnt);

// Keep req asserted until grant occurs.
assert property (@(posedge clk)
    req s_until gnt);
```

These correspond to the LTL requirements:

$$
\mathcal G(\texttt{req}\rightarrow\mathcal F^{[2,5]}\texttt{gnt})  
$$
$$
\mathcal G(\texttt{req}\rightarrow\mathcal F\texttt{gnt})  
$$
$$
\mathcal G(\texttt{req}\ \mathcal U\ \texttt{gnt})  
$$
SVA also distinguishes between *assumptions*, *assertions*, and *coverage* properties. This is useful for reactive synthesis because it naturally separates environmental constraints from requirements imposed on the controller.

# Minimum Viable Product 

The MVP accepts a strict subset of standard SystemVerilog/SVA. `assume property (...)` explicitly classifies an assumption, and `assert property (...)` explicitly classifies a guarantee. The frontend will not infer or silently change these roles from input/output dependencies. It separately recognizes supported initial, safety, and justice forms and translates verified templates into GR(1); unsupported syntax or temporal combinations exit early rather than requiring general LTL-to-GR(1) conversion.

The MVP also supports fixed-width unsigned packed bitvectors, constant widths 1–8, arithmetic addition/subtraction, bitwise and comparison expressions, and sampled vector history. The frontend preserves SystemVerilog expression sizing while reducing expressions to Boolean GR(1) constraints. Generated RTL restores packed input/output ports. The explicit backend retains its 12-bit total encoded-domain limit, including hidden state; signed ports and general datapath operators remain outside this MVP.

The MVP accepts module-local `wire`, `bit`, and `logic` signals, including supported bitvectors, and resolves their references in SVA. These are hidden system-owned synthesis signals constrained by assertions, not inferred environment inputs. The MVP remains an SVA contract frontend, with its established restricted history-register helper exception. General module-scoped functions and procedural blocks are deferred beyond the MVP. References into instantiated child modules remain outside the synthesis subset; external implementation values can be abstracted as input ports constrained by explicit `assume property` statements.

These specifications feed Spectra for realizability checking and controller synthesis. A Zig backend translates the static symbolic controller into behavioral SystemVerilog with explicit state registers, combinational output/next-state logic, and a clocked state update. Reset timing and polarity are explicit backend inputs. Verilator compilation and simulation validate the generated RTL. This SVA-to-RTL stage is called **reactive synthesis**; the subsequent RTL-to-netlist stage is called **logic synthesis**. 

# Logic Synthesis with Yosys

Reactive synthesis refers to the SVA-to-controller-RTL stage. Logic synthesis refers to the RTL-to-netlist stage.

The generated behavioral SystemVerilog will feed Yosys for logic synthesis and netlist generation. This extends the flow to:

```text
Standard SVA subset → GR(1) / Spectra → controller → SystemVerilog RTL → Yosys → netlist
```

The SVA frontend will reject unsupported syntax and temporal forms before synthesis. Yosys will consume the generated RTL, rather than parse the original temporal assertion specifications. The RTL-to-netlist step will provide a baseline for checking synthesis compatibility and collecting logic/register counts. Technology-specific mapping can use a target FPGA flow or an ASIC Liberty cell library.

# Procedural and Function Normalization (Beyond MVP)

The full frontend can accept module-scoped functions, `always_comb`, and
`always_ff`, then translate supported procedural shapes into explicit assertion
constraints before GR(1) reduction. This is future synthesis work, separate from
the MVP's SVA input path. Syntax inventory already accepts these constructs;
current reduction rejects their unmodeled implementation semantics.

An initial extension can normalize acyclic combinational blocks into value
equalities while preserving blocking-assignment order, branches and defaults.
Clocked blocks can become next-cycle relations that preserve nonblocking updates,
clock/reset events, initialization, and expression widths. Pure functions can be
inlined with typed arguments and return values. Incomplete combinational
assignments, side effects, unsupported event control, and other unmodeled
semantics must fail explicitly rather than yield weakened constraints.

All such lowering stays inside the declaring module's scope, including its
internal nets. It must not infer assumptions from implementation dependencies or
follow child-module internals. Derived constraints must retain provenance back
to their source statements for review.

# PPA Optimization with Yosys (Stretch)

A separate stretch goal is to optimize the generated controller for power, performance, and area through Yosys integration. This includes comparing state encodings, removing redundant state, simplifying next-state/output logic, and evaluating alternative deterministic implementations permitted by the synthesized strategy. Optimization must preserve the assertion contract and the selected clock/reset behavior.

An initial generic-cell comparison is implemented: `--yosys-no-fsm` preserves the generated binary state encoding by disabling Yosys FSM passes. The response example maps to 14 cells and 3 flip-flops, compared with 20 cells and 7 flip-flops in the default flow. Both pass RTL/netlist simulation checks. This is a logic-size baseline, not a technology-specific PPA result; see `reports/state-encoding.md`.

Datapath inference runs once in `src/rtl_inference.zig`, called by
`src/spectra_to_sv.zig` during conversion, before PPA. The current inference pass
uses the original Spectra controller to derive validated RTL, including exact
Mealy state reduction, strict cycle-to-counter recognition, and verified scalar
delay-line reconstruction. Register-update recovery now also extracts hidden
pipeline stages, enabled shift registers, and hold/load words, leaving residual
control as a smaller FSM. Updates, outputs, and BOOT correspondence are checked
against the selected controller before emission; five examples pass RTL/netlist
simulation and Yosys sequential-equivalence checks. The frontend exports a typed SVA dependency graph
(`MODULE.sva.json`) alongside Spectra; inference uses its expression/temporal
structure to propose replacements and checks them against the selected strategy.
Spatial word inference now recovers unsigned modular arithmetic, conditional
load/hold, and saturating updates with comparison outputs. Packed groups guide
the search; every accepted word-state mapping and transition is verified against
the controller. Four examples pass RTL/netlist simulation and sequential
equivalence; see `reports/spatial-inference.md`. Partial word decomposition and
pipeline scheduling remain future work. It can run with
`--infer-datapath` without Yosys or PPA measurement. Only after inferred RTL
candidates exist does `--ppa` run mapping variants and compare generic cell-count
or gate-depth proxies. Its baseline is already inferred RTL. Structural
inference does not depend on those PPA scores.

The three-bit counter's inferred datapath maps to 7 cells and 3 flip-flops,
compared with 28 cells and 10 flip-flops for its historical raw FSM. That change
comes from inference; subsequent PPA evaluates the resulting implementations.
Physical area, delay, and power remain unmeasured. The stages retain separate
reports and artifacts; see `reports/ppa-selection.md`.

Experiments will compare optimized designs against the baseline RTL/netlist using the same target technology and timing constraints. Yosys cell/register counts provide an initial area proxy; meaningful timing and power comparisons require a cell library, clock constraints, and appropriate timing/power analysis. Placement and routing remain part of the broader physical-design stretch work below.

# Full Project (Stretch)

The final project would be an end-to-end flow from SVA to "netlist", provided a process design kit (PDK) for chip fabrication. This would involve:
* Full support for SVA
* SVA to LTL conversion.
* LTL to GR(1) conversion.
* Vacuity and realizability checks. 
* Synthesis to state machine controller or registered datapath.
* Placement and routing of datapath to wafer plane. 
* Power, performance, area (PPA) analysis. 


## Incremental strategy reuse

The MVP now supports `--incremental-from PREVIOUS_OUTPUT`: compile the changed
contract, validate every path of the previous symbolic strategy for GR(1)
correctness and environment completeness, then reuse it or fall back to fresh
Spectra synthesis. Integrity manifests and conservative BDD-layout checks guard
loading; justice regressions are tested. Conversion, inference, and PPA remain
separate downstream stages. Incremental winning-region updates and reuse of
mapped netlists remain future work; see `reports/incremental-synthesis.md`.
