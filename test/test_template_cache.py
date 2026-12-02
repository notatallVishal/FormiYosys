#!/usr/bin/env python3
# @file : test/test_template_cache.py
# @brief : Test template cache regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Exercise persistent template reuse and verification at the converter CLI."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
JAR = ROOT / "spectra-cli.jar"
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")


# @brief : Run.
def run(*args):
    return subprocess.run([str(arg) for arg in args], cwd=ROOT, env=ENV,
                          capture_output=True, text=True, timeout=180)


# @type PersistentTemplateCache : Persistent template cache.
class PersistentTemplateCache(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        if not shutil.which("zig") or not shutil.which("java") or not JAR.is_file():
            raise unittest.SkipTest("Zig and the Java Spectra oracle are required")
        cls.tmp = tempfile.TemporaryDirectory(prefix="template-cache-")
        cls.work = Path(cls.tmp.name)
        cls.front, cls.converter = cls.work / "frontend", cls.work / "converter"
        for source, binary in (("full_sva_to_spectra.zig", cls.front), ("spectra_to_sv.zig", cls.converter)):
            built = run("zig", "build-exe", ROOT / "src" / source, "-femit-bin=" + str(binary))
            if built.returncode:
                raise RuntimeError(built.stdout + built.stderr)

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "tmp"):
            cls.tmp.cleanup()

    # @brief : Translate.
    def translate(self, module, extra_assertion=""):
        source = self.work / f"{module}.sva"
        source.write_text(f"""module {module}(input bit clk, input bit req, output bit gnt);
    assert property (@(posedge clk) req |-> ##4 gnt);
    {extra_assertion}
endmodule
""")
        spec, metadata = self.work / f"{module}.spectra", self.work / f"{module}.json"
        translated = run(self.front, source, spec, "--metadata", metadata)
        self.assertEqual(translated.returncode, 0, translated.stdout + translated.stderr)
        out = self.work / f"{module}-oracle"
        synthesized = run("java", "-jar", JAR, "-i", spec, "-s", "--static", "--jtlv", "-o", out)
        self.assertIn("Successfully synthesized a static controller", synthesized.stdout + synthesized.stderr)
        return module, out / "static" / module, metadata

    # @brief : Convert.
    def convert(self, module, prefix, metadata, cache, rtl, audit):
        return run(self.converter, prefix, rtl, module, "--reset", "sync-high",
                   "--outputs", "gnt", "--sva-metadata", metadata,
                   "--optimize", "counter", "--template-cache", cache, "--audit", audit)

    # @brief : Test cache hit is revalidated and corrupt cache fails before output.
    def test_cache_hit_is_revalidated_and_corrupt_cache_fails_before_output(self):
        low = self.translate("LowDelay")
        high = self.translate("HighGrant", "assert property (@(posedge clk) always gnt);")
        cache = self.work / "templates.json"
        low_rtl, low_audit = self.work / "low.sv", self.work / "low.audit.json"
        first = self.convert(*low, cache, low_rtl, low_audit)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertIn("__spectra_pipeline", low_rtl.read_text())
        self.assertEqual(json.loads(cache.read_text())["format_version"], 1)

        high_rtl, high_audit = self.work / "high.sv", self.work / "high.audit.json"
        second = self.convert(*high, cache, high_rtl, high_audit)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertNotIn("__spectra_pipeline", high_rtl.read_text())
        stats = json.loads(high_audit.read_text())["template_cache"]
        self.assertGreaterEqual(stats["hits"], 1, stats)
        self.assertGreaterEqual(stats["validations"], 1, stats)

        corrupted = json.loads(cache.read_text())
        corrupted["templates"][0]["output_stage"] += 1
        cache.write_text(json.dumps(corrupted))
        rejected_rtl = self.work / "rejected.sv"
        rejected = self.convert(*low, cache, rejected_rtl, self.work / "rejected.audit.json")
        self.assertNotEqual(rejected.returncode, 0)
        self.assertFalse(rejected_rtl.exists())


if __name__ == "__main__":
    unittest.main()
