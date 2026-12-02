#!/usr/bin/env python3
# @file : test/test_spectra_synt.py
# @brief : Test spectra synt regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Cross-check the native Spectra synthesizer against Spectra CLI/JTLV."""
import json
import itertools
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "test" / "spectra_synt"
EXPECTED = {
    "copy.spectra": True,
    "delayed_response.spectra": True,
    "fair_response.spectra": True,
    "two_justice.spectra": True,
    "fair_arbiter.spectra": True,
    "contradictory_initial.spectra": False,
    "future_environment.spectra": False,
}


# @brief : Run.
def run(command):
    return subprocess.run(command, cwd=ROOT, text=True, capture_output=True)


# @brief : Eval bdd.
def eval_bdd(document, root, current=0, following=0):
    nodes = document["bdd"]["nodes"]
    while root >= 2:
        node = nodes[root]
        variable = node["variable"]
        base_bit, prime = divmod(variable, 2)
        valuation = following if prime else current
        root = node["high"] if valuation & (1 << base_bit) else node["low"]
    return root == 1


# @brief : Env assignments.
def env_assignments(document):
    env_bits = [
        bit
        for variable in document["variables"]
        if variable["env"] and not variable["auxiliary"]
        for bit in range(variable["offset"], variable["offset"] + variable["bits"])
    ]
    for values in itertools.product((0, 1), repeat=len(env_bits)):
        yield sum(value << bit for bit, value in zip(env_bits, values))


# @brief : Check symbolic predicates against every edge and every concrete env choice.
def assert_strategy(document, testcase):
    """Check symbolic predicates against every edge and every concrete env choice."""
    testcase.assertEqual(document["format_version"], 1)
    testcase.assertEqual(document["implementation"], "native Zig")
    testcase.assertTrue(document["realizable"])
    strategy = document["strategy"]
    states = strategy["states"]
    initials = strategy["initial"]
    edges = strategy["edges"]
    env_values = list(env_assignments(document))
    initial_by_input = {item["input"]: item["state"] for item in initials}
    testcase.assertEqual(set(initial_by_input), set(env_values))

    for input_value, state_id in initial_by_input.items():
        state = states[state_id]
        testcase.assertEqual(state["valuation"] & sum(1 << bit for bit in range(document["state_bits"])), state["valuation"])
        testcase.assertEqual(state["valuation"] & input_value, input_value)
        testcase.assertTrue(eval_bdd(document, document["bdd"]["env_init"], input_value))
        testcase.assertTrue(eval_bdd(document, document["bdd"]["sys_init"], state["valuation"]))

    by_source_input = {(edge["source"], edge["input"]): edge for edge in edges}
    testcase.assertEqual(len(by_source_input), len(edges), "duplicate strategy transition")
    for state_id, state in enumerate(states):
        for input_value in env_values:
            legal_env = eval_bdd(document, document["bdd"]["env_trans"], state["valuation"], input_value)
            if not legal_env:
                continue
            edge = by_source_input.get((state_id, input_value))
            testcase.assertIsNotNone(edge, f"missing response from state {state_id} to input {input_value}")
            target = states[edge["target"]]
            testcase.assertTrue(eval_bdd(document, document["bdd"]["sys_trans"], state["valuation"], target["valuation"]))
            testcase.assertEqual(target["valuation"] & input_value, input_value)

    # Every reachable fair cycle must visit every system justice set. A fair
    # cycle violating one goal lives in the graph with that goal's states cut.
    outgoing = [[] for _ in states]
    for edge in edges:
        outgoing[edge["source"]].append(edge["target"])
    reachable = set(initial_by_input.values())
    stack = list(reachable)
    while stack:
        source = stack.pop()
        for target in outgoing[source]:
            if target not in reachable:
                reachable.add(target)
                stack.append(target)

    env_justice = document["bdd"]["env_justice"]
    for justice in document["bdd"]["sys_justice"]:
        allowed = {
            state_id for state_id in reachable
            if not eval_bdd(document, justice, states[state_id]["valuation"])
        }
        components = strongly_connected_components(allowed, outgoing)
        for component in components:
            cyclic = len(component) > 1 or any(node in outgoing[node] for node in component)
            if not cyclic:
                continue
            # A counterexample cycle must satisfy every environment fairness
            # assumption. Strong connectivity lets us join witnesses for each
            # set into one closed walk. Sink states represent assumption
            # violations and cannot witness a fair counterexample.
            fair = all(
                any(
                    not states[node]["sink"]
                    and eval_bdd(document, assumption, states[node]["valuation"])
                    for node in component
                )
                for assumption in env_justice
            )
            testcase.assertFalse(
                fair,
                "reachable fair cycle avoids a system justice goal",
            )


# @brief : Strongly connected components.
def strongly_connected_components(vertices, outgoing):
    index = 0
    indices, lowlinks = {}, {}
    stack, on_stack, result = [], set(), []

    # @brief : Visit.
    def visit(vertex):
        nonlocal index
        indices[vertex] = lowlinks[vertex] = index
        index += 1
        stack.append(vertex)
        on_stack.add(vertex)
        for target in outgoing[vertex]:
            if target not in vertices:
                continue
            if target not in indices:
                visit(target)
                lowlinks[vertex] = min(lowlinks[vertex], lowlinks[target])
            elif target in on_stack:
                lowlinks[vertex] = min(lowlinks[vertex], indices[target])
        if lowlinks[vertex] == indices[vertex]:
            component = set()
            while True:
                target = stack.pop()
                on_stack.remove(target)
                component.add(target)
                if target == vertex:
                    break
            result.append(component)

    for vertex in vertices:
        if vertex not in indices:
            visit(vertex)
    return result


