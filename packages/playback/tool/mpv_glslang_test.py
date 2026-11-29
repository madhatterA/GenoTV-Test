"""Every packaged Mpv slice (iOS and tvOS, device and simulator) must export libplacebo's glslang backend."""
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[3]
XCFRAMEWORKS = [
    ROOT / 'packages/media_kit_libs_ios_video/ios/Frameworks/Mpv.xcframework',
    ROOT / 'packages/media_kit_libs_tvos_video/tvos/Frameworks/Mpv.xcframework',
]


class MpvGlslangTest(unittest.TestCase):
    def test_every_slice_exports_pl_glslang_init(self):
        slices = []
        for xcframework in XCFRAMEWORKS:
            self.assertTrue(xcframework.is_dir(), f'{xcframework} is missing')
            slices += sorted(xcframework.glob('*/Mpv.framework/Mpv'))
        self.assertEqual(len(slices), 4, slices)
        for binary in slices:
            symbols = subprocess.check_output(['nm', str(binary)], text=True)
            self.assertIn('_pl_glslang_init', symbols, f'{binary}: libplacebo built without glslang')


if __name__ == '__main__':
    unittest.main()
