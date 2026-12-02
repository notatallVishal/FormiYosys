#!/usr/bin/env python3
# @file : test/test_incremental_synthesis.py
# @brief : Test incremental synthesis regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Integration tests for validated reuse of Spectra static controllers."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'src'))
from pipeline import synthesize


# @type IncrementalSynthesis : Incremental synthesis.
class IncrementalSynthesis(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        if not all(shutil.which(tool) for tool in ('zig', 'java', 'javac', 'verilator')) or not (ROOT / 'spectra-cli.jar').is_file():
            raise unittest.SkipTest('Zig, Java, Verilator, and the Spectra oracle are required')

    # @brief : Test reuse and safe fallback.
    def test_reuse_and_safe_fallback(self):
        with tempfile.TemporaryDirectory(prefix='incremental-synthesis-') as tmp:
            work = Path(tmp)
            source = work / 'input.sva'

            # @brief : Spec.
            def spec(property):
                source.write_text(f'''module Incremental(input bit clk, input bit req, output bit gnt);
    assert property (@(posedge clk) {property});
endmodule
''')

            # @brief : Check.
            def check(out, status, prior):
                report = json.loads((out / 'incremental_report.json').read_text())
                self.assertEqual(report['status'], status, report)
                self.assertTrue(report['reason'], report)
                self.assertEqual(report['source'], str(prior.resolve()) if prior else None)
                log = (out / 'synthesis.log').read_text()
                self.assertEqual(' -s --static --jtlv ' in log, status == 'fresh', log)
                lint = subprocess.run(['verilator', '--lint-only', '--top-module', 'Incremental',
                                       str(out / 'Incremental.sv')], capture_output=True, text=True)
                self.assertEqual(lint.returncode, 0, lint.stdout + lint.stderr)

            # @brief : Synth.
            def synth(name, prior=None):
                out = work / name
                synthesize(source, out, 'sync-high', timeout=180, incremental_from=prior)
                return out

            spec('gnt')
            strong = synth('strong')
            check(strong, 'fresh', None)
            same = synth('same', strong)
            check(same, 'reused', strong)

            # The prior strategy satisfies the weaker safety guarantee for every input.
            spec('req |-> gnt')
            weak = work / 'weak'
            result = subprocess.run([str(ROOT / 'zig-out/bin/formiyosys'), str(source),
                                     '-o', str(weak), '--reset', 'sync-high', '--timeout', '180',
                                     '--incremental-from', str(strong)], cwd=ROOT,
                                    env=dict(os.environ, ZIG_GLOBAL_CACHE_DIR='/tmp/spectra-zig-cache'),
                                    capture_output=True, text=True, timeout=300)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            check(weak, 'reused', strong)

            spec('!gnt')
            low = synth('low', strong)
            check(low, 'fresh', strong)

            # A controller that always keeps gnt low violates this justice guarantee.
            spec('s_eventually gnt')
            live = synth('live', low)
            check(live, 'fresh', low)

            spec('gnt')
            missing = work / 'missing'
            fallback = synth('missing-fallback', missing)
            check(fallback, 'fresh', missing)

            invalid = work / 'invalid'
            shutil.copytree(strong, invalid)
            (invalid / 'controller_manifest.json').write_text('{invalid json')
            fallback = synth('invalid-fallback', invalid)
            check(fallback, 'fresh', invalid)

            corrupt = work / 'corrupt'
            shutil.copytree(strong, corrupt)
            artifact = next((corrupt / 'controller').rglob('*.controller.trans.bdd'))
            artifact.write_text('corrupt controller\n')
            fallback = synth('corrupt-fallback', corrupt)
            check(fallback, 'fresh', corrupt)


if __name__ == '__main__':
    unittest.main()
