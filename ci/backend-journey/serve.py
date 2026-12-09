"""Serve the public Reader API facade on its synthetic world for the app's Backend journey.

Logins to a known user of the world are approved as soon as they start, standing in for
opening the mailed link. Synthetic data only, loopback only, over TLS with a throwaway
certificate (the session cookie is Secure, and Foundation keeps no Secure cookie from plain
http).

Usage: python -I serve.py <mecon-backend checkout> <port> <cert.pem> <key.pem>
"""

import json
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
port = int(sys.argv[2])
cert, key = sys.argv[3], sys.argv[4]
sys.path.insert(0, str(root / "reader-backend" / "src"))

import uvicorn  # noqa: E402
from mecon_reader_backend import FacadeConfig, create_app  # noqa: E402
from mecon_reader_backend.fakes import build as build_fake  # noqa: E402

origin = f"https://127.0.0.1:{port}"
with open(root / "contracts" / "reader-api" / "v1" / "cases" / "worlds.json", encoding="utf-8") as f:
    desc = json.load(f)["worlds"]["two-fleets"]
world, lookup, core = build_fake(desc)
world.reader_origins = (origin,)

start_login = core.start_login


async def start_and_approve(email, **kwargs):
    started = await start_login(email, **kwargs)
    core.approve_login(started["request_id"])
    return started


core.start_login = start_and_approve
app = create_app(lookup, core, FacadeConfig(reader_origins=(origin,)))
print(f"journey facade on {origin}: synthetic world two-fleets, logins approved at once", file=sys.stderr)
uvicorn.run(app, host="127.0.0.1", port=port, log_level="warning", ssl_certfile=cert, ssl_keyfile=key)
