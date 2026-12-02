#!/usr/bin/env python3
# @file : test/benchmark_spectra_delays.py
# @brief : Benchmark spectra delays regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Reproducible JTLV timing/BDD benchmark for bounded grant obligations."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
SUCCESS = 'Result: Successfully synthesized a static controller in output folder'


# @brief : Past.
def past(name, count):
    for _ in range(count):
        name = f'Y ({name})'
    return name


# @brief : Onehot.
def onehot():
    picks = [f'pick{k}' for k in range(2, 6)]
    clauses = ['(' + ' | '.join(picks) + ')']
    clauses += [f'!({a} & {b})' for i, a in enumerate(picks) for b in picks[i + 1:]]
    return ' & '.join(clauses)


# @brief : Workload lines.
def workload_lines(workload):
    if workload == 'unconstrained':
        return [], []
    declarations = ['env boolean ready;']
    declarations += [f'env boolean req_h{k};' for k in range(1, 6)]
    declarations += [f'env boolean ready_h{k};' for k in range(1, 4)]
    constraints = [f'asm initially !{name};' for name in
                   [f'req_h{k}' for k in range(1, 6)] + [f'ready_h{k}' for k in range(1, 4)]]
    constraints += ['asm always (next(req_h1) <-> req);']
    constraints += [f'asm always (next(req_h{k}) <-> req_h{k - 1});' for k in range(2, 6)]
    constraints += ['asm always (next(ready_h1) <-> ready);']
    constraints += [f'asm always (next(ready_h{k}) <-> ready_h{k - 1});' for k in range(2, 4)]
    if workload == 'ready_window':
        constraints.append('asm always (req_h5 -> (ready | ready_h1 | ready_h2 | ready_h3));')
    elif workload == 'late_ready':
        constraints.append('asm always (ready <-> req_h5);')
    constraints.append('gar always (gnt -> ready);')
    return declarations, constraints


# @brief : Spec.
def spec(name, kind, horizon=5, workload='unconstrained'):
    lines = [f'module {name}', 'env boolean req;', 'sys boolean gnt;']
    declarations, constraints = workload_lines(workload)
    lines[2:2] = declarations
    if kind == 'committed_onehot':
        lines += [f'sys boolean pick{k};' for k in range(2, 6)]
    if kind == 'aliases_window':
        lines += [f'sys boolean gnt{k};' for k in range(2, 6)]
        lines += ['gar always (gnt2 <-> Y (Y (Y (gnt))));',
                  'gar always (gnt3 <-> Y (Y (gnt)));',
                  'gar always (gnt4 <-> Y (gnt));',
                  'gar always (gnt5 <-> gnt);']
    lines += constraints
    if kind == 'baseline':
        lines.append('gar always (req -> gnt);')
    elif kind in ('fixed_mvp', 'window_mvp'):
        # Replaced with actual frontend output before writing benchmark inputs.
        pass
    elif kind == 'fixed2':
        lines.append(f'gar always ({past("req", 2)} -> gnt);')
    elif kind == 'fixed5':
        lines.append(f'gar always ({past("req", 5)} -> gnt);')
    elif kind == 'compact_window':
        grants = ' | '.join(past('gnt', k) for k in range(horizon - 1))
        lines.append(f'gar always ({past("req", horizon)} -> ({grants}));')
    elif kind == 'aliases_window':
        lines.append(f'gar always ({past("req", horizon)} -> (gnt2 | gnt3 | gnt4 | gnt5));')
    elif kind == 'committed_onehot':
        lines += [f'gar always (req -> {onehot()});',
                  'gar always (!req -> (!pick2 & !pick3 & !pick4 & !pick5));']
        lines += [f'gar always ({past("pick" + str(k), k)} -> gnt);' for k in range(2, 6)]
    else:
        raise ValueError(kind)
    return '\n'.join(lines) + '\n'


