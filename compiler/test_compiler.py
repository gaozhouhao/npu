"""SmallCNN numerical, deployment and file integrity tests with NumPy."""
import copy
import json
import shutil
import tempfile
import unittest
from pathlib import Path
import numpy as np
from test_pool_channel_tiling import CompilerFixture
from target import (HERE, MODEL_HEADER, MemoryPlan, digest, encode, load_target,
                    pack_pool_config, pack_pool_padding, pool_output_shape)
from verify_model import rtl_requant, verify_files, execute, compare_rtl_dump, max_pool_valid


class CompilerTests(CompilerFixture, unittest.TestCase):
    def test_pool_reference_arbitrary_strides_and_axes(self):
        value = ((np.arange(11*14*4).reshape(11, 14, 4)*19 % 251)-125).astype('i1')
        for sh, sw in ((1, 1), (3, 3), (5, 5), (2, 5), (5, 1)):
            config = pack_pool_config(3, 2, sh, sw)
            oh, ow = pool_output_shape(11, 14, config)
            expected = np.array([[[max(int(value[y*sh+ky, x*sw+kx, c])
                                      for ky in range(3) for kx in range(2))
                                   for c in range(4)] for x in range(ow)]
                                 for y in range(oh)], dtype='i1')
            np.testing.assert_array_equal(max_pool_valid(np, value, config), expected)
        odd = value[:5, :7]
        legacy = odd[:4, :6].reshape(2, 2, 3, 2, 4).max(axis=(1, 3))
        np.testing.assert_array_equal(max_pool_valid(np, odd), legacy)

    def test_pool_padding_reference_ignores_invalid_negative_samples(self):
        value = (-1-(np.arange(5*7*8).reshape(5, 7, 8) % 128)).astype('i1')
        for geometry, pads in (((3, 3, 2, 2), (0, 0, 1, 1)),
                               ((3, 3, 1, 1), (1, 1, 1, 1)),
                               ((3, 2, 2, 3), (2, 1, 0, 1))):
            config, padding = pack_pool_config(*geometry), pack_pool_padding(*pads)
            kh, kw, sh, sw = geometry
            pt, pl, _, _ = pads
            oh, ow = pool_output_shape(5, 7, config, padding)
            expected = np.empty((oh, ow, 8), dtype='i1')
            for y in range(oh):
                for x in range(ow):
                    for c in range(8):
                        valid = [int(value[iy, ix, c])
                                 for iy in range(y*sh-pt, y*sh-pt+kh)
                                 for ix in range(x*sw-pl, x*sw-pl+kw)
                                 if 0 <= iy < 5 and 0 <= ix < 7]
                        expected[y, x, c] = max(valid)
            actual = max_pool_valid(np, value, config, padding)
            np.testing.assert_array_equal(actual, expected)
            self.assertTrue(np.all(actual < 0))
        single = np.full((1, 1, 4), -128, dtype='i1')
        np.testing.assert_array_equal(
            max_pool_valid(np, single, pack_pool_config(3, 3, 1, 1),
                           pack_pool_padding(1, 1, 1, 1)), single)

    def test_config_mismatch_rejected(self):
        cfg=dict(self.cfg,pe_rows=8)
        with tempfile.TemporaryDirectory(dir=HERE, prefix='test_config_') as td:
            path=Path(td)/'config.json'
            path.write_text(json.dumps(cfg))
            with self.assertRaisesRegex(ValueError,'pe_rows'):
                load_target(path)

    def test_capacity_and_dma_bounds(self):
        p=MemoryPlan(dict(self.cfg,ddr_capacity_bytes=16))
        p.allocate('row',12,[12],'i1','row')
        with self.assertRaisesRegex(ValueError,'capacity'):
            p.allocate('overflow',8,[8],'i1','row')
        with self.assertRaisesRegex(ValueError,'escapes'):
            p.validate_access(8,8,'row')

    def test_rounding_and_saturation(self):
        values=np.array([-1000,-255,-7,-1,0,1,7,255,1000])
        np.testing.assert_array_equal(rtl_requant(np,values,1,1,False),[-128,-128,-4,-1,0,1,4,127,127])
        np.testing.assert_array_equal(rtl_requant(np,values,1,0),np.clip(values,0,127))
        with self.assertRaises(ValueError):
            rtl_requant(np,values,2**31,30)

    def test_all_serialized_images(self):
        results=verify_files(np,self.out)
        self.assertEqual([x['predicted'] for x in results],[7,2,1,0])

    def test_dump_comparator_detects_corruption(self):
        plan=json.loads((self.out/'memory_map.json').read_text())
        _,memory=execute(np,(self.out/'ddr/image_0000.bin').read_bytes(),(self.out/'commands.bin').read_bytes(),plan)
        with tempfile.TemporaryDirectory(dir=HERE, prefix='test_dump_') as td:
            dump=Path(td)/'dump.bin'
            dump.write_bytes(memory)
            compare_rtl_dump(np,self.out,dump,'image_0000')
            memory[plan['regions']['fc_output']['address']]^=1
            dump.write_bytes(memory)
            with self.assertRaisesRegex(ValueError,'fc: first mismatch'):
                compare_rtl_dump(np,self.out,dump,'image_0000')

    def test_fused_interpreter_matches_chain_without_intermediate_writes(self):
        plan = json.loads((self.out/'memory_map.json').read_text())
        descriptors, names, report = self.fused_commands()
        fused_plan = dict(plan, desc_count=len(descriptors), descriptor_layers=names,
                          elided_intermediate_regions=[pair['intermediate_region']
                                                       for pair in report['fused_pairs']])
        commands = b''.join(encode(d) for d in descriptors)
        for image in range(4):
            data = (self.out/f'ddr/image_{image:04d}.bin').read_bytes()
            expected, baseline_memory = execute(np, data, (self.out/'commands.bin').read_bytes(), plan)
            actual, fused_memory = execute(np, data, commands, fused_plan)
            for name, values in expected.items():
                np.testing.assert_array_equal(actual[name], values, err_msg=name)
            for region in fused_plan['elided_intermediate_regions']:
                r = plan['regions'][region]
                start, end = r['address'], r['address']+r['bytes']
                self.assertEqual(fused_memory[start:end], data[start:end])
            for region in ('pool1_output', 'pool2_output_fc_input', 'fc_output'):
                r = plan['regions'][region]
                start, end = r['address'], r['address']+r['bytes']
                self.assertEqual(fused_memory[start:end], baseline_memory[start:end])

    def test_runtime_pool_geometry_matches_fused_and_standalone_execution(self):
        plan = json.loads((self.out/'memory_map.json').read_text())
        data = (self.out/'ddr/image_0000.bin').read_bytes()
        for fields in ((15, 15, 1, 1), (3, 2, 3, 5), (2, 3, 5, 3)):
            descriptors = copy.deepcopy(self.report['descriptors'])
            descriptors[1]['pool_config'] = pack_pool_config(*fields)
            expected, _ = execute(np, data, b''.join(encode(d) for d in descriptors), plan)
            fused, names, _ = self.fused_commands(descriptors)
            actual, _ = execute(np, data, b''.join(encode(d) for d in fused),
                                dict(plan, descriptor_layers=names))
            for name, values in expected.items():
                np.testing.assert_array_equal(actual[name], values, err_msg=name)

    def test_fused_serialized_artifacts_and_dump_comparison(self):
        descriptors, names, fusion = self.fused_commands()
        commands = b''.join(encode(d) for d in descriptors)
        with tempfile.TemporaryDirectory(dir=HERE, prefix='test_fused_') as td:
            out = Path(td)/'artifacts'
            shutil.copytree(self.out, out)
            plan = json.loads((out/'memory_map.json').read_text())
            plan.update(desc_count=len(descriptors), descriptor_layers=names,
                        elided_intermediate_regions=[pair['intermediate_region']
                                                     for pair in fusion['fused_pairs']])
            start = plan['regions']['commands']['address']
            capacity = plan['regions']['commands']['bytes']

            def replace_commands(payload):
                payload = bytearray(payload)
                payload[start:start+capacity] = bytes(capacity)
                payload[start:start+len(commands)] = commands
                return bytes(payload)

            model = (out/'model.bin').read_bytes()
            fields = list(MODEL_HEADER.unpack_from(model))
            fields[-1] = len(descriptors)
            (out/'model.bin').write_bytes(MODEL_HEADER.pack(*fields)+
                                         replace_commands(model[MODEL_HEADER.size:]))
            for path in (out/'ddr').glob('image_*.bin'):
                path.write_bytes(replace_commands(path.read_bytes()))
            (out/'commands.bin').write_bytes(commands)
            (out/'memory_map.json').write_text(json.dumps(plan))
            report = copy.deepcopy(self.report)
            report.update(descriptors=descriptors, descriptor_layers=names, fusion=fusion,
                          hardware_config=self.cfg)
            (out/'compilation_report.json').write_text(json.dumps(report))
            manifest = json.loads((out/'manifest.json').read_text())
            manifest['files']['commands.bin']['shape'] = [len(descriptors), 16]
            for name, entry in manifest['files'].items():
                path = out/name
                entry.update(bytes=path.stat().st_size, sha256=digest(path))
                if name.endswith(('/conv1.bin', '/conv2.bin')):
                    entry.pop('load_address', None)
            (out/'manifest.json').write_text(json.dumps(manifest))
            self.assertEqual([item['predicted'] for item in verify_files(np, out)], [7, 2, 1, 0])
            _, memory = execute(np, (out/'ddr/image_0000.bin').read_bytes(), commands, plan)
            dump = Path(td)/'dump.bin'
            dump.write_bytes(memory)
            result = compare_rtl_dump(np, out, dump, 'image_0000')
            self.assertEqual(result['compared_outputs'], ['pool1', 'pool2', 'fc'])


if __name__=='__main__':
    unittest.main(verbosity=2)
