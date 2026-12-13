"""Small fixtures for provenance boundaries; no SDK, device or build needed."""
import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tools.firmware_notices import _assert_bundle, _certificate_mode, _map_inputs


class FirmwareNoticesTest(unittest.TestCase):
    def test_only_target_sections_count_as_shipped(self):
        text = '''Archive member included to satisfy reference by file (symbol)

esp-idf/mbedtls/libmbedtls.a(bundle.o)  app.o (bundle)
esp-idf/mbedtls/mbedtls/library/libmbedtls.a(tls.o)
                                        app.o (tls)
Discarded input sections
 .text          0x00000000   0x20 esp-idf/mbedtls/libmbedtls.a(bundle.o)
Memory Configuration
Name             Origin             Length             Attributes
flash            0x42000000         0x00002000         xr
*default*        0x00000000         0xffffffff
Linker script and memory map
LOAD app.o
LOAD optional/libmbedtls.a
 .text          0x42000000   0x10 esp-idf/mbedtls/mbedtls/library/libmbedtls.a(tls.o)
 .debug_info    0x00000020   0x30 esp-idf/mbedtls/libmbedtls.a(bundle.o)
OUTPUT(app.elf elf32-xtensa-le)
'''
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / 'app.map'
            path.write_text(text)
            selected, placed, direct = _map_inputs(path)
        tls = ('esp-idf/mbedtls/mbedtls/library/libmbedtls.a', 'tls.o')
        self.assertEqual(selected, {tls, ('esp-idf/mbedtls/libmbedtls.a', 'bundle.o')})
        self.assertEqual(placed, {tls})
        self.assertEqual(direct, {'app.o'})

    def test_custom_ca_never_inherits_the_public_mozilla_grant(self):
        config = {'MBEDTLS_CERTIFICATE_BUNDLE': True, 'MBEDTLS_CUSTOM_CERTIFICATE_BUNDLE': False,
                  'MBEDTLS_CERTIFICATE_BUNDLE_DEFAULT_FULL': False, 'MBEDTLS_CERTIFICATE_BUNDLE_DEFAULT_CMN': True,
                  'MBEDTLS_CERTIFICATE_BUNDLE_DEFAULT_NONE': False, 'MBEDTLS_CERTIFICATE_BUNDLE_DEPRECATED_LIST': False}
        self.assertEqual(_certificate_mode(config), 'common')
        config['MBEDTLS_CUSTOM_CERTIFICATE_BUNDLE'] = True
        with self.assertRaisesRegex(ValueError, 'distribution rights'):
            _certificate_mode(config)

    def test_stale_ca_table_does_not_certify_a_different_image(self):
        with TemporaryDirectory() as tmp:
            build = Path(tmp)
            table = build / 'esp-idf/mbedtls/x509_crt_bundle'
            table.parent.mkdir(parents=True)
            table.write_bytes(b'current reviewed CA table')
            (build / 'smart_mirror.bin').write_bytes(b'firmware with an old public key')
            choice = {'binary_sha256': hashlib.sha256(table.read_bytes()).hexdigest()}
            with self.assertRaisesRegex(ValueError, 'not present'):
                _assert_bundle(build, choice)


if __name__ == '__main__':
    unittest.main()
