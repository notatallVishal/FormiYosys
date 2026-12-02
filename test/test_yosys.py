#!/usr/bin/env python3
# @file : test/test_yosys.py
# @brief : Test yosys regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Synthesize with Yosys and simulate RTL/netlist equivalence with Verilator."""
import os
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
from pipeline import ROOT, synthesize

os.chdir(ROOT)
if not shutil.which('yosys'):
    raise SystemExit('This optional integration test requires Yosys')
env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR='/tmp/spectra-zig-cache')


# @brief : Rename.
def rename(source, module, renamed, path):
    text, count = re.subn(r'\bmodule\s+' + re.escape(module) + r'\b', 'module ' + renamed, source.read_text(), count=1)
    assert count == 1
    path.write_text(text)
    return path


with tempfile.TemporaryDirectory(prefix='sva-yosys-test-') as temporary:
    tmp = Path(temporary)
    invalid = subprocess.run([str(ROOT / 'zig-out/bin/formiyosys'), 'examples/response.sva', '-o', str(tmp / 'invalid'), '--reset', 'sync-high', '--yosys-no-fsm'], capture_output=True, text=True)
    assert invalid.returncode == 2 and 'YosysNoFsmRequiresYosys' in invalid.stderr
    assert not (tmp / 'invalid').exists()
    files = []
    counts = {}
    for label, example, module, mode, no_fsm in [
        ('Sync', 'response', 'Response', 'sync-high', False),
        ('Binary', 'response', 'Response', 'sync-high', True),
        ('Async', 'response', 'Response', 'async-low', False),
        ('Copy', 'mealy_copy', 'MealyCopy', 'sync-high', False),
    ]:
        output = tmp / label
        rtl = synthesize(ROOT / 'examples' / (example + '.sva'), output, mode, yosys=True, yosys_no_fsm=no_fsm)
        netlist_json = json.loads((output / (module + '.netlist.json')).read_text())
        cells = netlist_json['modules'][module]['cells']
        assert cells
        counts[label] = {'cells': len(cells), 'flip_flops': sum('DFF' in cell['type'] for cell in cells.values())}
        assert netlist_json['modules'][module]['ports']['grant']['direction'] == 'output' 
        script = (output / 'synthesis.ys').read_text()
        assert 'check -assert' in script
        assert ('-nofsm' in script) == no_fsm
        files.append(rename(rtl, module, label + 'RTL', tmp / (label + 'RTL.sv')))
        files.append(rename(output / (module + '.netlist.v'), module, label + 'Netlist', tmp / (label + 'Netlist.v')))
    print('Generic mapped cell comparison:', json.dumps(counts), flush=True)
    tb = tmp / 'tb.sv'
    tb.write_text('''`default_nettype none
module tb;
    logic clk=0, rst=1, rst_n=0, req=0;
    wire sync_rtl, sync_netlist, binary_rtl, binary_netlist, async_rtl, async_netlist, copy_rtl, copy_netlist;
    SyncRTL a(.clk, .rst, .req, .grant(sync_rtl));
    SyncNetlist b(.clk, .rst, .req, .grant(sync_netlist));
    BinaryRTL binary_original(.clk, .rst, .req, .grant(binary_rtl));
    BinaryNetlist binary_mapped(.clk, .rst, .req, .grant(binary_netlist));
    AsyncRTL c(.clk, .rst_n, .req, .grant(async_rtl));
    AsyncNetlist d(.clk, .rst_n, .req, .grant(async_netlist));
    CopyRTL e(.clk, .rst, .req, .grant(copy_rtl));
    CopyNetlist f(.clk, .rst, .req, .grant(copy_netlist));
    logic expected=0;
    initial begin
        #1; clk=1; #1; clk=0; rst=0; rst_n=1;
        for (integer t=0; t<128; t++) begin
            req = t%3 == 0; #1;
            if (sync_rtl !== sync_netlist || binary_rtl !== binary_netlist || binary_netlist !== sync_netlist || async_rtl !== async_netlist || copy_rtl !== copy_netlist) $fatal(1, "RTL/netlist mismatch at %0d", t);
            if (sync_netlist !== expected || async_netlist !== expected || copy_netlist !== req) $fatal(1, "mapped behavior at %0d", t);
            expected=req;
            clk=1; #1; clk=0;
        end
        // Compare assertion of asynchronous reset between edges.
        rst_n=0; #1;
        if (async_rtl !== async_netlist || async_netlist !== 0) $fatal(1, "mapped async reset");
        rst=1; #1; clk=1; #1; clk=0;
        if (sync_rtl !== sync_netlist || sync_netlist !== 0) $fatal(1, "mapped sync reset");
        if (binary_rtl !== binary_netlist || binary_netlist !== 0) $fatal(1, "mapped binary reset");
        $display("PASS: Yosys default/binary synthesis/check/netlist generation; 128-cycle RTL/netlist equivalence and resets");
        $finish;
    end
endmodule
''')
    subprocess.run(['verilator', '--binary', '--timing', '--top-module', 'tb', '--Mdir', str(tmp / 'obj'), '-o', 'simulate', str(tb), *(str(p) for p in files)], check=True, env=env)
    subprocess.run([str(tmp / 'obj/simulate')], check=True)
