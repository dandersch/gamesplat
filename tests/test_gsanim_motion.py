"""After ./build.sh: xvfb-run -a python3 tests/test_gsanim_motion.py"""
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]
IDENTITY = (1, 0, 0, 0)
GRAY = (.5, .5, .5)
SIZE = (.12, .05, .035)


def header(n):
    names = 'x y z nx ny nz'.split()
    for prefix, count in [('f_dc', 3), ('f_rest', 45), ('opacity', 1), ('scale', 3), ('rot', 4)]:
        names.extend(prefix if count == 1 else f'{prefix}_{i}' for i in range(count))
    text = f'ply\nformat binary_little_endian 1.0\nelement vertex {n}\n'
    return (text + ''.join(f'property float {k}\n' for k in names) + 'end_header\n').encode()


def row(center, rgb=GRAY, q=IDENTITY, scale=SIZE, opacity=10):
    dc = [(x-.5)*math.sqrt(4*math.pi) for x in rgb]
    return struct.pack('<62f', *center, 0, 0, 0, *dc, *([0]*45), opacity, *map(math.log, scale), *q)


def pack(path, rows, tracks=(), motion=(), layers=(), colors=b''):
    manifest = dict(format='gsanim', version='0.4', gaussian_count=len(rows), sh_degree=3,
                    coordinate_system='blender_world_z_up_meters', color_encoding='display_referred_agx_baked',
                    duration_seconds=4, tracks=tracks, layers=layers, provenance={'source': 'synthetic'})
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as z:
        z.writestr('manifest.json', json.dumps(manifest))
        z.writestr('base.ply', header(len(rows)) + b''.join(rows))
        z.writestr('motion.bin', struct.pack(f'<{len(motion)}f', *motion))
        z.writestr('layers.bin', colors)


class MotionTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / 'scene.gsanim'

    def harness(self, *args):
        return subprocess.run(['bash', 'tests/render_gsanim.sh', f'ply={self.path}', 'width=161',
                               'height=121', *args], cwd=ROOT, capture_output=True, text=True, timeout=60,
                              env=dict(os.environ, MESA_EXTENSION_OVERRIDE='-GL_NVX_gpu_memory_info'))

    def render(self, t, *args, invalid=False):
        pixels = self.path.with_suffix('.raw')
        time = [] if t is None else [f'fixed_time={t}']
        result = self.harness('frames=2', *time, f'linear_capture={pixels}', *args)
        if invalid:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Invalid, unsupported, or over-limit GSAnim', result.stderr)
            return
        self.assertEqual(result.returncode, 0, result.stderr)
        if 'render_mode=gps' in args:
            self.assertIn('samples=1' if t is None else 'samples=2', result.stdout)
        return list(struct.iter_unpack('<4f', pixels.read_bytes()))

    def compare_frozen(self, image, rows):
        # Independently posed static geometry, with no motion buffer.
        pack(self.path, rows, layers=[dict(scale=[1]*3, weights=[0, 0], interpolation='step')],
             colors=bytes(3*len(rows)))
        reference = self.render(0)
        self.assertGreater(sum(p[3] for p in reference), 5)
        self.assertLess(max(abs(a-b) for p, q in zip(image, reference) for a, b in zip(p, q)), .002)

    def test_rigid_and_deform(self):
        # Quarter interval, negative quaternion representative of a 120° Y turn.
        # Rigid SLERP gives 30°, whereas deform NLERP gives about 27.8°.
        end = (-1, 0, -math.sqrt(3), 0)
        q = (math.cos(math.pi/12), 0, math.sin(math.pi/12), 0)
        half = math.atan2(math.sqrt(3), 7)
        nlerp = (math.cos(half), 0, math.sin(half), 0)
        tracks = [dict(kind='rigid', name='rotor', first=0, count=1, samples=2, pivot=[1, 2, 3]),
                  dict(kind='deform', first=2, count=2, samples=2)]
        fixed = row((.75, 2, .6), (.9, .2, .1))
        # A pre-existing 90° Z rotation makes quaternion order observable.
        rows = [row((1.5, 2, 3), q=(1, 0, 0, 1)), fixed, row((0, -2, 0)), row((0, -2, 0))]
        motion = [0, 1, 0, *IDENTITY, 0, 3, 0, *end]
        for x, scale, rot in [(-.6, .08, IDENTITY), (-.2, .32, end)]:
            motion.extend([x, 1, .3, *rot, math.log(scale), -3, -4,
                           x, 1, -.4, *IDENTITY, -3, -3, -3])
        pack(self.path, rows, tracks, motion)
        image = self.render(.5)
        self.assertEqual(image, self.render(-.5))
        self.assertEqual(image, self.render(4.5))
        self.compare_frozen(image, [row((math.sqrt(3)/4, 1.5, -.25), q=(q[0], q[2], q[2], q[0])), fixed,
                                    row((-.5, 1, .3), q=nlerp, scale=(.08*math.sqrt(2), math.exp(-3), math.exp(-4))),
                                    row((-.5, 1, -.4), scale=(math.exp(-3),)*3)])

    def test_sort_and_layers(self):
        tracks = [dict(kind='rigid', first=1, count=1, pivot=[0, 0, 0], samples=2)]
        motion = [0, 1, 0, *IDENTITY, 0, 3, 0, *IDENTITY]
        layers = [dict(name='sun', scale=[.1, .2, .3], weights=[-1, 1], interpolation='linear'),
                  dict(scale=[.05]*3, weights=[0, 1, -1, 0], interpolation='step')]
        rows = [row((0, 2, 0), (0, 0, 1)), row((0, 0, 0))]
        colors = struct.pack('<12b', 0, 0, 0, -4, 6, 1, 0, 0, 0, 2, -4, 1)
        pack(self.path, rows, tracks, motion, layers, colors)
        self.assertGreater(self.render(2)[161*60+80][2], .95)
        self.compare_frozen(self.render(.5), [rows[0], row((0, 1.5, 0), (.7, 0, .35))])
        pack(self.path, [row((0, 1, 0), opacity=0)], layers=layers, colors=colors[3:6]+colors[9:])
        self.assertEqual(self.render(0), self.render(4))
        self.assertNotEqual(self.render(.9999), self.render(1))
        self.compare_frozen(self.render(1), [row((0, 1, 0), (.6, .3, .55), opacity=0)])

    def test_fixed_view_and_time(self):
        views = self.path.with_suffix('.views.json')
        views.write_text(json.dumps(dict(views=[dict(height=121, intrinsics=dict(fy=60.5),
            camera_to_world=[[1, 0, 0, x], [0, 0, -1, 0], [0, 1, 0, 0], [0, 0, 0, 1]])
            for x in [0, .5]])))
        track = dict(kind='rigid', first=0, count=1, samples=2, pivot=[0]*3)
        pack(self.path, [row((0, 0, 0))], [track], [0, 1, 0, *IDENTITY, 1, 1, 0, *IDENTITY])
        args = ['render_mode=alpha', f'baked_views={views}']
        first = self.render(0, *args, 'view=0')
        self.assertNotEqual(first, self.render(0, *args, 'view=1'))
        # The second camera translates by exactly the same amount as the object.
        self.assertEqual(first, self.render(1, *args, 'view=1'))

    def test_sequence(self):
        views = self.path.with_suffix('.views.json')
        views.write_text(json.dumps(dict(views=[dict(height=121, intrinsics=dict(fy=60.5),
            camera_to_world=[[1, 0, 0, x], [0, 0, -1, 0], [0, 1, 0, 0], [0, 0, 0, 1]])
            for x in [0, 0, .5, 0, 0]])))
        base = row((0, 1, 0))
        pack(self.path, [base], layers=[dict(scale=[.01]*3, weights=[0, 1], interpolation='step')],
             colors=bytes([30, 0, 0]))
        times = self.path.with_suffix('.txt')
        args = ['render_mode=alpha', f'baked_views={views}']
        output = self.path.parent / 'frames'
        for bad in ['0\n', '0\n1\nnan\n2\n0', '0\n1\n2s\n2\n0']:
            times.write_text(bad)
            result = self.harness(*args, f'sequence={output}', f'times={times}')
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(output.exists())

        seeks = [1.9999, 2, 2, -.25, 1.9999]
        times.write_text('\n'.join(map(str, seeks)))
        for animated in [True, False]:
            if not animated:
                self.path = self.path.with_suffix('.ply')
                self.path.write_bytes(header(1) + base)
            folder = output / self.path.stem / self.path.suffix[1:]
            result = self.harness(*args, f'sequence={folder}', f'times={times}')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(list(folder.glob('*.ppm'))), len(seeks))
            frames = []
            for i, t in enumerate(seeks):
                single = output / 'single.ppm'
                result = self.harness(*args, f'view={i}', f'fixed_time={t}', 'frames=2', f'capture={single}')
                self.assertEqual(result.returncode, 0, result.stderr)
                frames.append((folder / f'{i:04d}.ppm').read_bytes())
                self.assertEqual(frames[-1], single.read_bytes())
            self.assertEqual(frames[0] != frames[1], animated)
            self.assertNotEqual(frames[1], frames[2])
            self.assertEqual(frames[1], frames[3])
            self.assertEqual(frames[0], frames[4])

    def test_motion_invalidates_history(self):
        tracks = [dict(kind='rigid', first=0, count=1, samples=2, pivot=[0]*3)]
        pack(self.path, [row((0, 0, 0))], tracks, [-.5, 1, 0, *IDENTITY, .5, 1, 0, *IDENTITY])
        for mode in ['render_mode=gps', 'render_mode=stochastic']:
            self.render(None, mode)
            self.assertNotEqual(self.render(0, mode), self.render(2, mode))

    def test_clamp_after_all_layers_before_blending(self):
        layer = dict(scale=[.1]*3, weights=[1, 1], interpolation='step')
        pack(self.path, [row((0, 1, 0), opacity=0)], layers=[layer, layer],
             colors=struct.pack('<6b', 12, -9, 10, -3, 7, -8))
        self.compare_frozen(self.render(0), [row((0, 1, 0), (1, .3, .7), opacity=0)])

    def test_invalid_payloads(self):
        layer = dict(scale=[1]*3, weights=[0, 1], interpolation='step')
        track = dict(kind='rigid', first=0, count=1, samples=2, pivot=[0]*3)
        pose = [0, 1, 0, *IDENTITY]*2
        for options in [dict(tracks=[track]*2, motion=pose*2), dict(tracks=[track], motion=pose[:-1]),
                        dict(tracks=[track], motion=[0]*14), dict(tracks=[dict(track, first=1)], motion=pose),
                        dict(layers=[layer], colors=b'\x80\0\0'), dict(layers=[layer], colors=bytes(4)),
                        dict(layers=[dict(layer, scale=[0, 1, 1])], colors=bytes(3))]:
            with self.subTest(options=options):
                pack(self.path, [row((0, 1, 0))], **options)
                self.render(0, invalid=True)


if __name__ == '__main__':
    unittest.main()
