"""Check ResNet-8 artifact rewrites without a TFLite runtime or model."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name('optimize_dataflow.py')
sys.path.insert(0, str(SCRIPT.parents[2] / 'compiler'))
import target

FLOW_MASK = (1 << 5) | (1 << 6)


def conv(size, channels, kernel=1, fused=False):
    pad = kernel // 2
    desc = dict(opcode=2, flags=15, a=64, b=0x100000, c=0x200000, param=0x300000,
                m=size*size, n=16, k=channels*kernel*kernel,
                words10_12=[size * 0x10001, channels | kernel * 0x1010000,
                            0x101 | pad * 0x1010000])
    if fused:
        desc.update(flags=15 | 128, pool_config=target.pack_pool_config(2, 2, 2, 2))
    return desc


class OptimizeDataflowTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name)
        self.convs = [conv(8, 16), conv(8, 64, 3), conv(2, 16),
                      conv(8, 16, fused=True), conv(56, 64, fused=True),
                      conv(8, 64, 3, fused=True)]
        layers = [dict(opcode='CONV') for _ in self.convs]
        layers.extend([dict(opcode='RESHAPE_ALIAS'), dict(opcode='FC')])
        fc = dict(opcode=1, flags=11, a=64, b=1024, c=2048, param=3072,
                  m=4, n=12, k=64, words10_12=[64, 64, 12])
        raw = b''.join(target.encode(d) for d in self.convs + [fc])
        (self.path / 'descriptors.bin').write_bytes(raw)
        (self.path / 'ddr.bin').write_bytes(bytes(64) + raw + b'end!')
        (self.path / 'manifest.json').write_text(json.dumps(dict(
            layers=layers, descriptor_count=len(self.convs)+1, descriptor_addr=64)))

    def optimize(self, preference, *options):
        subprocess.run([sys.executable, str(SCRIPT), '--model-dir', str(self.path),
                        '--dataflow', preference, *options], check=True, stdout=subprocess.PIPE)
        manifest = json.loads((self.path / 'manifest.json').read_text())
        self.assertEqual(manifest['dataflow_preference'], preference)
        raw = (self.path / 'descriptors.bin').read_bytes()
        ddr = (self.path / 'ddr.bin').read_bytes()
        self.assertEqual(ddr, bytes(64) + raw + b'end!')
        words = (self.path / 'ddr.hex').read_text().split()
        self.assertEqual(b''.join(int(w, 16).to_bytes(4, 'little') for w in words), ddr)
        for i, original in enumerate(self.convs):
            block = raw[i*64:(i+1)*64]
            d = target.decode(block)
            layer = manifest['layers'][i]
            decision = manifest['cost_model']['decisions'][i]
            self.assertEqual(layer['flags'], int.from_bytes(block[1:4], 'little'))
            self.assertEqual(decision['flag'], d['flags'] & FLOW_MASK)
            self.assertEqual(decision['selected'], layer['dataflow'])
            self.assertEqual(layer['dataflow'], {
                0: 'OUTPUT_STATIONARY_A_REUSE',
                32: 'N_BLOCKED_A_REUSE_PSUM',
                64: 'B_STATIONARY',
            }[decision['flag']])
            self.assertEqual(decision['cost'], layer['dataflow_cost'])
            self.assertEqual(decision['reason'], layer['dataflow_reason'])
            self.assertEqual('conv_buf' in d, bool(layer.get('conv_buf', {}).get('mode')))
            d.pop('conv_buf', None)
            d['flags'] &= ~FLOW_MASK
            self.assertEqual(d, original)
        self.assertNotIn('conv_buf', manifest['layers'][-1])
        return manifest, raw

    def test_cycles_default_and_forced_modes(self):
        for preference, flag in [('a', 0), ('b', 64), ('auto', None)]:
            report, raw = self.optimize(preference, '--conv-buf')
            self.assertEqual(report['cost_model']['parameters']['conv_buf_policy'], 'cycles')
            decision = report['cost_model']['decisions'][0]
            plan = report['layers'][0]['conv_buf']
            self.assertEqual(decision['flag'], plan['dataflow_flags'])
            self.assertEqual(decision['cost']['estimated_cycles'], plan['estimated_cycles'])
            self.assertEqual(decision['cost']['estimated_read_bytes'], plan['estimated_read_bytes'])
            if flag is not None:
                self.assertEqual(decision['flag'], flag)
            self.assertEqual(report['layers'][1]['flags'] & FLOW_MASK,
                             64 if preference == 'b' else 32)  # Multi-K.
            self.assertEqual(report['layers'][2]['flags'] & FLOW_MASK, 0)   # Single M.
            self.assertEqual(report['layers'][5]['flags'] & FLOW_MASK, 32)  # Fused multi-K.
            explicit = self.optimize(preference, '--conv-buf', '--conv-buf-policy', 'cycles')
            self.assertEqual((report, raw), explicit)

    def test_unbuffered_multi_k_forces_b_and_counts_short_slice(self):
        report, _ = self.optimize('b')
        decision = report['cost_model']['decisions'][1]
        # M_tiles=16, N_tiles=4, K_tiles=3 with 64 live bytes in the tail.
        self.assertEqual(decision['flag'], 64)
        self.assertEqual(report['layers'][5]['flags'] & FLOW_MASK, 32)
        cost = decision['cost']
        self.assertEqual(cost['b_stationary']['a_loads'], 16*4*3)
        self.assertEqual(cost['b_stationary']['b_loads'], 4*4*3)
        self.assertEqual(cost['b_stationary']['operand_bytes'], (64*4+16*4)*576)
        self.assertEqual(cost['a_stationary']['a_loads'], 16*3)
        self.assertEqual(cost['a_stationary']['b_loads'], 16*4*3)

    def test_traffic_and_disable_on_previously_buffered_package(self):
        original, raw = self.optimize('auto')
        balanced, _ = self.optimize('auto', '--conv-buf', '--conv-buf-policy', 'balanced')
        self.assertEqual(balanced['cost_model']['version'], 2)
        self.assertEqual(balanced['cost_model']['parameters']['conv_buf_policy'], 'balanced')
        forced, _ = self.optimize('b', '--conv-buf', '--conv-buf-policy', 'traffic')
        self.assertEqual(forced['layers'][1]['flags'] & FLOW_MASK, 64)
        self.assertEqual(forced['layers'][5]['flags'] & FLOW_MASK, 32)
        self.optimize('b', '--conv-buf')
        traffic, buffered = self.optimize('auto', '--conv-buf', '--conv-buf-policy', 'traffic')
        self.assertEqual(traffic['cost_model']['decisions'], original['cost_model']['decisions'])
        self.assertNotEqual(raw, buffered)
        self.assertEqual(traffic['layers'][3]['conv_buf']['mode'], 1)
        self.assertEqual(traffic['layers'][4]['conv_buf']['mode'], 0)
        # Remove CBUF metadata and tile words while preserving fused pool config.
        self.assertEqual(self.optimize('auto'), (original, raw))


if __name__ == '__main__':
    unittest.main()
