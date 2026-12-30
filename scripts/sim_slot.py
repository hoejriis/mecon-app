#!/usr/bin/env python3
"""Run a command in the host's one simulator slot, waiting while another holds it.

Two simulator workloads on one host make each other's timing-sensitive tests fail, so every
script that drives a simulator runs inside this lock. See docs/Testing.md.

Usage: sim_slot.py [--wait SECONDS | --try] [--label TEXT] -- <command...>

  MC1_SIM_SLOT_DIR    lock, holder and log folder (default: ~/Library/Caches/mc1-sim-slot)
  MC1_SIM_SLOT_WAIT   the --wait used when neither --wait nor --try is given
  MC1_SIM_SLOT=off    run the command without the lock

Exits with the command's status, or 75 when the slot could not be had in time.
"""

import argparse
import contextlib
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


BUSY = 75
POLL_SECONDS = 0.5
REPORT_SECONDS = 60
# Set for whatever runs inside the slot, to the holder's pid: a script called from there must
# not wait for a slot its own caller holds.
HELD = "MC1_SIM_SLOT_HELD"
FORWARDED = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)


class Busy(Exception):
    """The slot was not free within the wait."""


def directory():
    return Path(os.environ.get("MC1_SIM_SLOT_DIR") or Path.home() / "Library/Caches/mc1-sim-slot")


def stamp(seconds=None):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(seconds))


def holder(folder):
    try:
        return json.loads((folder / "holder.json").read_text())
    except (OSError, ValueError):
        return {}


def record(folder, event, label, waited, status="-"):
    line = (f"{stamp()} {event} pid={os.getpid()} waited={waited:.1f} status={status} "
            f"label={json.dumps(label)}\n")
    try:
        with (folder / "slot.log").open("a") as log:
            log.write(line)
    except OSError as error:
        print(f"sim_slot: cannot write the log: {error}", file=sys.stderr)


def try_lock(descriptor):
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


class Slot:
    """What the holder reports back: the exit status for the release line of the log."""

    status = "-"


@contextlib.contextmanager
def held(label, wait=None):
    """Hold the slot for the block. `wait` is in seconds: None waits for ever, 0 not at all.

    The lock belongs to an open file that child processes do not inherit, so it ends with this
    process however that process ends.
    """
    slot = Slot()
    if os.environ.get("MC1_SIM_SLOT") == "off":
        yield slot
        return
    folder = directory()
    folder.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(folder / "slot.lock", os.O_RDWR | os.O_CREAT, 0o644)
    try:
        started = time.monotonic()
        next_report = started
        nested = False
        while not try_lock(descriptor):
            current = holder(folder)
            # Only a slot that is taken right now counts: the variable alone may be left over.
            if os.environ.get(HELD) and os.environ[HELD] == str(current.get("pid")):
                nested = True
                break
            owner = (f"{current.get('label', 'unknown')!r} (pid {current.get('pid', '?')}) "
                     f"since {current.get('since', '?')}")
            now = time.monotonic()
            if wait is not None and now - started >= wait:
                record(folder, "timeout", label, now - started)
                raise Busy(f"the simulator slot is still held by {owner}; "
                           f"gave up after {now - started:.0f}s")
            if now >= next_report:
                print(f"sim_slot: waiting for the simulator slot, held by {owner}",
                      file=sys.stderr, flush=True)
                next_report = now + REPORT_SECONDS
            pause = POLL_SECONDS if wait is None else min(POLL_SECONDS, started + wait - now)
            time.sleep(max(pause, 0))
        if nested:
            yield slot
            return
        waited = time.monotonic() - started
        temporary = folder / f"holder.{os.getpid()}.tmp"
        temporary.write_text(json.dumps({"label": label, "pid": os.getpid(), "since": stamp()}) + "\n")
        os.replace(temporary, folder / "holder.json")
        record(folder, "acquire", label, waited)
        previous = os.environ.get(HELD)
        os.environ[HELD] = str(os.getpid())
        try:
            yield slot
        finally:
            if previous is None:
                os.environ.pop(HELD, None)
            else:
                os.environ[HELD] = previous
            record(folder, "release", label, waited, slot.status)
    finally:
        os.close(descriptor)


def default_wait():
    """MC1_SIM_SLOT_WAIT in seconds, or None (no cap) when it is unset."""
    value = os.environ.get("MC1_SIM_SLOT_WAIT")
    return float(value) if value else None


def run(command):
    """Run `command`, passing on signals; its status, negative when a signal ended it."""
    child = None
    early = []

    def forward(signum, _frame):
        if child is None:
            early.append(signum)
        else:
            child.send_signal(signum)

    previous = {signum: signal.getsignal(signum) for signum in FORWARDED}
    try:
        for signum, handler in previous.items():
            # A signal the caller ignores stays ignored, here and in the command.
            if handler != signal.SIG_IGN:
                signal.signal(signum, forward)
        child = subprocess.Popen(command)
        for signum in early:
            child.send_signal(signum)
        return child.wait()
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, signal.SIG_DFL if handler is None else handler)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--wait", type=float, help="give up after this many seconds")
    group.add_argument("--try", dest="no_wait", action="store_true", help="do not wait")
    parser.add_argument("--label", help="what the slot is used for, shown to those waiting")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    command = options.command[1:] if options.command[:1] == ["--"] else options.command
    if not command:
        parser.error("no command given")
    label = options.label or os.environ.get("MC1_SIM_SLOT_LABEL") or Path(command[0]).name
    try:
        if os.environ.get("MC1_SIM_SLOT") == "off":
            os.execvp(command[0], command)
        wait = 0 if options.no_wait else options.wait if options.wait is not None else default_wait()
        with held(label, wait) as slot:
            status = run(command)
            slot.status = status if status >= 0 else 128 - status
    except Busy as error:
        print(f"sim_slot: {error}", file=sys.stderr)
        return BUSY
    except KeyboardInterrupt:
        return 128 + signal.SIGINT
    except FileNotFoundError as error:
        print(f"sim_slot: {error}", file=sys.stderr)
        return 127
    except (OSError, ValueError) as error:
        print(f"sim_slot: {error}", file=sys.stderr)
        return 1
    if status < 0:
        # End the same way the command did, so the caller sees the signal.
        with contextlib.suppress(OSError, ValueError):
            signal.signal(-status, signal.SIG_DFL)
        os.kill(os.getpid(), -status)
        return 128 - status
    return status


if __name__ == "__main__":
    sys.exit(main())
