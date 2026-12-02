#!/usr/bin/env python3
# @file : test/test_frontend.py
# @brief : Test frontend regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Check strict SVA syntax boundaries, typed aliases and early GR(1) rejection."""
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent.parent
os.chdir(ROOT)
env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR='/tmp/spectra-zig-cache')
with tempfile.TemporaryDirectory(prefix='sva-front-test-') as temporary:
    tmp = Path(temporary)
    binary = tmp / 'front'
    subprocess.run(["zig", "build-exe", "src/full_sva_to_spectra.zig", "-femit-bin=" + str(binary)], cwd=ROOT, env=env, check=True)
    prefix = 'module Check(input bit clk, input bit req, output bit grant);\n'
    rejected = [
        ('assert property (@(posedge clk) s_eventually always grant);', 'Boolean/past expression'),
        ('assert property (@(posedge clk) req |-> grant[=2]);', 'non-consecutive repetition'),
        ('assert property (@(posedge clk) req |-> ##[1:$] grant);', 'unbounded delay'),
        ('assert property (@(posedge clk) req[*0] ##1 req |-> grant);', 'empty repetitions'),
        ('(* safety *) assert property (@(posedge clk) s_eventually grant);', 'safety attribute conflicts'),
        ('assert property (@(posedge clk) $historically(req));', 'unsupported sampled-value function'),
        ('assert property (@(posedge clk) strong(req until grant));', 'unsupported combination'),
        ('property p; @(posedge clk) req; endproperty\nassert property (@(posedge clk) p |-> grant);', 'not a bounded sequence'),
        ('assert property (req |=> grant);', 'inline properties require'),
        ('bit h; always_ff @(posedge clk) h <= req;\nassert property (@(posedge clk) h |-> grant);', 'initial value'),
    ]
    for i, (body, diagnostic) in enumerate(rejected):
        source = tmp / f'bad{i}.sva'
        output = tmp / f'bad{i}.spectra'
        source.write_text(prefix + body + '\nendmodule\n')
        result = subprocess.run([str(binary), str(source), str(output)], env=env, capture_output=True, text=True)
        assert result.returncode == 2 and not output.exists(), result.stderr
        assert diagnostic in result.stderr, result.stderr
    # Do not silently choose a Boolean default for undefined logic history.
    logic_source = tmp / 'logic.sva'
    logic_source.write_text(prefix.replace('input bit req', 'input logic req') + 'assert property (@(posedge clk) grant == $past(req));\nendmodule\n')
    result = subprocess.run([str(binary), str(logic_source), str(tmp / 'logic.spectra')], env=env, capture_output=True, text=True)
    assert result.returncode == 2 and 'bit operands' in result.stderr
    source = tmp / 'alias.sva'
    source.write_text(prefix + '''sequence requests;
    req[*2];
endsequence
property respond;
    @(posedge clk) requests |=> grant;
endproperty
assert property (respond);
endmodule
''')
    subprocess.run(['verilator', '--lint-only', '--assert', '--language', '1800-2017', '--top-module', 'Check', str(source)], check=True)
    subprocess.run([str(binary), str(source), str(tmp / 'alias.spectra')], check=True, env=env)
    assert 'gar always' in (tmp / 'alias.spectra').read_text()
    # Native bounded F and bounded G are recognized without annotations.
    source.write_text(prefix + 'assert property (@(posedge clk) req |-> s_eventually [1:2] grant);\nassert property (@(posedge clk) always [1:2] grant);\nendmodule\n')
    subprocess.run([str(binary), str(source), str(tmp / 'bounded.spectra')], check=True, env=env)
    bounded = (tmp / 'bounded.spectra').read_text()
    assert 'Y (Y (req))' in bounded and 'Y (grant)' in bounded
    # Standard keywords cannot be accepted as unescaped source signal names.
    source.write_text('module Check(input bit clk, input bit if, output bit grant);\nassert property (@(posedge clk) grant);\nendmodule\n')
    result = subprocess.run([str(binary), str(source), str(tmp / 'keyword.spectra')], env=env, capture_output=True, text=True)
    assert result.returncode == 2 and 'non-keyword' in result.stderr
    print('PASS: strict-source boundaries, typed aliases, defined prehistory, and early GR(1) rejection')
