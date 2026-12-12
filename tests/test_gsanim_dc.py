"""Run after ./build.sh with xvfb-run -a python3 tests/test_gsanim_dc.py."""
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]


class LargeTrackTest(unittest.TestCase):
    def test_dc_only_step_track(self):
        # Just above the 256 MiB full-SH cap. Stream the fixture too, so the
        # test does not require a quarter-gigabyte Python byte string.
        count = 22000
        manifest = dict(format='gsanim', version='0.1', gaussian_count=count,
                        sh_degree=3, state_count=256, duration_seconds=2,
                        coordinate_system='blender_world_z_up_meters',
                        color_encoding='display_referred_agx_baked', interpolation='step',
                        keys=[dict(time_seconds=0, state=0), dict(time_seconds=1, state=255)])
        names = ['x', 'y', 'z', 'nx', 'ny', 'nz']
        for prefix, n in [('f_dc', 3), ('f_rest', 45), ('opacity', 1), ('scale', 3), ('rot', 4)]:
            names.extend(prefix if n == 1 else f'{prefix}_{i}' for i in range(n))
        header = f'ply\nformat binary_little_endian 1.0\nelement vertex {count}\n'
        header += ''.join(f'property float {name}\n' for name in names) + 'end_header\n'
        # Only the last Gaussian is visible. The fly camera faces +Y in Z-up scenes.
        def row(y):
            return struct.pack('<62f', 0, y, 0, 0, 0, 0, 2, -2, -2, *([0]*45),
                               10, -2, -2, -2, 1, 0, 0, 0)

        with tempfile.TemporaryDirectory() as folder:
            asset = Path(folder) / 'loop.gsanim'
            pixels = Path(folder) / 'frame.f32'
            with zipfile.ZipFile(asset, 'w', zipfile.ZIP_DEFLATED, compresslevel=1) as z:
                z.writestr('manifest.json', json.dumps(manifest))
                z.writestr('base.ply', header.encode() + row(-1)*(count-1) + row(1))
                z.writestr('scales.bin', struct.pack('<48f', *([1]*48)))
                with z.open('deltas.bin', 'w') as stream:
                    zeros = bytes(count*48)
                    for _ in range(254):
                        stream.write(zeros)
                    stream.write(zeros[:-48] + struct.pack('<3b45x', -4, 0, 4))
            for second, channel in [(0.99, 0), (1, 2), (2, 0)]:
                subprocess.run(['bash', 'tests/render_gsanim.sh', f'ply={asset}', 'frames=1',
                                'width=65', 'height=65', f'fixed_time={second}', f'linear_capture={pixels}'],
                               env=dict(os.environ, MESA_EXTENSION_OVERRIDE='-GL_NVX_gpu_memory_info'),
                               cwd=ROOT, check=True, timeout=60, stdout=subprocess.DEVNULL)
                center = struct.unpack_from('<4f', pixels.read_bytes(), 16*(65*65//2))
                self.assertGreater(center[channel], .9)
                self.assertLess(center[2-channel], .1)


if __name__ == '__main__':
    unittest.main()