# @type SpectraSynthesisTests : Spectra synthesis tests.
class SpectraSynthesisTests(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="spectra-synt-")
        cls.binary = Path(cls.tmp.name) / "spectra_synt"
        env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")
        subprocess.run(
            ["zig", "build-exe", "src/spectra_synt/main.zig", f"-femit-bin={cls.binary}"],
            cwd=ROOT,
            env=env,
            check=True,
        )

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    # @brief : Test native synthesis results.
    def test_native_synthesis_results(self):
        for name, realizable in EXPECTED.items():
            with self.subTest(spec=name):
                result = run([str(self.binary), "-i", str(FIXTURES / name), "--check"])
                self.assertEqual(result.returncode, 0 if realizable else 1, result.stderr)

    # @brief : Test bad input exit code and all reset modes.
    def test_bad_input_exit_code_and_all_reset_modes(self):
        malformed = Path(self.tmp.name) / "malformed.spectra"
        malformed.write_text("module Broken; gar G (;")
        result = run([str(self.binary), "-i", str(malformed), "--check"])
        self.assertEqual(result.returncode, 2)

        for mode in ("sync-high", "sync-low", "async-high", "async-low"):
            with self.subTest(reset=mode):
                rtl = Path(self.tmp.name) / f"copy-{mode}.sv"
                result = run([
                    str(self.binary), "-i", str(FIXTURES / "copy.spectra"),
                    "--rtl", str(rtl), "--reset", mode,
                ])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("module Copy", rtl.read_text())

    # @brief : Keep current Boolean-bit counter output accepted by native.
    def test_sva_frontend_counter_output(self):
        """Keep current Boolean-bit counter output accepted by native."""
        frontend = Path(self.tmp.name) / "sva_to_spectra"
        translated = Path(self.tmp.name) / "counter.spectra"
        subprocess.run(
            ["zig", "build-exe", "src/full_sva_to_spectra.zig", f"-femit-bin={frontend}"],
            cwd=ROOT,
            env=dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache"),
            check=True,
        )
        result = run([str(frontend), str(ROOT / "examples/counter.sva"), str(translated)])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("sys boolean __bv_x_0;", translated.read_text())
        result = run([str(self.binary), "-i", str(translated), "--check"])
        self.assertEqual(result.returncode, 0, result.stderr)

    # @brief : Retain compatibility with the manually authored bounded Int spec.
    def test_legacy_integer_counter(self):
        """Retain compatibility with the manually authored bounded Int spec."""
        source = ROOT / "spectra-exploration" / "examples" / "counter.spectra"
        self.assertIn("sys Int(0..3) count;", source.read_text())
        result = run([str(self.binary), "-i", str(source), "--check"])
        self.assertEqual(result.returncode, 0, result.stderr)

    # @brief : Test native emits json strategy for winning spec.
    def test_native_emits_json_strategy_for_winning_spec(self):
        output = Path(self.tmp.name) / "strategy.json"
        result = run([
            str(self.binary), "-i", str(FIXTURES / "fair_response.spectra"),
            "-o", str(output),
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        strategy = json.loads(output.read_text())
        assert_strategy(strategy, self)

    # @brief : Test impossible spec has no strategy.
    def test_impossible_spec_has_no_strategy(self):
        output = Path(self.tmp.name) / "unrealizable.json"
        result = run([
            str(self.binary), "-i", str(FIXTURES / "future_environment.spectra"),
            "-o", str(output),
        ])
        self.assertEqual(result.returncode, 1, result.stderr)
        document = json.loads(output.read_text())
        self.assertFalse(document["realizable"])
        self.assertIsNone(document["strategy"])

    # @brief : Test rtl copy and multiple justice.
    @unittest.skipUnless(shutil.which("verilator"), "Verilator not installed")
    def test_rtl_copy_and_multiple_justice(self):
        copy_rtl = Path(self.tmp.name) / "Copy.sv"
        justice_rtl = Path(self.tmp.name) / "TwoJustice.sv"
        for spec, rtl in (("copy.spectra", copy_rtl), ("two_justice.spectra", justice_rtl)):
            result = run([
                str(self.binary), "-i", str(FIXTURES / spec), "--rtl", str(rtl),
                "--reset", "sync-high",
            ])
            self.assertEqual(result.returncode, 0, result.stderr)
        testbench = Path(self.tmp.name) / "tb.sv"
        testbench.write_text('''module tb;
  logic clk = 0, rst = 1, req = 0, tick = 0;
  wire grant, a, b;
  logic saw_a = 0, saw_b = 0;
  Copy copy_dut(.clk, .rst, .req, .grant);
  TwoJustice justice_dut(.clk, .rst, .tick, .a, .b);
  initial begin
    #1; clk = 1; #1; clk = 0; rst = 0;
    for (integer i = 0; i < 32; i++) begin
      req = (i % 3 == 0); tick = (i % 2 == 0); #1;
      if (grant !== req) $fatal(1, "copy mismatch at %0d", i);
      saw_a = saw_a || a; saw_b = saw_b || b;
      clk = 1; #1; clk = 0;
    end
    if (!saw_a || !saw_b) $fatal(1, "justice goals were not both serviced");
    $display("PASS: copy behavior and alternating justice controller");
    $finish;
  end
endmodule
''')
        obj = Path(self.tmp.name) / "obj"
        result = run([
            "verilator", "--binary", "--timing", "--top-module", "tb",
            "--Mdir", str(obj), "-o", "simulate", str(testbench),
            str(copy_rtl), str(justice_rtl),
        ])
        self.assertEqual(result.returncode, 0, result.stderr[-4000:])
        result = run([str(obj / "simulate")])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

if __name__ == "__main__":
    unittest.main()
