#!/usr/bin/env python3
# @file : test/test_ppa_selection.py
# @brief : Test ppa selection regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Check Java-controller choice policies and their independently auditable edges."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from pipeline import CLI


ROOT = Path(__file__).resolve().parent.parent
JAR = ROOT / "spectra-cli.jar"
FIXTURE = ROOT / "test" / "ppa" / "choice.sva"
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")


# @brief : Run.
def run(*args, cwd=ROOT):
    return subprocess.run(args, cwd=cwd, env=ENV, capture_output=True, text=True, timeout=180)


# @brief : Bdd eval.
def bdd_eval(bdd, current, next_):
    nodes = {node["id"]: node for node in bdd["nodes"]}
    node_id = bdd["root"]
    while node_id > 1:
        node = nodes[node_id]
        variable = node["variable"]
        valuation = current if variable % 2 == 0 else next_
        node_id = node["high"] if (valuation >> (variable // 2)) & 1 else node["low"]
    return bool(node_id)


# @type PpaChoiceAudit : Ppa choice audit.
class PpaChoiceAudit(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        if not shutil.which("zig") or not shutil.which("java") or not JAR.is_file():
            raise unittest.SkipTest("Zig and the Java Spectra oracle are required")
        cls.tmp = tempfile.TemporaryDirectory(prefix="spectra-ppa-choice-")
        cls.work = Path(cls.tmp.name)
        cls.frontend, cls.converter = cls.work / "sva_to_spectra", cls.work / "spectra_to_sv"
        for source, binary in (("src/full_sva_to_spectra.zig", cls.frontend),
                               ("src/spectra_to_sv.zig", cls.converter)):
            result = run("zig", "build-exe", source, f"-femit-bin={binary}")
            if result.returncode:
                raise RuntimeError(result.stdout + result.stderr)
        cls.spectra = cls.work / "Choice.spectra"
        result = run(str(cls.frontend), str(FIXTURE), str(cls.spectra))
        if result.returncode:
            raise RuntimeError(result.stdout + result.stderr)
        cls.module = "Choice"
        cls.oracle_dir = cls.work / "oracle"
        result = run("java", "-jar", str(JAR), "-i", str(cls.spectra), "-s", "--static",
                     "--jtlv", "-o", str(cls.oracle_dir))
        if "Result: Successfully synthesized a static controller in output folder" not in result.stdout + result.stderr:
            raise RuntimeError(result.stdout + result.stderr)
        cls.prefix = cls.oracle_dir / "static" / cls.module

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    # @brief : Convert.
    def convert(self, choice, seed=0):
        output = self.work / f"{choice}-{seed}.sv"
        audit = self.work / f"{choice}-{seed}.json"
        result = run(str(self.converter), str(self.prefix), str(output), self.module,
                     "--reset", "sync-high", "--choice", choice, "--seed", str(seed),
                     "--audit", str(audit))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return output.read_text(), json.loads(audit.read_text())

    # @brief : Test policies are deterministic and edges satisfy java bdds.
    def test_policies_are_deterministic_and_edges_satisfy_java_bdds(self):
        for policy in ("low", "high", "min-toggle", "seeded"):
            with self.subTest(policy=policy):
                rtl, audit = self.convert(policy, 183)
                again_rtl, again_audit = self.convert(policy, 183)
                self.assertEqual(rtl, again_rtl)
                self.assertEqual(audit, again_audit)
                self.assertEqual(audit["choice"], policy)
                self.assertEqual(audit["seed"], 183)
                fields = audit["fields"]
                self.assertIn("req", {field["name"] for field in fields})
                self.assertIn("grant", {field["name"] for field in fields})

                outgoing = {}
                for edge in audit["edges"]:
                    current = 0 if edge["from"] == 0 else audit["states"][edge["from"] - 1]
                    bdd = audit["initial_bdd"] if edge["from"] == 0 else audit["transition_bdd"]
                    self.assertTrue(bdd_eval(bdd, current, edge["valuation"]), edge)
                    outgoing.setdefault(edge["from"], set()).add(edge["input"])
                # This fixture has no environment assumptions, so every
                # possible request valuation must retain a controller edge.
                req = next(field for field in fields if field["name"] == "req")
                expected_inputs = {value << req["offset"] for value in range(2)}
                self.assertTrue(outgoing)
                for inputs in outgoing.values():
                    self.assertEqual(inputs, expected_inputs)

    # @brief : Test seeded policy changes with seed without losing legal edges.
    def test_seeded_policy_changes_with_seed_without_losing_legal_edges(self):
        first, first_audit = self.convert("seeded", 1)
        second, second_audit = self.convert("seeded", 2)
        self.assertNotEqual(first, second)
        self.assertNotEqual(first_audit["seed"], second_audit["seed"])


# @type PpaSearchIntegration : Ppa search integration.
class PpaSearchIntegration(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        help_result = run(str(ROOT / "zig-out/bin/formiyosys"), "--help")
        if "--ppa" not in help_result.stdout + help_result.stderr:
            raise unittest.SkipTest("PPA CLI is not available")

    # @brief : Test report replays winner and publishes candidate artifacts.
    @unittest.skipUnless(shutil.which("yosys") and shutil.which("verilator"),
                         "Yosys and Verilator are required for PPA search integration")
    def test_report_replays_winner_and_publishes_candidate_artifacts(self):
        with tempfile.TemporaryDirectory(prefix="spectra-ppa-search-") as tmp:
            output = Path(tmp) / "out"
            result = run(str(ROOT / "zig-out/bin/formiyosys"), "test/ppa/area_choice.sva",
                         "-o", str(output), "--reset", "sync-high", "--ppa",
                         "--ppa-candidates", "4", "--timeout", "120")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            report = json.loads((output / "ppa_report.json").read_text())
            self.assertEqual(report["format_version"], 1)
            self.assertIn(report["objective"]["name"], ("area", "depth"))
            candidates = {candidate["id"]: candidate for candidate in report["candidates"]}
            self.assertIn(report["baseline"]["id"], candidates)
            self.assertIn(report["selected"]["id"], candidates)
            self.assertEqual(candidates[report["selected"]["id"]]["status"], "ok")

            order = report["objective"]["order"]
            selected_metrics = report["selected"]["metrics"]
            baseline_metrics = report["baseline"]["metrics"]
            self.assertLessEqual(tuple(selected_metrics[key] for key in order),
                                 tuple(baseline_metrics[key] for key in order))
            successful = [c for c in report["candidates"] if c["status"] == "ok"]
            replayed = min(tuple(c["metrics"][key] for key in order) for c in successful)
            self.assertEqual(tuple(selected_metrics[key] for key in order), replayed)

            selected = candidates[report["selected"]["id"]]
            candidate_dir = output / selected["directory"]
            self.assertTrue(candidate_dir.is_dir())
            self.assertTrue((output / "AreaChoice.sv").is_file())
            self.assertTrue((output / "AreaChoice.netlist.v").is_file())
            self.assertTrue(list(candidate_dir.glob("*.sv")))
            self.assertTrue(list(candidate_dir.glob("*.netlist.v")))
            self.assertIn(selected["id"], report["pareto_frontier"])

    # @brief : Test inference is a standalone pre ppa stage.
    def test_inference_is_a_standalone_pre_ppa_stage(self):
        with tempfile.TemporaryDirectory(prefix="spectra-datapath-inference-") as tmp:
            work = Path(tmp)
            output = work / "out"
            result = run(str(ROOT / "zig-out/bin/formiyosys"), "examples/counter.sva",
                         "-o", str(output), "--reset", "sync-high", "--infer-datapath",
                         "--timeout", "120")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            report_path = output / "inference_report.json"
            self.assertTrue(report_path.is_file())
            self.assertFalse((output / "ppa_report.json").exists())
            self.assertFalse((output / "Counter.netlist.v").exists())
            report = json.loads(report_path.read_text())
            self.assertEqual(report["format_version"], 1)
            self.assertEqual(report["stage"], "datapath_inference")
            self.assertFalse(report["measurement_performed"])
            self.assertTrue(report["candidates"])
            candidate = next(candidate for candidate in report["candidates"]
                             if candidate["status"] == "ok" and candidate["encoding"] == "counter")
            self.assertEqual(candidate["original_state_count"], 10)
            self.assertEqual(candidate["optimized_state_count"], 8)
            rtl = output / candidate["rtl"]
            self.assertTrue(rtl.is_file())
            self.assertIn("__spectra_phase <= __spectra_phase + 1'b1", rtl.read_text())
            audit = json.loads((output / candidate["audit"]).read_text())
            groups = {group["name"]: group for group in audit["inference_hints"]["packed_groups"]}
            self.assertEqual(groups["x"]["width"], 3)
            offsets = {field["name"]: field["offset"] for field in audit["fields"]}
            self.assertEqual(groups["x"]["bit_offsets"], [offsets[f"__bv_x_{bit}"] for bit in range(3)])

            tb = work / "counter_tb.sv"
            tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1;
    wire [2:0] x;
    Counter dut(.clk, .rst, .x);
    logic [2:0] expected = 0;
    initial begin
        #1; clk = 1; #1; clk = 0; rst = 0;
        for (integer cycle = 0; cycle < 67; cycle++) begin
            #1;
            if (x !== expected) $fatal(1, "counter at %0d: got %0d expected %0d", cycle, x, expected);
            clk = 1; #1; clk = 0;
            expected = expected + 3'd1;
        end
        $display("PASS: inferred counter RTL matches reference");
        $finish;
    end
endmodule
''')
            obj = work / "obj"
            build = run("verilator", "--binary", "--timing", "--top-module", "tb",
                        "--Mdir", str(obj), "-o", "simulate", str(tb), str(rtl))
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            simulation = run(str(obj / "simulate"), cwd=work)
            self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
            self.assertIn("PASS: inferred counter RTL", simulation.stdout)

            # The standalone mode needs no synthesis mapper: fail immediately if
            # the CLI attempts to invoke Yosys, regardless of the host PATH.
            fake_bin = work / "bin"
            fake_bin.mkdir()
            yosys = fake_bin / "yosys"
            yosys.write_text("#!/bin/sh\necho unexpected yosys invocation >&2\nexit 91\n")
            yosys.chmod(0o755)
            retry = work / "out-without-yosys"
            no_yosys_env = dict(ENV, PATH=str(fake_bin) + os.pathsep + os.environ.get("PATH", ""))
            result = subprocess.run([str(ROOT / "zig-out/bin/formiyosys"), "examples/counter.sva",
                                     "-o", str(retry), "--reset", "sync-high", "--infer-datapath"],
                                    cwd=ROOT, env=no_yosys_env, capture_output=True, text=True, timeout=180)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue((retry / "inference_report.json").is_file())
            self.assertFalse((retry / "Counter.netlist.v").exists())

    # @brief : Test selected arbiter rtl and netlist meet contract and justice.
    @unittest.skipUnless(shutil.which("yosys") and shutil.which("verilator"),
                         "Yosys and Verilator are required for PPA search integration")
    def test_selected_arbiter_rtl_and_netlist_meet_contract_and_justice(self):
        with tempfile.TemporaryDirectory(prefix="spectra-ppa-arbiter-") as tmp:
            work = Path(tmp)
            output = work / "out"
            result = run(str(ROOT / "zig-out/bin/formiyosys"), "examples/arbiter.sva",
                         "-o", str(output), "--reset", "sync-high", "--ppa",
                         "--ppa-candidates", "1", "--timeout", "120")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            tb = work / "tb.sv"
            tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1, req0 = 0, req1 = 0;
    wire grant0, grant1;
    Arbiter dut(.clk, .rst, .req0, .req1, .grant0, .grant1);
    integer served0 = 0, served1 = 0;
    initial begin
        #1; clk = 1; #1; clk = 0; rst = 0;
        req0 = 1; req1 = 1;
        for (integer cycle = 0; cycle < 128; cycle++) begin
            #1;
            if (grant0 && grant1) $fatal(1, "mutual exclusion at %0d", cycle);
            if ((grant0 && !req0) || (grant1 && !req1)) $fatal(1, "unsolicited grant at %0d", cycle);
            if (grant0) served0++;
            if (grant1) served1++;
            clk = 1; #1; clk = 0;
        end
        if (served0 == 0 || served1 == 0) $fatal(1, "persistent requester starved: %0d %0d", served0, served1);
        $display("PASS: arbiter safety and both persistent requesters served");
        $finish;
    end
endmodule
''')
            for name, artifact in (("rtl", output / "Arbiter.sv"),
                                   ("netlist", output / "Arbiter.netlist.v")):
                with self.subTest(artifact=name):
                    obj = work / f"obj-{name}"
                    build = run("verilator", "--binary", "--timing", "--top-module", "tb",
                                "--Mdir", str(obj), "-o", "simulate", str(tb), str(artifact))
                    self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
                    simulation = run(str(obj / "simulate"), cwd=work)
                    self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
                    self.assertIn("PASS: arbiter safety", simulation.stdout)

    # @brief : Test counter encoding requires and records an eight phase cycle.
    @unittest.skipUnless(shutil.which("yosys") and shutil.which("verilator"),
                         "Yosys and Verilator are required for PPA search integration")
    def test_counter_encoding_requires_and_records_an_eight_phase_cycle(self):
        with tempfile.TemporaryDirectory(prefix="spectra-ppa-counter-") as tmp:
            output = Path(tmp) / "out"
            result = run(str(ROOT / "zig-out/bin/formiyosys"), "examples/counter.sva",
                         "-o", str(output), "--reset", "sync-high", "--ppa",
                         "--ppa-candidates", "6", "--timeout", "120")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            command_lines = [line for line in (output / "synthesis.log").read_text().splitlines()
                             if line.startswith("$ ")]
            converter_calls = [index for index, line in enumerate(command_lines)
                               if "spectra_to_sv" in line and "--optimize counter" in line]
            first_yosys = next(index for index, line in enumerate(command_lines) if " yosys " in line)
            self.assertTrue(converter_calls)
            self.assertTrue(all(index < first_yosys for index in converter_calls))
            report = json.loads((output / "ppa_report.json").read_text())
            self.assertEqual(report["stage"], "ppa_selection")
            self.assertEqual(report["input_stage"], "datapath_inference")
            candidates = report["candidates"]
            baseline = next(candidate for candidate in candidates
                            if candidate["id"] == report["baseline"]["id"])
            self.assertEqual(baseline["status"], "ok")
            self.assertEqual(baseline["encoding"], "counter")
            self.assertEqual(baseline["original_state_count"], 10)
            self.assertEqual(baseline["optimized_state_count"], 8)
            inference = json.loads((output / "inference_report.json").read_text())
            inference_candidates = {candidate["id"]: candidate for candidate in inference["candidates"]}
            self.assertTrue(inference_candidates)
            self.assertTrue(all(candidate["optimize"] == "counter" for candidate in inference_candidates.values()))
            self.assertIn(baseline["inference_candidate"], inference_candidates)
            self.assertEqual(inference_candidates[baseline["inference_candidate"]]["choice"], "low")
            self.assertEqual(baseline["metrics"]["generic_cells"], 7)
            self.assertEqual(baseline["metrics"]["flip_flops"], 3)
            self.assertTrue((output / baseline["inference_directory"] / "Counter.sv").is_file())
            selected = next(candidate for candidate in candidates
                            if candidate["id"] == report["selected"]["id"])
            self.assertEqual(selected["encoding"], "counter")

            audit_path = output / selected["directory"] / "Counter.audit.json"
            audit = json.loads(audit_path.read_text())
            certificate = audit["optimization"]
            self.assertEqual(certificate["encoding"], "counter")
            self.assertEqual(certificate["original_state_count"], 10)
            self.assertEqual(certificate["optimized_state_count"], 8)
            phases = certificate["phase_blocks"]
            self.assertEqual(len(phases), 8)
            self.assertEqual(phases[0], 0)
            self.assertEqual(set(phases), set(range(8)))
            counter_rtl = (output / selected["directory"] / "Counter.sv").read_text()
            self.assertIn("__spectra_phase <= __spectra_phase + 1'b1", counter_rtl)

            selected_rtl = output / "Counter.sv"
            selected_netlist = output / "Counter.netlist.v"
            self.assertEqual(selected_rtl.read_text().splitlines()[0], "`default_nettype none")
            renamed_netlist = output / "CounterNetlist.sv"
            netlist_text, replacements = re.subn(r"(?m)^module Counter\b", "module CounterNetlist",
                                                  selected_netlist.read_text(), count=1)
            self.assertEqual(replacements, 1)
            renamed_netlist.write_text(netlist_text)

            tb = output / "counter_tb.sv"
            tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1;
    wire [2:0] x, x_netlist;
    Counter rtl_dut(.clk, .rst, .x);
    CounterNetlist netlist_dut(.clk, .rst, .x(x_netlist));
    logic [2:0] expected = 0;
    task automatic check(input integer cycle);
        if (x !== expected) $fatal(1, "RTL counter at %0d: got %0d expected %0d", cycle, x, expected);
        if (x_netlist !== expected) $fatal(1, "netlist counter at %0d: got %0d expected %0d", cycle, x_netlist, expected);
    endtask
    initial begin
        #1; clk = 1; #1; clk = 0; rst = 0;
        for (integer cycle = 0; cycle < 67; cycle++) begin
            #1; check(cycle);
            clk = 1; #1; clk = 0;
            expected = expected + 3'd1;
        end
        #1; check(67);
        if (expected != 3) $fatal(1, "reset setup did not reach three");
        rst = 1; #1; clk = 1; #1; clk = 0; expected = 0; rst = 0;
        for (integer cycle = 0; cycle < 20; cycle++) begin
            #1; check(68 + cycle);
            clk = 1; #1; clk = 0;
            expected = expected + 3'd1;
        end
        $display("PASS: selected counter RTL and netlist wrap, reset from three, and restart");
        $finish;
    end
endmodule
''')
            obj = output / "counter-obj"
            build = run("verilator", "--binary", "--timing", "--top-module", "tb",
                        "--Mdir", str(obj), "-o", "simulate", str(tb), str(selected_rtl),
                        str(renamed_netlist))
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            simulation = run(str(obj / "simulate"), cwd=output)
            self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
            self.assertIn("PASS: selected counter RTL and netlist", simulation.stdout)


if __name__ == "__main__":
    unittest.main()
