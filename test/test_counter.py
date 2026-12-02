#!/usr/bin/env python3
# @file : test/test_counter.py
# @brief : Test counter regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Check vector counter synthesis, reset, rollover, and mapped simulation."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
from pipeline import ROOT, synthesize

os.chdir(ROOT)
env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")


# @brief : Renamed.
def renamed(source, module, name, target):
    text, count = re.subn(r"\bmodule\s+" + re.escape(module) + r"\b", "module " + name, source.read_text(), count=1)
    assert count == 1
    target.write_text(text)
    return target


with tempfile.TemporaryDirectory(prefix="sva-counter-test-") as temporary:
    tmp = Path(temporary)
    out = tmp / "synthesis"
    rtl = synthesize(ROOT / "examples/counter.sva", out, "sync-high", yosys=True)
    module = "Counter"
    data = json.loads((out / f"{module}.netlist.json").read_text())
    cells = data["modules"][module]["cells"]
    assert cells
    counts = {"cells": len(cells), "flip_flops": sum("DFF" in cell["type"] for cell in cells.values())}
    files = [
        renamed(rtl, module, "CounterRTL", tmp / "CounterRTL.sv"),
        renamed(out / f"{module}.netlist.v", module, "CounterNetlist", tmp / "CounterNetlist.v"),
    ]
    tb = tmp / "tb.sv"
    tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1;
    wire [2:0] a_x, b_x;
    CounterRTL a(.clk, .rst, .x(a_x));
    CounterNetlist b(.clk, .rst, .x(b_x));
    logic [2:0] expected = 0;
    task automatic check(input integer cycle);
        if (a_x !== expected || b_x !== expected)
            $fatal(1, "counter value at cycle %0d: RTL=%h netlist=%h expected=%h", cycle, a_x, b_x, expected);
    endtask
    initial begin
        #1; clk = 1; #1; clk = 0; rst = 0;
        for (integer t=0; t<67; t++) begin
            #1; check(t);
            expected = expected + 1'b1;
            clk = 1; #1; clk = 0;
        end
        #1; check(67);
        rst = 1; #1; clk = 1; #1; clk = 0;
        expected = 0; check(68);
        rst = 0;
        for (integer t=0; t<20; t++) begin
            #1; check(69+t);
            expected = expected + 1'b1;
            clk = 1; #1; clk = 0;
        end
        $display("PASS: vector x[2:0], 87 running samples plus reset check, rollover, synchronous reset from 3, RTL/netlist; Yosys cells=%0d flops=%0d", CELL_COUNT, FF_COUNT);
        $finish;
    end
endmodule
'''.replace("CELL_COUNT", str(counts["cells"])).replace("FF_COUNT", str(counts["flip_flops"])))
    subprocess.run(["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir", str(tmp / "obj"), "-o", "simulate", str(tb), *(str(p) for p in files)], cwd=ROOT, env=env, check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    simulation = subprocess.run([str(tmp / "obj/simulate")], cwd=ROOT, env=env, check=True, capture_output=True, text=True)
    simulation_pass = next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:"))
    report = f"{simulation_pass}\n"
    Path("test/results/counter.log").write_text(report)
    print(report, end="")
