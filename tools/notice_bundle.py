"""Stage offline notice catalogues and distribute a firmware image with its notices.

From the repository root: python3 -m tools.notice_bundle --help
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import tempfile
import zipfile
from contextlib import contextmanager
from pathlib import Path

from . import firmware_version as fw

ROOT = fw.ROOT
ASSETS = ROOT / 'designer/assets/notices'
IMAGE = 'smart_mirror.bin'
INDEX = 'index.json'
README = 'THIRD_PARTY_NOTICES.txt'
DOC = re.compile(r'doc-[0-9a-f]{16}-[a-zA-Z0-9_.-]+')
SCOPES = {'android': {'android'}, 'firmware': {'firmware', 'shared'}}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def file_digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(256 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def json_bytes(value):
    return (json.dumps(value, indent=2, ensure_ascii=False, sort_keys=True) + '\n').encode()


def catalogue(entries, target, version, **metadata):
    """Deduplicate verbatim documents, not credits: each component keeps its own notice."""
    manifest = dict(schema=1, target=target, version=version, entries=[], **metadata)
    files = {}
    by_digest = {}
    ids = set()
    if not entries or not version:
        raise ValueError(f'empty {target} release or notice inventory')
    for source in sorted(entries, key=lambda e: e['id']):
        item = {k: source[k] for k in ('id', 'title', 'version', 'scope', 'summary')}
        key = item['id']
        if (not re.fullmatch(r'[a-z0-9]+(?:-[a-z0-9]+)*', key) or key in ids
                or item['scope'] not in SCOPES[target] or not item['title'] or not item['summary']):
            raise ValueError(f'invalid or duplicate {target} notice: {key}')
        ids.add(key)
        item['documents'] = []
        for label, basename, data in source['files']:
            if not label or not data or not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_.-]*', basename):
                raise ValueError(f'invalid document in {key}: {basename}')
            checksum = digest(data)
            name = by_digest.setdefault(checksum, f'doc-{checksum[:16]}-{basename}')
            files[name] = data
            item['documents'].append(dict(title=label, file=name, sha256=checksum))
        if not item['documents']:
            raise ValueError(f'{key} has no offline notice document')
        manifest['entries'].append(item)
    files[INDEX] = json_bytes(manifest)
    return manifest, files


@contextmanager
def destination(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=path.parent, prefix='.' + path.name + '-')
    os.close(fd)
    temp = Path(name)
    try:
        yield temp
        temp.chmod(0o644)
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def write_changed(path, data):
    if path.is_file() and path.stat().st_size == len(data) and path.read_bytes() == data:
        return
    with destination(path) as temp:
        temp.write_bytes(data)


def stage(directory, files):
    directory.mkdir(parents=True, exist_ok=True)
    obsolete = [p for p in directory.iterdir() if p.name not in files]
    for p in obsolete:
        if not DOC.fullmatch(p.name) or not p.is_file():
            raise ValueError(f'unexpected file in generated notice assets: {p}')
    # Publish the index only after all the files it references are available.
    for name, data in files.items():
        if name != INDEX:
            write_changed(directory / name, data)
    write_changed(directory / INDEX, files[INDEX])
    for p in obsolete:
        p.unlink()


def descriptor(image):
    if (len(image) < 208 or image[0] != 0xe9 or
            int.from_bytes(image[fw.DESC_MAGIC_OFFSET:fw.DESC_MAGIC_OFFSET + 4], 'little') != fw.DESC_MAGIC):
        raise ValueError('not an ESP application image with an IDF app descriptor')
    def field(start):
        return image[start:start + 32].split(b'\0', 1)[0].decode('ascii')
    return field(48), field(80), field(144), image[176:208].hex()


def firmware_info(build, image):
    project = json.loads((build / 'project_description.json').read_bytes())
    version, name, sdk, elf_hash = descriptor(image)
    if (name != 'smart_mirror' or name != project['project_name'] or version != project['project_version']
            or version != fw.declared_version() or elf_hash != file_digest(build / project['app_elf'])):
        raise ValueError('application binary, linked ELF and project release do not match')
    lock = fw.read_lock()
    if lock.get('version') != version or lock.get('inputs') != fw.inputs_hash():
        raise ValueError('checkout no longer matches the stamped firmware release inputs')
    return version, dict(image=IMAGE, image_sha256=digest(image), elf_sha256=elf_hash,
                         map_sha256=file_digest(build / f'{name}.map'), target=project['target'],
                         esp_idf=sdk, sdkconfig_sha256=file_digest(Path(project['config_file'])),
                         dependencies_lock_sha256=file_digest(ROOT / 'firmware/dependencies.lock'),
                         source_inputs=lock['inputs'])


def firmware_readme(manifest):
    info = manifest['build']
    lines = [f"Smart Mirror firmware {manifest['version']} — Third-party notices", '',
             f"{info['image']}  SHA-256: {info['image_sha256']}",
             'This is the ESP application/OTA image, not a bootloader or full-flash image.',
             'Distribute this archive rather than the bare binary. The notices/ directory contains',
             'the original texts and applicable source; its index.json records versions and hashes.', '']
    for entry in manifest['entries']:
        lines.extend([f"{entry['title']} {entry['version']}".rstrip(), entry['summary']])
        lines.extend(f"  {d['title']}: notices/{d['file']}" for d in entry['documents'])
        lines.append('')
    return ('\n'.join(lines) + '\n').encode()


def release_zip(path, manifest, docs, image):
    members = {IMAGE: image, README: firmware_readme(manifest)}
    members.update((f'notices/{name}', data) for name, data in docs.items())
    members['SHA256SUMS'] = ''.join(f'{digest(data)}  {name}\n' for name, data in sorted(members.items())).encode()
    with destination(path) as temp, zipfile.ZipFile(temp, 'w') as out:
        for name, data in sorted(members.items()):
            entry = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            out.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)


def check_catalogue(read, names, target, image=None):
    """Check files actually present, not just declarations in a packaging input."""
    manifest = json.loads(read(INDEX))
    if (manifest['schema'] != 1 or manifest['target'] != target or not manifest['entries']
            or not manifest['version']):
        raise ValueError(f'missing or incompatible {target} notices')
    if image is not None:
        version, name, _, elf_hash = descriptor(image)
        if (name != 'smart_mirror' or manifest['version'] != version
                or manifest['build']['elf_sha256'] != elf_hash
                or manifest['build']['image_sha256'] != digest(image)):
            raise ValueError('firmware notices do not describe these exact image bytes')
    expected = {}
    for e in manifest['entries']:
        if e['scope'] not in SCOPES[target] or not e['documents']:
            raise ValueError(f"invalid {target} entry: {e['id']}")
        for d in e['documents']:
            name, checksum = d['file'], d['sha256']
            if not DOC.fullmatch(name) or expected.setdefault(name, checksum) != checksum:
                raise ValueError(f'inconsistent {target} notice reference: {name}')
    if set(names) != {INDEX, *expected}:
        raise ValueError(f'missing or unexpected files in the {target} notice inventory')
    for name, checksum in expected.items():
        if digest(read(name)) != checksum:
            raise ValueError(f'changed {target} notice: {name}')
    return manifest


def firmware(build):
    from . import app_notices, firmware_notices
    image = (build / IMAGE).read_bytes()
    version, info = firmware_info(build, image)
    entries = app_notices.shared(ROOT) + firmware_notices.collect(ROOT, build)
    manifest, files = catalogue(entries, 'firmware', version, build=info)
    archive = build / 'release' / f'smart-mirror-{version}.zip'
    release_zip(archive, manifest, files, image)
    stage(ASSETS / 'firmware', files)
    write_changed(fw.STAGED, image)
    print(f'Firmware {version}: {len(entries)} notices, {archive}')


def android(artifacts, version):
    from . import android_native_notices, app_notices
    folder = ASSETS / 'firmware'
    check_catalogue(lambda n: (folder / n).read_bytes(), (p.name for p in folder.iterdir()),
                    'firmware', fw.STAGED.read_bytes())
    package_config = ROOT / 'designer/.dart_tool/package_config.json'
    entries = app_notices.android(ROOT, package_config) + android_native_notices.collect(ROOT, artifacts)
    manifest, files = catalogue(entries, 'android', version,
                                 pubspec_lock_sha256=file_digest(ROOT / 'designer/pubspec.lock'))
    stage(ASSETS / 'android', files)
    print(f"Mirror Designer {manifest['version']}: {len(entries)} Android notices staged")


def verify(path):
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        if len(set(names)) != len(names):
            raise ValueError('duplicate archive member')
        def check_at(prefix, target, image=None):
            return check_catalogue(lambda name: archive.read(prefix + name),
                                   (n[len(prefix):] for n in names if n.startswith(prefix) and not n.endswith('/')),
                                   target, image)
        if IMAGE in names:
            if any(n not in (IMAGE, README, 'SHA256SUMS') and not n.startswith('notices/') for n in names):
                raise ValueError('unexpected file in standalone firmware archive')
            mf = check_at('notices/', 'firmware', archive.read(IMAGE))
            sums = ''.join(f'{digest(archive.read(n))}  {n}\n' for n in sorted(names) if n != 'SHA256SUMS')
            if archive.read(README) != firmware_readme(mf) or archive.read('SHA256SUMS') != sums.encode():
                raise ValueError('inconsistent standalone notices or checksums')
            print(f"Verified standalone firmware {mf['version']} ({len(mf['entries'])} notice entries)")
        else:
            assets = ('base/' if 'base/manifest/AndroidManifest.xml' in names else '') + 'assets/flutter_assets/'
            mf = check_at(assets + 'assets/notices/firmware/', 'firmware', archive.read(assets + 'assets/firmware/' + IMAGE))
            app = check_at(assets + 'assets/notices/android/', 'android')
            if not any(assets + n in names for n in ('NOTICES.Z', 'NOTICES')):
                raise ValueError('Flutter package licences missing from Android artifact')
            print(f"Verified Android {app['version']} + firmware {mf['version']} "
                  f"({len(app['entries']) + len(mf['entries'])} notice entries and Flutter licences)")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest='action', required=True)
    sub.add_parser('firmware', help='Package an already-built IDF application with matching notices').add_argument(
        '--build', type=Path, default=ROOT / 'firmware/build')
    phone = sub.add_parser('android', help='Stage resolved Android notices (invoked by Gradle)')
    phone.add_argument('--artifacts', type=Path, required=True)
    phone.add_argument('--version', required=True)
    sub.add_parser('verify', help='Inspect the distributed APK, AAB or standalone ZIP').add_argument('archive', type=Path)
    args = cli.parse_args()
    try:
        if args.action == 'firmware': firmware(args.build)
        elif args.action == 'android': android(args.artifacts, args.version)
        else: verify(args.archive)
    except (ValueError, OSError, KeyError, zipfile.BadZipFile) as error:
        cli.exit(1, f'notice bundle: {error}\n')


if __name__ == '__main__':
    main()
