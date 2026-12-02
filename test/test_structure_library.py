#!/usr/bin/env python3
# @file : test/test_structure_library.py
# @brief : Test structure library regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Exercise the versioned structure library through the converter cache."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")
sys.path.insert(0, str(ROOT / "src"))
from pipeline import synthesize


# @brief : Run.
def run(*args):
    return subprocess.run([str(arg) for arg in args], cwd=ROOT, env=ENV,
                          capture_output=True, text=True, timeout=240)


# @type PersistentStructureLibrary : Persistent structure library.
class PersistentStructureLibrary(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        if not shutil.which("zig"):
            raise unittest.SkipTest("Zig is required")
        cls.temp = tempfile.TemporaryDirectory(prefix="structure-library-")
        cls.work = Path(cls.temp.name)
        cls.converter = cls.work / "spectra_to_sv"
        built = run("zig", "build-exe", ROOT / "src" / "spectra_to_sv.zig",
                    "-femit-bin=" + str(cls.converter))
        if built.returncode:
            raise RuntimeError(built.stdout + built.stderr)

        # Reuse the existing workspace artifacts when present. A clean checkout
        # creates this one source case once, then all cache runs share its BDDs.
        cls.module = "InferredHoldLoad"
        artifact_dir = ROOT / "build/register-inference/inferred_hold_load"
        cls.prefix = artifact_dir / "controller" / "static" / cls.module
        cls.metadata = artifact_dir / (cls.module + ".sva.json")
        if not all(Path(str(cls.prefix) + suffix).is_file()
                   for suffix in (".vars.doms", ".controller.init.bdd", ".controller.trans.bdd")):
            out = cls.work / "fallback"
            synthesize(ROOT / "examples/inferred_hold_load.sva", out,
                                "sync-high", timeout=180, infer_datapath=True)
            cls.prefix = out / "controller" / "static" / cls.module
            cls.metadata = out / (cls.module + ".sva.json")

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "temp"):
            cls.temp.cleanup()

    # @brief : Convert.
    def convert(self, cache, output, audit):
        return run(self.converter, self.prefix, output, self.module, "--reset", "sync-high",
                   "--outputs", "__bv_q_0,__bv_q_1", "--vectors", "data:2,q:2",
                   "--sva-metadata", self.metadata,
                   "--optimize", "counter", "--template-cache", cache, "--audit", audit)

    # @brief : Test cache round trip reuses templates and rejects corruption.
    def test_cache_round_trip_reuses_templates_and_rejects_corruption(self):
        cache = self.work / "cache.json"
        rtl1, rtl2 = self.work / "one.sv", self.work / "two.sv"
        audit1, audit2 = self.work / "one.json", self.work / "two.json"
        first = self.convert(cache, rtl1, audit1)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        first_doc = json.loads(cache.read_text())
        self.assertEqual(first_doc["format_version"], 1)
        self.assertEqual(first_doc["library_version"], 1)
        self.assertEqual(len(first_doc["structures"]), 8)
        self.assertEqual({item["key"]["kind"] for item in first_doc["structures"]},
                         {"zero", "one", "copy", "invert", "mux", "hold_load",
                          "delay_line", "enabled_delay_line"})
        # Serialized structures contain only canonical structure IR, not instance
        # bindings or controller state/proof data.
        encoded = json.dumps(first_doc["structures"])
        for forbidden in ("state_values", "bindings", "signal_name"):
            self.assertNotIn(forbidden, encoded)

        second = self.convert(cache, rtl2, audit2)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(rtl1.read_text(), rtl2.read_text())
        metrics = json.loads(audit2.read_text())["template_cache"]
        self.assertGreater(metrics["library_hits"], 0, metrics)
        self.assertGreaterEqual(metrics["library_entries"], 8, metrics)
        self.assertGreaterEqual(metrics["library_validations"], 1, metrics)

        damaged = json.loads(cache.read_text())
        damaged["structures"][0]["updates"][0]["then_value"]["index"] = 7
        cache.write_text(json.dumps(damaged))
        rejected_rtl = self.work / "rejected.sv"
        rejected = self.convert(cache, rejected_rtl, self.work / "rejected.json")
        self.assertNotEqual(rejected.returncode, 0)
        self.assertFalse(rejected_rtl.exists())

    # @brief : Test word cache round trip and corruption.
    def test_word_cache_round_trip_and_corruption(self):
        module = "SpatialCounter"
        artifact_dir = ROOT / "build/spatial-inference/spatial_counter"
        if not (artifact_dir / (module + ".sva.json")).is_file():
            artifact_dir = self.work / "word-source"
            synthesize(ROOT / "examples/spatial_counter.sva", artifact_dir,
                                "sync-high", timeout=180, infer_datapath=True)
        prefix = artifact_dir / "controller/static" / module
        metadata = artifact_dir / (module + ".sva.json")
        cache = self.work / "word-cache.json"
        # @brief : Convert.
        def convert(stem):
            return run(self.converter, prefix, self.work / (stem + ".sv"), module,
                       "--reset", "sync-high", "--outputs", "__bv_count_0,__bv_count_1,__bv_count_2",
                       "--vectors", "count:3", "--sva-metadata", metadata,
                       "--optimize", "counter", "--template-cache", cache,
                       "--audit", self.work / (stem + ".json"))
        for stem in ("word-cold", "word-warm"):
            result = convert(stem)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.work / "word-cold.sv").read_bytes(),
                         (self.work / "word-warm.sv").read_bytes())
        audit = json.loads((self.work / "word-warm.json").read_text())
        self.assertEqual(audit["optimization"]["encoding"], "word_datapath")
        self.assertGreater(audit["template_cache"]["word_hits"], 0)
        self.assertGreater(audit["template_cache"]["word_validations"], 0)
        doc = json.loads(cache.read_text())
        self.assertEqual(doc["word_library_version"], 1)
        self.assertTrue(doc["word_templates"])
        doc["word_templates"][0]["root"] = 99999
        cache.write_text(json.dumps(doc))
        rejected = convert("word-rejected")
        self.assertNotEqual(rejected.returncode, 0)
        self.assertFalse((self.work / "word-rejected.sv").exists())

    # @brief : Test legacy template cache loads and upgrades.
    def test_legacy_template_cache_loads_and_upgrades(self):
        cache = self.work / "legacy.json"
        cache.write_text(json.dumps({"format_version": 1, "templates": []}))
        rtl, audit = self.work / "legacy.sv", self.work / "legacy.audit.json"
        result = self.convert(cache, rtl, audit)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        upgraded = json.loads(cache.read_text())
        self.assertEqual(upgraded["library_version"], 1)
        self.assertEqual(len(upgraded["structures"]), 8)


if __name__ == "__main__":
    unittest.main()