# @brief : Run measured.
def run_measured(command, cwd, log_path, timeout):
    start_wall = time.monotonic()
    with log_path.open('w') as log:
        process = subprocess.Popen(command, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                   start_new_session=True, env=os.environ.copy())
        deadline = start_wall + timeout
        while True:
            try:
                pid, status, usage = os.wait4(process.pid, os.WNOHANG)
            except ChildProcessError:
                pid = 0
            if pid:
                process.returncode = os.waitstatus_to_exitcode(status)
                break
            if time.monotonic() >= deadline:
                os.killpg(process.pid, 9)
                _, status, usage = os.wait4(process.pid, 0)
                process.returncode = os.waitstatus_to_exitcode(status)
                return {'status': 'timeout', 'wall_s': time.monotonic() - start_wall,
                        'cpu_s': usage.ru_utime + usage.ru_stime,
                        'peak_rss_kb': usage.ru_maxrss, 'returncode': process.returncode}
            time.sleep(.02)
    elapsed = time.monotonic() - start_wall
    output = log_path.read_text(errors='replace')
    lower = output.lower()
    status = ('realizable' if SUCCESS in output else
              'unrealizable' if any(marker in lower for marker in
                                    ('unrealizable', 'not realizable', 'no controller found')) else 'failed')
    stats = {name: int(value) for name, value in
             re.findall(r'Spec Stats (env|sys) vars: (\d+)', output)}
    return {'status': status, 'wall_s': elapsed,
            'cpu_s': usage.ru_utime + usage.ru_stime, 'peak_rss_kb': usage.ru_maxrss,
            'translated_environment_vars_including_primed': stats.get('env'),
            'translated_system_vars_including_primed': stats.get('sys'),
            'translated_environment_vars': stats.get('env', 0) // 2 if 'env' in stats else None,
            'translated_system_vars': stats.get('sys', 0) // 2 if 'sys' in stats else None,
            'returncode': process.returncode}


# @brief : Controller stats.
def controller_stats(directory, module, specification):
    prefix = directory / 'static' / module
    declarations = re.findall(r'(?m)^(env|sys) boolean ([A-Za-z_][A-Za-z_0-9]*);', specification)
    env_count = sum(owner == 'env' for owner, _ in declarations)
    sys_count = sum(owner == 'sys' for owner, _ in declarations)
    trans_file = Path(str(prefix) + '.controller.trans.bdd')
    rows = trans_file.read_text(errors='replace').splitlines()
    header = rows[0].split() if rows else []
    # JTLV's first transition-BDD row lists the current/primed encoding bits.
    # Some exports serialize the count as one integer instead of listing indices.
    try:
        exported_state_bits = int(header[0]) // 2 if len(header) == 1 else len(header) // 2
    except ValueError:
        exported_state_bits = 0
    node_counts = []
    for line in rows[2:]:
        nums = re.findall(r'-?\d+', line)
        if len(nums) == 4:
            node_counts.append(nums)
    return {'declared_environment_variables': env_count, 'declared_system_variables': sys_count,
            'exported_state_bits': exported_state_bits,
            'transition_bdd_first_line': rows[0] if rows else '',
            'transition_bdd_encoded_bits': exported_state_bits,
            'transition_bdd_nodes': len(node_counts)}


