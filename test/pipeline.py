# @file : test/pipeline.py
# @brief : Pipeline regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Test-only adapter for the Formiyosys CLI; no synthesis implementation."""
import os
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
CLI = str(ROOT / 'zig-out/bin/formiyosys')
ENV = dict(os.environ, ZIG_GLOBAL_CACHE_DIR='/tmp/spectra-zig-cache')


# @brief : Build cli.
def build_cli():
    subprocess.run(['zig', 'build', '-j1'], cwd=ROOT, env=ENV, check=True)


# @brief : Synthesize.
def synthesize(source, output_dir, reset, reset_name=None, jar=ROOT / 'spectra-cli.jar',
               timeout=60, yosys=False, yosys_no_fsm=False, ppa=False, ppa_candidates=24,
               ppa_seed=0, ppa_objective='area', infer_datapath=True, template_cache=None,
               incremental_from=None):
    args = [CLI, str(source), '-o', str(output_dir), '--reset', reset,
            '--jar', str(jar), '--timeout', str(timeout)]
    for flag, enabled in (('--yosys', yosys), ('--yosys-no-fsm', yosys_no_fsm),
                          ('--ppa', ppa), ('--no-infer-datapath', not infer_datapath)):
        if enabled:
            args.append(flag)
    for flag, value in (('--reset-name', reset_name), ('--template-cache', template_cache),
                        ('--incremental-from', incremental_from)):
        if value is not None:
            args.extend((flag, str(value)))
    if ppa:
        args.extend(('--ppa-candidates', str(ppa_candidates), '--ppa-seed', str(ppa_seed),
                     '--ppa-objective', ppa_objective))
    result = subprocess.run(args, cwd=ROOT, env=ENV, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(result.stdout + result.stderr)
    return next(Path(output_dir).glob('*.sv'))


build_cli()
