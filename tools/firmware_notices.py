"""Collect offline notices for the linked ESP32-S3 *application*, not every IDF component.

The release input is an in-place, completed ESP-IDF Ninja build with its source
checkout, managed components and toolchain still available. No compilation,
network access or device access is performed. Only reviewed public documents
and, for MPL, the actual certificate collection source leave this module.

On a change, review the differences against the map, compiler inputs, IDF's
version-specific docs/en/COPYRIGHT.rst and individual source/third-party
notices before changing notices/firmware/{linked-inputs.txt,catalogue.json}.
"""
from __future__ import annotations

from collections import defaultdict
from functools import cache
import hashlib
import json
import mmap
from pathlib import Path
import re
import subprocess


_MEMBER = re.compile(r'(\S.*?\.a)\(([^()]+)\)')
_SECTION = re.compile(r'^\s*(?:\S+\s+)?(0x[0-9a-fA-F]+)\s+(0x[0-9a-fA-F]+)\s+(.*?)\s*$')
_REGION = re.compile(r'^\w+\s+(0x[0-9a-fA-F]+)\s+(0x[0-9a-fA-F]+)\s')
_OBJECT = ('.o', '.obj')


def _map_inputs(path):
    """Keep both the archive extraction ledger and what survived section GC.

    LOAD alone says nothing about use of a library. Debug sections also have
    nonzero offsets and sizes, but aren't in a mapped target memory region.
    A library supplied under two different directories is not one identity.
    """
    selected, placed, direct = set(), set(), set()
    with path.open(encoding='utf-8') as lines:
        if not lines.readline().startswith('Archive member included to satisfy reference'):
            raise ValueError('unrecognised firmware link map header')
        for line in lines:
            if line.startswith(('Allocating common symbols', 'Discarded input sections')):
                break
            if line and not line[0].isspace():
                match = _MEMBER.match(line)
                if not match:
                    raise ValueError('unrecognised archive selection in firmware link map')
                selected.add(match.groups())  # the reference can be on this same line
        for line in lines:
            if line.rstrip() == 'Memory Configuration':
                break
        regions = []
        for line in lines:
            if line.rstrip() == 'Linker script and memory map':
                break
            match = _REGION.match(line)
            if match:  # exclude *default*, which also covers debug sections at zero
                addr, size = (int(field, 16) for field in match.groups())
                regions.append((addr, addr + size))
        if not regions:
            raise ValueError('missing firmware memory configuration')
        for line in lines:
            if line.startswith('OUTPUT('):
                break
            if line.startswith('LOAD '):
                name = line[5:].strip()
                if name.endswith(_OBJECT):
                    direct.add(name)
                elif not name.endswith('.a'):
                    raise ValueError('unreviewed linker input type: ' + name)
                continue
            match = _SECTION.match(line)
            if not match or not match[3] or match[3].startswith('load address '):
                continue
            addr = int(match[1], 16)
            if not int(match[2], 16) or not any(lo <= addr < hi for lo, hi in regions):
                continue
            member = _MEMBER.fullmatch(match[3])
            if member:
                placed.add(member.groups())
            elif match[3].endswith(_OBJECT):
                placed.add((match[3], ''))
            else:
                raise ValueError('unrecognised mapped firmware contribution: ' + match[3])
        else:
            raise ValueError('incomplete firmware link map')
    if not selected or not placed:
        raise ValueError('empty firmware link inventory')
    return selected, placed, direct


def _includes(build, targets):
    """Read Ninja's existing compiler dependency ledger; do not run a target."""
    names = set()
    pending = set(targets)
    with subprocess.Popen(['ninja', '-C', str(build), '-t', 'deps', *sorted(targets)],
                          stdout=subprocess.PIPE, text=True, encoding='utf-8') as proc:
        for line in proc.stdout:
            if line.startswith('    '):
                names.add(line[4:].rstrip('\n'))
            elif line.strip():
                target, sep, info = line.rstrip().partition(': #deps ')
                if not sep or not info.endswith('(VALID)') or target not in pending:
                    raise ValueError('missing or stale Ninja dependency record for a linked object')
                pending.remove(target)
        if proc.wait() or pending:
            raise ValueError('incomplete Ninja dependency ledger for the firmware application')
    return names


