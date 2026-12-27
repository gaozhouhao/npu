"""Keep the synthetic ResNet-50 timing fixture and scheduled graph package reproducible."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import prepare_resnet50_replay as replay
from run_graph_model import file_hash, load_package


class ReplayTests(unittest.TestCase):
    def test_seed8_replay_and_cycles_package(self):
        with tempfile.TemporaryDirectory() as tmp:
            base, package = Path(tmp)/'base', Path(tmp)/'package'
            replay.prepare(base, 8)
            self.assertEqual({p.name for p in base.iterdir()}, {'ddr.bin', 'manifest.json'})
            manifest = json.loads((base/'manifest.json').read_text())
            self.assertEqual(file_hash(base/'ddr.bin'), manifest['ddr_sha256'])
            self.assertEqual(manifest['ddr_sha256'],
                             '0d00133a439bb6e90a226de627e282a476241e2bf9d1284306885f61fd587516')

            subprocess.run([sys.executable, replay.__file__, str(package), '--package'],
                           check=True, cwd=tmp)
            plan, image, descriptors, hashes = load_package(package)
            self.assertEqual(plan['descriptor_count'], 72)
            self.assertEqual(plan['weights'], 'synthetic')
            self.assertFalse(plan['calibrated'])
            self.assertEqual(plan['conv_schedule']['policy'], 'cycles')
            self.assertEqual(len(plan['conv_schedule']['layers']), 53)
            self.assertEqual(plan['archived_base_descriptors_sha256'], manifest['descriptors_sha256'])
            self.assertEqual(plan['base_ddr_sha256'], manifest['ddr_sha256'])
            self.assertEqual(plan['descriptors_sha256'], hashes['descriptors.bin'])
            # Reversing only the grouped B choices must reproduce both V20
            # digests, including the complete synthetic weights and inputs.
            previous = bytearray(descriptors)
            for index in (21, 25, 29):
                choice = plan['conv_schedule']['layers'][str(index)]
                self.assertEqual(choice['dataflow_flags'], 64)
                self.assertLess(100*choice['grouped_b_cycles'], 96*choice['grouped_a_cycles'])
                flag = index*64+1
                self.assertEqual(previous[flag] & 96, 64)
                previous[flag] ^= 96
            self.assertEqual(hashlib.sha256(previous).hexdigest(),
                             '2ca95a2d74a530de12bc0e2a5654fecab7fb49914a63f40ce791b1d94a896803')
            offset = plan['descriptor_base']
            old_image = bytearray(image)
            old_image[offset:offset+len(previous)] = previous
            self.assertEqual(hashlib.sha256(old_image).hexdigest(),
                             '80acdf16269a7950f0dba7c45296907ef8c07b632ba75f0c424588fe514b150d')

    def test_existing_package_files_are_preserved(self):
        for name in ('ddr.bin', 'manifest.json', 'descriptors.bin', 'ddr.hex'):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                dest = Path(tmp)/name
                dest.write_bytes(b'keep')
                with self.assertRaises(FileExistsError):
                    replay.prepare(Path(tmp), 8, package=True)
                self.assertEqual(dest.read_bytes(), b'keep')


if __name__ == '__main__':
    unittest.main()
