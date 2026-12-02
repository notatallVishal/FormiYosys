#!/usr/bin/env python3
# @file : test/test_spatial_inference.py
# @brief : Test spatial inference regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""End-to-end tests for inferred word arithmetic and muxed datapaths."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))
from pipeline import synthesize
from controller_audit import validate_audit

CASES = {
    "spatial_counter": ("SpatialCounter", "sync-high", "rst", {"count": 3}),
    "spatial_load_counter": ("SpatialLoadCounter", "sync-high", "rst", {"count": 2}),
    "spatial_accumulator": ("SpatialAccumulator", "async-low", "rst_n", {"sum": 3}),
    "spatial_saturating_counter": ("SpatialSaturatingCounter", "sync-high", "rst", {"count": 3}),
}


# @type SpatialInference : Spatial inference.
class SpatialInference(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        if any(not shutil.which(tool) for tool in ("zig", "java", "verilator")) or not (ROOT / "spectra-cli.jar").is_file():
            raise unittest.SkipTest("Zig, Java, Verilator, and the Java Spectra oracle are required")
        cls.tmp = tempfile.TemporaryDirectory(prefix="spatial-inference-")
        cls.work = Path(cls.tmp.name)
        cls.outputs = {}
        for stem, (module, reset, reset_name, widths) in CASES.items():
            out = cls.work / stem
            synthesize(ROOT / "examples" / f"{stem}.sva", out, reset,
                                reset_name=reset_name, timeout=240,
                                yosys=bool(shutil.which("yosys")), infer_datapath=True)
            report = json.loads((out / "inference_report.json").read_text())
            candidate = next(c for c in report["candidates"] if c.get("encoding") == "word_datapath")
            audit = json.loads((out / candidate["audit"]).read_text())
            cls.outputs[stem] = (out, module, audit)

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "tmp"):
            cls.tmp.cleanup()

    # @brief : Test word datapaths cover all four examples.
    def test_word_datapaths_cover_all_four_examples(self):
        for stem, (module, _, _, widths) in CASES.items():
            with self.subTest(stem=stem):
                out, actual_module, audit = self.outputs[stem]
                self.assertEqual(actual_module, module)
                network = audit["optimization"]["word_network"]
                self.assertEqual(len(network["words"]), 1, network)
                self.assertEqual(network["words"][0]["width"], next(iter(widths.values())), network)
                self.assertEqual(len(network["state_values"]), audit["optimization"]["optimized_state_count"], network)
                self.assertNotIn("typedef enum", (out / f"{module}.sv").read_text())
                self.assertIn("+", (out / f"{module}.sv").read_text())
                self.assertTrue((out / f"{module}.netlist.v").is_file() if shutil.which("yosys") else True)

    # @brief : Test audit mutations are rejected.
    def test_audit_mutations_are_rejected(self):
        for stem, (module, _, _, _) in CASES.items():
            with self.subTest(stem=stem):
                _, _, audit = self.outputs[stem]
                output_offsets = {entry["offset"] for entry in audit["optimization"]["word_network"]["outputs"]}
                names = {field["name"] for field in audit["fields"]
                         if not field["env"] and field["offset"] in output_offsets}
                validate_audit(audit, names)
                mutations = []
                changed = json.loads(json.dumps(audit))
                network = changed["optimization"]["word_network"]
                update = network["words"][0]["update"]
                node = network["nodes"][update]
                node["op"] = "sub" if node["op"] == "add" else "add"
                mutations.append(changed)
                changed = json.loads(json.dumps(audit))
                changed["optimization"]["word_network"]["words"][0]["width"] += 1
                mutations.append(changed)
                changed = json.loads(json.dumps(audit))
                changed["optimization"]["word_network"]["outputs"][0]["offset"] += 1
                mutations.append(changed)
                changed = json.loads(json.dumps(audit))
                values = changed["optimization"]["word_network"]["state_values"]
                values[1] = values[0]
                mutations.append(changed)
                for invalid in mutations:
                    with self.assertRaises((ValueError, KeyError, IndexError)):
                        validate_audit(invalid, names)

    # @brief : Test generated rtl matches reference with reset and rollover.
    def test_generated_rtl_matches_reference_with_reset_and_rollover(self):
        reference = {
            "spatial_counter": """module Gold(input logic clk,rst,en, output logic [2:0] count); always @(posedge clk) if(rst) count<=3'd2; else count<=count+en; endmodule""",
            "spatial_load_counter": """module Gold(input logic clk,rst,load,input logic [1:0] data, output logic [1:0] count); always @(posedge clk) if(rst) count<=2'd1; else count<=load?data:count+2'd1; endmodule""",
            "spatial_accumulator": """module Gold(input logic clk,rst_n,input logic [1:0] data, output logic [2:0] sum); always @(posedge clk or negedge rst_n) if(!rst_n) sum<=0; else sum<=sum+data; endmodule""",
            "spatial_saturating_counter": """module Gold(input logic clk,rst, output logic [2:0] count, output logic done); always @(posedge clk) if(rst) count<=0; else if(count!=7) count<=count+1'b1; assign done=(count==7); endmodule""",
        }
        for stem, (module, reset, reset_name, widths) in CASES.items():
            with self.subTest(stem=stem):
                out, _, _ = self.outputs[stem]
                ports = {"spatial_counter": ".clk(clk),.rst(rst),.en(en),.count(a)",
                         "spatial_load_counter": ".clk(clk),.rst(rst),.load(load),.data(data),.count(a)",
                         "spatial_accumulator": ".clk(clk),.rst_n(rst_n),.data(data),.sum(a)",
                         "spatial_saturating_counter": ".clk(clk),.rst(rst),.count(a),.done(done_a)"}[stem]
                gold_ports = ports.replace(".count(a)", ".count(b)").replace(".sum(a)", ".sum(b)").replace("done_a", "done_b")
                width = next(iter(widths.values()))
                dut_signals = f"logic clk=0,rst=1,en=0,load=0,rst_n=0; logic [1:0] data=0; wire [{width-1}:0] a,b; wire done_a,done_b;"
                compare = "a!==b" + (" || done_a!==done_b" if stem == "spatial_saturating_counter" else "")
                tb = f"""module tb; {dut_signals}
{module} dut({ports}); Gold gold({gold_ports});
initial begin #1; clk=1; #1; clk=0; rst=0; rst_n=1;
for(integer i=0;i<180;i=i+1) begin
 en=(i%3!=0); load=(i%5==2); data=(i*7+i/3)%4;
 if(i==73) begin rst=1; rst_n=0; #1; clk=1; #1; clk=0; if({compare}) $fatal(1,"reset mismatch"); rst=0; rst_n=1; end
 #1; if({compare}) $fatal(1,"mismatch at %0d",i); clk=1; #1; clk=0;
end $display("PASS {stem}"); $finish; end endmodule
{reference[stem]}
"""
                tb_file = self.work / f"{stem}_tb.sv"
                tb_file.write_text(tb)
                rtl_sources = [out / f"{module}.sv"]
                if shutil.which("yosys"):
                    rtl_sources.append(out / f"{module}.netlist.v")
                for variant, rtl in enumerate(rtl_sources):
                    obj = self.work / f"{stem}_obj_{variant}"
                    built = subprocess.run(["verilator", "--binary", "--timing", "-Wno-WIDTHTRUNC", "--top-module", "tb", "--Mdir", obj, "-o", "simulate", tb_file, rtl], cwd=self.work, text=True, capture_output=True)
                    self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
                    run = subprocess.run([obj / "simulate"], cwd=self.work, text=True, capture_output=True)
                    self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
                    self.assertIn("PASS", run.stdout)
