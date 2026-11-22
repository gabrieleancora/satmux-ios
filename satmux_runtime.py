"""Shared TLS bridge helpers for the desktop client and relay."""

import asyncio
from contextlib import suppress
from pathlib import Path
import sys

REFERENCE = Path(__file__).resolve().parent / "upstream" / "satmux"
sys.path.insert(0, str(REFERENCE))


async def close(writer):
    writer.close()
    with suppress(OSError, TimeoutError):
        await asyncio.wait_for(writer.wait_closed(), 3)


async def pipe(reader, writer):
    while data := await reader.read(64 * 1024):
        writer.write(data)
        await writer.drain()


async def bridge(reader, writer, connect):
    upstream = None
    pumps = []
    try:
        remote, upstream = await connect()
        pumps = [
            asyncio.create_task(pipe(reader, upstream)),
            asyncio.create_task(pipe(remote, writer)),
        ]
        await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
    except (OSError, TimeoutError):
        pass
    finally:
        for pump in pumps:
            pump.cancel()
        await asyncio.gather(*pumps, return_exceptions=True)
        writers = [writer] if upstream is None else [writer, upstream]
        await asyncio.gather(*(close(item) for item in writers))
