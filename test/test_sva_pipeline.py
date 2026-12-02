#!/usr/bin/env python3
# @file : test/test_sva_pipeline.py
# @brief : Test sva pipeline regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Exercise the documented SVA subset and simulate the full MVP pipeline."""
import os
from pathlib import Path
import subprocess
import tempfile
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
from pipeline import ROOT, synthesize

os.chdir(ROOT)
env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR='/tmp/spectra-zig-cache')


# @brief : Run.
def run(*args):
    subprocess.run([str(a) for a in args], check=True, env=env)


with tempfile.TemporaryDirectory(prefix='sva-pipeline-test-') as tmp:
    tmp = Path(tmp)
    front = tmp / 'front'
    subprocess.run(["zig", "build-exe", "src/full_sva_to_spectra.zig", "-femit-bin=" + str(front)], cwd=ROOT, env=env, check=True)
    translated = tmp / 'response.spectra'
    run(front, 'examples/response.sva', translated)
    text = translated.read_text()
    assert text.startswith('module Response\nenv boolean req;\nsys boolean grant;\n')
    assert 'gar initially !(grant);' in text
    assert 'gar always (Y (req) -> grant);' in text
    assert 'asm GF !(req);' in text and 'gar GF !(grant);' in text
    # Reject unsupported syntax/semantics instead of silently weakening properties.
    prefix = 'module Bad(input logic clk, input logic req, output logic grant);\n'
    invalid = [
        ('(* safety *) property (@(posedge clk) grant);', 'explicit assume or assert'),
        ('(* justice *) assert property (@(posedge clk) grant);', 'justice attribute conflicts'),
        ('(* safety *) assert property (@(posedge clk) req |=> missing);', 'declared Boolean signal'),
        ('(* safety *) assume property (@(posedge clk) req |=> grant);', 'cannot constrain next-cycle outputs'),
        ('initial assume (grant);', 'GR(1) assumptions'),
        ('(* safety *) assert property (@(posedge clk) disable iff (req) grant);', 'declared Boolean signal'),
        ('(* safety *) assert property (@(posedge clk) req |-> (req ##1 req) |-> grant);', 'nested temporal antecedent'),
        ('(* safety *) assert property (@(posedge clk) clk);', 'sampling clock'),
    ]
    for i, (body, diagnostic) in enumerate(invalid):
        source, output = tmp / f'bad{i}.sv', tmp / f'bad{i}.spectra'
        source.write_text(prefix + body + '\nassert property (@(posedge clk) 1);\nendmodule\n')
        result = subprocess.run([str(front), str(source), str(output)], env=env, capture_output=True, text=True)
        assert result.returncode != 0 and not output.exists(), body
        assert diagnostic in result.stderr, result.stderr
    # Boolean precedence: equality > bitwise > logical operators.
    source = tmp / 'precedence.sv'
    source.write_text(prefix + '(* safety *) assert property (@(posedge clk) !req && grant || req == grant);\nendmodule\n')
    run(front, source, tmp / 'precedence.spectra')
    assert 'gar always ((!(req) & grant) | (req <-> grant));' in (tmp / 'precedence.spectra').read_text()
    response = synthesize(ROOT / 'examples/response.sva', tmp / 'response', 'async-low')
    arbiter = synthesize(ROOT / 'examples/arbiter.sva', tmp / 'arbiter', 'sync-high')
    copy = synthesize(ROOT / 'examples/mealy_copy.sva', tmp / 'copy', 'sync-high', reset_name='reset_controller')
    try:
        synthesize(ROOT / 'examples/impossible.sva', tmp / 'impossible', 'sync-high')
        raise AssertionError('Unrealizable SVA unexpectedly produced RTL')
    except RuntimeError as error:
        assert 'unrealizable' in str(error)
        assert not (tmp / 'impossible').exists()
    tb = tmp / 'tb.sv'
    tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1, rst_n = 0, req = 0, req0 = 0, req1 = 0;
    wire grant, copied, grant0, grant1;
    Response response(.clk, .rst_n, .req, .grant);
    MealyCopy copy_dut(.clk, .reset_controller(rst), .req, .grant(copied));
    Arbiter arbiter(.clk, .rst, .req0, .req1, .grant0, .grant1);
    logic expected = 0;
    integer served0 = 0, served1 = 0;
    initial begin
        #1; clk = 1; #1; clk = 0; rst = 0; rst_n = 1;
        for (integer cycle = 0; cycle < 96; cycle++) begin
            req = (cycle % 3 == 0); // Also check nonzero input at logical step zero. // Satisfies infinitely-often !req on repetition.
            req0 = cycle < 64 || cycle % 3 == 0;
            req1 = cycle < 64 || cycle % 5 == 0;
            #1;
            if (grant !== expected) $fatal(1, "non-overlapping implication at %0d", cycle);
            if (copied !== req) $fatal(1, "Boolean equality at %0d", cycle);
            if (grant0 && grant1) $fatal(1, "mutual exclusion");
            if ((grant0 && !req0) || (grant1 && !req1)) $fatal(1, "overlapping implication");
            if (cycle < 64) begin
                if (grant0) served0++;
                if (grant1) served1++;
            end
            expected = req;
            clk = 1; #1; clk = 0;
        end
        if (served0 < 2 || served1 < 2) $fatal(1, "justice smoke check");
        $display("PASS: end-to-end SVA -> Spectra -> RTL; 96 simulated cycles");
        $finish;
    end
endmodule
''')
    run('verilator', '--binary', '--timing', '--top-module', 'tb', '--Mdir', tmp / 'obj', '-o', 'simulate', tb, response, arbiter, copy)
    run(tmp / 'obj/simulate')
    print('PASS: translation, rejection diagnostics, precedence, unrealizability, custom reset name, Verilator compilation and simulation')
