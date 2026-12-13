"""Maintenance clients must refuse legacy, bad panel proof, or a different TLS peer."""
import hashlib
import json
import unittest
from unittest.mock import AsyncMock, Mock, patch

from tools import netlog, owner_link


class OwnerLinkTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.cert = b'ephemeral test peer certificate'
        self.pin = hashlib.sha256(self.cert).hexdigest()
        self.record = {'id':'0123456789ab', 'pin':self.pin, 'token':'a' * 64}
        self.wire = json.dumps(self.record, separators=(',', ':')).encode()

    def test_checked_material_and_failures(self):
        material = tuple(self.record.values())
        first = hashlib.sha256(('mirror-owner-v1:' + ':'.join(material)).encode()).digest()[:4]
        code = '%06d' % (int.from_bytes(first, 'big') % 1_000_000)
        self.assertEqual(owner_link.verified_material(self.wire, code), material)
        for wire, entered in ((self.wire, code[1:]), (self.wire, 'invalid'),
                              (self.wire, '%06d' % ((int(code) + 1) % 1_000_000)),
                              (self.wire + b' ', code), (self.wire.replace(b'aaaa', b'XXXX'), code)):
            with self.assertRaises(ValueError) as exc:
                owner_link.verified_material(wire, entered)
            self.assertNotIn(self.record['token'], str(exc.exception))

    async def test_legacy_does_not_read_characteristics(self):
        client = Mock(read_gatt_char=AsyncMock())
        client.services.get_service.return_value = None
        with self.assertRaises(ValueError):
            await owner_link.confirm_panel(client)
        client.read_gatt_char.assert_not_awaited()

    @patch('tools.owner_link.http.client.HTTPSConnection')
    def test_no_private_bytes_before_pin_and_no_redirect(self, connect):
        conn = connect.return_value
        conn.sock.getpeercert.return_value = b'a different peer'
        with self.assertRaises(ValueError):
            owner_link.read_netlog(tuple(self.record.values()))
        conn.request.assert_not_called()
        conn.sock.getpeercert.return_value = self.cert
        conn.getresponse.return_value.status = 307
        with self.assertRaises(ValueError):
            owner_link.read_netlog(tuple(self.record.values()))
        conn.request.assert_called_once_with('GET', '/api/log', headers={'Authorization': 'Bearer ' + self.record['token']})
        self.assertEqual(conn.auto_open, 0)

    def test_netlog_refuses_http_urls(self):
        with self.assertRaises(SystemExit):
            netlog.main(['netlog', 'http://example.invalid/api/log'])
