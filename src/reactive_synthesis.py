#!/usr/bin/env python3
"""Reactive synthesis: standard SVA specifications to controller RTL.

The optional --yosys flag then invokes the separate logic_synthesis stage:
RTL to gate-level netlist. PPA optimization remains a stretch goal.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from logic_synthesis import logic_synthesize

ROOT = Path(__file__).resolve().parent.parent


def reactive_synthesize(source, output_dir, reset, reset_name=None, jar=ROOT / 'spectra-cli.jar', timeout=60, yosys=False, yosys_no_fsm=False):
    if yosys_no_fsm and not yosys:
        raise ValueError('yosys_no_fsm requires Yosys logic synthesis')
    source, output_dir, jar = Path(source).resolve(), Path(output_dir).resolve(), Path(jar).resolve()
    if output_dir.exists() and any(output_dir.iterdir()):
        raise ValueError(f'Output directory must be new or empty: {output_dir}')
    if not source.is_file() or not jar.is_file():
        raise ValueError('The input file and spectra-cli.jar must exist')
    env = dict(os.environ)
    # Do not require writes to the user-global Zig cache.
    env.setdefault('ZIG_GLOBAL_CACHE_DIR', '/tmp/spectra-zig-cache')
    with tempfile.TemporaryDirectory(prefix='sva-synthesis-') as tmp:
        stage = Path(tmp)
        log = []

        def run(*args, cwd=None):
            result = subprocess.run([str(a) for a in args], text=True, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, env=env, timeout=timeout, cwd=cwd)
            log.append('$ ' + ' '.join(str(a) for a in args) + '\n' + result.stdout)
            if result.returncode:
                raise RuntimeError(result.stdout.strip() or f'Command failed: {args[0]}')
            return result.stdout

        for name in ('sva_to_spectra', 'spectra_to_sv'):
            run('zig', 'build-exe', ROOT / 'src' / f'{name}.zig', '-femit-bin=' + str(stage / name))
        run(stage / 'sva_to_spectra', source, stage / 'input.spectra')
        spectra = (stage / 'input.spectra').read_text()
        module = re.match(r'module ([A-Za-z_][A-Za-z_0-9]*)\n', spectra).group(1)
        spec = stage / f'{module}.spectra'
        (stage / 'input.spectra').rename(spec)
        # Pure Java BDDs keep the MVP portable without loading a native library.
        result = run('java', '-jar', jar, '-i', spec, '-s', '--static', '--jtlv', '-o', stage / 'controller')
        # Spectra sometimes returns exit status zero on unsuccessful synthesis.
        if 'Result: Successfully synthesized a static controller in output folder' not in result:
            raise RuntimeError('Spectra did not synthesize a controller:\n' + result)
        prefix = stage / 'controller' / 'static' / module
        if not all(Path(str(prefix) + suffix).is_file() for suffix in
                   ('.vars.doms', '.controller.init.bdd', '.controller.trans.bdd')):
            raise RuntimeError('Spectra reported success but the static controller files are missing')
        rtl = stage / f'{module}.sv'
        internals = re.findall(r'^// sva-internal ([A-Za-z_][A-Za-z_0-9]*)$', spectra, re.M)
        outputs = [name for name in re.findall(r'^sys boolean ([A-Za-z_][A-Za-z_0-9]*);$', spectra, re.M) if name not in set(internals)]
        args = [stage / 'spectra_to_sv', prefix, rtl, module, '--reset', reset, '--outputs', ','.join(outputs)]
        if internals:
            args += ['--internals', ','.join(internals)]
        vectors = re.findall(r'^// sva-vector (?:input|output|internal) ([A-Za-z_][A-Za-z_0-9]*) ([0-9]+)$', spectra, re.M)
        if vectors:
            args += ['--vectors', ','.join(f'{name}:{width}' for name, width in vectors)]
        if reset_name:
            args += ['--reset-name', reset_name]
        run(*args)
        run('verilator', '--lint-only', '--top-module', module, rtl)
        (stage / 'reactive_synthesis.log').write_text('\n'.join(log))
        logic_artifacts = logic_synthesize(rtl, module, run, no_fsm=yosys_no_fsm) if yosys else []
        # Publish only after successful translation, synthesis, conversion and lint.
        output_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(spec, output_dir / spec.name)
        shutil.copy2(rtl, output_dir / rtl.name)
        shutil.copy2(stage / 'reactive_synthesis.log', output_dir / 'reactive_synthesis.log')
        shutil.copytree(stage / 'controller', output_dir / 'controller', dirs_exist_ok=True)
        for artifact in logic_artifacts:
            shutil.copy2(artifact, output_dir / artifact.name)
        return output_dir / rtl.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('input', type=Path)
    parser.add_argument('-o', '--output-dir', type=Path, required=True)
    parser.add_argument('--reset', required=True, choices=('sync-high', 'sync-low', 'async-high', 'async-low'))
    parser.add_argument('--reset-name')
    parser.add_argument('--jar', type=Path, default=ROOT / 'spectra-cli.jar')
    parser.add_argument('--yosys', action='store_true', help='After reactive synthesis, run Yosys logic synthesis to produce/check a netlist')
    parser.add_argument('--yosys-no-fsm', action='store_true', help='With --yosys, disable FSM passes and preserve the generated binary state encoding')
    parser.add_argument('--timeout', type=int, default=60, help='Timeout in seconds for each command')
    args = parser.parse_args()
    if args.yosys_no_fsm and not args.yosys:
        parser.error('--yosys-no-fsm requires --yosys')
    try:
        rtl = reactive_synthesize(args.input, args.output_dir, args.reset, args.reset_name, args.jar, args.timeout, args.yosys, args.yosys_no_fsm)
    except (ValueError, RuntimeError, OSError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f'{error}\n')
    print(f'Reactive synthesis complete; controller RTL compiled with Verilator: {rtl}')
    if args.yosys:
        print(f'Logic synthesis complete; Yosys netlist compiled with Verilator: {rtl.with_suffix(".netlist.v")}')


if __name__ == '__main__':
    main()
