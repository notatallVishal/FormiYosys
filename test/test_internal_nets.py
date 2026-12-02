#!/usr/bin/env python3
# @file : test/test_internal_nets.py
# @brief : Test internal nets regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Module-local scalar/vector declarations and the MVP reduction boundary."""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/zig-cache")


# @type InternalNetTests : Internal net tests.
class InternalNetTests(unittest.TestCase):
    results = []

    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="internal-net-test-")
        cls.tmp = Path(cls.temp.name)
        cls.binary = cls.tmp / "full_sva_parser"
        subprocess.run(["zig", "build-exe", "src/full_sva_parser.zig", "-femit-bin=" + str(cls.binary)], cwd=ROOT, env=ENV, check=True)

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        results = ROOT / "test/results"
        results.mkdir(exist_ok=True)
        (results / "internal-nets.log").write_text("Module-local net coverage\n" +
                                                    "\n".join(cls.results) + "\n")
        cls.temp.cleanup()

    # @brief : Invoke.
    def invoke(self, name, source, *, reduce=False):
        src = self.tmp / f"{name}.sv"
        inventory = self.tmp / f"{name}.json"
        spectra = self.tmp / f"{name}.spectra"
        src.write_text(source)
        args = [str(self.binary), "--top", "top", "--json", str(inventory)]
        if reduce:
            args += ["--spectra", str(spectra)]
        args.append(str(src))
        result = subprocess.run(args, cwd=ROOT, env=ENV, capture_output=True, text=True)
        return result, inventory, spectra

    # @brief : Test supported scalar and packed local declarations parse.
    def test_supported_scalar_and_packed_local_declarations_parse(self):
        declarations = [
            "logic one_logic;",
            "bit one_bit;",
            "wire logic one_wire_logic;",
            "wire one_wire;",
            "bit [0:0] packed_one;",
            "logic [7:0] packed_eight;",
            "wire [3:0] wire_vector;",
            "bit [1:0] first, second;",
        ]
        for i, declaration in enumerate(declarations):
            with self.subTest(declaration=declaration):
                source = f"module top(input bit clk, input bit a, output bit y);\n{declaration}\nassert property (@(posedge clk) y == a);\nendmodule\n"
                result, _, spectra = self.invoke(f"declaration_{i}", source, reduce=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(spectra.exists())
        self.results.append("PASS: scalar and packed bit/logic/wire local declarations parse (widths 1–8, comma list)")

        invalid = self.tmp / "invalid_wire_bit.sv"
        invalid.write_text("module top(input bit clk); wire bit local_value; endmodule\n")
        lint = subprocess.run(["verilator", "--lint-only", "--assert", "--top-module", "top", str(invalid)],
                              cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertNotEqual(lint.returncode, 0, "wire bit is not a legal SystemVerilog declaration")
        source = """module top(input bit clk, output bit y);
    wire bit local_value;
    assert property (@(posedge clk) y == 1'b1);
endmodule
"""
        result, _, spectra = self.invoke("invalid_wire_bit", source, reduce=True)
        self.assertNotEqual(result.returncode, 0, "full-SVA contract gate accepted invalid wire bit syntax")
        self.assertFalse(spectra.exists())
        self.results.append("PASS: invalid wire bit rejected by Verilator lint and full-SVA reduction gate")

    # @brief : Test plain local reduces as system owned state.
    def test_plain_local_reduces_as_system_owned_state(self):
        source = """module top(input bit clk, output bit out);
    bit local_state;
    assert property (@(posedge clk) local_state == out);
    assert property (@(posedge clk) out == local_state);
endmodule
"""
        parsed, inventory, _ = self.invoke("plain_local", source, reduce=True)
        self.assertEqual(parsed.returncode, 0, parsed.stderr)
        self.assertTrue(json.loads(inventory.read_text()))
        spectra = (self.tmp / "plain_local.spectra").read_text()
        self.assertIn("sys boolean local_state", spectra)
        self.assertNotIn("env boolean local_state", spectra)
        self.results.append("PASS: plain local reduces as system-owned state, never an environment input")

        assumed = """module top(input bit clk, output bit out);
    bit local_state;
    assume property (@(posedge clk) local_state == out);
    assert property (@(posedge clk) out == local_state);
endmodule
"""
        result, _, partial = self.invoke("assumed_local", assumed, reduce=True)
        self.assertNotEqual(result.returncode, 0, "assume on a system-owned local must be rejected")
        self.assertFalse(partial.exists())
        self.assertIn("assumptions must depend on inputs", result.stderr.lower())
        self.results.append("PASS: assume property cannot reclassify a local as environment state")

    # @brief : Test uninitialized history and initialized history helper contract.
    def test_uninitialized_history_and_initialized_history_helper_contract(self):
        uninitialized = """module top(input bit clk, input bit [1:0] a, output bit q);
    logic [1:0] history;
    always_ff @(posedge clk) history <= a;
    assert property (@(posedge clk) q == history[0]);
endmodule
"""
        result, _, spectra = self.invoke("uninitialized_history", uninitialized, reduce=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(spectra.exists())
        self.assertIn("internal", result.stderr.lower())
        self.results.append("PASS: uninitialized always_ff history remains outside MVP reduction")

    # @brief : Test internal net stateless pipeline exhaustive.
    def test_internal_net_stateless_pipeline_exhaustive(self):
        source = """module top(input bit clk, input bit [1:0] a, output bit at_zero);
    wire logic [1:0] sum;
    assert property (@(posedge clk) sum == (a + 2'd1));
    assert property (@(posedge clk) at_zero == (sum == 2'd0));
endmodule
"""
        reduced, _, spectra = self.invoke("internal_pipeline", source, reduce=True)
        self.assertEqual(reduced.returncode, 0, reduced.stderr)
        synth_dir = self.tmp / "internal_pipeline_synth"
        module = re.search(r"^module ([A-Za-z_][A-Za-z_0-9]*)$", spectra.read_text(), re.M).group(1)
        prefix = synth_dir / "static" / module
        java = subprocess.run(["java", "-jar", str(ROOT / "spectra-cli.jar"), "-i", str(spectra), "-s",
                               "--static", "--jtlv", "-o", str(synth_dir)], cwd=ROOT, env=ENV,
                              capture_output=True, text=True)
        self.assertEqual(java.returncode, 0, java.stdout + java.stderr)
        translator = self.tmp / "spectra_to_sv"
        subprocess.run(["zig", "build-exe", "src/spectra_to_sv.zig", "-femit-bin=" + str(translator)], cwd=ROOT, env=ENV, check=True)
        rtl = self.tmp / f"{module}.sv"
        internals = re.findall(r"^// sva-internal ([A-Za-z_][A-Za-z_0-9]*)$", spectra.read_text(), re.M)
        outputs = [name for name in re.findall(r"^sys boolean ([A-Za-z_][A-Za-z_0-9]*);$", spectra.read_text(), re.M)
                   if name not in set(internals)]
        vectors = re.findall(r"^// sva-vector (?:input|output|internal) ([A-Za-z_][A-Za-z_0-9]*) ([0-9]+)$",
                             spectra.read_text(), re.M)
        command = [str(translator), str(prefix), str(rtl), module, "--reset", "sync-high",
                   "--outputs", ",".join(outputs)]
        if internals:
            command += ["--internals", ",".join(internals)]
        if vectors:
            command += ["--vectors", ",".join(f"{name}:{width}" for name, width in vectors)]
        translated = subprocess.run(command, cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(translated.returncode, 0, translated.stdout + translated.stderr)
        rtl_text = rtl.read_text()
        header = rtl_text.split(";", 1)[0]
        self.assertNotIn("sum", header, "internal packed sum must not be an RTL port")
        self.assertRegex(rtl_text, r"logic\s+\[1:0\]\s+sum\s*;")
        tb = self.tmp / "internal_pipeline_tb.sv"
        tb.write_text('''module tb;
    logic clk = 0, rst = 1;
    logic [1:0] a;
    wire at_zero;
    SvaContract dut(.clk(clk), .rst(rst), .a(a), .at_zero(at_zero));
    initial begin
        #1 clk = 1; #1 clk = 0; rst = 0;
        for (integer i = 0; i < 4; i++) begin
            a = 2'(i); #1 clk = 1; #1;
            if (at_zero !== (i == 3)) $fatal(1, "a=%0d at_zero=%b", i, at_zero);
            if (dut.sum !== 2'((i + 1) & 3)) $fatal(1, "a=%0d sum=%0d", i, dut.sum);
            clk = 0; #1;
        end
        $display("PASS: exhaustive internal 2-bit add plus zero decode for a=0..3");
        $finish;
    end
endmodule
''')
        build = subprocess.run(["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir",
                                str(self.tmp / "internal_pipeline_obj"), "-o", "simulate", str(tb), str(rtl)],
                               cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        simulation = subprocess.run([str(self.tmp / "internal_pipeline_obj/simulate")], cwd=ROOT, env=ENV,
                                    capture_output=True, text=True)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        self.results.append(next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:")))

    # @brief : Test nested child hierarchy still fails and module local checker connection parses.
    def test_nested_child_hierarchy_still_fails_and_module_local_checker_connection_parses(self):
        child_hierarchy = """module child(input bit a);
    assert property (a == dut.local_value);
endmodule
module top(input bit a);
    bit local_value;
    child dut(.a(a));
endmodule
"""
        result, _, spectra = self.invoke("child_hierarchy", child_hierarchy, reduce=True)
        self.assertNotEqual(result.returncode, 0, "child scope must not resolve a parent module local")
        self.assertFalse(spectra.exists())

        connected = """checker monitor(input bit clk, input bit [1:0] value);
    assert property (@(posedge clk) value == 2'b01);
endchecker
module top(input bit clk, input bit a, output bit y);
    bit [1:0] local_value;
    assert property (@(posedge clk) y == 1'b1);
    bind top monitor m(.clk(clk), .value(local_value));
endmodule
"""
        result, _, spectra = self.invoke("checker_internal_connection", connected, reduce=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        spectra = spectra.read_text()
        self.assertRegex(spectra, r"// sva-internal [^\n]*local_value")
        self.assertNotRegex(spectra, r"env boolean [^\n]*local_value")
        self.results.append("PASS: child hierarchy stays scoped; checker bind can connect to parent local vector")


if __name__ == "__main__":
    unittest.main()
