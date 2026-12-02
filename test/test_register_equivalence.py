#!/usr/bin/env python3
# @file : test/test_register_equivalence.py
# @brief : Test register equivalence regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Prove generated RTL and netlists against reference designs with Yosys.

Generate each artifact with:
  ./zig-out/bin/formiyosys examples/STEM.sva -o build/register-inference/STEM --reset sync-high --yosys
Use --reset async-high for inferred_mixed_control.

Yosys equiv_induct proves convergence from matching prior outputs, not an
independent reset-reachability proof; the controller audit checks that separately.
"""
import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
CASES = {
    "inferred_pipeline": ("InferredPipeline", """module gold(input clk, rst, input [1:0] data, output reg [1:0] stage0, stage1);
always @(posedge clk) if (rst) begin stage0 <= 0; stage1 <= 0; end
else begin stage0 <= data; stage1 <= stage0; end
endmodule"""),
    "inferred_hidden_pipeline": ("InferredHiddenPipeline", """module gold(input clk, rst, input [1:0] data, output reg [1:0] q);
reg [1:0] hidden;
always @(posedge clk) if (rst) begin hidden <= 0; q <= 0; end
else begin hidden <= data; q <= hidden; end
endmodule"""),
    "inferred_hold_load": ("InferredHoldLoad", """module gold(input clk, rst, en, input [1:0] data, output reg [1:0] q);
always @(posedge clk) if (rst) q <= 2'b10; else if (en) q <= data;
endmodule"""),
    "inferred_enabled_pipeline": ("InferredEnabledPipeline", """module gold(input clk, rst, en, data, output reg stage0, stage1);
always @(posedge clk) if (rst) begin stage0 <= 0; stage1 <= 0; end
else if (en) begin stage0 <= data; stage1 <= stage0; end
endmodule"""),
    "inferred_mixed_control": ("InferredMixedControl", """module gold(input clk, rst, data, output reg q, output reg [2:0] mode);
always @(posedge clk or posedge rst) if (rst) begin q <= 0; mode <= 0; end
else begin mode <= mode + 1'b1; if (mode[0]) q <= data; end
endmodule"""),
}


# @brief : Main.
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=ROOT / "build/register-inference")
    args = parser.parse_args()
    if not shutil.which("yosys"):
        parser.error("yosys is required")
    artifacts = args.artifacts.resolve()
    failed = False
    with tempfile.TemporaryDirectory(prefix="register-equivalence-") as tmp:
        work = Path(tmp)
        for stem, (module, reference) in CASES.items():
            for suffix in (".sv", ".netlist.v"):
                source = artifacts / stem / (module + suffix)
                label = f"{stem}{suffix}"
                if not source.is_file():
                    print(f"FAIL {label}: missing {source}; generate artifacts first (see script docstring)")
                    failed = True
                    continue
                (work / "gold.sv").write_text(reference)
                shutil.copyfile(source, work / "gate.sv")
                script = f"""read_verilog -sv gold.sv
read_verilog -sv gate.sv
rename {module} gate
proc
opt
async2sync
opt
equiv_make gold gate equiv
hierarchy -top equiv
equiv_simple
equiv_induct -seq 8
equiv_status -assert
"""
                (work / "check.ys").write_text(script)
                result = subprocess.run(["yosys", "-s", "check.ys"], cwd=work, text=True, capture_output=True, timeout=30)
                if result.returncode:
                    print(f"FAIL {label}\n{result.stdout}\n{result.stderr}")
                    failed = True
                else:
                    print(f"PASS {label}")
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
