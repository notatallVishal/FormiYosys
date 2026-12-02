#!/usr/bin/env python3
# @file : test/test_full_pipeline.py
# @brief : Verify default full-SVA synthesis, metadata, preprocessing, and GR(1) gating.
# @author : vishal.
# File styled by GPT-6.
# @see src/main.zig, src/full_sva_gr1.zig
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from pipeline import CLI, ENV, ROOT
from controller_audit import validate_audit


# @type FullPipeline : Integration checks for the sole full-language frontend.
class FullPipeline(unittest.TestCase):
    # @brief : Run the unified CLI without a frontend selector.
    def invoke(self, source, output, *options):
        return subprocess.run([CLI, str(source), '-o', str(output), '--reset', 'sync-high',
                               '--timeout', '120', *map(str, options)], cwd=ROOT, env=ENV,
                              capture_output=True, text=True, timeout=180)

    # @brief : Bound parameterized checkers reach inferred RTL and a mapped netlist.
    def test_bound_checker_with_metadata_and_netlist_simulation(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            output = work / 'out'
            original = (ROOT / 'examples/full_sva/reducible_bind.sv').read_text()
            first = original.index('checker device_contract')
            last = original.index('endchecker', first) + len('endchecker')
            system, checker = work / 'system.sv', work / 'checker.sv'
            system.write_text(original[:first] + original[last:])
            checker.write_text(original[first:last])
            result = self.invoke(system, output, '--source', checker,
                                 '--top', 'system_top', '--instance', 'system_top.u_device', '--yosys')
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            report = json.loads((output / 'frontend_report.json').read_text())
            self.assertEqual(report['frontend'], 'full')
            self.assertEqual(report['selected_instance'], 'system_top.u_device')
            self.assertTrue(any(a['bound'] for a in report['project']['assertions']))
            metadata = json.loads((output / 'device.sva.json').read_text())
            self.assertEqual({s['name'] for s in metadata['signals']}, {'req', 'grant'})
            validate_audit(json.loads((output / 'device.audit.json').read_text()), {'grant'})
            testbench = work / 'tb.sv'
            testbench.write_text('''module tb;
  logic clk=0, rst=1, req=0;
  wire grant;
  device dut(.clk, .rst, .req, .grant);
  bit expected=0;
  initial begin
    #1; clk=1; #1; clk=0; rst=0;
    for (integer cycle=0; cycle<40; cycle++) begin
      req=(cycle%3==0);
      #1;
      if (grant !== expected) $fatal(1, "response mismatch at %0d", cycle);
      expected=req;
      clk=1; #1; clk=0;
    end
    $display("PASS: bound checker response");
    $finish;
  end
endmodule
''')
            for label, artifact in (('rtl', 'device.sv'), ('netlist', 'device.netlist.v')):
                obj = work / label
                built = subprocess.run(['verilator', '--binary', '--timing', '--top-module', 'tb',
                                        '--Mdir', str(obj), '-o', 'simulate', str(testbench),
                                        str(output / artifact)], env=ENV, capture_output=True, text=True)
                self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
                simulated = subprocess.run([str(obj / 'simulate')], capture_output=True, text=True)
                self.assertEqual(simulated.returncode, 0, simulated.stdout + simulated.stderr)

    # @brief : Existing helper registers and packed-word inference remain supported.
    def test_helpers_and_word_metadata_remain_supported(self):
        with tempfile.TemporaryDirectory() as tmp:
            for stem, module in (('history', 'History'), ('spatial_accumulator', 'SpatialAccumulator')):
                with self.subTest(stem=stem):
                    out = Path(tmp) / stem
                    result = self.invoke(ROOT / 'examples' / (stem + '.sva'), out)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    metadata = json.loads((out / (module + '.sva.json')).read_text())
                    self.assertTrue(metadata['properties'])
                    if stem == 'history':
                        self.assertTrue(any(s['helper'] for s in metadata['signals']))
                    else:
                        self.assertTrue(any(s['width'] == 3 for s in metadata['signals']))
                        report = json.loads((out / 'inference_report.json').read_text())
                        self.assertEqual(report['candidates'][0]['encoding'], 'word_datapath')

    # @brief : Expanded syntax is synthesized only after a verified GR(1) reduction.
    def test_reductions_preprocessing_and_failure_preservation(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / 'contract.sv'
            source.write_text('''`define RESPONSE req implies grant
module Expanded(input bit clk, req, output bit grant);
  assert property (@(posedge clk) `RESPONSE);
endmodule
''')
            out = work / 'out'
            result = self.invoke(source, out)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue((out / 'preprocessed.sv').exists())
            self.assertTrue((out / 'Expanded.sv').exists())
            metadata = json.loads((out / 'Expanded.sva.json').read_text())
            self.assertTrue(any(node['op'] == 'implies' for node in metadata['nodes']))
            before = {str(p.relative_to(out)): p.read_bytes() for p in out.rglob('*') if p.is_file()}
            source.write_text('''module Expanded(input bit clk, req, output bit grant);
  assert property (@(posedge clk) s_eventually always grant);
endmodule
''')
            result = self.invoke(source, out)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(before, {str(p.relative_to(out)): p.read_bytes()
                                      for p in out.rglob('*') if p.is_file()})


if __name__ == '__main__':
    unittest.main()
