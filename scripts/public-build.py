#!/usr/bin/env python3
"""Build and package the public SwiftPM backend without launching Flow."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = Path(__file__).resolve().parent


def build_candidate(signing_identity):
    subprocess.run([sys.executable, str(SCRIPTS / 'build-flow.py')], cwd=ROOT, check=True)
    argv = [sys.executable, str(SCRIPTS / 'package-preview.py'), '--signing-identity', signing_identity]
    if signing_identity == '-':
        argv.append('--allow-adhoc')
    result = subprocess.run(argv, cwd=ROOT, check=True, stdout=subprocess.PIPE, text=True)
    package = json.loads(result.stdout.strip().splitlines()[-1])
    candidate = Path(package['candidate'])
    receipt = Path(package['receipt'])
    build = (ROOT / 'build').resolve()
    if (candidate.is_symlink() or candidate.resolve().parent != build or not candidate.is_dir()
            or candidate.suffix != '.app' or not candidate.name.startswith('Flow-')
            or receipt.is_symlink() or receipt.resolve().parent != build or not receipt.is_file()):
        raise ValueError('Refused an unexpected candidate or receipt path')
    recorded = json.loads(receipt.read_text())
    if (recorded.get('candidate') != str(candidate) or recorded.get('signatureVerified') is not True
            or package.get('signatureVerified') is not True):
        raise ValueError('Candidate does not match a verified packaging receipt')
    return candidate, receipt


def rename_exclusive(source, destination):
    # macOS renamex_np(RENAME_EXCL) atomically fails if the destination appeared
    # while we were copying, unlike mv to an existing app directory.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(os.fsencode(source), os.fsencode(destination), 0x4):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def install_candidate(candidate, destination):
    if destination.exists() or destination.is_symlink():
        raise FileExistsError('Refusing to overwrite %s; move it yourself before installing.' % destination)
    destination.parent.mkdir(exist_ok=True, parents=True)
    # Only our newly created temporary directory is cleaned on failure. Nothing
    # touches an existing app, and the final rename is exclusive.
    with tempfile.TemporaryDirectory(prefix='.flow-install-', dir=destination.parent) as stage:
        staged = Path(stage) / destination.name
        subprocess.run(['ditto', str(candidate), str(staged)], check=True)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(staged)], check=True)
        rename_exclusive(staged, destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--install', action='store_true', help='Install only if ~/Applications/Flow.app does not already exist')
    parser.add_argument('--signing-identity', default='-', help='Your own local signing identity (default: ad-hoc)')
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.error('Flow builds require macOS')
    if not args.signing_identity.strip():
        parser.error('Signing identity cannot be empty')
    destination = Path.home() / 'Applications/Flow.app'
    if args.install and (destination.exists() or destination.is_symlink()):
        parser.error('Refusing to overwrite %s; move it yourself before installing.' % destination)
    if args.signing_identity == '-':
        print('Using ad-hoc signing; macOS permission grants may need to be renewed after rebuilding.', file=sys.stderr)
    try:
        candidate, receipt = build_candidate(args.signing_identity)
        print('Verified bundle signature: %s\nBuild receipt: %s' % (candidate, receipt))
        if args.install:
            install_candidate(candidate, destination)
            print('Installed (not launched): %s' % destination)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, 'Flow build or install refused: %s\nBuild log: %s\n' %
                    (error, ROOT / 'build/build.log'))


if __name__ == '__main__':
    main()