def _inventory(build, desc, qualify):
    selected, placed, direct = _map_inputs(build / 'smart_mirror.map')
    # project_description lists the component *owning* a CMake archive, not all
    # of its consumers. The Mbed TLS sub-build produces further (similarly named)
    # libraries; compile_commands supplies their qualified targets and sources.
    components = {Path(c['file']): c for c in desc['build_component_info'].values() if c['file']}
    objects = defaultdict(list)
    by_output = {}
    for unit in json.loads((build / 'compile_commands.json').read_bytes()):
        output = Path(unit['directory']) / unit['output']
        rel = output.relative_to(build)
        prefix, sep, target_and_member = rel.as_posix().partition('CMakeFiles/')
        target, subdir, _ = target_and_member.partition('.dir/')
        if not sep or not subdir:
            raise ValueError('unrecognised IDF CMake compiler output: ' + str(rel))
        archive = build / prefix / ('lib' + target.removeprefix('__idf_') + '.a')
        src = Path(unit['file']).resolve()
        objects[archive, output.name].append((rel.as_posix(), src))
        by_output[rel.as_posix()] = src

    @cache
    def locate(name):
        p = (build / name).resolve(strict=True)
        return p, qualify(p)

    records, targets, sources = set(), set(), set()
    registered_sources = {}
    for archive, member in selected | placed:
        path, key = locate(archive)
        retained = (archive, member) in placed
        label = 'placed' if retained else 'extracted'
        row = f'{label} {key}({member})' if member else f'{label} {key}'
        if not member:  # direct, non-archive contribution; ownership checked below
            records.add(row)
            direct.add(archive)
            continue
        if path in components and path not in registered_sources:
            c = components[path]
            records.add(f"component {key} <- {qualify(Path(c['dir']).resolve())}")
            registered_sources[path] = {Path(s).resolve() for s in c['sources']}
        if retained and path.is_relative_to(build):
            candidates = objects.get((path, member))
            if not candidates:
                raise ValueError(f'no compile unit for linked {key}({member})')
            # ar can contain two objects with the same leaf name. Account for
            # both possible source notices rather than arbitrarily picking one.
            for target, src in candidates:
                if path in components and src not in registered_sources[path]:
                    raise ValueError('compile unit disagrees with project_description: ' + row)
                records.add(f'{row} <- {qualify(src)}')
                sources.add(src)
                targets.add(target)
        else:
            records.add(row)
    for name in direct:
        path, key = locate(name)
        obj = path.relative_to(build).as_posix() if path.is_relative_to(build) else None
        if obj not in by_output:
            raise ValueError('unreviewed directly linked object: ' + key)
        records.add(f'direct {key} <- {qualify(by_output[obj])}')
        if (name, '') in placed:
            sources.add(by_output[obj])
            targets.add(obj)
    included = {(build / name).resolve(strict=True) for name in _includes(build, targets)} - sources
    records.update('include ' + qualify(path) for path in included)
    return records, sources | included


def _reviewed_inputs(actual, file):
    expected = {line for line in file.read_text(encoding='utf-8').splitlines() if line and not line.startswith('#')}
    if actual != expected:
        def sample(items):
            return '; '.join(sorted(items)[:4]) or 'none'
        raise ValueError('firmware provenance changed; review notices before releasing. '
                         f'New: {sample(actual - expected)}. Missing: {sample(expected - actual)}')


def _certificate_mode(config):
    """Never read or redistribute an arbitrary custom CA file or directory."""
    if (not config['MBEDTLS_CERTIFICATE_BUNDLE'] or config['MBEDTLS_CUSTOM_CERTIFICATE_BUNDLE']
            or config['MBEDTLS_CERTIFICATE_BUNDLE_DEPRECATED_LIST']
            or config['MBEDTLS_CERTIFICATE_BUNDLE_DEFAULT_NONE']):
        raise ValueError('custom, deprecated, empty or disabled CA bundle: review source and distribution rights')
    full, common = config['MBEDTLS_CERTIFICATE_BUNDLE_DEFAULT_FULL'], config['MBEDTLS_CERTIFICATE_BUNDLE_DEFAULT_CMN']
    if full == common:
        raise ValueError('ambiguous ESP-IDF default certificate selection')
    return 'full' if full else 'common'


def _assert_bundle(build, choice):
    # The IDF conversion produces a sorted subject/public-key table. Compare
    # its reviewed digest AND the actual image, not just current Kconfig or
    # a PEM file which may have changed since the last link.
    data = (build / 'esp-idf/mbedtls/x509_crt_bundle').read_bytes()
    if hashlib.sha256(data).hexdigest() != choice['binary_sha256']:
        raise ValueError('compiled CA table does not match the selected, reviewed source')
    with (build / 'smart_mirror.bin').open('rb') as app, mmap.mmap(app.fileno(), 0, access=mmap.ACCESS_READ) as image:
        if image.find(data) < 0:
            raise ValueError('selected CA table is not present in the released firmware image')


