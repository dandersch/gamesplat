"""Run ./build.sh, then xvfb-run -a python3 tests/test_gps_render.py."""
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
RED = (2, -2, -2)
BLUE = (-2, -2, 2)


class GPSRenderTests(unittest.TestCase):
    def render(self, rows, frames=1, ss=1, accumulate=True, extra=(), budget_m=1):
        with tempfile.TemporaryDirectory() as directory:
            scene = Path(directory) / 'scene.ply'
            pixels = Path(directory) / 'frame.f32'
            with scene.open('wb') as f:
                f.write(f'ply\nformat binary_little_endian 1.0\nelement vertex {len(rows)}\n'.encode())
                for name in 'x y z scale_0 scale_1 scale_2 f_dc_0 f_dc_1 f_dc_2'.split():
                    f.write(f'property float {name}\n'.encode())
                f.write(b'end_header\n')
                for z, scale, rgb in rows:
                    f.write(struct.pack('<9f', 0, 0, z, *([math.log(scale)] * 3), *rgb))
            # llvmpipe can report a tiny synthetic NVX free-memory budget.
            env = dict(os.environ, MESA_EXTENSION_OVERRIDE='-GL_NVX_gpu_memory_info')
            run = subprocess.run(['bash', 'tests/render_gsanim.sh', f'ply={scene}',
                                  'render_mode=gps', 'width=97', 'height=65', f'gps_budget_m={budget_m}',
                                  f'gps_ss={ss}', f'frames={frames}', f'linear_capture={pixels}',
                                  'gps_accumulation=' + ('on' if accumulate else 'off'), *extra],
                                 cwd=ROOT, env=env, text=True, capture_output=True, timeout=60)
            self.assertEqual(run.returncode, 0, run.stderr)
            stats = re.search(r'GPS requested=(\d+) clipped=(\d+) samples=(\d+)', run.stdout)
            self.assertIsNotNone(stats, run.stderr)
            image = list(struct.iter_unpack('<4f', pixels.read_bytes()))
            self.assertEqual(len(image), 97 * 65)
            return tuple(map(int, stats.groups())), image

    def test_empty_dispatch(self):
        stats, image = self.render([(-1, .1, RED)], frames=2)
        self.assertEqual(stats, (0, 0, 2))
        self.assertTrue(all(a == 0 and abs(r - .1) < 1e-6 for r, g, b, a in image))

    def test_offscreen_footprint(self):
        # With a 90 degree vertical FOV, the center is 32.5 * 1.85 pixels
        # from the middle, outside the viewport but inside the frustum guard.
        yaw = [f'fly_yaw={math.atan(1.85)}']
        small, _ = self.render([(1, .001, RED)] * 32, extra=yaw)
        self.assertEqual(small[0], 0)
        wide, image = self.render([(1, .04, BLUE)] * 32, extra=yaw)
        self.assertGreater(wide[0], 0)
        self.assertTrue(any(b > .5 for r, g, b, a in image))

    def test_depth_and_ties(self):
        # Identical screen footprints: the nearest red layer wins, including
        # when later blue splats tie its depth. Cross workgroup boundaries.
        # The first two depths round to the same normalized depth; ordering
        # them in view space must still prefer the second layer.
        rows = [(10.000001, 2, BLUE)] * 320 + [(10, 2, RED)] * 320 + [(10, 2, BLUE)] * 320
        stats, image = self.render(rows, ss=2, frames=3)
        self.assertEqual(stats[1:], (0, 3))
        self.assertEqual(image[len(image) // 2], (1, 0, 0, 1))

    def test_history(self):
        rows = [(1, .23, RED), (1.5, .5, BLUE)]
        for ss in [1, 2, 3, 4]:
            with self.subTest(ss=ss):
                _, first = self.render(rows, ss=ss)
                _, second = self.render(rows, frames=2, ss=ss, accumulate=False)
                stats, average = self.render(rows, frames=2, ss=ss)
                self.assertEqual(stats[2], 2)
                self.assertNotEqual(first, second)
                error = max(abs((a+b)/2-c) for p, q, r in zip(first, second, average)
                            for a, b, c in zip(p, q, r))
                self.assertLess(error, 1e-6)

    def test_camera_and_mode_changes(self):
        rows = [(1, .17, RED), (2, .45, BLUE)]
        moving, _ = self.render(rows, frames=5, extra=['camera_motion=look'])
        self.assertEqual(moving[2], 1)
        # One alpha and one stochastic frame precede three GPS frames. The
        # shared projection must be rebuilt before the GPS history starts.
        switched, image = self.render(rows, frames=5, extra=['exercise_modes=1'])
        self.assertEqual(switched[2], 3)
        self.assertTrue(any(r > .5 for r, g, b, a in image))

    def test_multirow_dispatch(self):
        # A full default budget needs 65,536 groups, one beyond the portable
        # X limit. The native harness checks the indirect command dimensions.
        stats, image = self.render([(1, 1, RED)] * 2048, budget_m=16)
        self.assertGreater(stats[0], 16 * 1024 * 1024)
        self.assertEqual(stats[1:], (1, 1))
        self.assertEqual(image[len(image) // 2], (1, 0, 0, 1))

    def test_clipped_work(self):
        rows = [(1, 1, RED)] * 128
        stats, image = self.render(rows, frames=2)
        self.assertGreater(stats[0], 1024 * 1024)
        self.assertEqual(stats[1:], (1, 2))
        self.assertEqual(image[len(image) // 2], (1, 0, 0, 1))
        resized, _ = self.render(rows, frames=3, extra=['resize_gps=1'])
        self.assertEqual(resized, (stats[0], 0, 2))


if __name__ == '__main__':
    unittest.main()
