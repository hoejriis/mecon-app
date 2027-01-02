#!/usr/bin/env python3
"""Fails when the Reader package reads the Reader API by hand instead of through the generated client.

In the Swift sources of MECONReaderAPI, comments aside, it refuses:
- a JSON decode of a Reader API type (a generated schema, or a model made from one), anywhere;
- any JSON decode outside the areas in LOCAL, which read documents that are not Reader API answers;
- a string with a Reader API path in it;
- an entry of ALLOWED_DECODES or ALLOWED_PATHS that nothing uses any more.

It reads text, not Swift: a decode through a type of a LOCAL area's own is not seen there.
"""

import pathlib
import re
import sys

SOURCES = "MECONReaderAPI/Sources/MECONReaderAPI"

# Not Reader API answers: endpoint discovery, coverage ingestion, and what the app stored or signed.
LOCAL = (
    "Coverage/",  # coverage ingestion and observations, and the stored credential and outbox
    "EndpointDiscovery/",  # /api/endpoints/v1 and /.well-known documents, and the stored discovery state
    "Lease/",  # the signed lease payload
    "OfflineCache/",  # the encrypted store
    "SessionCookieStore.swift",  # the stored cookie
)

# The adapters: (file, decoded type) and why the generated client cannot do it.
ALLOWED_DECODES = {
    ("RequestBuilder.swift", "Components.Schemas._Error"): "a non-2xx body never reaches the generated client",
    ("RequestBuilder.swift", "Components.Schemas.SendRefusal"): "a non-2xx body never reaches the generated client",
    ("EventStreamRunner.swift", "Components.Schemas.EventEnvelope"): "the generated client does not split an event stream",
    ("Lease/LeaseVerifier.swift", "LeasePayload"): "the signed bytes of a lease, read once their signature verified",
    ("Models.swift", "[String: CapabilityState]"): "reads the generated payload's own encoding, not the wire",
}

# (file, the whole string literal) and why it is no request built by hand.
ALLOWED_PATHS = {
    ("EndpointDiscovery/DiscoveredEndpoint.swift", "/api/reader/v1"): "the base URL handed to the generated client",
    ("EndpointDiscovery/RouteGuard.swift", "/api/reader/v1/"): "a prefix a discovered endpoint may be asked on",
}

TOKEN = re.compile(r'//[^\n]*|/\*.*?\*/|"""(?:\\.|.)*?"""|"(?:\\.|[^"\\\n])*"', re.DOTALL)
DECODE = re.compile(r"\.decode\(\s*([\w.\[\]<>: ,?]+?)\.self\s*,\s*from\s*:")
SERIALIZATION = re.compile(r"\bJSONSerialization\s*\.\s*jsonObject\b")
ANSWER = re.compile(r"\b(?:struct|enum|class|extension)\s+(\w+)\s*(?:<[^>{]*>)?\s*:[^{]*?\bReaderAPIAnswer\b")


def without_comments(text):
    """The text with its comments blanked, line numbers kept. String literals stay."""
    return TOKEN.sub(lambda m: re.sub(r"[^\n]", " ", m[0]) if m[0].startswith("/") else m[0], text)


def line_of(text, offset):
    return text.count("\n", 0, offset) + 1


def problems(root):
    base = pathlib.Path(root) / SOURCES
    files = {p.relative_to(base).as_posix(): without_comments(p.read_text(encoding="utf-8"))
             for p in sorted(base.rglob("*.swift"))}
    if not files:
        return [f"{SOURCES}: no Swift sources found"]
    # The coverage contract's models come from its own generated client.
    models = {name for text in files.values() if "import MECONCoverageClient" not in text for name in ANSWER.findall(text)}
    found, used_decodes, used_paths = [], set(), set()
    for name, text in files.items():
        local = name.startswith(LOCAL)
        for match in DECODE.finditer(text):
            kind = " ".join(match[1].split())
            words = set(re.findall(r"\w+", kind))
            reader = kind.lstrip("[").startswith(("Components.", "Operations.")) or bool(words & models)
            if (name, kind) in ALLOWED_DECODES:
                used_decodes.add((name, kind))
            elif reader or not local:
                found.append(f"{name}:{line_of(text, match.start())}: decodes {kind} from JSON by hand")
        if not local:
            for match in SERIALIZATION.finditer(text):
                found.append(f"{name}:{line_of(text, match.start())}: reads JSON by hand with JSONSerialization")
        for match in TOKEN.finditer(text):
            literal = match[0].strip('"')
            if not match[0].startswith('"') or "api/reader" not in literal:
                continue
            if (name, literal) in ALLOWED_PATHS:
                used_paths.add((name, literal))
            else:
                found.append(f"{name}:{line_of(text, match.start())}: builds a Reader API path by hand: {literal}")
    found += [f"{name}: allowed decode of {kind} is no longer there" for name, kind in sorted(set(ALLOWED_DECODES) - used_decodes)]
    found += [f"{name}: allowed path {path} is no longer there" for name, path in sorted(set(ALLOWED_PATHS) - used_paths)]
    return found


def main():
    found = problems(pathlib.Path(__file__).resolve().parent.parent)
    for problem in found:
        print(problem)
    if found:
        print("Use the generated client (MECONReaderClient); an adapter it cannot replace is listed in ci/check_reader_client_generated.py.")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