def collect(root: Path, build: Path) -> list[dict]:
    """Return third-party documents for the reviewed standalone application image."""
    root, build = root.resolve(), build.resolve()
    base = root / 'notices/firmware'
    profile = json.loads((base / 'catalogue.json').read_bytes())
    desc = json.loads((build / 'project_description.json').read_bytes())
    compiler = Path(desc['c_compiler'])
    if (desc['target'] != profile['target'] or desc['git_revision'] != 'v' + profile['idf_version']
            or desc['project_name'] != 'smart_mirror' or not desc['project_version']
            or desc['app_bin'] != 'smart_mirror.bin' or Path(desc['build_dir']).resolve() != build
            or Path(desc['project_path']).resolve() != root / 'firmware'
            or compiler.name != 'xtensa-esp32s3-elf-gcc'):
        raise ValueError('unreviewed firmware project, location, SDK version or target toolchain')
    roots = {'build': build, 'idf': Path(desc['idf_path']).resolve(), 'toolchain': compiler.parents[1].resolve(),
             'project': root, 'notices': base}

    def path_for(key):
        origin, _, rel = key.partition('/')
        return roots[origin] / rel

    def qualify(path):
        for name, parent in roots.items():
            if path.is_relative_to(parent):
                return f'{name}/{path.relative_to(parent).as_posix()}'
        raise ValueError('linked input outside the reviewed build, project, ESP-IDF and toolchain roots')

    tool = json.loads((roots['toolchain'] / 'package.json').read_bytes())
    if any(tool.get(k) != v for k, v in profile['toolchain'].items()):
        raise ValueError('unreviewed Xtensa toolchain release')
    for origin, revision in profile['revisions'].items():
        git = ['git', '-C', str(path_for(origin))]
        if subprocess.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != revision:
            raise ValueError('unreviewed SDK or submodule revision: ' + origin)
        if subprocess.run([*git, 'diff', '--quiet', '--ignore-submodules=all', 'HEAD', '--']).returncode:
            raise ValueError('modified vendor checkout; review against released sources: ' + origin)

    mode = _certificate_mode(json.loads((build / 'config/sdkconfig.json').read_bytes()))
    choice = profile['certificate_bundle'][mode]
    _assert_bundle(build, choice)
    records, inputs = _inventory(build, desc, qualify)
    _reviewed_inputs(records, base / 'linked-inputs.txt')

    documents = {doc[2] for entry in profile['entries'] for doc in entry['documents']}
    documents.update(item['document'][2] for item in profile['certificate_bundle'].values() if 'document' in item)
    pins = profile['input_sha256']
    for key in pins.keys() - documents:
        # Includes the full IDF registry lock, managed manifests, and the actual
        # prebuilt archive bytes. Hash in chunks; never emit private SDK binaries.
        with path_for(key).open('rb') as source:
            if hashlib.file_digest(source, 'sha256').hexdigest() != pins[key]:
                raise ValueError('release input changed; review firmware notices: ' + key)

    managed = root / 'firmware/managed_components'
    registries = {}
    for path in inputs:
        if path.is_relative_to(managed):
            component, *tail = path.relative_to(managed).parts
            if component not in registries:
                inventory = json.loads((managed / component / 'CHECKSUMS.json').read_bytes())
                registries[component] = {r['path']: r['hash'] for r in inventory['files']}
            if hashlib.sha256(path.read_bytes()).hexdigest() != registries[component].get('/'.join(tail)):
                raise ValueError('linked managed component source differs from its locked release: ' + qualify(path))

    @cache
    def document(key):
        data = path_for(key).read_bytes()
        if not data or hashlib.sha256(data).hexdigest() != pins[key]:
            raise ValueError('missing or changed public notice/source: ' + key)
        return data

    result = []
    for entry in profile['entries']:
        refs = entry['documents']
        summary = entry['summary']
        if entry['id'] == 'mozilla-ca-bundle':
            summary += ' ' + choice['summary']
            if 'document' in choice:
                refs = [*refs, choice['document']]
        if not entry['version'] or not refs:
            raise ValueError('missing reviewed version or documents for ' + entry['id'])
        result.append(dict(id=entry['id'], title=entry['title'], version=entry['version'],
                           scope='firmware', summary=summary,
                           files=[(title, name, document(key)) for title, name, key in refs]))
    return result
