#!/usr/bin/env python3
# @file : test/test_temporal.py
# @brief : Test temporal regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Compile standard SVA fixtures, synthesize them, and compare RTL to trace semantics."""
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
from pipeline import ROOT, synthesize

os.chdir(ROOT)
env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR='/tmp/spectra-zig-cache')


# @brief : Run.
def run(*args):
    subprocess.run([str(a) for a in args], check=True, env=env)


# @brief : Before.
def before(trace, t, key, offset=1):
    return trace[t - offset][key] if t >= offset else False


features = {
    'Delay': ('a ##1 b', lambda x, t: before(x, t, 'a') and x[t]['b']),
    'Window': ('a ##[1:2] b', lambda x, t: x[t]['b'] and (before(x, t, 'a') or before(x, t, 'a', 2))),
    'First': ('first_match(a ##[1:2] b)', lambda x, t: x[t]['b'] and (before(x, t, 'a') or (before(x, t, 'a', 2) and not before(x, t, 'b')))),
    'Throughout': ('a throughout b[*2]', lambda x, t: before(x, t, 'a') and before(x, t, 'b') and x[t]['a'] and x[t]['b']),
    'Or': ('(a ##1 b) or a', lambda x, t: x[t]['a'] or (before(x, t, 'a') and x[t]['b'])),
    'And': ('(a ##1 b) and b', lambda x, t: before(x, t, 'a') and before(x, t, 'b') and x[t]['b']),
    'Intersect': ('(a ##1 b) intersect (b ##1 a)', lambda x, t: before(x, t, 'a') and before(x, t, 'b') and x[t]['a'] and x[t]['b']),
    'Within': ('a within b[*2]', lambda x, t: before(x, t, 'b') and x[t]['b'] and (before(x, t, 'a') or x[t]['a'])),
    'Repeat': ('a[*2]', lambda x, t: before(x, t, 'a') and x[t]['a']),
    'Nonconsecutive': ('a[=2:3]', lambda x, t: sum(row['a'] for row in x[:t + 1]) >= 2),
    'Unbounded': ('a ##[1:$] b', lambda x, t: any(row['a'] for row in x[:t]) and x[t]['b']),
    'Past': ('$past(a, 2)', lambda x, t: before(x, t, 'a', 2)),
    'Rose': ('$rose(a)', lambda x, t: x[t]['a'] and not before(x, t, 'a')),
    'Fell': ('$fell(a)', lambda x, t: not x[t]['a'] and before(x, t, 'a')),
    'Stable': ('$stable(a)', lambda x, t: x[t]['a'] == before(x, t, 'a')),
    'Changed': ('$changed(a)', lambda x, t: x[t]['a'] != before(x, t, 'a')),
}
randomizer = random.Random(624)
trace = [dict(a=bool(randomizer.getrandbits(1)), b=bool(randomizer.getrandbits(1))) for _ in range(96)]

