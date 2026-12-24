#!/usr/bin/env python3
"""The host's end of `dev/windows-vm.sh link` (dev/windows-vm/link.ps1 has the VM's).

Usage: link.py VM_ADDRESS SERVER_HOST:SERVER_PORT

Sends every datagram that arrives from the VM on to the server, from one socket per client in
the VM, so the server sees them as separate peers, and the answers back. The host opens the
flow to the VM and keeps it open with a one-byte datagram every second.
"""

import selectors
import socket
import sys
import time

LINK_PORT = 40123
BUFFER_BYTES = 4 << 20


def udp_socket(address: tuple[str, int]) -> socket.socket:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, BUFFER_BYTES)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, BUFFER_BYTES)
    sock.connect(address)
    sock.setblocking(False)
    return sock


def receive(sock: socket.socket) -> bytes | None:
    try:
        return sock.recv(65536)
    except (BlockingIOError, ConnectionRefusedError):
        return None


def send(sock: socket.socket, data: bytes) -> None:
    try:
        sock.send(data)
    except (BlockingIOError, ConnectionRefusedError):
        pass  # UDP: the sender repeats what matters


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    host, _, port = sys.argv[2].rpartition(":")
    server = (host, int(port))
    vm = udp_socket((sys.argv[1], LINK_PORT))
    selector = selectors.DefaultSelector()
    selector.register(vm, selectors.EVENT_READ, None)
    clients: dict[bytes, socket.socket] = {}
    next_hello = 0.0
    while True:
        now = time.monotonic()
        if now >= next_hello:
            send(vm, b"\0")
            next_hello = now + 1
        for key, _ in selector.select(max(0.0, next_hello - now)):
            while (data := receive(key.fileobj)) is not None:
                if key.data is not None:
                    send(vm, key.data + data)
                    continue
                client = data[:2]
                if client not in clients:
                    clients[client] = udp_socket(server)
                    selector.register(clients[client], selectors.EVENT_READ, client)
                    number = int.from_bytes(client, "little")
                    print(f"link: client {number} from the VM", flush=True)
                send(clients[client], data[2:])


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
