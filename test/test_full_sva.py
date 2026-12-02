#!/usr/bin/env python3
# @file : test/test_full_sva.py
# @brief : Test full sva regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Regression tests for native full-SVA parsing, bind tracing, and gated GR(1)."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
FIXTURES = Path(__file__).resolve().parent / "full_sva"
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/zig-cache")


# @type FullSvaTests : Full sva tests.
class FullSvaTests(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="full-sva-test-")
        cls.tmp = Path(cls.temp.name)
        cls.binary = cls.tmp / "full_sva_parser"
        subprocess.run(["zig", "build-exe", "src/full_sva_parser.zig", "-femit-bin=" + str(cls.binary)], cwd=ROOT, env=ENV, check=True)
        cls.converter = cls.tmp / "spectra_to_sv"
        subprocess.run(["zig", "build-exe", "src/spectra_to_sv.zig", "-femit-bin=" + str(cls.converter)], cwd=ROOT, env=ENV, check=True)

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    # @brief : Invoke.
    def invoke(self, *args):
        return subprocess.run([str(self.binary), *map(str, args)], cwd=ROOT, env=ENV, capture_output=True, text=True)

    # @brief : Parse.
    def parse(self, fixture, name):
        output = self.tmp / f"{name}.json"
        result = self.invoke("--top", "top", "--json", output, FIXTURES / fixture)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(output.read_text()), result

    # @brief : Test full grammar inventory and parameterized declarations.
    def test_full_grammar_inventory_and_parameterized_declarations(self):
        report, _ = self.parse("grammar.sv", "grammar")
        self.assertEqual(report["implementation"], "native Zig")
        self.assertEqual({d["kind"] for d in report["definitions"]}, {"module", "checker"})
        checker = next(d for d in report["definitions"] if d["kind"] == "checker")
        kinds = {d["kind"] for d in checker["declarations"]}
        self.assertTrue({"sequence", "property", "let"} <= kinds, kinds)
        self.assertTrue(checker["assertions"])
        roles = {a["role"] for a in checker["assertions"]}
        self.assertTrue({"assert", "assume", "cover", "restrict"} <= roles, roles)

    # @brief : Test bind targets instance traversal and assertion expansion.
    def test_bind_targets_instance_traversal_and_assertion_expansion(self):
        report, _ = self.parse("../../examples/full_sva/binds.sv", "binds")
        self.assertEqual(len(report["binds"]), 2)
        self.assertEqual(len(report["instances"]), 6)
        paths = {a["instance"] for a in report["assertions"]}
        self.assertIn("top.u0.type_monitor", paths)
        self.assertIn("top.u1.type_monitor", paths)
        self.assertIn("top.u0.instance_monitor", paths)

    # @brief : Test reducible bind generates spectra only after analysis.
    def test_reducible_bind_generates_spectra_only_after_analysis(self):
        output, spectra = self.tmp / "reducible.json", self.tmp / "reducible.spectra"
        result = self.invoke("--top", "system_top", "--instance", "system_top.u_device", "--json", output,
                             "--spectra", spectra, ROOT / "examples/full_sva/reducible_bind.sv")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(json.loads(output.read_text())["assertions"])
        content = spectra.read_text()
        self.assertIn("module SvaContract", content)
        self.assertIn("gar", content)
        self.assertIn("asm", content)

    # @brief : Test non reducible sva preserves json without emitting spectra.
    def test_non_reducible_sva_preserves_json_without_emitting_spectra(self):
        source = self.tmp / "unsupported.sv"
        source.write_text('module top(input bit clk, req); assert property (@(posedge clk) req throughout req); endmodule\n')
        output, spectra = self.tmp / "unsupported.json", self.tmp / "unsupported.spectra"
        result = self.invoke("--top", "top", "--json", output, "--spectra", spectra, source)
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertTrue(output.exists(), "syntax inventory should survive failed reduction")
        self.assertFalse(spectra.exists())

    # @brief : Test unresolved bind is an error.
    def test_unresolved_bind_is_an_error(self):
        output = self.tmp / "unresolved.json"
        result = self.invoke("--top", "top", "--json", output, FIXTURES / "unresolved.sv")
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("Bind resolution failed", result.stderr)
        self.assertTrue(output.exists(), "failed bind resolution should preserve its partial inventory")
        self.assertFalse(json.loads(output.read_text())["hierarchy_complete"])

    # @brief : Test preprocessing include macros and source locations.
    def test_preprocessing_include_macros_and_source_locations(self):
        output = self.tmp / "preprocessed.json"
        result = self.invoke("--top", "top", "--json", output, "--preprocess", "--include-dir",
                             FIXTURES / "include", "--define", "WIDTH=2", FIXTURES / "preprocess.sv")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(output.read_text())
        assertion = next(a for a in report["assertions"] if a["source"].endswith("included.svh"))
        self.assertEqual(assertion["source"], str(FIXTURES / "include" / "included.svh"))
        self.assertGreater(assertion["line"], 0)

    # @brief : Run contract case.
    def run_contract_case(self, source_text, name, success):
        source = self.tmp / f"{name}.sv"
        output, spectra = self.tmp / f"{name}.json", self.tmp / f"{name}.spectra"
        source.write_text(source_text)
        result = self.invoke("--top", "top", "--json", output, "--spectra", spectra, source)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(spectra.exists())
            return spectra.read_text()
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertTrue(output.exists())
        self.assertFalse(spectra.exists())
        return result.stderr

    # @brief : Test data port types and clock type.
    def test_data_port_types_and_clock_type(self):
        good = "module top(input logic clk, input bit req, output bit grant); assert property (@(posedge clk) req |=> grant); endmodule\n"
        self.run_contract_case(good, "logic_clock_bit_data", True)
        bad = "module top(input logic clk, input logic req, output bit grant); assert property (@(posedge clk) req |=> grant); endmodule\n"
        self.run_contract_case(bad, "logic_data_rejected", False)

    # @brief : Test disable iff boundaries fail closed.
    def test_disable_iff_boundaries_fail_closed(self):
        prefix = "module top(input bit clk, req, grant);\n"
        bad_default = prefix + "default clocking cb @(posedge clk); endclocking\ndefault disable iff (req); assert property (req |=> grant); endmodule\n"
        self.run_contract_case(bad_default, "nonzero_default_disable", False)
        bad_nested = prefix + "property p; @(posedge clk) disable iff (1'b0) req |=> grant; endproperty\nassert property (p); endmodule\n"
        self.run_contract_case(bad_nested, "nested_disable", False)

    # @brief : Test omitted and named property formals use bound checker ports.
    def test_omitted_and_named_property_formals_use_bound_checker_ports(self):
        source = """checker c(input bit clk, req, grant);
    property defaulted(bit a = req, bit b = a);
        @(posedge clk) a |=> b;
    endproperty
    assert property (defaulted());
    assert property (defaulted(.b(grant)));
endchecker
module top(input bit clk, req, output bit grant);
    bind top c c0(.clk(clk), .req(req), .grant(grant));
endmodule
"""
        spectra = self.run_contract_case(source, "property_formal_binding", True)
        self.assertIn("req", spectra)
        self.assertIn("grant", spectra)

    # @brief : Test reducible bind to synthesis to clocked simulation.
    def test_reducible_bind_to_synthesis_to_clocked_simulation(self):
        log = ["Native full-SVA -> Spectra -> JTLV static synthesis -> Zig RTL -> Verilator"]
        source = ROOT / "examples/full_sva/reducible_bind.sv"
        inventory, spec = self.tmp / "e2e.json", self.tmp / "e2e.spectra"
        parsed = subprocess.run([str(self.binary), "--top", "system_top", "--instance", "system_top.u_device",
                                 "--json", str(inventory), "--spectra", str(spec), str(source)], cwd=ROOT,
                                env=ENV, capture_output=True, text=True)
        self.assertEqual(parsed.returncode, 0, parsed.stderr)
        log.append("parser: PASS; resolved the selected bound checker contract")
        synth = self.tmp / "synth"
        result = subprocess.run(["java", "-jar", str(ROOT / "spectra-cli.jar"), "-i", str(spec), "-s", "--static",
                                 "--jtlv", "-o", str(synth)], cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Specification is realizable", result.stdout + result.stderr)
        log.append("spectra-cli --jtlv -s --static: realizable; static controller synthesized")
        rtl = self.tmp / "SvaContract.sv"
        result = subprocess.run([str(self.converter), str(synth / "static/SvaContract"), str(rtl), "SvaContract",
                                 "--reset", "sync-high", "--outputs", "grant"], cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        tb = self.tmp / "tb.sv"
        tb.write_text('''module tb;
    logic clk = 0, rst = 1, req = 0;
    wire grant;
    SvaContract dut(.clk(clk), .rst(rst), .req(req), .grant(grant));
    bit expected = 0;
    initial begin
        #1 clk = 1; #1;
        if (grant !== 1'b0) $fatal(1, "reset state grant=%b", grant);
        clk = 0; rst = 0;
        for (integer cycle = 0; cycle < 40; cycle++) begin
            req = (cycle % 2 == 0) || (cycle % 7 == 3);
            #1;
            if (grant !== expected) $fatal(1, "early/late grant before edge cycle=%0d req=%b expected=%b got=%b", cycle, req, expected, grant);
            clk = 1; #1;
            if (grant !== req) $fatal(1, "grant not one sampled cycle behind cycle=%0d req=%b got=%b", cycle, req, grant);
            clk = 0; expected = req;
        end
        $display("PASS: 40 cycles; grant changes one sampled cycle after req");
        $finish;
    end
endmodule
''')
        build = subprocess.run(["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir", str(self.tmp / "obj"),
                                "-o", "simulate", str(tb), str(rtl)], cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(build.returncode, 0, build.stderr)
        simulation = subprocess.run([str(self.tmp / "obj/simulate")], cwd=ROOT, env=ENV, capture_output=True, text=True)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        self.assertIn("PASS: 40 cycles", simulation.stdout)
        passed = next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:"))
        log.append("spectra_to_sv --reset sync-high --outputs grant: PASS; generated controller RTL")
        log.append("Verilator: " + passed)
        results = ROOT / "test/results"
        results.mkdir(exist_ok=True)
        (results / "full-sva.log").write_text("\n".join(log) + "\n")

    # @brief : Test literal array and multi instance type bind.
    def test_literal_array_and_multi_instance_type_bind(self):
        report, _ = self.parse("arrays.sv", "arrays")
        paths = {instance["path"] for instance in report["instances"]}
        self.assertTrue({"top.u0", "top.u1", "top.array[0]", "top.array[1]"} <= paths, paths)
        bound = {instance["path"] for instance in report["instances"] if instance["bound"]}
        self.assertTrue({"top.u0.monitor", "top.u1.monitor", "top.array[0].monitor", "top.array[1].monitor"} <= bound, bound)

    # @brief : Test package scoped duplicate checkers root and whitespace paths.
    def test_package_scoped_duplicate_checkers_root_and_whitespace_paths(self):
        report, _ = self.parse("packages.sv", "packages")
        names = [d["name"] for d in report["definitions"] if d["kind"] == "checker"]
        self.assertIn("pkg_a::check", names)
        self.assertIn("pkg_b::check", names)
        resolved = {(a["instance"], a["definition"], a["role"]) for a in report["assertions"]}
        self.assertIn(("top.u0.a_monitor", "pkg_a::check", "assert"), resolved)
        self.assertIn(("top.u1.b_monitor", "pkg_b::check", "assume"), resolved)
        self.assertIn(("top.array[1].b_monitor", "pkg_b::check", "assume"), resolved)

    # @brief : Test constructive reductions and spectra realizability.
    def test_constructive_reductions_and_spectra_realizability(self):
        cases = [
            ("reduced_boolean.sv", "Boolean equivalence to two implications", "gar always", None),
            ("reduced_conditional.sv", "nested Boolean implication to conjoined trigger", "Y ((req & req)) -> grant", None),
            ("reduced_until.sv", "overlapping until: p U/W (p and q)", "gar GF", None),
            ("reduced_recurrence.sv", "idempotence of unbounded G/G or F/F", "gar GF", "asm GF !(req)"),
        ]
        log = ["Constructive full-SVA reductions: generated Spectra passed JTLV static realizability"]
        for index, (fixture, reduction, expected_clause, expected_assumption) in enumerate(cases):
            with self.subTest(fixture=fixture):
                output, spectra = self.tmp / f"reduced-{index}.json", self.tmp / f"reduced-{index}.spectra"
                result = self.invoke("--top", "top", "--json", output, "--spectra", spectra, FIXTURES / fixture)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(reduction, result.stderr)
                if fixture == "reduced_recurrence.sv":
                    self.assertIn("duality: not G p = F not p", result.stderr)
                report = json.loads(output.read_text())
                self.assertIn("assume", {a["role"] for a in report["assertions"]}) if expected_assumption else None
                emitted = spectra.read_text()
                self.assertIn(expected_clause, emitted)
                if fixture == "reduced_conditional.sv":
                    self.assertIn("Y ((req & !(req))) -> !(grant)", emitted)
                if fixture == "reduced_boolean.sv":
                    self.assertGreaterEqual(emitted.count("gar always"), 2, emitted)
                if fixture == "reduced_until.sv":
                    self.assertIn("property 1: guarantee, safety", result.stderr)
                    self.assertIn("property 2: guarantee, safety + justice", result.stderr)
                    self.assertIn("gar always", emitted)
                    self.assertIn("gar GF", emitted)
                if fixture == "reduced_recurrence.sv":
                    self.assertIn("property 1: guarantee, safety", result.stderr)
                    self.assertIn("property 2: guarantee, justice", result.stderr)
                    self.assertIn("property 3: assumption, justice", result.stderr)
                    self.assertIn("gar GF grant", emitted)
                    self.assertIn("asm GF !(req)", emitted)
                if expected_assumption:
                    self.assertIn(expected_assumption, emitted)
                synth = self.tmp / f"reduced-synth-{index}"
                result = subprocess.run(["java", "-jar", str(ROOT / "spectra-cli.jar"), "-i", str(spectra), "-s",
                                         "--static", "--jtlv", "-o", str(synth)], cwd=ROOT, env=ENV,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("Specification is realizable", result.stdout + result.stderr)
                log.append(f"{fixture}: {reduction}; Spectra realizable")
        results = ROOT / "test/results"
        results.mkdir(exist_ok=True)
        (results / "full-sva-reductions.log").write_text("\n".join(log) + "\n")

    # @brief : Test eventually always is not silently reduced.
    def test_eventually_always_is_not_silently_reduced(self):
        source = self.tmp / "eventually_always.sv"
        source.write_text("module top(input bit clk, output bit grant); assert property (@(posedge clk) s_eventually always grant); endmodule\n")
        output, spectra = self.tmp / "eventually_always.json", self.tmp / "eventually_always.spectra"
        result = self.invoke("--top", "top", "--json", output, "--spectra", spectra, source)
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertTrue(output.exists())
        self.assertFalse(spectra.exists())


if __name__ == "__main__":
    unittest.main()
