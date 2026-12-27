import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('packaging', Path(__file__).with_name('ios_framework_packaging.py'))
packaging = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packaging)


class PackagingTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='vp-ios-packaging-test-'))
        self.frameworks = self.root / 'Frameworks'
        self.cache = self.root / 'cache'
        self.engines = {}
        self.commands = []
        for target in ['ios', 'iossimulator']:
            engine = self.root / (target + '.dylib')
            engine.write_bytes(target.encode())
            self.engines[target] = engine
            built = self.cache / ('build/intermediate/frameworks_' + target + '-arm64-video-default')
            for name, version in [
                ('Avcodec', '60.3'),
                ('Avutil', '58.2'),
                ('Avfilter', '9.3'),
                ('Avformat', '60.3'),
                ('Swresample', '4.10'),
                ('Swscale', '7.1'),
            ]:
                folder = built / (name + '.' + version + '.framework')
                folder.mkdir(parents=True)
                (folder / (name + '.' + version)).write_bytes((name + target).encode())
                (folder / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name + '.' + version}))
        for name in ['Mpv', 'Avcodec', 'Avutil', 'Avfilter', 'Avformat', 'Swresample', 'Swscale']:
            xc = self.frameworks / (name + '.xcframework')
            items = []
            for target in self.engines:
                variant = 'ios-arm64-simulator' if target == 'iossimulator' else 'ios-arm64'
                folder = xc / variant / (name + '.framework')
                folder.mkdir(parents=True)
                (folder / name).write_bytes(b'old')
                (folder / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name, 'CFBundleIdentifier': 'original.' + name}))
                items.append(dict(LibraryIdentifier=variant, LibraryPath=name + '.framework', SupportedArchitectures=['arm64'], SupportedPlatform='ios', **({'SupportedPlatformVariant': 'simulator'} if target == 'iossimulator' else {})))
            (xc / 'Info.plist').write_bytes(plistlib.dumps({'AvailableLibraries': items}))

    def command(self, args):
        self.commands.append(args)
        if args[:2] == ['otool', '-L']:
            return str(args[-1]) + ':\n\t@rpath/Avutil.58.2.framework/Avutil.58.2 (compatibility version 58.0.0)\n'
        return ''

    def test_versioned_sources_are_normalized_and_old_tree_retained(self):
        backup = packaging.package_frameworks(self.frameworks, self.cache, self.engines, command=self.command)
        self.assertEqual((backup / 'Mpv.xcframework/ios-arm64/Mpv.framework/Mpv').read_bytes(), b'old')
        folder = self.frameworks / 'Avcodec.xcframework/ios-arm64-simulator/Avcodec.framework'
        info = plistlib.loads((folder / 'Info.plist').read_bytes())
        self.assertEqual(info['CFBundleExecutable'], 'Avcodec')
        self.assertEqual(info['CFBundleIdentifier'], 'com.github.media-kit.Avcodec')
        self.assertEqual((folder / 'Avcodec').read_bytes(), b'Avcodeciossimulator')
        self.assertTrue(any(args[:4] == ['install_name_tool', '-change', '@rpath/Avutil.58.2.framework/Avutil.58.2', '@rpath/Avutil.framework/Avutil'] for args in self.commands))
        self.assertEqual(sum(args[:3] == ['codesign', '--verify', '--strict'] for args in self.commands), 14)

    def test_initial_sign_repairs_layout_before_install_name_changes(self):
        packaging.package_frameworks(self.frameworks, self.cache, self.engines, command=self.command)
        for index, args in enumerate(self.commands):
            if args[0] == 'install_name_tool':
                self.assertTrue(any(prior[0] == 'codesign' and prior[-1] == args[-1]
                                    for prior in self.commands[:index]))

    def test_missing_source_leaves_engine_untouched(self):
        self.engines['ios'] = self.root / 'missing'
        with self.assertRaises(FileNotFoundError):
            packaging.package_frameworks(self.frameworks, self.cache, self.engines, command=self.command)
        self.assertEqual((self.frameworks / 'Mpv.xcframework/ios-arm64/Mpv.framework/Mpv').read_bytes(), b'old')
        self.assertEqual(self.commands, [])

    def test_ambiguous_source_fails_before_staging(self):
        folder = self.cache / 'build/intermediate/frameworks_ios-arm64-video-default/Avcodec.framework'
        folder.mkdir()
        with self.assertRaises(ValueError):
            packaging.package_frameworks(self.frameworks, self.cache, self.engines, command=self.command)
        self.assertEqual(self.commands, [])

    def test_invalid_source_plist_fails_before_staging(self):
        info = self.cache / 'build/intermediate/frameworks_ios-arm64-video-default/Avutil.58.2.framework/Info.plist'
        info.write_bytes(plistlib.dumps({'CFBundleExecutable': '../outside'}))
        with self.assertRaises(ValueError):
            packaging.package_frameworks(self.frameworks, self.cache, self.engines, command=self.command)
        self.assertEqual(self.commands, [])

    def test_sign_failure_preserves_destination(self):
        def fail(args):
            if args[0] == 'codesign':
                raise RuntimeError('sign failure')
            return self.command(args)
        with self.assertRaisesRegex(RuntimeError, 'sign failure'):
            packaging.package_frameworks(self.frameworks, self.cache, self.engines, command=fail)
        self.assertEqual((self.frameworks / 'Mpv.xcframework/ios-arm64/Mpv.framework/Mpv').read_bytes(), b'old')


if __name__ == '__main__':
    unittest.main()
