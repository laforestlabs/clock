import json
from pathlib import Path
import tempfile
import unittest
import zipfile

from tools import notice_bundle as bundle


def entry(key, scope, contents=b'Copyright\r\nTerms\r\n'):
    return dict(id=key, title=key.title(), version='1', scope=scope,
                summary='Credit and terms', files=[('Licence', 'LICENSE.txt', contents)])


def image(version):
    data = bytearray(256)
    data[0] = 0xe9
    data[32:36] = bundle.fw.DESC_MAGIC.to_bytes(4, 'little')
    data[48:48 + len(version)] = version.encode()
    data[80:92] = b'smart_mirror'
    return bytes(data)


class NoticeBundleTest(unittest.TestCase):
    def test_standalone_is_reproducible_and_readable_without_android(self):
        binary = image('1.2.3')
        entries = [entry('shared-font', 'shared'), entry('panel', 'firmware')]
        build = dict(image=bundle.IMAGE, image_sha256=bundle.digest(binary), elf_sha256=binary[176:208].hex())
        mf, docs = bundle.catalogue(entries, 'firmware', '1.2.3', build=build)
        with tempfile.TemporaryDirectory() as tmp:
            a, b = [Path(tmp) / n for n in ('a.zip', 'b.zip')]
            bundle.release_zip(a, mf, docs, binary)
            reversed_mf, reversed_docs = bundle.catalogue(list(reversed(entries)), 'firmware', '1.2.3', build=build)
            bundle.release_zip(b, reversed_mf, reversed_docs, binary)
            self.assertEqual(a.read_bytes(), b.read_bytes())
            bundle.verify(a)
            with zipfile.ZipFile(a) as z:
                self.assertEqual(z.read(bundle.IMAGE), binary)
                for e in mf['entries']:
                    path = 'notices/' + e['documents'][0]['file']
                    self.assertIn(e['title'], z.read(bundle.README).decode())
                    self.assertIn(path, z.read(bundle.README).decode())
                    self.assertEqual(z.read(path), b'Copyright\r\nTerms\r\n')
                self.assertEqual(len({e['documents'][0]['file'] for e in mf['entries']}), 1)
        with self.assertRaisesRegex(ValueError, 'invalid or duplicate'):
            bundle.catalogue(entries + [entry('phone-sdk', 'android')], 'firmware', '1.2.3')

    def test_skip_cannot_pair_a_stale_or_damaged_catalogue_with_an_image(self):
        binary = image('1.2.3')
        _, docs = bundle.catalogue([entry('source', 'firmware')], 'firmware', '1.2.3',
                                   build=dict(image_sha256=bundle.digest(binary), elf_sha256=binary[176:208].hex()))
        doc = next(n for n in docs if n != bundle.INDEX)
        for candidate in (binary + b'changed', image('1.2.4')):
            with self.assertRaisesRegex(ValueError, 'exact image'):
                bundle.check_catalogue(docs.__getitem__, docs, 'firmware', candidate)
        for update in ({doc: b'wrong'}, {'stale.txt': b'old'}, {doc: None}):
            changed = {k: v for k, v in (docs | update).items() if v is not None}
            with self.assertRaises(ValueError):
                bundle.check_catalogue(changed.__getitem__, changed, 'firmware', binary)

    def test_refresh_retires_old_documents_but_never_removes_unrelated_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            for text in (b'first', b'second'):
                _, docs = bundle.catalogue([entry('credit', 'android', text)], 'android', '2')
                bundle.stage(path, docs)
            self.assertEqual({p.name for p in path.iterdir()}, set(docs))
            info = json.loads((path / bundle.INDEX).read_bytes())['entries'][0]
            self.assertEqual((path / info['documents'][0]['file']).read_bytes(), b'second')
            extra = path / 'local-note.txt'
            extra.write_text('keep')
            with self.assertRaisesRegex(ValueError, 'unexpected file'):
                bundle.stage(path, docs)
            self.assertEqual(extra.read_text(), 'keep')


if __name__ == '__main__':
    unittest.main()
