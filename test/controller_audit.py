# @file : test/controller_audit.py
# @brief : Controller audit regression checks.
# @author : vishal.
# File styled by GPT-6.
# @see README.md, src/root.zig
"""Independent test oracle for native controller certificates."""
import itertools
import json


# @brief :  bdd.
def _bdd(document, current, following):
    nodes = {node['id']: node for node in document['nodes']}
    at = document['root']
    while at > 1:
        node = nodes[at]
        index, prime = divmod(node['variable'], 2)
        at = node['high'] if ((following if prime else current) >> index) & 1 else node['low']
    return bool(at)


# @brief : Check original BDD membership and the exact deterministic quotient.
def validate_audit(audit, observable_names):
    """Check original BDD membership and the exact deterministic quotient."""
    fields, states, edges = audit['fields'], audit['states'], audit['edges']
    observed = sum(((1 << f['bits']) - 1) << f['offset'] for f in fields if f['name'] in observable_names)
    env_mask = sum(((1 << f['bits']) - 1) << f['offset'] for f in fields if f['env'])
    originals = {i: {} for i in range(len(states) + 1)}
    for edge in edges:
        source, target, inp, value = (edge[k] for k in ('from', 'target', 'input', 'valuation'))
        if source not in originals or not 1 <= target <= len(states) or states[target - 1] != value:
            raise ValueError('Invalid controller edge/state reference')
        if any(((value >> f['offset']) & ((1 << f['bits']) - 1)) >= len(f['values']) for f in fields):
            raise ValueError('Controller valuation is outside an exported variable domain')
        if value & env_mask != inp or inp in originals[source]:
            raise ValueError('Controller is not a deterministic response to environment inputs')
        current = 0 if source == 0 else states[source - 1]
        allowed = _bdd(audit['initial_bdd'], value, 0) if source == 0 else _bdd(audit['transition_bdd'], current, value)
        if not allowed:
            raise ValueError('Candidate edge is outside the Spectra controller')
        originals[source][inp] = edge
    # Verify totality wherever the exported controller permits a response.
    env_fields, sys_fields = ([f for f in fields if f['env']], [f for f in fields if not f['env']])
    # @brief : Valuations.
    def valuations(group):
        return [sum(value << f['offset'] for f, value in zip(group, values))
                for values in itertools.product(*(range(len(f['values'])) for f in group))]
    env_values, sys_values = valuations(env_fields), valuations(sys_fields)
    for source, outgoing in originals.items():
        current = 0 if source == 0 else states[source - 1]
        for inp in env_values:
            if inp in outgoing:
                continue
            allowed = any(_bdd(audit['initial_bdd'], inp | system, 0) if source == 0 else
                          _bdd(audit['transition_bdd'], current, inp | system) for system in sys_values)
            if allowed:
                raise ValueError('Candidate dropped an environment input with a permitted response')
    opt = audit['optimization']
    partition, count = opt['partition'], opt['optimized_state_count']
    if len(partition) != len(states) + 1 or partition[0] != 0 or set(partition) != set(range(count)):
        raise ValueError('Invalid state-reduction partition')
    reduced = {i: {} for i in range(count)}
    for edge in audit['optimized_edges']:
        if edge['from'] not in reduced or not 0 <= edge['target'] < count or edge['input'] in reduced[edge['from']]:
            raise ValueError('Invalid quotient edge')
        reduced[edge['from']][edge['input']] = (edge['target'], edge['valuation'] & observed)
    for source, outgoing in originals.items():
        expected = {inp: (partition[e['target']], e['valuation'] & observed) for inp, e in outgoing.items()}
        if expected != reduced[partition[source]]:
            raise ValueError('State reduction changed observable behavior')
    if opt['encoding'] == 'counter':
        phases = opt['phase_blocks']
        if env_fields or count < 2 or count & (count - 1) or len(phases) != count or set(phases) != set(range(count)) or phases[0] != 0:
            raise ValueError('Invalid counter-recognition certificate')
        for phase, block in enumerate(phases):
            if len(reduced[block]) != 1 or 0 not in reduced[block] or reduced[block][0][0] != phases[(phase + 1) % count]:
                raise ValueError('Recognized counter is not an unconditional cycle')
    if opt['encoding'] == 'shift_register':
        pipeline = opt['pipeline']
        stages, values = pipeline['stages'], pipeline['state_values']
        input_mask, output_mask = 1 << pipeline['input_offset'], 1 << pipeline['output_offset']
        if not 1 <= stages <= 16 or len(values) != count or values[0] != 0 or env_mask != input_mask or observed != output_mask:
            raise ValueError('Invalid pipeline-recognition certificate')
        mask = (1 << stages) - 1
        if any(not 0 <= value <= mask for value in values):
            raise ValueError('Pipeline state is outside the register width')
        for state, outgoing in reduced.items():
            if set(outgoing) != {0, input_mask}:
                raise ValueError('Pipeline replacement changed input availability')
            for inp, (target, output) in outgoing.items():
                expected = (values[state] >> (stages - 1)) * output_mask
                if output != expected or values[target] != ((values[state] << 1) | bool(inp)) & mask:
                    raise ValueError('Pipeline replacement changed controller behavior')
    if opt['encoding'] == 'register_network':
        network = opt['register_network']
        registers, values = network['registers'], network['state_values']
        residual, residual_count = network['residual_states'], network['residual_state_count']
        if not 1 <= len(registers) <= 64 or len(values) != count or len(residual) != count or not 1 <= residual_count < count:
            raise ValueError('Invalid register decomposition dimensions')
        if any(not isinstance(v, int) or not 0 <= v < (1 << len(registers)) for v in values):
            raise ValueError('Invalid extracted register value')
        if any(not isinstance(v, int) or not 0 <= v < residual_count for v in residual):
            raise ValueError('Invalid residual controller state')
        if len(set(zip(values, residual))) != count:
            raise ValueError('Register decomposition loses state information')
        if sum(int(reg['reset']) << i for i, reg in enumerate(registers)) != values[0]:
            raise ValueError('Register reset differs from BOOT')

        # @brief : Atom.
        def atom(node, inp, data):
            kind, index = node['kind'], node['index']
            if not isinstance(index, int) or index < 0:
                raise ValueError('Invalid expression index')
            if kind == 'constant' and index in (0, 1):
                value = index
            elif kind == 'input' and index < 64 and env_mask & (1 << index):
                value = (inp >> index) & 1
            elif kind == 'register' and index < len(registers):
                value = (data >> index) & 1
            else:
                raise ValueError('Invalid expression atom')
            return value ^ bool(node['invert'])

        # @brief : Expression.
        def expression(expr, inp, data):
            condition = expr['condition']
            if condition is None:
                if expr['else_value'] is not None:
                    raise ValueError('Unexpected alternative in direct expression')
                return atom(expr['then_value'], inp, data)
            if expr['else_value'] is None:
                raise ValueError('Missing mux alternative')
            # Validate both arms even if only one is selected on this edge.
            yes, no = atom(expr['then_value'], inp, data), atom(expr['else_value'], inp, data)
            return yes if atom(condition, inp, data) else no

        outputs = network['outputs']
        offsets = [out['offset'] for out in outputs]
        if len(set(offsets)) != len(offsets) or any(not isinstance(i, int) or not 0 <= i < 64 for i in offsets):
            raise ValueError('Invalid decomposed output offsets')
        if sum(1 << i for i in offsets) != observed:
            raise ValueError('Register decomposition dropped an output')
        for state, outgoing in reduced.items():
            if len(outgoing) != len(env_values) or set(outgoing) != set(env_values):
                raise ValueError('Register decomposition changed input availability')
            for inp, (target, output) in outgoing.items():
                next_data = sum(expression(reg['update'], inp, values[state]) << i for i, reg in enumerate(registers))
                if next_data != values[target]:
                    raise ValueError('Inferred update changed controller behavior')
                for out in outputs:
                    if out['expression'] is not None and expression(out['expression'], inp, values[state]) != (output >> out['offset']) & 1:
                        raise ValueError('Inferred output changed controller behavior')
    if opt['encoding'] == 'word_datapath':
        network = opt['word_network']
        inputs, words, nodes, values = (network[k] for k in ('inputs', 'words', 'nodes', 'state_values'))
        if not words or not nodes or len(nodes) > 16384 or len(values) != count:
            raise ValueError('Invalid word decomposition dimensions')
        field_bits = {f['offset']: f for f in fields if f['bits'] == 1 and f['values'] == ['false', 'true']}
        # @brief : Offsets.
        def offsets(group, environment):
            width, bits = group['width'], group['bit_offsets']
            if not isinstance(width, int) or not 1 <= width <= 8 or len(bits) != width or len(set(bits)) != width:
                raise ValueError('Invalid word width/binding')
            for bit in bits:
                if bit not in field_bits or field_bits[bit]['env'] != environment:
                    raise ValueError('Word binding changed signal ownership')
            return sum(1 << bit for bit in bits)
        occupied = 0
        for inp in inputs:
            bits = offsets(inp, True)
            if bits & occupied:
                raise ValueError('Overlapping word inputs')
            occupied |= bits
        if occupied != env_mask:
            raise ValueError('Word datapath dropped an input')
        total, reset = 0, 0
        for word in words:
            bits = offsets(word, False)
            if bits & occupied or word['width'] < 2 or not 0 <= word['reset'] < (1 << word['width']):
                raise ValueError('Invalid word state/reset')
            occupied |= bits
            reset |= word['reset'] << total
            total += word['width']
        if total > 64 or any(not isinstance(v, int) or not 0 <= v < (1 << total) for v in values) or len(set(values)) != count or values[0] != reset:
            raise ValueError('Word state encoding/reset loses controller information')
        for i, node in enumerate(nodes):
            op, width = node['op'], node['width']
            if not isinstance(width, int) or not 1 <= width <= 8:
                raise ValueError('Invalid expression width')
            lhs, rhs, other = (node[k] for k in ('lhs', 'rhs', 'other'))
            if any(v is not None and (not isinstance(v, int) or not 0 <= v < i) for v in (lhs, rhs, other)):
                raise ValueError('Word expression is not an acyclic graph')
            if op in ('constant', 'input', 'word'):
                if any(v is not None for v in (lhs, rhs, other)):
                    raise ValueError('Unexpected leaf operands')
                if op == 'constant' and not 0 <= node['value'] < (1 << width):
                    raise ValueError('Invalid constant')
                if op in ('input', 'word'):
                    group = inputs if op == 'input' else words
                    if not isinstance(node['index'], int) or not 0 <= node['index'] < len(group) or group[node['index']]['width'] != width:
                        raise ValueError('Invalid word reference')
            elif op in ('copy', 'bit_not', 'bit'):
                if lhs is None or rhs is not None or other is not None:
                    raise ValueError('Invalid unary expression')
                if op == 'bit' and (width != 1 or not 0 <= node['index'] < nodes[lhs]['width']):
                    raise ValueError('Invalid word bit select')
            elif op == 'mux':
                if lhs is None or rhs is None or other is None or nodes[lhs]['width'] != 1 or nodes[rhs]['width'] != width or nodes[other]['width'] != width:
                    raise ValueError('Invalid word mux')
            elif op in ('add', 'sub', 'bit_and', 'bit_or', 'bit_xor', 'eq', 'lt', 'le'):
                if lhs is None or rhs is None or other is not None or (op in ('eq', 'lt', 'le') and width != 1):
                    raise ValueError('Invalid binary expression')
            else:
                raise ValueError('Unknown word operation')
        roots = [w['update'] for w in words] + [o['expression'] for o in network['outputs']]
        if any(not isinstance(root, int) or not 0 <= root < len(nodes) for root in roots):
            raise ValueError('Invalid word expression root')
        output_offsets = [o['offset'] for o in network['outputs']]
        if len(set(output_offsets)) != len(output_offsets) or any(not isinstance(i, int) or not 0 <= i < 64 for i in output_offsets) or sum(1 << i for i in output_offsets) != observed:
            raise ValueError('Word datapath dropped an output')
        if any(nodes[w['update']]['width'] != w['width'] for w in words) or any(nodes[o['expression']]['width'] != 1 for o in network['outputs']):
            raise ValueError('Word expression result width mismatch')
        # @brief : Extract.
        def extract(value, group):
            return sum(((value >> bit) & 1) << i for i, bit in enumerate(group['bit_offsets']))
        # @brief : Unpack.
        def unpack(value):
            result = []
            for word in words:
                result.append(value & ((1 << word['width']) - 1))
                value >>= word['width']
            return result
        for state, outgoing in reduced.items():
            if set(outgoing) != set(env_values):
                raise ValueError('Word datapath changed input availability')
            current_words = unpack(values[state])
            for inp, (target, output) in outgoing.items():
                current_inputs = [extract(inp, group) for group in inputs]
                computed = []
                for node in nodes:
                    op, index = node['op'], node['index']
                    a = computed[node['lhs']] if node['lhs'] is not None else 0
                    b = computed[node['rhs']] if node['rhs'] is not None else 0
                    if op == 'constant': value = node['value']
                    elif op == 'input': value = current_inputs[index]
                    elif op == 'word': value = current_words[index]
                    elif op == 'copy': value = a
                    elif op == 'bit_not': value = ~a
                    elif op == 'bit': value = a >> index
                    elif op == 'add': value = a + b
                    elif op == 'sub': value = a - b
                    elif op == 'bit_and': value = a & b
                    elif op == 'bit_or': value = a | b
                    elif op == 'bit_xor': value = a ^ b
                    elif op == 'eq': value = a == b
                    elif op == 'lt': value = a < b
                    elif op == 'le': value = a <= b
                    else: value = b if a else computed[node['other']]
                    computed.append(int(value) & ((1 << node['width']) - 1))
                if [computed[w['update']] for w in words] != unpack(values[target]):
                    raise ValueError('Word update changed controller behavior')
                if any(computed[o['expression']] != (output >> o['offset']) & 1 for o in network['outputs']):
                    raise ValueError('Word output changed controller behavior')



