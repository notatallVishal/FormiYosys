#!/usr/bin/env python3
# @file : test/test_semantic_inference.py
# @brief : Test semantic inference regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Exercise typed SVA metadata and verified fixed-delay datapath inference."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from pipeline import CLI


ROOT = Path(__file__).resolve().parent.parent
JAR = ROOT / "spectra-cli.jar"
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")
sys.path.insert(0, str(ROOT / "src"))
from controller_audit import validate_audit


# @brief : Run.
def run(*args, cwd=ROOT):
    return subprocess.run([str(arg) for arg in args], cwd=cwd, env=ENV,
                          capture_output=True, text=True, timeout=180)


# @type SemanticMetadataAndInference : Semantic metadata and inference.
class SemanticMetadataAndInference(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        if not shutil.which("zig") or not shutil.which("java") or not JAR.is_file():
            raise unittest.SkipTest("Zig and the Java Spectra oracle are required")
        cls.tmp = tempfile.TemporaryDirectory(prefix="sva-semantic-inference-")
        cls.work = Path(cls.tmp.name)

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "tmp"):
            cls.tmp.cleanup()

    # @brief : Test frontend exports typed arithmetic dag and past.
    def test_frontend_exports_typed_arithmetic_dag_and_past(self):
        spectra, metadata = self.work / "counter.spectra", self.work / "counter.json"
        result = run("zig", "build-exe", "src/full_sva_to_spectra.zig",
                     "-femit-bin=" + str(self.work / "front"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        result = run(self.work / "front", ROOT / "examples/counter.sva", spectra,
                     "--metadata", metadata)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        data = json.loads(metadata.read_text())
        self.assertEqual(data["format_version"], 1)
        signals = {signal["name"]: signal for signal in data["signals"]}
        self.assertEqual(signals["x"]["width"], 3)
        self.assertTrue(signals["x"]["bits"])
        ops = {node["op"] for node in data["nodes"]}
        self.assertTrue({"+", "==", "$past"} <= ops, data["nodes"])

    # @brief : Test pipeline is verified and simulates four sample delay.
    def test_pipeline_is_verified_and_simulates_four_sample_delay(self):
        source = self.work / "delay.sva"
        source.write_text("""module ReqDelay(input bit clk, input bit req, output bit gnt);
    assert property (@(posedge clk) req |-> ##4 gnt);
endmodule
""")
        output = self.work / "delay-out"
        synthesis_args = [str(ROOT / "zig-out/bin/formiyosys"), source, "-o", output,
                          "--reset", "sync-high", "--infer-datapath", "--timeout", "120"]
        if shutil.which("yosys"):
            synthesis_args.append("--yosys")
        result = run(*synthesis_args)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        rtl_path = output / "ReqDelay.sv"
        rtl = rtl_path.read_text()
        self.assertIn("__spectra_pipeline", rtl)
        self.assertNotIn("typedef enum", rtl)
        self.assertTrue((output / "ReqDelay.sva.json").is_file())
        report = json.loads((output / "inference_report.json").read_text())
        candidates = [c for c in report["candidates"] if c.get("encoding") == "shift_register"]
        self.assertTrue(candidates, report)
        audit = json.loads((output / candidates[0]["audit"]).read_text())
        pipeline = audit["optimization"]["pipeline"]
        self.assertTrue(pipeline["stages"])
        self.assertTrue({"source", "target", "input_offset", "output_offset", "state_values"} <= pipeline.keys())
        self.assertEqual(pipeline["stages"], 4)
        corrupted = json.loads(json.dumps(audit))
        corrupted["optimization"]["pipeline"]["state_values"][1] = 0
        with self.assertRaisesRegex(ValueError, "Pipeline replacement changed controller behavior"):
            validate_audit(corrupted, {"gnt"})

        tb = self.work / "delay_tb.sv"
        tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1, req = 0;
    wire gnt;
    ReqDelay dut(.clk, .rst, .req, .gnt);
    logic [3:0] history = 0;
    initial begin
        #1; clk = 1; #1; clk = 0; rst = 0;
        for (integer cycle = 0; cycle < 100; cycle++) begin
            if (cycle == 40) begin rst = 1; req = 0; end
            req = ((cycle * 17 + cycle / 3) % 7 < 3);
            #1;
            if (gnt !== history[3]) $fatal(1, "delay mismatch at %0d: got %b expected %b", cycle, gnt, history[3]);
            clk = 1; #1; clk = 0;
            if (rst) begin history = 0; rst = 0; end
            else history = {history[2:0], req};
        end
        $display("PASS: four-sample delay line");
        $finish;
    end
endmodule
''')
        build = run("verilator", "--binary", "--timing", "--top-module", "tb",
                    "--Mdir", self.work / "obj", "-o", "simulate", tb, rtl_path)
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        simulation = run(self.work / "obj/simulate", cwd=self.work)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        self.assertIn("PASS: four-sample delay line", simulation.stdout)
        if shutil.which("yosys"):
            mapped = output / "ReqDelay.netlist.v"
            self.assertTrue(mapped.is_file())
            build = run("verilator", "--binary", "--timing", "--top-module", "tb",
                        "--Mdir", self.work / "mapped-obj", "-o", "simulate", tb, mapped)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            simulation = run(self.work / "mapped-obj/simulate", cwd=self.work)
            self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
            self.assertIn("PASS: four-sample delay line", simulation.stdout)

    # @brief : Test single bit vector binding uses actual rtl ports.
    def test_single_bit_vector_binding_uses_actual_rtl_ports(self):
        source = self.work / "vector.sva"
        source.write_text("""module VectorDelay(input bit clk, input bit [0:0] req, output bit [0:0] gnt);
    assert property (@(posedge clk) req |-> ##1 gnt);
endmodule
""")
        front, converter = self.work / "vector-front", self.work / "vector-converter"
        for name, binary in (("sva_to_spectra", front), ("spectra_to_sv", converter)):
            built = run("zig", "build-exe", ROOT / "src" / (name + ".zig"), "-femit-bin=" + str(binary))
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
        spec, metadata = self.work / "VectorDelay.spectra", self.work / "vector.json"
        converted = run(front, source, spec, "--metadata", metadata)
        self.assertEqual(converted.returncode, 0, converted.stdout + converted.stderr)
        oracle = self.work / "vector-oracle"
        synthesized = run("java", "-jar", JAR, "-i", spec, "-s", "--static", "--jtlv", "-o", oracle)
        self.assertIn("Successfully synthesized a static controller", synthesized.stdout + synthesized.stderr)
        for label, options in (("flat", []), ("packed", ["--vectors", "req:1,gnt:1"])):
            rtl, audit = self.work / (label + ".sv"), self.work / (label + ".json")
            converted = run(converter, oracle / "static/VectorDelay", rtl, "VectorDelay",
                            "--reset", "async-low", "--outputs", "__bv_gnt_0", "--optimize", "counter",
                            "--sva-metadata", metadata, "--audit", audit, *options)
            self.assertEqual(converted.returncode, 0, converted.stdout + converted.stderr)
            self.assertEqual(json.loads(audit.read_text())["optimization"]["encoding"], "shift_register")
            self.assertIn("negedge rst_n", rtl.read_text())
            lint = run("verilator", "--lint-only", "--top-module", "VectorDelay", rtl)
            self.assertEqual(lint.returncode, 0, lint.stdout + lint.stderr)

    # @brief : Test semantic candidate cannot override controller equivalence.
    def test_semantic_candidate_cannot_override_controller_equivalence(self):
        source = self.work / "always-grant.sva"
        source.write_text("""module AlwaysGrant(input bit clk, input bit req, output bit gnt);
    assert property (@(posedge clk) req |-> ##4 gnt);
    assert property (@(posedge clk) always gnt);
endmodule
""")
        output = self.work / "always-grant-out"
        result = run(str(ROOT / "zig-out/bin/formiyosys"), source, "-o", output,
                     "--reset", "sync-high", "--infer-datapath", "--timeout", "120")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        rtl = (output / "AlwaysGrant.sv").read_text()
        self.assertNotIn("__spectra_pipeline", rtl)
        tb = self.work / "always_tb.sv"
        tb.write_text('''module tb; logic clk=0, rst=1, req=0; wire gnt;
AlwaysGrant dut(.clk, .rst, .req, .gnt);
initial begin #1; clk=1; #1; clk=0; rst=0;
for (integer i=0; i<12; i++) begin #1; if (!gnt) $fatal(1,"grant dropped"); clk=1; #1; clk=0; end
$display("PASS: always grant preserved"); $finish; end endmodule
''')
        build = run("verilator", "--binary", "--timing", "--top-module", "tb",
                    "--Mdir", self.work / "always-obj", "-o", "simulate", tb, output / "AlwaysGrant.sv")
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        sim = run(self.work / "always-obj/simulate", cwd=self.work)
        self.assertEqual(sim.returncode, 0, sim.stdout + sim.stderr)
        self.assertIn("PASS: always grant preserved", sim.stdout)


if __name__ == "__main__":
    unittest.main()
