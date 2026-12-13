import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest
import zipfile

from tools import android_native_notices as native


class NativeCreditsTest(unittest.TestCase):
    def test_nested_library_keeps_its_own_credit(self):
        inner = io.BytesIO()
        with zipfile.ZipFile(inner, 'w') as jar:
            jar.writestr('META-INF/NOTICE', b'Original Android library author\r\n')
        outer = io.BytesIO()
        with zipfile.ZipFile(outer, 'w') as aar:
            aar.writestr('classes.jar', inner.getvalue())
            aar.writestr('third_party_licenses.txt', b'Other included SDK works\n')
            aar.writestr('third_party_licenses.json', b'{"Other":{"start":0,"length":24}}')
            aar.writestr('R.txt', b'Non-legal build metadata')
        with zipfile.ZipFile(outer) as source:
            self.assertEqual(list(native.embedded(source)), [
                ('classes.jar!/META-INF/NOTICE', 'NOTICE.txt', b'Original Android library author\r\n'),
                ('third_party_licenses.txt', 'third_party_licenses.txt', b'Other included SDK works\n'),
            ])

    def test_changed_or_new_runtime_archives_do_not_inherit_a_previous_review(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            reviews = root / 'notices/android-maven'
            reviews.mkdir(parents=True)
            (reviews / 'reviewed.json').write_text(json.dumps({'g:a:1': {
                'family': 'androidx', 'licence': 'Apache-2.0', 'sha256': hashlib.sha256(b'old').hexdigest()}}))
            changed = root / 'a.jar'
            changed.write_bytes(b'new')
            inputs = root / 'artifacts.json'
            for coord, message in [('g:a:1', 'bytes do not match'), ('g:a:2', 'unreviewed')]:
                inputs.write_text(json.dumps([{'coordinate': coord, 'path': str(changed)}]))
                with self.assertRaisesRegex(ValueError, message):
                    native.collect(root, inputs)


if __name__ == '__main__':
    unittest.main()
