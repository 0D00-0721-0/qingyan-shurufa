"""The QingType product version and checks used by builds and releases."""
import argparse
import os
import plistlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERSION_PATTERN = r'(?:0|[1-9][0-9]{0,3})\.(?:0|[1-9][0-9]?)\.(?:0|[1-9][0-9]?)'


def product_version():
    value = (ROOT / 'VERSION').read_text(encoding='utf-8').removesuffix('\n')
    if not re.fullmatch(VERSION_PATTERN, value):
        raise ValueError('VERSION must be three numeric components (major.minor.patch)')
    return value


def validate_release_tag(version, tag, *, preview_only=False):
    if not preview_only and tag == 'v' + version:
        return
    if not isinstance(tag, str) or not re.fullmatch(r'v' + re.escape(version) + r'-preview\.[0-9]+', tag):
        raise ValueError(f'release tag {tag!r} does not match VERSION {version}')


def check_bundles(version, bundles, *, expected_tag=None):
    tags = set()
    for bundle in bundles:
        path = Path(bundle) / 'Contents/Info.plist'
        with path.open('rb') as source:
            info = plistlib.load(source)
        for key in ('CFBundleShortVersionString', 'CFBundleVersion'):
            if info.get(key) != version:
                raise ValueError(f'{path}: {key} is {info.get(key)!r}, expected {version!r}')
        tag = info.get('QingTypeReleaseTag')
        if tag is not None:
            validate_release_tag(version, tag)
        tags.add(tag)
    if len(tags) > 1 or (expected_tag is not None and tags != {expected_tag}):
        raise ValueError('Bundle release tags do not match')


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('read')
    tag_parser = commands.add_parser('check-tag')
    tag_parser.add_argument('tag')
    bundles_parser = commands.add_parser('check-bundles')
    bundles_parser.add_argument('bundles', nargs='+')
    name_parser = commands.add_parser('package-name')
    name_parser.add_argument('architecture', choices=['arm64'])
    args = parser.parse_args()
    version = product_version()
    if args.command == 'read':
        print(version)
    elif args.command == 'check-tag':
        validate_release_tag(version, args.tag, preview_only=True)
    elif args.command == 'check-bundles':
        check_bundles(version, args.bundles, expected_tag=os.environ.get('QINGTYPE_RELEASE_TAG'))
    elif args.command == 'package-name':
        print(f'QingType-{version}-{args.architecture}.dmg')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        print(f'Version check failed: {error}', file=sys.stderr)
        sys.exit(1)
