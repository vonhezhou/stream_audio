#!/usr/bin/env python3
"""Local-only USB forwarding for a paired test device (no pairing changes).

Protocol reference: https://github.com/libimobiledevice/libusbmuxd/blob/master/src/libusbmuxd.c
Use when the Flutter-bundled iproxy cannot run on the host architecture.
"""
import argparse
import plistlib
import select
import socket
import struct
import threading


def read_exact(sock, length):
    data = bytearray()
    while len(data) < length:
        chunk = sock.recv(length - len(data))
        if not chunk:
            raise EOFError('usbmuxd closed the connection')
        data.extend(chunk)
    return bytes(data)


def request(sock, message_type, **fields):
    payload = plistlib.dumps(dict(MessageType=message_type,
                                 ClientVersionString='m6-test', ProgName='m6-test',
                                 kLibUSBMuxVersion=3, **fields))
    sock.sendall(struct.pack('<IIII', len(payload) + 16, 1, 8, 1) + payload)
    length, version, message, tag = struct.unpack('<IIII', read_exact(sock, 16))
    if not (16 <= length <= 1024 * 1024 and version == 1 and message == 8 and tag == 1):
        raise ValueError('Unexpected usbmuxd response header')
    return plistlib.loads(read_exact(sock, length - 16))


def connect_mux():
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(5)
    sock.connect('/var/run/usbmuxd')
    return sock


def forward(client, device_id, port):
    with client:
        try:
            with connect_mux() as remote:
                reply = request(remote, 'Connect', DeviceID=device_id, PortNumber=socket.htons(port))
                if reply.get('Number') != 0:
                    raise ConnectionError(f'usbmuxd connection result {reply.get("Number")}')
                remote.settimeout(None)
                while True:
                    readable, _, _ = select.select([client, remote], [], [], 300)
                    if not readable:
                        return
                    for source in readable:
                        data = source.recv(65536)
                        if not data:
                            return
                        (remote if source is client else client).sendall(data)
        except (OSError, EOFError, ValueError) as error:
            print(error, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--udid', required=True)
    parser.add_argument('--local-port', type=int, required=True)
    parser.add_argument('--device-port', type=int, required=True)
    args = parser.parse_args()
    if not all(0 < port < 65536 for port in (args.local_port, args.device_port)):
        parser.error('Ports must be between 1 and 65535')
    with connect_mux() as mux:
        devices = request(mux, 'ListDevices')['DeviceList']
    matches = [d for d in devices if d['Properties']['ConnectionType'] == 'USB'
               and d['Properties']['SerialNumber'].replace('-', '').lower()
               == args.udid.replace('-', '').lower()]
    if len(matches) != 1:
        raise RuntimeError('Expected exactly one matching USB device')
    with socket.socket() as server:
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        server.bind(('127.0.0.1', args.local_port))
        server.listen()
        print(f'USB forwarding on 127.0.0.1:{args.local_port}; Ctrl-C to stop', flush=True)
        try:
            while True:
                client, _ = server.accept()
                threading.Thread(target=forward,
                                 args=(client, matches[0]['DeviceID'], args.device_port),
                                 daemon=True).start()
        except KeyboardInterrupt:
            pass


if __name__ == '__main__':
    main()
