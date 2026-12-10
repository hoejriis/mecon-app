"""Relays each test address's newest confirmation code to a file, for the journey tests.

Usage: python relay_codes.py <control socket> <codes directory> <address>...

One process asks the app test endpoint's control socket for every address in turn, so a
round costs one socket call per address, not a Python start. Writes the newest code of each
address to <codes directory>/<address> through a temporary file and a rename (a reader never
sees half a code), and removes the file when the address has no unconfirmed code any more,
so a stale code is never read. No code is ever printed. Runs until it is killed.
"""

import asyncio
import os
import sys

from mecon_reader_backend.app_test.control import send_command


async def relay(socket_path: str, directory: str, addresses: list[str]) -> None:
    while True:
        for address in addresses:
            try:
                answer = await send_command(socket_path, "code", [address])
            except Exception:
                continue  # the endpoint is starting or busy: try again next round
            if not isinstance(answer, dict) or not answer.get("ok"):
                continue
            codes = answer.get("codes") or []
            target = os.path.join(directory, address)
            if codes:
                temporary = os.path.join(directory, f".{address}.tmp")
                with open(temporary, "w", encoding="utf-8") as handle:
                    handle.write(str(codes[-1]))
                os.replace(temporary, target)
            else:
                try:
                    os.remove(target)
                except FileNotFoundError:
                    pass
        await asyncio.sleep(0.3)


def main() -> int:
    if len(sys.argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    asyncio.run(relay(sys.argv[1], sys.argv[2], sys.argv[3:]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
