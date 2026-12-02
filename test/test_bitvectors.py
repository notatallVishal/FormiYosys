#!/usr/bin/env python3
# @file : test/test_bitvectors.py
# @brief : Test bitvectors regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Bitvector parsing and lowering boundary tests for the native SVA frontend."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))

ROOT = Path(__file__).resolve().parent.parent
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/zig-cache")


# @type BitvectorTests : Bitvector tests.
class BitvectorTests(unittest.TestCase):
    results = []

    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="bitvector-test-")
        cls.tmp = Path(cls.temp.name)
        cls.binary = cls.tmp / "full_sva_parser"
        subprocess.run(["zig", "build-exe", "src/full_sva_parser.zig", "-femit-bin=" + str(cls.binary)], cwd=ROOT, env=ENV, check=True)
        cls.legacy_binary = cls.tmp / "sva_to_spectra"
        subprocess.run(["zig", "build-exe", "src/full_sva_to_spectra.zig", "-femit-bin=" + str(cls.legacy_binary)], cwd=ROOT, env=ENV, check=True)

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        results = ROOT / "test/results"
        results.mkdir(exist_ok=True)
        (results / "bitvectors.log").write_text("Native full-SVA bitvector frontend\n" +
                                                "\n".join(cls.results) + "\n")
        cls.temp.cleanup()

    # @brief : Parse.
    def parse(self, name, body, *, ports="input bit clk, output bit [2:0] x", success=True):
        source = self.tmp / f"{name}.sv"
        inventory, spectra = self.tmp / f"{name}.json", self.tmp / f"{name}.spectra"
        source.write_text(f"module top({ports});\n{body}\nendmodule\n")
        result = subprocess.run([str(self.binary), "--top", "top", "--json", str(inventory),
                                 "--spectra", str(spectra), str(source)], cwd=ROOT, env=ENV,
                                capture_output=True, text=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(spectra.exists())
            self.results.append(f"PASS: {name} lowered to Spectra")
            return json.loads(inventory.read_text()), spectra.read_text()
        self.assertNotEqual(result.returncode, 0, "unsupported bitvector input was accepted")
        self.assertFalse(spectra.exists(), "rejected input must not produce a partial Spectra file")
        self.results.append(f"PASS: {name} rejected before Spectra emission")
        return result.stderr

    # @brief : Parse source.
    def parse_source(self, name, text, *, success=True):
        source = self.tmp / f"{name}.sv"
        inventory, spectra = self.tmp / f"{name}.json", self.tmp / f"{name}.spectra"
        source.write_text(text)
        result = subprocess.run([str(self.binary), "--top", "top", "--json", str(inventory),
                                 "--spectra", str(spectra), str(source)], cwd=ROOT, env=ENV,
                                capture_output=True, text=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(spectra.exists())
            self.results.append(f"PASS: {name} accepted by full-contract gate")
        else:
            self.assertNotEqual(result.returncode, 0, "unsupported typed binding was accepted")
            self.assertFalse(spectra.exists())
            self.results.append(f"PASS: {name} rejected by full-contract gate")
        return result

    # @brief : Test unsigned vector ports widths one and eight.
    def test_unsigned_vector_ports_widths_one_and_eight(self):
        for width in (1, 8):
            with self.subTest(width=width):
                self.parse(f"width_{width}", f"initial assert (x == {width}'d0); assert property (@(posedge clk) 1'b1 |=> x == $past(x));",
                   ports=f"input bit clk, output bit [{width-1}:0] x")

    # @brief : Test arithmetic bitwise comparison and default past.
    def test_arithmetic_bitwise_comparison_and_default_past(self):
        cases = {
            "add_wrap": "assert property (@(posedge clk) 1'b1 |=> x == ($past(x) + 3'd1));",
            "sub_wrap": "assert property (@(posedge clk) 1'b1 |=> x == ($past(x) - 3'd1));",
            "bitwise": "assert property (@(posedge clk) 1'b1 |=> x == ($past(x) ^ 3'b101));",
            "comparison": "assert property (@(posedge clk) ($past(x) < 3'd7) |-> x != 3'b111);",
            "past_zero": "initial assert (x == 3'd0); assert property (@(posedge clk) 1'b1 |=> x == ($past(x) + 3'd1));",
        }
        for name, body in cases.items():
            with self.subTest(name=name):
                self.parse(name, body)

    # @brief : Test sized and unsized literal width semantics are distinct.
    def test_sized_and_unsized_literal_width_semantics_are_distinct(self):
        # The unsized decimal 1 is a 32-bit signed integer. At x=7, the sized
        # addition wraps to 0 while the unsized addition requires x=8.
        sized_body = "initial assert (x == 3'd0); assert property (@(posedge clk) 1'b1 |=> x == ($past(x) + 3'd1));"
        unsized_body = "initial assert (x == 3'd0); assert property (@(posedge clk) 1'b1 |=> x == ($past(x) + 1));"
        sized = self.parse("sized_increment", sized_body)[1]
        unsized = self.parse("unsized_increment", unsized_body)[1]
        self.assertNotEqual(sized, unsized, "literal sizing was erased during lowering")
        for name, result in (("sized_increment", "realizable"), ("unsized_increment", "unrealizable")):
            spectra = self.tmp / f"{name}.spectra"
            synth = self.tmp / f"{name}-synth"
            java = subprocess.run(["java", "-jar", str(ROOT / "spectra-cli.jar"), "-i", str(spectra), "-s",
                                   "--static", "--jtlv", "-o", str(synth)], cwd=ROOT, env=ENV,
                                  capture_output=True, text=True)
            output = java.stdout + java.stderr
            if result == "realizable":
                self.assertEqual(java.returncode, 0, output)
                self.assertIn("Specification is realizable", output)
            else:
                self.assertIn("Cannot synthesize an unrealizable specification", output)
        self.results.append("PASS: sized 3-bit increment wraps and is realizable; unsized 32-bit increment is unrealizable")

    # @brief : Test signed unknown and unsupported widths rejected.
    def test_signed_unknown_and_unsupported_widths_rejected(self):
        self.parse("signed", "assert property (@(posedge clk) x == $past(x));",
                   ports="input bit clk, output bit signed [2:0] x", success=False)
        self.parse("unknown", "assert property (@(posedge clk) x == 3'bx01);", success=False)
        self.parse("high_z", "assert property (@(posedge clk) x == 3'bz01);", success=False)
        self.parse("width_9", "assert property (@(posedge clk) x == $past(x));",
                   ports="input bit clk, output bit [8:0] x", success=False)
        self.parse("multiply", "assert property (@(posedge clk) x == ($past(x) * 3'd2));", success=False)

    # @brief : Test bound vector width and typed formal fail closed.
    def test_bound_vector_width_and_typed_formal_fail_closed(self):
        matching = """checker monitor(input bit clk, input bit [2:0] x);
    assert property (@(posedge clk) x == 3'd0);
endchecker
module top(input bit clk, output bit [2:0] x);
    bind top monitor m(.clk(clk), .x(x));
endmodule
"""
        mismatch = """checker monitor(input bit clk, input bit x);
    assert property (@(posedge clk) x == 1'b0);
endchecker
module top(input bit clk, output bit [2:0] x);
    bind top monitor m(.clk(clk), .x(x));
endmodule
"""
        typed_formal = """module top(input bit clk, output bit [2:0] x);
    property p(bit arg); @(posedge clk) arg == 1'b0; endproperty
    assert property (p(x));
endmodule
"""
        compound_constant = """checker monitor(input bit clk, input bit f);
    assert property (@(posedge clk) f);
endchecker
module top(input bit clk, output bit grant);
    bind top monitor m(.clk(clk), .f(~1));
    assert property (@(posedge clk) grant);
endmodule
"""
        four_state_formal = """checker monitor(input bit clk, input logic f);
    assert property (@(posedge clk) f);
endchecker
module top(input bit clk, input bit req, output bit grant);
    bind top monitor m(.clk(clk), .f(req));
    assert property (@(posedge clk) grant);
endmodule
"""
        self.parse_source("matching_bound_width", matching)
        self.parse_source("mismatched_bound_width", mismatch, success=False)
        self.parse_source("typed_vector_formal", typed_formal, success=False)
        self.parse_source("compound_constant_formal", compound_constant, success=False)
        self.parse_source("four_state_formal", four_state_formal, success=False)

    # @brief : Test exhaustive two bit operations against verilog reference.
    def test_exhaustive_two_bit_operations_against_verilog_reference(self):
        from pipeline import synthesize

        source = self.tmp / "bit_ops.sva"
        source.write_text("""module BitOps(input bit clk, input bit [1:0] a, b,
    output bit [1:0] add, sub, bxor, output bit less);
    assert property (@(posedge clk) add == (a + b));
    assert property (@(posedge clk) sub == (a - b));
    assert property (@(posedge clk) bxor == (a ^ b));
    assert property (@(posedge clk) less == (a < b));
endmodule
""")
        output = self.tmp / "bit_ops_synth"
        rtl = synthesize(source, output, "sync-high")
        tb = self.tmp / "bit_ops_tb.sv"
        tb.write_text('''module tb;
    logic clk = 0, rst = 1;
    logic [1:0] a, b;
    wire [1:0] add, sub, bxor;
    wire less;
    BitOps dut(.clk(clk), .rst(rst), .a(a), .b(b), .add(add), .sub(sub), .bxor(bxor), .less(less));
    initial begin
        #1 clk = 1; #1 clk = 0; rst = 0;
        for (integer i = 0; i < 4; i++) begin
            for (integer j = 0; j < 4; j++) begin
                a = 2'(i); b = 2'(j); #1 clk = 1; #1;
                if (add !== 2'((i+j) & 3) || sub !== 2'((i-j) & 3) ||
                    bxor !== 2'(i^j) || less !== (i<j))
                    $fatal(1, "a=%0d b=%0d add=%0d sub=%0d xor=%0d less=%b", i, j, add, sub, bxor, less);
                clk = 0; #1;
            end
        end
        $display("PASS: exhaustive 2-bit add/subtract/xor/less (16 input pairs)");
        $finish;
    end
endmodule
''')
        build = subprocess.run(["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir",
                                str(self.tmp / "bit_ops_obj"), "-o", "simulate", str(tb), str(rtl)],
                               cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        simulation = subprocess.run([str(self.tmp / "bit_ops_obj/simulate")], cwd=ROOT, env=ENV,
                                    capture_output=True, text=True)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        self.assertIn("PASS: exhaustive 2-bit", simulation.stdout)
        self.results.append(next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:")))

    # @brief : Test mixed width carry and sampled expression sizing.
    def test_mixed_width_carry_and_sampled_expression_sizing(self):
        from pipeline import synthesize

        sum_source = self.tmp / "sum3.sva"
        sum_source.write_text("""module Sum3(input bit clk, input bit [1:0] a, b, output bit [2:0] y);
    assert property (@(posedge clk) y == (a + b));
endmodule
""")
        sampled_source = self.tmp / "sampled_width.sva"
        sampled_source.write_text("""module SampledWidth(input bit clk, input bit [2:0] a, output bit match);
    assert property (@(posedge clk) match == (4'd8 == $past(a + 3'd1)));
endmodule
""")
        sum_rtl = synthesize(sum_source, self.tmp / "sum3_synth", "sync-high")
        sampled_rtl = synthesize(sampled_source, self.tmp / "sampled_synth", "sync-high")
        tb = self.tmp / "mixed_width_tb.sv"
        tb.write_text('''module tb;
    logic clk = 0, rst = 1;
    logic [1:0] a2, b2;
    logic [2:0] a3;
    wire [2:0] sum;
    wire match;
    Sum3 s(.clk(clk), .rst(rst), .a(a2), .b(b2), .y(sum));
    SampledWidth m(.clk(clk), .rst(rst), .a(a3), .match(match));
    initial begin
        #1 clk = 1; #1 clk = 0; rst = 0;
        for (integer i = 0; i < 4; i++) begin
            for (integer j = 0; j < 4; j++) begin
                a2 = 2'(i); b2 = 2'(j); a3 = 3'(i*2+j);
                #1 clk = 1; #1;
                if (sum !== 3'(i+j)) $fatal(1, "carry lost: %0d + %0d = %0d", i, j, sum);
                if (match !== 1'b0) $fatal(1, "self-determined 3-bit sum widened before $past comparison for a=%0d", i*2+j);
                clk = 0; #1;
            end
        end
        $display("PASS: exhaustive mixed-width 2+2->3 carry and sampled 3-bit expression sizing");
        $finish;
    end
endmodule
''')
        build = subprocess.run(["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir",
                                str(self.tmp / "mixed_width_obj"), "-o", "simulate", str(tb),
                                str(sum_rtl), str(sampled_rtl)], cwd=ROOT, env=ENV,
                               capture_output=True, text=True)
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        simulation = subprocess.run([str(self.tmp / "mixed_width_obj/simulate")], cwd=ROOT, env=ENV,
                                    capture_output=True, text=True)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        self.assertIn("PASS: exhaustive mixed-width", simulation.stdout)
        self.results.append(next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:")))

    # @brief : Test sampled functions on vector values.
    def test_sampled_functions_on_vector_values(self):
        from pipeline import synthesize

        source = self.tmp / "sampled_functions.sva"
        source.write_text("""module SampledFunctions(input bit clk, input bit [1:0] a,
    output bit stable, changed, rose, fell);
    assert property (@(posedge clk) stable == $stable(a));
    assert property (@(posedge clk) changed == $changed(a));
    assert property (@(posedge clk) rose == $rose(a));
    assert property (@(posedge clk) fell == $fell(a));
endmodule
""")
        rtl = synthesize(source, self.tmp / "sampled_functions_synth", "sync-high")
        tb = self.tmp / "sampled_functions_tb.sv"
        tb.write_text('''module tb;
    logic clk = 0, rst = 1;
    logic [1:0] a;
    wire stable, changed, rose, fell;
    SampledFunctions dut(.clk(clk), .rst(rst), .a(a), .stable(stable), .changed(changed), .rose(rose), .fell(fell));
    initial begin
        a = 0; #1 clk = 1; #1 clk = 0; rst = 0;
        for (integer previous = 0; previous < 4; previous++) begin
            for (integer current = 0; current < 4; current++) begin
                a = 2'(previous); #1 clk = 1; #1 clk = 0;
                a = 2'(current); #1;
                if (stable !== (previous == current) || changed !== (previous != current) ||
                    rose !== ((previous[0] == 0) && (current[0] == 1)) ||
                    fell !== ((previous[0] == 1) && (current[0] == 0)))
                    $fatal(1, "vector sampled functions: previous=%0d current=%0d stable=%b changed=%b rose=%b fell=%b",
                           previous, current, stable, changed, rose, fell);
                clk = 1; #1 clk = 0; #1;
            end
        end
        $display("PASS: $stable/$changed compare full 2-bit samples; $rose/$fell follow LSB across all 16 transitions");
        $finish;
    end
endmodule
''')
        build = subprocess.run(["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir",
                                str(self.tmp / "sampled_functions_obj"), "-o", "simulate", str(tb), str(rtl)],
                               cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        simulation = subprocess.run([str(self.tmp / "sampled_functions_obj/simulate")], cwd=ROOT, env=ENV,
                                    capture_output=True, text=True)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        self.assertIn("PASS: $stable/$changed", simulation.stdout)
        self.results.append(next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:")))

    # @brief : Test vector to scalar history helper uses lsb.
    def test_vector_to_scalar_history_helper_uses_lsb(self):
        from pipeline import synthesize

        source = self.tmp / "history_helper.sva"
        source.write_text("""module HistoryHelper(input bit clk, input bit [1:0] x, output bit ok);
    bit h = 0;
    always_ff @(posedge clk) h <= x;
    assert property (@(posedge clk) ok == (h == $past(x[0])));
endmodule
""")
        rtl = synthesize(source, self.tmp / "history_helper_synth", "sync-high")
        tb = self.tmp / "history_helper_tb.sv"
        tb.write_text('''module tb;
    logic clk = 0, rst = 1;
    logic [1:0] x;
    wire ok;
    HistoryHelper dut(.clk(clk), .rst(rst), .x(x), .ok(ok));
    initial begin
        x = 0; #1 clk = 1; #1 clk = 0; rst = 0;
        for (integer value = 0; value < 4; value++) begin
            x = 2'(value); #1;
            if (ok !== 1'b1) $fatal(1, "helper mismatch before sample x=%0d ok=%b", value, ok);
            clk = 1; #1 clk = 0; #1;
        end
        $display("PASS: 1-bit history helper assigned from 2-bit x keeps x[0] (x=2 yields zero)");
        $finish;
    end
endmodule
''')
        build = subprocess.run(["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir",
                                str(self.tmp / "history_helper_obj"), "-o", "simulate", str(tb), str(rtl)],
                               cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        simulation = subprocess.run([str(self.tmp / "history_helper_obj/simulate")], cwd=ROOT, env=ENV,
                                    capture_output=True, text=True)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        self.assertIn("x=2 yields zero", simulation.stdout)
        self.results.append(next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:")))

    # @brief : Test model boundary errors and assume input abstraction.
    def test_model_boundary_errors_and_assume_input_abstraction(self):
        function_call = """module top(input bit clk, input bit req, output bit grant);
    function automatic bit f(input bit x); f = x; endfunction
    assert property (@(posedge clk) grant == f(req));
endmodule
"""
        procedural = """module top(input bit clk, input bit req, output bit grant);
    always_comb grant = req;
    assert property (@(posedge clk) grant == req);
endmodule
"""
        internal_net = """module top(input bit clk, input bit req, output bit grant);
    wire internal_value;
    assign internal_value = req;
    assert property (@(posedge clk) grant == internal_value);
endmodule
"""
        instance = """module child(input bit x, output bit y); assign y = x; endmodule
module top(input bit clk, input bit req, output bit grant);
    child u(.x(req), .y(grant));
    assert property (@(posedge clk) grant == req);
endmodule
"""
        hierarchical = """module top(input bit clk, input bit req, output bit grant);
    assert property (@(posedge clk) grant == dut.internal_value);
endmodule
"""
        for name, source in (("module_instance", instance),
                             ("hierarchical_reference", hierarchical)):
            with self.subTest(name=name):
                result = self.parse_source(name, source, success=False)
                self.assertIn("assume property", result.stderr)
                self.assertIn("input", result.stderr)

        # Full-SVA inventory accepts ordinary implementation syntax. The MVP
        # reducer still fails closed until it can execute these semantics.
        for name, source in (("function_call", function_call), ("procedural", procedural)):
            with self.subTest(name=name):
                source_path = self.tmp / f"{name}.sv"
                inventory = self.tmp / f"{name}.json"
                source_path.write_text(source)
                parsed = subprocess.run([str(self.binary), "--top", "top", "--json", str(inventory),
                                         str(source_path)], cwd=ROOT, env=ENV,
                                        capture_output=True, text=True)
                self.assertEqual(parsed.returncode, 0, parsed.stderr)
                reduced = self.parse_source(f"{name}_reduction", source, success=False)
                expected = "function" if name == "function_call" else "procedural"
                self.assertIn(expected, reduced.stderr.lower())

        abstracted = """module top(input bit clk, input bit model_input, output bit grant);
    assume property (@(posedge clk) model_input == 1'b0);
    assert property (@(posedge clk) grant == !model_input);
endmodule
"""
        self.parse_source("input_abstraction", abstracted)
        spectra = (self.tmp / "input_abstraction.spectra").read_text()
        self.assertIn("env boolean model_input", spectra)
        self.assertIn("sys boolean grant", spectra)
        self.assertIn("asm", spectra)
        self.assertIn("gar", spectra)

    # @brief : Test legacy pipeline rejects unmodeled rtl with guidance.
    def test_legacy_pipeline_rejects_unmodeled_rtl_with_guidance(self):
        cases = {
            "function_call": "function automatic bit f(input bit x); f=x; endfunction\nassert property (@(posedge clk) grant == f(req));",
            "procedural": "always_comb grant = req;\nassert property (@(posedge clk) grant == req);",
            "internal_net": "wire internal_value; assign internal_value=req;\nassert property (@(posedge clk) grant == internal_value);",
            "module_instance": "child u();\nassert property (@(posedge clk) grant == req);",
            "hierarchical_reference": "assert property (@(posedge clk) grant == dut.internal_value);",
        }
        for name, body in cases.items():
            with self.subTest(name=name):
                source = self.tmp / f"legacy_{name}.sva"
                spectra = self.tmp / f"legacy_{name}.spectra"
                source.write_text(f"module top(input bit clk, input bit req, output bit grant);\n{body}\nendmodule\n")
                result = subprocess.run([str(self.legacy_binary), str(source), str(spectra)], cwd=ROOT, env=ENV,
                                        capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0, f"{name} unexpectedly accepted")
                self.assertFalse(spectra.exists())
                self.assertIn("assume property", result.stderr)
                self.assertIn("input", result.stderr)
                self.results.append(f"PASS: legacy pipeline rejected {name} with input-abstraction guidance")


if __name__ == "__main__":
    unittest.main()
