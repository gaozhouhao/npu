"""Describe the serial, single-active-task contract of the AXI64 FlexCross.

The two-bit task fields name logical clients. L1M staging is internal to RTL.

The sidecar mirrors RTL dispatch. Producer IDs describe only data dependencies.
Activation storage can be reused, so only wait_for governs execution order.
"""
from target import decode, require


_ENGINES = {1: ('FullyConnected', 1), 2: ('Conv', 1), 3: ('MaxPool', 2),
            4: ('GlobalAveragePool', 2), 5: ('Add', 3)}


def plan_tasks(manifest, descriptors):
    """Use the serialized commands, including their actual CBUF and fusion flags."""
    count, base = manifest['descriptor_count'], manifest['descriptor_base']
    require(type(count) is int and 0 < count < 65536 and len(descriptors) == 64 * count,
            'Invalid descriptor count or table size')
    require(type(base) in (int, type(2**64)) and base >= 0 and base % 4 == 0 and
            base + len(descriptors) <= min(manifest['image_bytes'], 1 << 64),
            'Invalid descriptor table address')
    require('graph' in manifest and 'regions' in manifest, 'Task planning needs a graph package')
    graph, regions = manifest['graph'], manifest['regions']
    require(len(graph['nodes']) == count, 'Graph and descriptor counts differ')
    source = graph['input']['name']
    produced = {source: None}
    tasks = []
    for i, node in enumerate(graph['nodes']):
        cmd = decode(descriptors[64*i:64*(i+1)])
        op = cmd['opcode']
        require(op in _ENGINES and _ENGINES[op][0] == node['op'],
                'Opcode mismatch at task %d' % i)
        inputs, out = node['inputs'], node['output']
        require(len(inputs) == (2 if op == 5 else 1) and out not in produced and
                all(name in produced for name in inputs), 'Invalid graph order at task %d' % i)
        # Only ADD reads a second activation. Matrix B is a constant.
        for name, key in zip(inputs + [out], ('a', 'b', 'c') if op == 5 else ('a', 'c')):
            region = regions.get(name, {})
            size = region.get('logical_bytes')
            require(region.get('address') == cmd[key] and type(size) in (int, type(2**64)) and
                    0 < size <= min(manifest['image_bytes'], 1 << 64) - cmd[key],
                    'Activation address mismatch at task %d for %s' % (i, name))

        read_dst = _ENGINES[op][1]
        fused_pool = read_dst == 1 and bool(cmd['flags'] & 128)
        buffered = 'conv_buf' in cmd
        write_src = 2 if fused_pool else read_dst
        header = (i | read_dst << 16 | write_src << 18 | buffered << 20 |
                  fused_pool << 21 | (i != 0) << 22)
        tasks.append(dict(task_id=i, descriptor_addr=base + 64*i, header=header,
                          read_dst=read_dst, write_src=write_src, buffered=buffered,
                          fused_pool=fused_pool, wait_for=i-1 if i else None,
                          producers=[produced[name] for name in inputs if name != source]))
        produced[out] = i
    return dict(schema_version=1, ports=4, data_width=64, max_active=1,
                order='serial', producers_are_hints=True, tasks=tasks)
