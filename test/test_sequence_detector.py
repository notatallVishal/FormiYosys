#!/usr/bin/env python3
# @file : test/test_sequence_detector.py
# @brief : Verify sequence-detector FSM extraction and RTL/netlist behavior.
# @see examples/sequence_detector.sva
"""Run from the repository root with Zig, Java, Yosys, and Verilator installed."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR="/tmp/spectra-zig-cache")


# @brief : Run a command, retaining diagnostics on failure.
def run(*args):
    result = subprocess.run([str(arg) for arg in args], cwd=ROOT, env=ENV,
                            capture_output=True, text=True, timeout=240)
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout


# @brief : Synthesize, check FSM evidence, and simulate both emitted forms.
def main():
    run("zig", "build")
    with tempfile.TemporaryDirectory(prefix="sequence-detector-") as directory:
        work = Path(directory)
        out = work / "synthesis"
        run(ROOT / "zig-out/bin/formiyosys", "examples/sequence_detector.sva",
            "-o", out, "--reset", "sync-high", "--yosys", "--timeout", "180")
        candidate = json.loads((out / "inference_report.json").read_text())["candidates"][0]
        assert candidate["encoding"] == "fsm", candidate
        assert candidate["optimized_state_count"] == 8, candidate
        mapping = (out / "mapping.log").read_text()
        assert "Found FSM state register SequenceDetector.__spectra_state." in mapping
        assert "Extracting FSM" in mapping
        assert "mapping auto encoding to `one-hot`" in mapping
        tb = work / "tb.sv"
        tb.write_text('''module tb;
    logic clk = 0, rst = 1, serial = 0;
    wire detected;
    logic [7:0] history = 0;
    localparam bit [7:0] PATTERN = 8'b11100010;
    logic [31:0] random_bits = 32'h12345678;
    integer match_count = 0;
    SequenceDetector dut(.clk, .rst, .serial, .detected);

    task automatic reset_detector;
        rst = 1; #1; clk = 1; #1; clk = 0;
        history = 0; rst = 0; #1;
        if (detected !== 0) $fatal(1, "reset mismatch");
    endtask

    task automatic sample(input bit value);
        serial = value;
        history = {history[6:0], value};
        #1;
        // Mealy output includes the input being sampled at this edge.
        if (detected !== (history == 8'b11100010))
            $fatal(1, "history=%b detected=%b", history, detected);
        if (detected) match_count++;
        clk = 1; #1; clk = 0;
    endtask

    initial begin
        // Every 12-bit stream includes exact matches, near misses, and fallback.
        for (integer word_value = 0; word_value < 4096; word_value++) begin
            reset_detector();
            for (integer position = 11; position >= 0; position--)
                sample(1'((word_value >> position) & 1));
        end
        // Continuous traffic checks repeated matches without intervening resets.
        for (integer cycle = 0; cycle < 4096; cycle++) begin
            random_bits ^= random_bits << 13;
            random_bits ^= random_bits >> 17;
            random_bits ^= random_bits << 5;
            sample(random_bits[0]);
        end
        // A reset after any proper prefix must discard that partial match.
        for (integer prefix = 1; prefix < 8; prefix++) begin
            reset_detector();
            for (integer position = 7; position >= 8-prefix; position--)
                sample(PATTERN[position]);
            reset_detector();
            for (integer position = 7-prefix; position >= 0; position--)
                sample(PATTERN[position]);
        end
        if (match_count < 80) $fatal(1, "insufficient positive matches: %0d", match_count);
        $display("PASS: 4096 exhaustive streams, continuous traffic, reset; %0d matches", match_count);
        $finish;
    end
endmodule
''')
        for suffix in ("sv", "netlist.v"):
            obj = work / suffix
            run("verilator", "--binary", "--timing", "--top-module", "tb",
                "--Mdir", obj, "-o", "simulate", tb, out / ("SequenceDetector." + suffix))
            print(suffix + ": " + run(obj / "simulate").strip())
        print("PASS: default inference produced 8 FSM states; Yosys extracted and recoded the FSM")


if __name__ == "__main__":
    main()
