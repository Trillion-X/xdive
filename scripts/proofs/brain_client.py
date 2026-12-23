"""Sends typed lines to a running brain (`freefall serve`) over its v1 session socket, then prints every error event
the brain sends back, one JSON line each, and exits after WAIT seconds.

A proof client for scripts/proofs/v32-proofs.sh: loopback only, no owner token, no key. Usage:
  uv run --with websockets==15.0.1 python -I scripts/proofs/brain_client.py URL WAIT_S LINE [LINE ...]
"""

import asyncio
import json
import sys
import time

from websockets.asyncio.client import connect


async def run(url: str, wait_s: float, lines: list[str]) -> int:
    errors = 0
    async with connect(url, max_size=8 << 20, origin=None) as ws:
        await ws.send(
            json.dumps(
                {
                    "type": "session.create",
                    "data": {"client": "v32-proof", "mode": "dry-run", "modes": ["dry-run"]},
                }
            )
        )
        while True:
            event = json.loads(await asyncio.wait_for(ws.recv(), 30))
            if event.get("type") == "session.created":
                break
            if event.get("type") == "error":
                print(json.dumps(event, ensure_ascii=False), flush=True)
                errors += 1
        for line in lines:
            spoken = line.startswith(
                "spoken:"
            )  # a spoken transcript, the way the app sends speech it could not transcribe
            text = line[len("spoken:") :] if spoken else line
            await ws.send(json.dumps({"type": "input.text.append", "data": {"text": text, "spoken": spoken}}))
        end = time.monotonic() + wait_s
        while (left := end - time.monotonic()) > 0:
            try:
                event = json.loads(await asyncio.wait_for(ws.recv(), left))
            except TimeoutError:
                break
            if event.get("type") == "error":
                print(json.dumps(event, ensure_ascii=False), flush=True)
                errors += 1
    return errors


def main(argv: list[str]) -> int:
    url, wait_s, lines = argv[0], float(argv[1]), argv[2:]
    asyncio.run(run(url, wait_s, lines))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
