"""Logic synthesis: lower controller RTL to a generic Yosys gate-level netlist.

Reactive synthesis has already selected a controller satisfying the contract.
This stage maps that implementation to logic; it does not interpret SVA or
choose the assumption/guarantee contract.
"""


def logic_synthesize(rtl, module, run, no_fsm=False):
    """Run Yosys and check its netlist; return the produced artifact paths."""
    stage = rtl.parent
    script = stage / 'logic_synthesis.ys'
    script.write_text(f'''read_verilog -sv {module}.sv
hierarchy -check -top {module}
synth {"-nofsm " if no_fsm else ""}-top {module}
check -assert
stat
write_verilog -noattr {module}.netlist.v
write_json {module}.netlist.json
''')
    yosys_log = run('yosys', '-Q', '-T', '-s', script, cwd=stage)
    log = stage / 'logic_synthesis.log'
    netlist = stage / f'{module}.netlist.v'
    netlist_check = run('verilator', '--lint-only', '--top-module', module, netlist)
    log.write_text(yosys_log + '\nVerilator netlist check:\n' + netlist_check)
    return [script, log, netlist, stage / f'{module}.netlist.json']
