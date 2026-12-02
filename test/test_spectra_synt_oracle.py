#!/usr/bin/env python3
# @file : test/test_spectra_synt_oracle.py
# @brief : Test spectra synt oracle regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Optional JTLV differential checks and native counter RTL simulation."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
EXAMPLES = sorted((ROOT / "examples").glob("*.sva"))
LEGACY_INT = ROOT / "spectra-exploration" / "examples" / "counter.spectra"
JAR = ROOT / "spectra-cli.jar"
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")


# @type NativeOracleDifferential : Native oracle differential.
class NativeOracleDifferential(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="spectra-oracle-")
        cls.work = Path(cls.tmp.name)
        cls.frontend = cls.work / "sva_to_spectra"
        cls.native = cls.work / "spectra_synt"
        for source, binary in (
            ("src/full_sva_to_spectra.zig", cls.frontend),
            ("src/spectra_synt/main.zig", cls.native),
        ):
            subprocess.run(
                ["zig", "build-exe", source, f"-femit-bin={binary}"],
                cwd=ROOT, env=ENV, check=True,
            )

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    # @brief : Test mvp examples and integer counter match jtlv.
    @unittest.skipUnless(shutil.which("java") and JAR.is_file(), "Java oracle unavailable")
    def test_mvp_examples_and_integer_counter_match_jtlv(self):
        specs = [(source, source.stem) for source in EXAMPLES]
        specs.append((LEGACY_INT, "legacy_int_counter"))
        log_path = ROOT / "test" / "results" / "spectra-synt.log"
        preserved = []
        if log_path.is_file():
            preserved = [line for line in log_path.read_text().splitlines()
                         if line.startswith("PASS: native ")]
        report = preserved
        mismatches = []
        for index, (source, label) in enumerate(specs):
            with self.subTest(spec=label):
                folder = self.work / f"case-{index}"
                folder.mkdir()
                if source.suffix == ".sva":
                    spectra = folder / f"{source.stem}.spectra"
                    translated = subprocess.run(
                        [str(self.frontend), str(source), str(spectra)],
                        cwd=ROOT, env=ENV, capture_output=True, text=True,
                    )
                    self.assertEqual(translated.returncode, 0, translated.stderr)
                else:
                    spectra = source

                oracle = subprocess.run(
                    ["java", "-jar", str(JAR), "-i", str(spectra), "-s", "--static", "--jtlv",
                     "-o", str(folder / "oracle")],
                    cwd=folder, env=ENV, capture_output=True, text=True,
                )
                oracle_text = oracle.stdout + "\n" + oracle.stderr
                matches = re.findall(r"Result: Specification is (un)?realizable", oracle_text)
                if matches:
                    expected = not bool(matches[-1])
                elif "Cannot synthesize an unrealizable specification" in oracle_text:
                    # JTLV's synthesis command reports losing games as a
                    # synthesis refusal instead of printing its check result.
                    expected = False
                else:
                    mismatches.append(f"{label}: JTLV emitted no realizability result")
                    report.append(f"FAIL {label}: no JTLV realizability result (exit {oracle.returncode})")
                    log_path.write_text("\n".join(report) + "\n")
                    continue

                native = subprocess.run(
                    [str(self.native), "-i", str(spectra), "--check"],
                    cwd=folder, env=ENV, capture_output=True, text=True,
                )
                if native.returncode not in (0, 1):
                    mismatches.append(f"{label}: native returned bad-input/resource exit {native.returncode}")
                    report.append(f"FAIL {label}: native exit {native.returncode}; JTLV={'realizable' if expected else 'unrealizable'}")
                    log_path.write_text("\n".join(report) + "\n")
                    continue
                actual = native.returncode == 0
                status = "PASS" if actual == expected else "FAIL"
                report.append(f"{status} {label}: JTLV/native {'realizable' if actual else 'unrealizable'}")
                if actual != expected:
                    mismatches.append(f"{label}: JTLV={'realizable' if expected else 'unrealizable'}, native={'realizable' if actual else 'unrealizable'}")
                log_path.write_text("\n".join(report) + "\n")

        self.assertFalse(mismatches, "\n".join(mismatches))


# @type NativeCounterRTL : Native counter r t l.
class NativeCounterRTL(unittest.TestCase):
    # @brief : Set up class.
    @classmethod
    def setUpClass(cls):
        if not shutil.which("verilator"):
            raise unittest.SkipTest("Verilator unavailable")
        cls.tmp = tempfile.TemporaryDirectory(prefix="spectra-native-counter-")
        cls.work = Path(cls.tmp.name)
        cls.frontend = cls.work / "sva_to_spectra"
        cls.native = cls.work / "spectra_synt"
        for source, binary in (
            ("src/full_sva_to_spectra.zig", cls.frontend),
            ("src/spectra_synt/main.zig", cls.native),
        ):
            subprocess.run(
                ["zig", "build-exe", source, f"-femit-bin={binary}"],
                cwd=ROOT, env=ENV, check=True,
            )
        spectra = cls.work / "counter.spectra"
        subprocess.run(
            [str(cls.frontend), str(ROOT / "examples/counter.sva"), str(spectra)],
            cwd=ROOT, env=ENV, check=True, capture_output=True, text=True,
        )
        cls.rtl = cls.work / "Counter.sv"
        subprocess.run(
            [str(cls.native), "-i", str(spectra), "--rtl", str(cls.rtl), "--reset", "sync-high"],
            cwd=ROOT, env=ENV, check=True, capture_output=True, text=True,
        )

    # @brief : Tear down class.
    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    # @brief : Test counter rollover and reset from three.
    def test_counter_rollover_and_reset_from_three(self):
        tb = self.work / "tb.sv"
        tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1;
    wire [2:0] x;
    Counter dut(.clk, .rst, .x);
    logic [2:0] expected = 0;
    task automatic check(input integer cycle);
        if (x !== expected)
            $fatal(1, "counter value at cycle %0d: got=%0d expected=%0d", cycle, x, expected);
    endtask
    initial begin
        #1; clk = 1; #1; clk = 0; rst = 0;
        for (integer t = 0; t < 87; t++) begin
            #1; check(t);
            expected = expected + 1'b1;
            clk = 1; #1; clk = 0;
        end
        // Reach and check value 3 after the 87-sample rollover run.
        for (integer t = 87; t < 91; t++) begin
            #1; check(t);
            expected = expected + 1'b1;
            clk = 1; #1; clk = 0;
        end
        if (expected !== 3) $fatal(1, "setup did not reach three");
        #1; check(92);
        rst = 1; #1; clk = 1; #1; clk = 0;
        expected = 0; check(93);
        rst = 0;
        for (integer t = 94; t < 114; t++) begin
            #1; check(t);
            expected = expected + 1'b1;
            clk = 1; #1; clk = 0;
        end
        $display("PASS: native 3-bit counter, 87 samples, rollover, synchronous reset from 3, and 20 resumed samples");
        $finish;
    end
endmodule
''')
        obj = self.work / "obj"
        build = subprocess.run(
            ["verilator", "--binary", "--timing", "--top-module", "tb", "--Mdir", str(obj),
             "-o", "simulate", str(tb), str(self.rtl)],
            cwd=ROOT, env=ENV, capture_output=True, text=True,
        )
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
        simulation = subprocess.run([str(obj / "simulate")], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(simulation.returncode, 0, simulation.stdout + simulation.stderr)
        passed = next(line for line in simulation.stdout.splitlines() if line.startswith("PASS:"))
        with (ROOT / "test" / "results" / "spectra-synt.log").open("a") as report:
            report.write(passed + "\n")


if __name__ == "__main__":
    unittest.main()
