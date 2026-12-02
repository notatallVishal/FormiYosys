# Formiyosys

## How to build

Requires Zig 0.17. Java and Verilator must be on `PATH` to run synthesis.
Place `spectra-cli.jar` in the repository root, or supply `--jar PATH`.
Strategy reuse also requires `javac`; netlist generation and PPA search require Yosys.

From the repository root:

```sh
zig build
```

## How to run

```sh
./zig-out/bin/formiyosys examples/counter.sva --reset sync-high
```

Outputs are written to `./frys-out`. Add `--yosys` to generate a mapped netlist,
or use `-o DIR` to select another output directory.

## --help

```sh
./zig-out/bin/formiyosys --help
```

```text
Usage: formiyosys INPUT.sva --reset MODE [options]

Synthesize with Java Spectra and infer datapaths by default.
  -o, --output-dir DIR     Output and incremental cache (default: ./frys-out)
  --yosys                 Also generate and lint a Yosys netlist
  --yosys-no-fsm          Preserve binary encoding (requires --yosys)
  --ppa                   Search inferred controllers and Yosys mappings
  --ppa-candidates N      Mapping budget, 1 through 128 (default: 24)
  --ppa-seed N            Initial unsigned 64-bit seed (default: 0)
  --ppa-objective NAME    area|depth (default: area)
  --no-infer-datapath     Disable datapath inference and state reduction
  --reset MODE            sync-high|sync-low|async-high|async-low
  --reset-name NAME       Override rst/rst_n
  --jar PATH              Spectra CLI JAR (default: spectra-cli.jar)
  --template-cache PATH   Share validated RTL templates between runs
  --incremental-from DIR  Verify and reuse a previous strategy when valid
  --timeout SECONDS       Deadline per external command (default: 60)
  --symbolic-node-budget N  BDD nodes per symbolic operation manager (default: 500000)
  --top MODULE            Top module for full-SVA project resolution
  --instance PATH         Selected controller interface (default: top)
  --source FILE           Additional full-SVA source (repeatable)
  --include-dir DIR       Preprocessor include directory (repeatable)
  --define NAME[=VALUE]    Preprocessor definition (repeatable)
  -h, --help              Show this help
```
