#!/usr/bin/env python3
# @file : test/test_spatial_equivalence.py
# @brief : Test spatial equivalence regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Yosys sequential equivalence checks for spatial word datapaths.

Generate artifacts first with --infer-datapath --yosys; the test compares both
RTL and mapped netlists against behavioral references using equiv_induct.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
CASES = {
    "SpatialCounter": """module gold(input clk,rst,en, output reg [2:0] count);
always @(posedge clk) if(rst) count<=3'd2; else count<=count+en;
endmodule""",
    "SpatialLoadCounter": """module gold(input clk,rst,load,input [1:0] data, output reg [1:0] count);
always @(posedge clk) if(rst) count<=2'd1; else count<=load?data:count+2'd1;
endmodule""",
    "SpatialAccumulator": """module gold(input clk,rst_n,input [1:0] data, output reg [2:0] sum);
always @(posedge clk or negedge rst_n) if(!rst_n) sum<=0; else sum<=sum+data;
endmodule""",
    "SpatialSaturatingCounter": """module gold(input clk,rst, output reg [2:0] count, output done);
always @(posedge clk) if(rst) count<=0; else if(count!=7) count<=count+1'b1;
assign done=(count==7);
endmodule""",
}
STEMS = {"SpatialCounter": "spatial_counter", "SpatialLoadCounter": "spatial_load_counter",
         "SpatialAccumulator": "spatial_accumulator", "SpatialSaturatingCounter": "spatial_saturating_counter"}


# @brief : Main.
def main():
    if not shutil.which("yosys"):
        raise SystemExit("yosys is required")
    artifacts = ROOT / "build/spatial-inference"
    failed = False
    with tempfile.TemporaryDirectory(prefix="spatial-equivalence-") as tmp:
        work = Path(tmp)
        for module, reference in CASES.items():
            stem = STEMS[module]
            for suffix in (".sv", ".netlist.v"):
                source = artifacts / stem / (module + suffix)
                if not source.is_file():
                    print(f"FAIL {module}{suffix}: missing {source}; generate artifacts first")
                    failed = True
                    continue
                (work / "gold.sv").write_text(reference)
                shutil.copyfile(source, work / "gate.sv")
                (work / "check.ys").write_text(f"""read_verilog -sv gold.sv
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
""")
                result = subprocess.run(["yosys", "-s", "check.ys"], cwd=work, text=True, capture_output=True, timeout=60)
                if result.returncode:
                    print(f"FAIL {module}{suffix}\n{result.stdout}\n{result.stderr}")
                    failed = True
                else:
                    print(f"PASS {module}{suffix}")
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
