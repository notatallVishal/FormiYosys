#!/usr/bin/env python3
# @file : test/test_main_cli.py
# @brief : Test main cli regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Exercise default output, automatic reuse, safe replacement, and unified mapping."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from pipeline import CLI, ENV, ROOT
from controller_audit import validate_audit


# @type UnifiedCli : Unified cli.
class UnifiedCli(unittest.TestCase):
    # @brief : Run cli.
    def run_cli(self, work, source, *args):
        return subprocess.run([CLI, str(source), '--jar', str(ROOT / 'spectra-cli.jar'),
                               '--reset', 'sync-high', *map(str, args)],
                              cwd=work, env=ENV, capture_output=True, text=True, timeout=180)

    # @brief : Require ok.
    def require_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # @brief : Test verifier failure falls back and timeout preserves output.
    def test_verifier_failure_falls_back_and_timeout_preserves_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = ROOT / 'examples/incremental_base.sva'
            self.require_ok(self.run_cli(work, source))
            fake_bin = work / 'bin'
            fake_bin.mkdir()
            real_java = shutil.which('java')
            java = fake_bin / 'java'
            java.write_text('#!/bin/sh\nif [ "$1" = "-cp" ]; then exit 83; fi\n'
                            'exec ' + real_java + ' "$@"\n')
            java.chmod(0o755)
            env = dict(ENV, PATH=str(fake_bin) + os.pathsep + ENV['PATH'])
            result = subprocess.run([CLI, str(source), '--jar', str(ROOT / 'spectra-cli.jar'),
                                     '--reset', 'sync-high'], cwd=work, env=env,
                                    capture_output=True, text=True, timeout=180)
            self.require_ok(result)
            report = json.loads((work / 'frys-out/incremental_report.json').read_text())
            self.assertEqual(report['status'], 'fresh')
            java.write_text('#!/bin/sh\nexec sleep 3\n')
            before = (work / 'frys-out/controller_manifest.json').read_bytes()
            result = subprocess.run([CLI, str(source), '--jar', str(ROOT / 'spectra-cli.jar'),
                                     '--reset', 'sync-high', '--timeout', '1'], cwd=work,
                                    env=env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Timeout', result.stderr)
            self.assertEqual(before, (work / 'frys-out/controller_manifest.json').read_bytes())

    # @brief : Test default cache reuse fallback and preservation.
    def test_default_cache_reuse_fallback_and_preservation(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / 'contract.sva'
            # @brief : Spec.
            def spec(expr):
                source.write_text('module Demo(input bit clk, input bit req, output bit gnt);\n'
                                  'assert property (@(posedge clk) ' + expr + ');\nendmodule\n')
            spec('gnt')
            self.require_ok(self.run_cli(work, source))
            output = work / 'frys-out'
            self.assertTrue((output / 'inference_report.json').is_file())
            self.assertFalse((output / 'Demo.netlist.v').exists())
            self.require_ok(self.run_cli(work, source))
            report = json.loads((output / 'incremental_report.json').read_text())
            self.assertEqual(report['status'], 'reused', report)
            self.assertNotIn(' -s --static --jtlv ', (output / 'synthesis.log').read_text())
            self.assertFalse((output / 'previous').exists())
            self.assertFalse((output / 'verifier').exists())
            spec('req |-> gnt')
            self.require_ok(self.run_cli(work, source))
            self.assertEqual(json.loads((output / 'incremental_report.json').read_text())['status'], 'reused')
            spec('!gnt')
            self.require_ok(self.run_cli(work, source))
            self.assertEqual(json.loads((output / 'incremental_report.json').read_text())['status'], 'fresh')
            # Malformed manifests and damaged controllers must synthesize afresh.
            (output / 'controller_manifest.json').write_text('[]')
            self.require_ok(self.run_cli(work, source))
            self.assertEqual(json.loads((output / 'incremental_report.json').read_text())['status'], 'fresh')
            artifact = output / 'controller/static/Demo.controller.trans.bdd'
            artifact.write_text('damaged')
            self.require_ok(self.run_cli(work, source))
            self.assertEqual(json.loads((output / 'incremental_report.json').read_text())['status'], 'fresh')
            before = {str(p.relative_to(output)): p.read_bytes() for p in output.rglob('*') if p.is_file()}
            spec('gnt && !gnt')
            self.assertNotEqual(self.run_cli(work, source).returncode, 0)
            self.assertEqual(before, {str(p.relative_to(output)): p.read_bytes() for p in output.rglob('*') if p.is_file()})
            self.assertFalse(list(work.glob('.formiyosys-*')))
            unrelated = work / 'unrelated'
            unrelated.mkdir()
            (unrelated / 'keep.txt').write_text('keep')
            self.assertNotEqual(self.run_cli(work, source, '-o', unrelated).returncode, 0)
            self.assertEqual((unrelated / 'keep.txt').read_text(), 'keep')

    # @brief : Test default inference yosys and ppa.
    @unittest.skipUnless(shutil.which('yosys'), 'Yosys required')
    def test_default_inference_yosys_and_ppa(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = ROOT / 'examples/counter.sva'
            self.require_ok(self.run_cli(work, source, '--yosys'))
            out = work / 'frys-out'
            self.assertTrue((out / 'Counter.netlist.v').exists())
            self.assertIn('__spectra_phase', (out / 'Counter.sv').read_text())
            validate_audit(json.loads((out / 'Counter.audit.json').read_text()), {f'__bv_x_{i}' for i in range(3)})
            self.require_ok(self.run_cli(work, source, '--ppa', '--ppa-candidates', 8,
                                         '--ppa-objective', 'depth', '--ppa-seed', 42))
            report = json.loads((out / 'ppa_report.json').read_text())
            order = report['objective']['order']
            successful = [c for c in report['candidates'] if c['status'] == 'ok']
            winner = min(successful, key=lambda c: tuple(c['metrics'][key] for key in order) + (c['id'],))
            self.assertEqual(report['selected']['id'], winner['id'])
            self.assertEqual((out / 'Counter.sv').read_bytes(), (out / winner['directory'] / 'Counter.sv').read_bytes())
            self.assertTrue(any(c['duplicate_of'] is not None for c in successful))
            self.require_ok(self.run_cli(work, source, '--no-infer-datapath'))
            self.assertFalse((out / 'inference_report.json').exists())
            self.assertNotIn('__spectra_phase', (out / 'Counter.sv').read_text())


if __name__ == '__main__':
    unittest.main()