with tempfile.TemporaryDirectory(prefix='sva-temporal-test-') as temporary:
    tmp = Path(temporary)
    rtl = []
    sources = {}
    for name, (sequence, reference) in features.items():
        source = tmp / f'Feature{name}.sva'
        source.write_text(f'''module Feature{name}(input bit clk, input bit a, b, output bit grant);
    assert property (@(posedge clk) ({sequence}) |-> grant);
endmodule
''')
        # Check that the accepted input is standard SVA, not an invented dialect.
        check = subprocess.run(['verilator', '--lint-only', '--assert', '--language', '1800-2017', '--top-module', 'Feature' + name, str(source)], env=env, capture_output=True, text=True)
        if check.returncode:
            if (name == 'Within' and 'Unsupported: within with ranged cycle-delay operand' in check.stderr) or (name == 'Nonconsecutive' and 'Unsupported: [=M:N] nonconsecutive range repetition' in check.stderr):
                print(f'Known Verilator limitation on original {name} assertion; generated RTL will be checked against trace semantics', flush=True)
            else:
                raise RuntimeError(check.stdout + check.stderr)
        sources[name] = source
    for name, source in sources.items():
        rtl.append(synthesize(source, tmp / name, 'sync-high'))
        print('synthesized', name, flush=True)
    extra_specs = ['bounded_response', 'history', 'until', 'nexttime']
    for name in extra_specs:
        rtl.append(synthesize(ROOT / 'examples' / (name + '.sva'), tmp / name, 'sync-high'))
        print('synthesized', name, flush=True)
    # X and G use their standard property keywords. Also verify a strong
    # unbounded sequence consequent, whose semantics differ from weak default.
    for name, body in {
        'Next': 'assert property (@(posedge clk) a |-> nexttime grant);',
        'Global': 'assert property (@(posedge clk) a |-> always grant);',
        'Eventually': 'assert property (@(posedge clk) a |-> s_eventually grant);',
        'StrongDelay': 'assert property (@(posedge clk) a |-> strong(##[1:$] grant));',
        'WeakUntil': 'assert property (@(posedge clk) a |-> (b until grant));',
    }.items():
        source = tmp / (name + '.sva')
        source.write_text(f'module Feature{name}(input bit clk, input bit a, b, output bit grant);\n{body}\nendmodule\n')
        rtl.append(synthesize(source, tmp / name, 'sync-high'))
        features[name] = (body, None)
        print('synthesized', name, flush=True)
    declarations = []
    for name in features:
        declarations.append(f'wire g_{name}; Feature{name} dut_{name}(.clk, .rst, .a, .b, .grant(g_{name}));')
    checks = []
    for t, row in enumerate(trace):
        checks.append(f"a = 1'b{int(row['a'])}; b = 1'b{int(row['b'])}; #1;")
        for name, (_, reference) in features.items():
            if reference:
                checks.append(f"if (g_{name} !== 1'b{int(bool(reference(trace, t)))}) $fatal(1, \"{name} trace mismatch at {t}\");")
        if t > 0:
            if trace[t - 1]['a']:
                checks.append('if (!g_Next) $fatal(1, "nexttime");')
            if any(x['a'] for x in trace[:t + 1]):
                checks.append('if (!g_Global) $fatal(1, "always");')
        checks += ['clk = 1; #1; clk = 0;']
    tb = tmp / 'tb.sv'
    tb.write_text('''`default_nettype none
module tb;
    logic clk=0, rst=1, a=0, b=0;
    ''' + '\n    '.join(declarations) + '''
    wire bounded_grant, busy, done;
    wire via_nonoverlap, via_delay, via_nexttime;
    Nexttime nexttime_dut(.clk, .rst, .req(a), .via_nonoverlap, .via_delay, .via_nexttime);
    wire once_out, historically_out, since_out, weak_since_out;
    BoundedResponse bounded_dut(.clk, .rst, .req(a), .grant(bounded_grant));
    Until until_dut(.clk, .rst, .req(a), .busy, .done);
    History history_dut(.clk, .rst, .p(a), .q(b), .once(once_out), .historically(historically_out), .since(since_out), .weak_since(weak_since_out));
    logic h=1, o=0, s=0, w=1;
    logic pending=0, weak_pending=0;
    integer served=0, response_events=0, strong_events=0;
    logic req_history[0:127], grant_history[0:127];
    initial begin
        #1; clk=1; #1; clk=0; rst=0;
        ''' + '\n        '.join(checks) + '''
        // Restart each observer, then test bounded response, past recurrences,
        // weak/strong until, and unbounded response on a persistent request.
        rst=1; #1; clk=1; #1; clk=0; rst=0;
        for (integer t=0; t<96; t++) begin
            a = t % 4 == 0; b = t % 5 != 0; #1;
            if (historically_out !== (h && a)) $fatal(1, "historically");
            if (once_out !== (o || a)) $fatal(1, "once");
            if (since_out !== (b || (a && s))) $fatal(1, "since");
            if (weak_since_out !== (b || (a && w))) $fatal(1, "weak since");
            h=h && a; o=o || a; s=b || (a && s); w=b || (a && w);
            if (t>0 && (via_nonoverlap !== req_history[t-1] || via_delay !== req_history[t-1] || via_nexttime !== req_history[t-1])) $fatal(1, "nexttime spelling equivalence");
            req_history[t]=a; grant_history[t]=bounded_grant;
            if (t>=3 && req_history[t-3] && !(grant_history[t-1] || grant_history[t])) $fatal(1, "bounded F missed deadline");
            if ((weak_pending || a) && !g_WeakUntil && !b) $fatal(1, "weak until safety");
            weak_pending=(weak_pending || a) && !g_WeakUntil;
            if ((pending || a) && !done && !busy) $fatal(1, "strong until safety");
            if (done) served++;
            pending=(pending || a) && !done;
            clk=1; #1; clk=0;
        end
        if (served==0) $fatal(1, "strong until justice smoke check");
        rst=1; #1; clk=1; #1; clk=0; rst=0;
        a=1; b=1;
        repeat (64) begin
            #1;
            if (g_Eventually) response_events++;
            if (g_StrongDelay) strong_events++;
            if (!g_WeakUntil && !b) $fatal(1, "weak until safety");
            clk=1; #1; clk=0;
        end
        if (response_events<2 || strong_events<2) $fatal(1, "response justice smoke check");
        $display("PASS: standard SVA syntax, all requested sequence operators, X/G/F/U/W, bounded F, and past recurrences");
        $finish;
    end
endmodule
''')
    run('verilator', '--binary', '--timing', '--top-module', 'tb', '--Mdir', tmp / 'obj', '-o', 'simulate', tb, *rtl)
    run(tmp / 'obj/simulate')
