#!/usr/bin/env python3
# @file : test/test_spectra_to_sv.py
# @brief : Test spectra to sv regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Build the Zig converter, regenerate fixtures, and simulate with Verilator."""
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent.parent
os.chdir(ROOT)
env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR='/tmp/spectra-zig-cache')

# @brief : Run.
def run(*args):
    subprocess.run(args, check=True, env=env)

with tempfile.TemporaryDirectory(prefix='spectra-rtl-') as tmp:
    binary = str(Path(tmp) / 'spectra_to_sv')
    subprocess.run(["zig", "build-exe", "src/spectra_to_sv.zig", "-femit-bin=" + str(binary)], cwd=ROOT, env=env, check=True)
    rtl = ROOT / 'spectra-exploration/rtl'
    rtl.mkdir(exist_ok=True)
    fixtures = {
        'response': 'static/static/Response',
        'arbiter': 'arbiter/static/Arbiter',
        'counter': 'counter/static/Counter',
        'mealy_copy': 'mealy-copy/static/MealyCopy',
        'response_java': 'java/static/Response',
    }
    for module, prefix in fixtures.items():
        output = rtl / f'{module}.sv'
        run(binary, 'spectra-exploration/results/' + prefix, str(output), module, '--reset', 'sync-high')
        assert output.read_text().splitlines()[0] == '`default_nettype none'
        run('verilator', '--lint-only', '--top-module', module, str(output))
    reset_variants = {'sync_low': 'sync-low', 'async_high': 'async-high', 'async_low': 'async-low'}
    for module, mode in reset_variants.items():
        run(binary, 'spectra-exploration/results/static/static/Response', str(rtl / f'{module}.sv'), module, '--reset', mode)
        run('verilator', '--lint-only', '--top-module', module, str(rtl / f'{module}.sv'))
    assert 'input logic req' in (rtl / 'response.sv').read_text()
    assert 'if (~req)' in (rtl / 'response.sv').read_text()
    assert "1'b1 &&" not in (rtl / 'response.sv').read_text()
    run(binary, 'spectra-exploration/results/static/static/Response', tmp + '/keyword.sv', 'checker', '--reset', 'sync-high')
    run('verilator', '--lint-only', '--top-module', 'checker', tmp + '/keyword.sv')
    rejected = subprocess.run([binary, 'spectra-exploration/results/static/static/Response', tmp + '/missing-reset.sv', 'missing_reset'], env=env, capture_output=True)
    assert rejected.returncode != 0 and not Path(tmp + '/missing-reset.sv').exists()
    tb = Path(tmp) / 'tb.sv' 
    tb.write_text('''`default_nettype none
module tb;
    logic clk = 0, rst = 1;
    logic req = 0, reset = 0, req0 = 0, req1 = 0;
    wire grant, copy_grant, grant_java, grant0, grant1;
    wire signed [31:0] count;
    response response_dut(.clk, .rst, .req, .grant);
    response_java java_dut(.clk, .rst, .req, .grant(grant_java));
    mealy_copy copy_dut(.clk, .rst, .req, .grant(copy_grant));
    counter counter_dut(.clk, .rst, .reset, .count);
    arbiter arbiter_dut(.clk, .rst, .req0, .req1, .grant0, .grant1);
    logic mode_rst = 1, mode_rst_n = 0;
    logic mode_req = 1;
    wire sync_high_grant, sync_low_grant, async_high_grant, async_low_grant;
    response sync_high_dut(.clk, .rst(mode_rst), .req(mode_req), .grant(sync_high_grant));
    sync_low sync_low_dut(.clk, .rst_n(mode_rst_n), .req(mode_req), .grant(sync_low_grant));
    async_high async_high_dut(.clk, .rst(mode_rst), .req(mode_req), .grant(async_high_grant));
    async_low async_low_dut(.clk, .rst_n(mode_rst_n), .req(mode_req), .grant(async_low_grant));
    integer expected_count = 0;
    logic expected_grant = 0;
    integer served0 = 0, served1 = 0;
    initial begin
        // Establish synchronous reset, then observe logical step zero.
        #1; clk = 1; #1; clk = 0; rst = 0;
        for (integer cycle = 0; cycle < 128; cycle++) begin
            req = (cycle % 3 != 0);
            reset = (cycle % 13 == 7);
            req0 = (cycle < 64) || (cycle % 4 == 0);
            req1 = (cycle < 64) || (cycle % 5 == 0);
            #1;
            if (grant !== expected_grant) $fatal(1, "response at %0d", cycle);
            if (grant_java !== grant) $fatal(1, "backend mismatch at %0d", cycle);
            if (copy_grant !== req) $fatal(1, "Mealy copy at %0d", cycle);
            if (count !== expected_count) $fatal(1, "counter at %0d: got %0d expected %0d", cycle, count, expected_count);
            if (grant0 && grant1) $fatal(1, "mutual exclusion");
            if ((grant0 && !req0) || (grant1 && !req1)) $fatal(1, "unsolicited grant");
            if (cycle < 64) begin
                if (grant0) served0++;
                if (grant1) served1++;
            end
            expected_grant = req;
            expected_count = reset ? 0 : ((expected_count + 1) % 4);
            clk = 1; #1; clk = 0;
        end
        if (served0 < 2 || served1 < 2) $fatal(1, "arbiter starved a persistent requester");
        // Reset after activity must restore initial output behavior.
        rst = 1; #1; clk = 1; #1; clk = 0; rst = 0; #1;
        if (grant !== 0 || count !== 0) $fatal(1, "reset did not restore initial step");
        // Exercise each polarity and check reset assertion between clock edges.
        mode_rst = 1; mode_rst_n = 0;
        #1; clk = 1; #1; clk = 0; mode_rst = 0; mode_rst_n = 1;
        repeat (3) begin #1; clk = 1; #1; clk = 0; end
        #1;
        if ({sync_high_grant, sync_low_grant, async_high_grant, async_low_grant} !== 4'b1111) $fatal(1, "reset test setup");
        mode_rst = 1; mode_rst_n = 0; #1;
        if ({async_high_grant, async_low_grant} !== 2'b00) $fatal(1, "asynchronous reset waited for clock");
        if ({sync_high_grant, sync_low_grant} !== 2'b11) $fatal(1, "synchronous reset acted without clock");
        clk = 1; #1; clk = 0;
        if ({sync_high_grant, sync_low_grant} !== 2'b00) $fatal(1, "synchronous reset failed at clock");
        mode_rst = 0; mode_rst_n = 1;
        #1; clk = 1; #1; clk = 0; #1;
        if ({sync_high_grant, sync_low_grant, async_high_grant, async_low_grant} !== 4'b1111) $fatal(1, "reset release");
        $display("PASS: 128 cycles; response, Java/native equivalence, Mealy copy, counter, arbiter, all four reset modes");
        $finish;
    end
endmodule
''')
    run('verilator', '--binary', '--timing', '--top-module', 'tb', '--Mdir', tmp + '/obj', '-o', 'simulate', str(tb), *(str(rtl / (m + '.sv')) for m in [*fixtures, *reset_variants]))
    run(tmp + '/obj/simulate')