# @brief : Main.
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repeats', type=int, default=3)
    parser.add_argument('--timeout', type=float, default=30)
    parser.add_argument('--output', type=Path, default=ROOT / 'build/spectra-runtime')
    parser.add_argument('--jar', type=Path, default=ROOT / 'spectra-cli.jar')
    args = parser.parse_args()
    if args.repeats < 1 or args.timeout <= 0 or not args.jar.is_file():
        parser.error('repeats and timeout must be positive and the Spectra jar must exist')
    output = args.output.resolve()
    if output.exists() and any(output.iterdir()):
        parser.error(f'output directory must be empty: {output}')
    output.mkdir(parents=True, exist_ok=True)
    metadata = {'date_utc': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
                'platform': platform.platform(), 'python': sys.version,
                'cpu_model': next((line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')), 'unknown'),
                'benchmark_script_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                'java': subprocess.run(['java', '-version'], capture_output=True, text=True).stderr,
                'java_heap': '-Xmx1g', 'spectra_jar': str(args.jar.resolve()),
                'timeout_s': args.timeout, 'repeats': args.repeats,
                'timing_scope': 'fresh JVM wall and process CPU, including JVM/Spectra startup; not solver-only'}
    # Generate the fixed-delay spec with the project frontend once; frontend time is excluded.
    tmp = output / 'frontend'
    tmp.mkdir(exist_ok=True)
    frontend = tmp / 'sva_to_spectra'
    env = dict(os.environ)
    env.setdefault('ZIG_GLOBAL_CACHE_DIR', '/tmp/spectra-zig-cache')
    subprocess.run(['zig', 'build-exe', ROOT / 'src/full_sva_to_spectra.zig', '-femit-bin=' + str(frontend)], check=True, env=env)
    frontend_specs = {}
    source_hashes = {}
    for label, sequence in (('FixedMvp', '##5'), ('WindowMvp', '##[2:5]')):
        source = tmp / f'{label}.sva'
        source.write_text(f'module {label}(input bit clk, input bit req, output bit gnt);\n'
                          f'assert property (@(posedge clk) req |-> {sequence} gnt);\nendmodule\n')
        dest = tmp / f'{label}.spectra'
        subprocess.run([frontend, source, dest], check=True, env=env)
        frontend_specs[label] = dest.read_text()
        source_hashes[label] = hashlib.sha256(source.read_bytes()).hexdigest()
    metadata['source_sha256'] = source_hashes
    metadata['spectra_jar_sha256'] = hashlib.sha256(args.jar.read_bytes()).hexdigest()
    (output / 'metadata.json').write_text(json.dumps(metadata, indent=2) + '\n')

    cases = []
    main_kinds = ['baseline', 'fixed_mvp', 'window_mvp', 'compact_window', 'aliases_window', 'committed_onehot']
    for workload in ('unconstrained', 'ready_window', 'late_ready'):
        for kind in (main_kinds if workload == 'unconstrained' else
                     ['fixed2', 'fixed5', 'window_mvp', 'compact_window', 'aliases_window', 'committed_onehot']):
            cases.append((workload, kind, 5))
    for horizon in (3, 8, 12):
        cases.append(('unconstrained', 'compact_window', horizon))
    rng = random.Random(624)
    rng.shuffle(cases)
    # One fresh-JVM warmup, then randomized measured runs.
    warm = spec('Warmup', 'baseline')
    warm_path = output / 'warmup.spectra'
    warm_path.write_text(warm)
    run_measured(['java', '-Xmx1g', '-jar', args.jar.resolve(), '-i', warm_path, '-s', '--static', '--jtlv', '-o', output / 'warmup-controller', '--verbose'], output, output / 'warmup.log', args.timeout)

    all_runs = []
    for workload, kind, horizon in cases:
        label = f'{workload}_{kind}_h{horizon}'
        case_dir = output / label
        case_dir.mkdir(exist_ok=True)
        module = 'Benchmark'
        text = spec(module, kind, horizon, workload)
        if kind in ('fixed_mvp', 'window_mvp'):
            frontend_module = 'FixedMvp' if kind == 'fixed_mvp' else 'WindowMvp'
            text = frontend_specs[frontend_module].replace(f'module {frontend_module}', f'module {module}')
            if workload != 'unconstrained':
                declarations, constraints = workload_lines(workload)
                text = text.replace('env boolean req;', 'env boolean req;\n' + '\n'.join(declarations))
                text += '\n'.join(constraints) + '\n'
        spec_path = case_dir / f'{module}.spectra'
        spec_path.write_text(text)
        for repeat in range(args.repeats):
            run_dir = case_dir / f'run-{repeat + 1:02d}'
            run_dir.mkdir(exist_ok=True)
            control = run_dir / 'controller'
            measured = run_measured(['java', '-Xmx1g', '-jar', args.jar.resolve(), '-i', spec_path,
                                     '-s', '--static', '--jtlv', '-o', control, '--verbose'],
                                    run_dir, run_dir / 'spectra.log', args.timeout)
            if measured['status'] == 'realizable' and measured['returncode'] == 0:
                measured.update(controller_stats(control, module, text))
            record = {'case': label, 'workload': workload, 'encoding': kind, 'horizon': horizon,
                      'repeat': repeat + 1, 'spec_sha256': hashlib.sha256(text.encode()).hexdigest(), **measured}
            all_runs.append(record)
            with (output / 'runs.jsonl').open('a') as stream:
                stream.write(json.dumps(record) + '\n')
            print(json.dumps(record), flush=True)

    summaries = []
    for workload, kind, horizon in cases:
        subset = [r for r in all_runs if r['workload'] == workload and r['encoding'] == kind and r['horizon'] == horizon]
        statuses = sorted({r['status'] for r in subset})
        summary = {'workload': workload, 'encoding': kind, 'horizon': horizon,
                   'status': statuses[0] if len(statuses) == 1 else 'mixed', 'statuses': statuses}
        for metric in ('wall_s', 'cpu_s', 'peak_rss_kb', 'transition_bdd_nodes', 'exported_state_bits'):
            values = sorted(r[metric] for r in subset if metric in r)
            if values:
                summary[metric] = {'median': values[len(values) // 2], 'min': values[0], 'max': values[-1]}
        summaries.append(summary)
    (output / 'report.json').write_text(json.dumps({'metadata': metadata, 'runs': all_runs,
                                                    'summaries': summaries}, indent=2) + '\n')
    print('\nworkload / encoding / h | status | wall median | CPU median | RSS median | BDD nodes', flush=True)
    for r in summaries:
        wall = r.get('wall_s', {}).get('median', '-')
        cpu = r.get('cpu_s', {}).get('median', '-')
        rss = r.get('peak_rss_kb', {}).get('median', '-')
        nodes = r.get('transition_bdd_nodes', {}).get('median', '-')
        print(f"{r['workload']} / {r['encoding']} / {r['horizon']} | {r['status']} | {wall} | {cpu} | {rss} | {nodes}")


if __name__ == '__main__':
    main()
