#!/usr/bin/env python3
# @file : test/test_controller_verifier.py
# @brief : Test controller verifier regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""The reusable strategy must satisfy every path, including justice."""
import json
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
JAR = ROOT / 'spectra-cli.jar'


# @type ControllerVerifierTest : Controller verifier test.
class ControllerVerifierTest(unittest.TestCase):
    # @brief : Test safety justice and variable compatibility.
    def test_safety_justice_and_variable_compatibility(self):
        with tempfile.TemporaryDirectory() as directory:
            d = Path(directory)
            deps = d / 'deps'
            deps.mkdir()
            with zipfile.ZipFile(JAR) as jar:
                for name in jar.namelist():
                    if name.endswith('.jar') and '/' not in name:
                        (deps / name).write_bytes(jar.read(name))
            subprocess.run(['javac', '-cp', str(JAR), '-d', str(d), str(ROOT / 'src/ControllerVerifier.java')], check=True)
            spec = d / 'Copy.spectra'
            base = 'module Copy\nenv boolean req;\nsys boolean grant;\ngar G (grant = req);\n'
            spec.write_text(base)
            result = subprocess.run(['java', '-jar', str(JAR), '-i', str(spec), '-s', '--static', '--jtlv', '-o', str(d / 'out')], capture_output=True, text=True, check=True)
            self.assertIn('Successfully synthesized a static controller', result.stdout)
            prefix = d / 'out/static/Copy'
            # @brief : Verify.
            def verify(text):
                spec.write_text(text)
                result = subprocess.run(['java', '-cp', f'{JAR}:{d}:{deps}/*', 'ControllerVerifier', str(spec), str(prefix)], capture_output=True, text=True, timeout=30)
                return json.loads(result.stdout)['status']
            self.assertEqual(verify(base), 'verified')
            self.assertEqual(verify(base + 'gar GF grant;\n'), 'rejected')
            self.assertEqual(verify(base + 'gar G (!grant);\n'), 'rejected')
            self.assertEqual(verify(base + 'asm GF req;\ngar GF grant;\n'), 'verified')
            self.assertEqual(verify(base.replace('boolean req', 'boolean other').replace('= req', '= other')), 'unsupported')


if __name__ == '__main__':
    unittest.main()
