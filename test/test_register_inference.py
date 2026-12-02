#!/usr/bin/env python3
# @file : test/test_register_inference.py
# @brief : Test register inference regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""End-to-end checks for inferred register networks and residual control."""
import json
import copy
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")
sys.path.insert(0, str(ROOT / "src"))
from pipeline import synthesize
from controller_audit import validate_audit


# @brief : Run.
def run(*args, cwd=ROOT):
    return subprocess.run([str(arg) for arg in args], cwd=cwd, env=ENV,
                          capture_output=True, text=True, timeout=240)


# @type RegisterNetworkInference : Register network inference.
class RegisterNetworkInference(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        required = ("zig", "java", "verilator")
        if any(not shutil.which(tool) for tool in required) or not (ROOT / "spectra-cli.jar").is_file():
            raise unittest.SkipTest("Zig, Java, Verilator, and the Java Spectra oracle are required")
        cls.tmp = tempfile.TemporaryDirectory(prefix="register-network-inference-")
        cls.work = Path(cls.tmp.name)

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "tmp"):
            cls.tmp.cleanup()

    # @brief : Synthesize.
    def synthesize(self, stem, module, reset="sync-high"):
        out = self.work / stem
        result = synthesize(ROOT / "examples" / (stem + ".sva"), out,
                                     reset, timeout=180, yosys=bool(shutil.which("yosys")),
                                     infer_datapath=True)
        self.assertTrue((out / (module + ".sv")).is_file(), result)
        report = json.loads((out / "inference_report.json").read_text())
        candidates = [c for c in report["candidates"] if c.get("encoding") == "register_network"]
        self.assertTrue(candidates, report)
        audit = json.loads((out / candidates[0]["audit"]).read_text())
        return out, audit

    # @brief : Simulate.
    def simulate(self, out, module, tb):
        tb_path = self.work / (module + "_tb.sv")
        tb_path.write_text(tb)
        rtl = out / (module + ".sv")
        obj = self.work / (module + "_obj")
        built = run("verilator", "--binary", "--timing", "-Wno-WIDTHTRUNC", "--top-module", "tb",
                    "--Mdir", obj, "-o", "simulate", tb_path, rtl)
        self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
        sim = run(obj / "simulate", cwd=self.work)
        self.assertEqual(sim.returncode, 0, sim.stdout + sim.stderr)
        self.assertIn("PASS", sim.stdout)
        if shutil.which("yosys"):
            mapped = out / (module + ".netlist.v")
            self.assertTrue(mapped.is_file())
            mapped_obj = self.work / (module + "_mapped_obj")
            built = run("verilator", "--binary", "--timing", "-Wno-WIDTHTRUNC", "--top-module", "tb",
                        "--Mdir", mapped_obj, "-o", "simulate", tb_path, mapped)
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            sim = run(mapped_obj / "simulate", cwd=self.work)
            self.assertEqual(sim.returncode, 0, sim.stdout + sim.stderr)
            self.assertIn("PASS", sim.stdout)

    # @brief : Test pipeline data registers have no residual control.
    def test_pipeline_data_registers_have_no_residual_control(self):
        out, audit = self.synthesize("inferred_pipeline", "InferredPipeline")
        network = audit["optimization"]["register_network"]
        self.assertEqual(network["residual_state_count"], 1, network)
        self.assertTrue(network["registers"], network)
        self.simulate(out, "InferredPipeline", '''module tb;
logic clk=0, rst=1; logic [1:0] data=0; wire [1:0] stage0,stage1;
InferredPipeline dut(.clk,.rst,.data,.stage0,.stage1);
logic [1:0] e0=0,e1=0;
initial begin #1; clk=1; #1; clk=0; rst=0;
for(integer i=0;i<80;i++) begin data=(i*3+i/5)%4; #1;
if(stage0!==e0 || stage1!==e1) $fatal(1,"pipeline mismatch at %0d",i);
clk=1; #1; clk=0; e1=e0; e0=data; end
$display("PASS pipeline"); $finish; end endmodule
''')

    # @brief : Test hold load data registers have no residual control.
    def test_hold_load_data_registers_have_no_residual_control(self):
        out, audit = self.synthesize("inferred_hold_load", "InferredHoldLoad")
        network = audit["optimization"]["register_network"]
        self.assertEqual(network["residual_state_count"], 1, network)
        self.assertTrue(network["registers"], network)
        self.simulate(out, "InferredHoldLoad", '''module tb;
logic clk=0, rst=1, en=0; logic [1:0] data=0; wire [1:0] q;
InferredHoldLoad dut(.clk,.rst,.en,.data,.q); logic [1:0] expected=2'b10;
initial begin #1; clk=1; #1; clk=0; rst=0;
for(integer i=0;i<96;i++) begin rst=(i==41); en=(i%4!=1); data=(i*7+i/3)%4; #1;
if(q!==expected) $fatal(1,"hold/load mismatch at %0d",i);
clk=1; #1; clk=0; if(rst) expected=2'b10; else if(en) expected=data; end
$display("PASS hold/load"); $finish; end endmodule
''')

    # @brief : Test enabled two stage pipeline holds during stalls.
    def test_enabled_two_stage_pipeline_holds_during_stalls(self):
        out, audit = self.synthesize("inferred_enabled_pipeline", "InferredEnabledPipeline")
        network = audit["optimization"]["register_network"]
        self.assertEqual(network["residual_state_count"], 1, network)
        self.assertEqual(len(network["registers"]), 2, network)
        self.simulate(out, "InferredEnabledPipeline", '''module tb;
logic clk=0, rst=1, en=0, data=0; wire stage0,stage1;
InferredEnabledPipeline dut(.clk,.rst,.en,.data,.stage0,.stage1);
logic e0=0,e1=0;
initial begin #1; clk=1; #1; clk=0; rst=0;
for(integer i=0;i<120;i++) begin en=(i%7!=2 && i%7!=3); data=(i*19+i/5)%2; #1;
if(stage0!==e0 || stage1!==e1) $fatal(1,"enabled pipeline mismatch at %0d",i);
clk=1; #1; clk=0; if(en) begin e1=e0; e0=data; end end
$display("PASS enabled pipeline stalls"); $finish; end endmodule
''')

    # @brief : Test hidden pipeline stages are recovered.
    def test_hidden_pipeline_stages_are_recovered(self):
        out, audit = self.synthesize("inferred_hidden_pipeline", "InferredHiddenPipeline")
        network = audit["optimization"]["register_network"]
        self.assertEqual(network["residual_state_count"], 1, network)
        self.assertEqual(len(network["registers"]), 4, network)
        self.simulate(out, "InferredHiddenPipeline", '''module tb;
logic clk=0, rst=1; logic [1:0] data=0; wire [1:0] q;
InferredHiddenPipeline dut(.clk,.rst,.data,.q);
logic [1:0] e0=0,e1=0;
initial begin #1; clk=1; #1; clk=0; rst=0;
for(integer i=0;i<100;i++) begin data=(i*11+i/4)%4; #1;
if(q!==e1) $fatal(1,"hidden pipeline mismatch at %0d",i);
clk=1; #1; clk=0; e1=e0; e0=data; end
$display("PASS hidden pipeline stages"); $finish; end endmodule
''')

    # @brief : Test mixed control is partially recovered and simulates.
    def test_mixed_control_is_partially_recovered_and_simulates(self):
        out, audit = self.synthesize("inferred_mixed_control", "InferredMixedControl", "async-high")
        network = audit["optimization"]["register_network"]
        optimized = len(network["state_values"])
        self.assertGreater(network["residual_state_count"], 1, network)
        self.assertLess(network["residual_state_count"], optimized, network)
        self.assertTrue(network["registers"], network)
        self.simulate(out, "InferredMixedControl", '''module tb;
logic clk=0, rst=1, data=0; wire q; wire [2:0] mode;
InferredMixedControl dut(.clk,.rst,.data,.q,.mode);
logic expected_q=0; logic [2:0] expected_mode=0;
initial begin #1; clk=1; #1; clk=0; rst=0;
for(integer i=0;i<96;i++) begin
if(i==41) begin rst=1; expected_q=0; expected_mode=0; #1;
if(q!==expected_q || mode!==expected_mode) $fatal(1,"asynchronous reset mismatch"); rst=0; #1; end
data=(i*13+i/7)%2; #1;
if(q!==expected_q || mode!==expected_mode) $fatal(1,"mixed-control mismatch at %0d",i);
clk=1; #1; clk=0; expected_q=expected_mode[0]?data:expected_q; expected_mode=expected_mode+1'b1; end
$display("PASS mixed-control"); $finish; end endmodule
''')
        observed_names = {field["name"] for field in audit["fields"] if not field["env"]}
        base = audit["optimization"]["register_network"]

        altered = copy.deepcopy(audit)
        regs = altered["optimization"]["register_network"]["registers"]
        for reg in regs:
            reset = reg["reset"]
            reg["update"] = {"condition": None,
                              "then_value": {"kind": "constant", "index": 1 - reset, "invert": False},
                              "else_value": None}
            try:
                validate_audit(altered, observed_names)
            except ValueError:
                break
            altered = copy.deepcopy(audit)
            regs = altered["optimization"]["register_network"]["registers"]
        else:
            self.fail("validator accepted all constant register-update corruptions")

        output = next(item for item in base["outputs"] if item["expression"] is not None)
        # Choose the expected bit on the first transition, then force the opposite constant.
        first_value = audit["optimized_edges"][0]["valuation"]
        opposite = 1 - ((first_value >> output["offset"]) & 1)
        altered = copy.deepcopy(audit)
        corrupted_output = next(item for item in altered["optimization"]["register_network"]["outputs"]
                                if item["offset"] == output["offset"])
        corrupted_output["expression"] = {"condition": None,
                                           "then_value": {"kind": "constant", "index": opposite, "invert": False},
                                           "else_value": None}
        with self.assertRaises(ValueError):
            validate_audit(altered, observed_names)

        values, residual = base["state_values"], base["residual_states"]
        same_data = next((i, j) for i in range(len(values)) for j in range(i + 1, len(values))
                         if values[i] == values[j] and residual[i] != residual[j])
        altered = copy.deepcopy(audit)
        altered["optimization"]["register_network"]["residual_states"][same_data[1]] = residual[same_data[0]]
        with self.assertRaises(ValueError):
            validate_audit(altered, observed_names)


if __name__ == "__main__":
    unittest.main()
