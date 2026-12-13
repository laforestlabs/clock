"""Maintenance access for an explicitly enrolled Bluetooth workstation.

No background enrollment, exported keys, trust-on-first-use or credential files.
The OS bond and the CHECK on the physical panel are both needed for each run.
"""
import asyncio
import getpass
import hashlib
import hmac
import http.client
import json
import re
import ssl
import sys

SERVICE = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a01'
OWNER = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a06'


def verified_material(data, entered):
    denied = 'Panel CHECK or owner identity did not match; no private request was sent.'
    if len(data) != 169 or not re.fullmatch(r'[0-9]{6}', entered):
        raise ValueError(denied)
    try:
        record = json.loads(data)
        identity, pin, token = (record[k] for k in ('id', 'pin', 'token'))
        if (set(record) != {'id', 'pin', 'token'} or not re.fullmatch('[0-9a-f]{12}', identity)
                or not all(re.fullmatch('[0-9a-f]{64}', v) for v in (pin, token))):
            raise ValueError
    except (ValueError, KeyError, TypeError):
        raise ValueError(denied) from None
    digest = hashlib.sha256(f'mirror-owner-v1:{identity}:{pin}:{token}'.encode('ascii')).digest()
    expected = '%06d' % (int.from_bytes(digest[:4], 'big') % 1_000_000)
    if not hmac.compare_digest(expected, entered):
        raise ValueError(denied)
    return identity, pin, token


async def confirm_panel(client):
    service = client.services.get_service(SERVICE)
    char = service.get_characteristic(OWNER) if service is not None else None
    if char is None:
        raise ValueError('Secure owner service missing. Upgrade by trusted USB first.')
    if not sys.stdin.isatty():
        raise ValueError('A terminal and physical access to the panel are required.')
    data = await client.read_gatt_char(char)
    try:
        entered = await asyncio.wait_for(asyncio.to_thread(getpass.getpass, 'CHECK from panel: '), 90)
        return verified_material(data, entered)
    finally:
        if isinstance(data, bytearray):
            data[:] = bytes(len(data))


def read_netlog(material):
    identity, pin, token = material
    host = f'smart-mirror-{identity}.local'
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    # These mirrors have no CA. Authenticate the certificate on this very
    # socket before sending any HTTP bytes; never reconnect or redirect.
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    conn = http.client.HTTPSConnection(host, 443, context=ctx, timeout=10)
    conn.auto_open = 0
    try:
        conn.connect()
        cert = conn.sock.getpeercert(binary_form=True)
        if not cert or not hmac.compare_digest(hashlib.sha256(cert).hexdigest(), pin):
            raise ValueError('Unverified mirror certificate; no request was sent.')
        conn.request('GET', '/api/log', headers={'Authorization': 'Bearer ' + token})
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError('The paired mirror refused access to the log.')
        limit = 16 + 4096 * 8
        data = response.read(limit + 1)
        if len(data) > limit:
            raise ValueError('Unexpected log size.')
        return data
    finally:
        conn.close()
