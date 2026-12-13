"""Disclose the exact Maven components in releaseRuntimeClasspath, without network I/O.

notices/android-maven/reviewed.json pins the original AAR/JAR digest and the
licence in its published POM. On an upgrade review that version's POM (including
its parent) and any nested works before updating this record. Flutter/Dart and
app-local plugin projects have their own licence registry; this is additive.
"""
from __future__ import annotations

import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import re
import zipfile

FAMILIES = {
    'androidx': ('AndroidX libraries', 'The Android Open Source Project and contributors.'),
    'protobuf': ('Protocol Buffers for AndroidX DataStore',
                 'Copyright 2008 Google Inc. DataStore 1.1.7 repackages protobuf-javalite 4.28.2. '
                 'Source: https://android.googlesource.com/platform/frameworks/support/+/420da5f291449f11801e378c6789a328a06ec6cb/gradle/libs.versions.toml ; '
                 'licence: https://github.com/protocolbuffers/protobuf/blob/v28.2/LICENSE'),
    'play-services': ('Google Play services', 'Google LLC. The Android SDK licence applies to the SDK; '
                      'the bundled third-party works have their own notices and terms.'),
    'relinker': ('ReLinker', 'KeepSafe Software, Inc. and contributors.'),
    'guava': ('Guava ListenableFuture', 'Google and Guava contributors. The licence is inherited from '
              'com.google.guava:guava-parent:26.0-android.'),
    'okio': ('Okio', 'Square, Inc. and contributors.'),
    'kotlin': ('Kotlin runtime', 'JetBrains and the Kotlin contributors.'),
    'kotlin-coroutines': ('Kotlin coroutines', 'JetBrains and the kotlinx.coroutines contributors.'),
    'jetbrains-annotations': ('JetBrains annotations', 'JetBrains and contributors.'),
    'jspecify': ('JSpecify', 'The JSpecify contributors.'),
}
TERMS = {
    'Apache-2.0': ('Apache License, Version 2.0', 'shared/Apache-2.0.txt'),
    'Android-SDK': ('Android Software Development Kit License Agreement', 'android-maven/Android-SDK.txt'),
    'BSD-3-Clause': ('Protocol Buffers BSD licence and copyright', 'android-maven/Protobuf-BSD-3-Clause.txt'),
}
LEGAL = re.compile(r'(?:LICEN[CS]E|NOTICE|COPYING|COPYRIGHT|THIRD[-_]PARTY[-_](?:LICEN[CS]ES?|NOTICES?))'
                   r'(?:[._-][\w.-]*)?', re.IGNORECASE)


def published_pom(coordinate):
    group, name, version = coordinate.split(':')
    repo = ('https://dl.google.com/dl/android/maven2' if group.startswith(('androidx.', 'com.google.android.gms'))
            else 'https://repo.maven.apache.org/maven2')
    return f"{repo}/{group.replace('.', '/')}/{name}/{version}/{name}-{version}.pom"


def embedded(archive, nested=False):
    for name in sorted(archive.namelist()):
        leaf = PurePosixPath(name).name
        if not name.endswith('/') and LEGAL.fullmatch(leaf):
            if leaf.lower().endswith('.json') and 'third_party_licenses.txt' in archive.namelist():
                # Google's JSON supplies byte offsets into an already labelled,
                # complete plain-text collection. Do not show raw offset tables.
                continue
            yield name, leaf if '.' in leaf else leaf + '.txt', archive.read(name)
        elif not nested and (name == 'classes.jar' or name.startswith('libs/') and name.endswith('.jar')):
            with zipfile.ZipFile(io.BytesIO(archive.read(name))) as jar:
                for member, basename, data in embedded(jar, True):
                    yield name + '!/' + member, basename, data


def collect(root: Path, artifacts: Path):
    base = root / 'notices'
    reviewed = json.loads((base / 'android-maven/reviewed.json').read_bytes())
    members, docs, licenses = {}, {}, {}
    seen = set()
    for entry in sorted(json.loads(artifacts.read_bytes()), key=lambda r: r['coordinate']):
        coord, path = entry['coordinate'], Path(entry['path'])
        if (coord, path) in seen:
            continue
        seen.add((coord, path))
        record = reviewed.get(coord)
        if record is None:
            raise ValueError(f'unreviewed Android runtime dependency: {coord}; review the published POM and notices')
        if hashlib.sha256(path.read_bytes()).hexdigest() != record['sha256']:
            raise ValueError(f'Android runtime bytes do not match the notice review for {coord}')
        family = record['family']
        coords = members.setdefault(family, {})
        if coord in coords:
            continue  # same original archive selected by two Gradle variants
        coords[coord] = f"{coord}\n  {record['licence']} — {published_pom(coord)}"
        licenses.setdefault(family, set()).add(record['licence'])
        credits = docs.setdefault(family, {})
        with zipfile.ZipFile(path) as z:
            for member, basename, data in embedded(z):
                checksum = hashlib.sha256(data).digest()
                if checksum not in credits:
                    credits[checksum] = (f'{coord.split(":")[1]}: {member}', basename, data)
    if not members:
        raise ValueError('empty external Android runtime inventory')
    out = []
    for family, coords in sorted(members.items()):
        title, summary = FAMILIES[family]
        files = [('Released modules and upstream declarations', 'modules.txt',
                  ('\n\n'.join(coords.values()) + '\n').encode())]
        for licence in sorted(licenses[family]):
            label, path = TERMS[licence]
            files.append((label, Path(path).name, (base / path).read_bytes()))
        files.extend(docs[family].values())
        versions = sorted({c.split(':')[2] for c in coords})
        out.append(dict(id='maven-' + family, title=title, version=versions[0] if len(versions) == 1 else '',
                        scope='android', summary=summary, files=files))
    return out
