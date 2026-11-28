#!/usr/bin/env python3
"""Byte-for-byte forwarder between a TCP port and a Unix socket file, both directions.

1. INSIDE the sealed agent container (no network):
       python3 uds_proxy.py <socket-path> <port>
   listens on the container's own 127.0.0.1:<port> and passes every connection to the socket
   file, so the agent simply uses http://127.0.0.1:<port>/v1.

2. On the HOST, next to the vLLM server (which runs outside any container, on a TCP port):
       python3 uds_proxy.py --to-tcp <socket-path> <host:port>
   listens on the socket file and passes every connection to vLLM's host:port. The socket
   file's folder is what the sealed agent containers mount, so they reach the model without
   having any network themselves.

Standard library only, Python 3.7+. Many connections at once (asyncio).
"""
import asyncio
import os
import sys


async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


def forward(open_upstream, what):
    async def handle(client_r, client_w):
        try:
            up_r, up_w = await open_upstream()
        except OSError as e:
            print(f"uds_proxy: cannot reach {what}: {e}", file=sys.stderr, flush=True)
            client_w.close()
            return
        await asyncio.gather(pipe(client_r, up_w), pipe(up_r, client_w))
    return handle


def main():
    args = sys.argv[1:]
    if len(args) == 3 and args[0] == "--to-tcp":           # host: socket file -> vLLM's TCP port
        sock, target = args[1], args[2]
        host, _, port = target.rpartition(":")
        handle = forward(lambda: asyncio.open_connection(host or "127.0.0.1", int(port)), target)

        async def serve():
            if os.path.exists(sock):
                os.unlink(sock)
            server = await asyncio.start_unix_server(handle, sock)
            print(f"uds_proxy: {sock} -> {target}", file=sys.stderr, flush=True)
            async with server:
                await server.serve_forever()
    elif len(args) == 2:                                   # container: 127.0.0.1:port -> socket
        sock, port = args[0], int(args[1])
        handle = forward(lambda: asyncio.open_unix_connection(sock), sock)

        async def serve():
            server = await asyncio.start_server(handle, "127.0.0.1", port)
            print(f"uds_proxy: 127.0.0.1:{port} -> {sock}", file=sys.stderr, flush=True)
            async with server:
                await server.serve_forever()
    else:
        sys.exit("usage: uds_proxy.py <socket-path> <port>\n"
                 "       uds_proxy.py --to-tcp <socket-path> <host:port>")
    asyncio.run(serve())


if __name__ == "__main__":
    main()
