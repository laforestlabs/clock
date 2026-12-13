"""Owner-facing BLE reports must not echo the private data they validate."""
import unittest
from unittest.mock import AsyncMock

from tools import ble_check


class DiagnosticPrivacyTest(unittest.IsolatedAsyncioTestCase):
    def link(self, *replies):
        client = AsyncMock()
        runner = ble_check.Runner(client, timeout=1)

        def deliver(*args, **kwargs):
            for reply in replies:
                runner.on_notify(None, reply.encode())

        client.write_gatt_char.side_effect = deliver
        return runner

    async def test_private_reply_is_validated_without_echoing_on_success_or_failure(self):
        config = next(c for c in ble_check.CHECKS if c.command == 'get config')
        record = 'config {"route_from":"private-origin","traffic_key":"private-key"}'
        for line, valid in [(record, True), (record[:-1], False),
                            (record.replace('config ', 'wifi '), False)]:
            with self.subTest(line=line):
                ok, detail = await self.link(line).simple(config)
                self.assertEqual(ok, valid)
                self.assertNotIn('private-', detail)

    async def test_delayed_private_reply_cannot_leak_from_other_commands(self):
        late = 'config {"route_to":"private-destination"}'
        ok, detail = await self.link('wifi-scan start', late).scan()
        self.assertFalse(ok)
        self.assertNotIn('private-destination', detail)
        results = []
        await ble_check.write_check(self.link(late), 'set brightness auto',
                                    'brightness ok auto', results, 'restore')
        self.assertFalse(results[0][1])
        self.assertNotIn('private-destination', results[0][2])

    async def test_version_is_reported_without_dumping_the_layout_name(self):
        ping = next(c for c in ble_check.CHECKS if c.command == 'ping')
        runner = self.link('pong 0.4.24 192.0.2.1 private-layout 64 32')
        ok, detail = await runner.simple(ping)
        self.assertTrue(ok)
        self.assertEqual(runner.version, '0.4.24')
        self.assertNotIn('private-layout', detail)
