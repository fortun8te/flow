"""Public build contract; never runs a build or app during these tests."""
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / 'scripts'
sys.path.insert(0, str(SCRIPTS))


def load(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class PublicBuildTests(unittest.TestCase):
    def setUp(self):
        self.builder = load('public-build')
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.app = self.root / 'build/Flow-test.app'
        self.app.mkdir(parents=True)
        self.receipt = self.root / 'build/receipt-test.json'
        self.receipt.write_text(json.dumps({'candidate': str(self.app), 'signatureVerified': True}))
        self.destination = self.root / 'Applications/Flow.app'

    def fake_run(self, args, **kwargs):
        if 'package-preview.py' in str(args[1]):
            return subprocess.CompletedProcess(args, 0, stdout=json.dumps({'candidate': str(self.app), 'receipt': str(self.receipt), 'signatureVerified': True}))
        return subprocess.CompletedProcess(args, 0)

    def test_build_only_uses_public_swiftpm_route_and_no_install(self):
        with patch.object(self.builder, 'ROOT', self.root), patch.object(self.builder.subprocess, 'run', side_effect=self.fake_run) as run, patch.object(self.builder, 'install_candidate') as install:
            self.builder.build_candidate(signing_identity='-')
            argv = [call.args[0] for call in run.call_args_list]
            self.assertEqual(len(argv), 2)
            self.assertEqual(Path(argv[0][1]).name, 'build-flow.py')
            self.assertEqual(Path(argv[1][1]).name, 'package-preview.py')
            self.assertIn('--allow-adhoc', argv[1])
            install.assert_not_called()

    def test_stable_signing_does_not_opt_in_to_ad_hoc(self):
        with patch.object(self.builder, 'ROOT', self.root), patch.object(self.builder.subprocess, 'run', side_effect=self.fake_run) as run:
            self.builder.build_candidate(signing_identity='Example Local Signing')
            self.assertNotIn('--allow-adhoc', run.call_args_list[1].args[0])
            self.assertIn('Example Local Signing', run.call_args_list[1].args[0])

    def test_install_refuses_existing_destination_before_copy(self):
        self.destination.mkdir(parents=True)
        existing = self.destination / 'existing'
        existing.write_text('leave me alone')
        with patch.object(self.builder.subprocess, 'run') as run:
            with self.assertRaises(FileExistsError):
                self.builder.install_candidate(self.app, self.destination)
            run.assert_not_called()
        self.assertEqual(existing.read_text(), 'leave me alone')

    def test_failed_install_keeps_no_partial_destination(self):
        def fail_cmd(args, **kw):
            if args[0] == 'ditto':
                Path(args[-1]).mkdir()
            if args[0] == 'codesign':
                raise subprocess.CalledProcessError(1, args)
        with patch.object(self.builder.subprocess, 'run', side_effect=fail_cmd), patch.object(self.builder, 'rename_exclusive') as rename:
            with self.assertRaises(subprocess.CalledProcessError):
                self.builder.install_candidate(self.app, self.destination)
            rename.assert_not_called()
        self.assertFalse(self.destination.exists())
        self.assertEqual(list(self.destination.parent.iterdir()), [])

    def test_verified_candidate_is_only_installed_by_exclusive_rename(self):
        def run(args, **kw):
            if args[0] == 'ditto':
                Path(args[-1]).mkdir()
            return subprocess.CompletedProcess(args, 0)
        with patch.object(self.builder.subprocess, 'run', side_effect=run) as commands, patch.object(self.builder, 'rename_exclusive', side_effect=lambda src,dst: src.rename(dst)) as rename:
            self.builder.install_candidate(self.app, self.destination)
            self.assertEqual([x.args[0][0] for x in commands.call_args_list], ['ditto', 'codesign'])
            self.assertEqual(rename.call_args.args[1], self.destination)
        self.assertTrue(self.destination.is_dir())
        self.assertEqual(list(self.destination.parent.iterdir()), [self.destination])

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS renamex_np required')
    def test_exclusive_rename_cannot_replace_existing_directory(self):
        source = self.root / 'source'
        target = self.root / 'target'
        source.mkdir()
        target.mkdir()
        (target / 'keep').write_text('untouched')
        with self.assertRaises(FileExistsError):
            self.builder.rename_exclusive(source, target)
        self.assertTrue(source.is_dir())
        self.assertEqual((target / 'keep').read_text(), 'untouched')
        self.builder.rename_exclusive(source, self.root / 'new-target')
        self.assertTrue((self.root / 'new-target').is_dir())

    def test_existing_install_during_copy_is_preserved(self):
        def run(args, **kw):
            if args[0] == 'ditto':
                Path(args[-1]).mkdir()
            if args[0] == 'codesign':
                self.destination.mkdir()
                (self.destination / 'keep').write_text('untouched')
            return subprocess.CompletedProcess(args, 0)
        with patch.object(self.builder.subprocess, 'run', side_effect=run), patch.object(self.builder, 'rename_exclusive', side_effect=FileExistsError):
            with self.assertRaises(FileExistsError):
                self.builder.install_candidate(self.app, self.destination)
        self.assertEqual((self.destination / 'keep').read_text(), 'untouched')
        self.assertEqual(list(self.destination.parent.iterdir()), [self.destination])

    def test_candidate_names_are_reserved_exclusively(self):
        packager = load('package-preview')
        first = packager.reserve_candidate(self.root, 'somehash', '20261224120000')
        (first / 'keep').write_text('first candidate')
        second = packager.reserve_candidate(self.root, 'somehash', '20261224120000')
        self.assertNotEqual(first, second)
        self.assertEqual((first / 'keep').read_text(), 'first candidate')
        self.assertTrue(second.is_dir())
        self.assertTrue(first.name.startswith('Flow-'))
        self.assertTrue(second.name.endswith('.app'))

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS codesign required')
    def test_packaging_can_sign_a_synthetic_app(self):
        packager = load('package-preview')
        products = self.root / 'products'
        bundle = products / 'Voice_Voice.bundle' / 'Contents'
        (bundle / 'Resources').mkdir(parents=True)
        (bundle / 'Resources/fixture.txt').write_text('Synthetic bundle marker')
        (bundle / 'Resources/default.metallib').write_bytes(b'pillGlass pillSolidGlass pillPlate')
        (bundle / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundlePackageType': 'BNDL', 'CFBundleIdentifier': 'com.example.fixture',
            'CFBundleName': 'Fixture', 'CFBundleVersion': '1'}))
        # Copy bytes only to avoid copying system-protected flags. This binary
        # is never executed: the fixture tests signing and the packaging recipe.
        binary = products / 'Flow'
        shutil.copyfile('/usr/bin/true', binary)
        binary.chmod(0o755)
        candidate = self.root / 'Flow-fixture.app'
        packager.package(ROOT, binary, products, candidate, '1', 'fixturehash', {}, '-')
        info = plistlib.loads((candidate / 'Contents/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleIdentifier'], 'com.fortun8te.flow')
        self.assertTrue(json.loads((self.root / 'receipt-Flow-fixture.json').read_text())['signatureVerified'])
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(candidate)], check=True)

    def test_candidate_from_wrong_directory_is_refused(self):
        wrong = self.root / 'not-build/Flow.app'
        wrong.mkdir(parents=True)
        def fake_run(args, **kwargs):
            return subprocess.CompletedProcess(args, 0, stdout=json.dumps({'candidate': str(wrong), 'receipt': str(self.receipt), 'signatureVerified': True}))
        with patch.object(self.builder, 'ROOT', self.root), patch.object(self.builder.subprocess, 'run', side_effect=fake_run):
            with self.assertRaises(ValueError):
                self.builder.build_candidate(signing_identity='-')


if __name__ == '__main__':
    unittest.main()
