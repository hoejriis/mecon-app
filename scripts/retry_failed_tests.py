#!/usr/bin/env python3
"""Runs the failed tests of a `swift test` run once more, serially (Issue #177).

  retry_failed_tests.py run -- swift test ...
      Run the command; when it fails, retry its failed tests, or else print ci/test-summary.sh.
  retry_failed_tests.py retry --status N --log LOG --events EVENTS -- swift test ...
      For a step that ran the tests itself (with `--event-stream-output-path EVENTS
      --event-stream-version 0` and its output in LOG) and got exit status N.

Exit status 0 only when every failed test passed the second time; otherwise the first run's status.
Each of those tests is also appended to $MC1_RETRIED_TESTS_FILE, or else
$RUNNER_TEMP/retried-tests-<run>-<job>-<attempt>.txt, which ci.yml prints at the end of the job.

The names come from Swift Testing's event stream, because the console output shows a test's
display name and not its suite or function. The event's testID is the string `--filter` matches.
Anything that cannot be established means no second run, or a failed one.
"""

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

MAX_TESTS = 5
TIMEOUT = 480  # seconds, the CI steps' watchdog
SUMMARY_HEADING = "Tests that passed only on a second run (each needs a flake Issue)"
SUMMARY_SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ci", "test-summary.sh")

CRASH = re.compile(r"unexpected signal|Fatal error: |^error: Exited with", re.M)
SIGNAL = re.compile(r"unexpected signal code (\d+)")
RUN_LINE = re.compile(r"^\S+ Test run with (\d+) tests?\b", re.M)
XCTEST_COUNT = re.compile(r"Executed (\d+) tests?\b")
XCTEST_LINE = re.compile(r"^Test Case '(.*)' (passed|failed)\b", re.M)
XCTEST_NAME = re.compile(r"-\[([\w.]+) (\w+)\]")


class NoRetry(Exception):
    """Why the run fails without (or despite) a second run."""


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def read_events(path):
    """Test records by id, and the event payloads, of a finished Swift Testing run."""
    tests, events = {}, []
    try:
        for line in read(path).splitlines():
            if not line.strip():
                continue
            record = json.loads(line)
            payload = record["payload"]
            if record["kind"] == "test":
                tests[payload["id"]] = payload
            elif record["kind"] == "event":
                events.append(payload)
    except OSError:
        raise NoRetry("no event stream: the build failed or the tests did not start")
    except (ValueError, KeyError, TypeError):
        raise NoRetry("the event stream is incomplete or unreadable")
    if not any(e.get("kind") == "runEnded" for e in events):
        raise NoRetry("the test run did not end: the build failed, or the tests crashed or hung")
    return tests, events


def unfinished(events_path):
    """The names of the tests that started and did not end, from an event stream that may stop anywhere."""
    names, open_tests = {}, []
    try:
        lines = read(events_path).splitlines()
    except OSError:
        return []
    for line in lines:
        try:
            record = json.loads(line)
            payload = record["payload"]
            if record["kind"] == "test":
                if payload.get("kind") == "function":  # a suite also starts, and stays open around its tests
                    names[payload["id"]] = payload.get("displayName") or payload["name"]
            elif payload.get("kind") == "testStarted" and payload.get("testID") in names:
                open_tests.append(payload["testID"])
            elif payload.get("kind") == "testEnded" and payload.get("testID") in open_tests:
                open_tests.remove(payload["testID"])
        except (ValueError, KeyError, TypeError, AttributeError):
            continue
    return [names[test] for test in open_tests]


def where_it_stopped(log, events_path):
    """What ended a run early, and the tests that were running: a crash and a hang need different work."""
    signal = SIGNAL.search(log)
    how = f"the test process crashed (signal {signal[1]})" if signal else "the log shows a crash"
    running = [f'"{name}"' for name in unfinished(events_path)]
    return how + (f" while running {', '.join(running)}" if running else "")


def is_failure(event):
    if event.get("kind") != "issueRecorded":
        return False
    issue = event.get("issue") or {}
    return not issue.get("isKnown") and issue.get("severity") != "warning"


def failed_tests(status, log_path, events_path):
    """{name for people: (filter regex, Swift Testing id or None, XCTest name or None)}"""
    if status < 0 or status >= 128:
        raise NoRetry(f"the test command was ended by a signal (status {status})")
    log = read(log_path)
    try:
        tests, events = read_events(events_path)
    except NoRetry as why:
        if CRASH.search(log) and os.path.exists(events_path):
            raise NoRetry(where_it_stopped(log, events_path)) from None
        running = [f'"{name}"' for name in unfinished(events_path)]
        raise NoRetry(f"{why}" + (f" while running {', '.join(running)}" if running else "")) from None
    if CRASH.search(log):
        raise NoRetry(where_it_stopped(log, events_path))
    # One event stream file holds one test product's run; a second product would overwrite it.
    if len(RUN_LINE.findall(log)) != 1:
        raise NoRetry("the log does not hold exactly one Swift Testing run")

    failed, labels = {}, []
    for event in filter(is_failure, events):
        test_id = event.get("testID")
        test = tests.get(test_id)
        if test and test.get("kind") == "suite":
            # Its ID as a filter would select the whole suite.
            raise NoRetry(f"a suite-level issue cannot be retried: {test_id}")
        if not test or test.get("kind") != "function":
            raise NoRetry("an issue was recorded outside any one test")
        display = test.get("displayName")
        labels.append(f'"{display}"' if display else test["name"])
        name = f"{test_id} ({display})" if display else test_id
        failed[name] = (f"^{escape(test_id)}$", test_id, None)

    # Every Swift Testing failure in the log must be one the event stream named.
    for line in log.splitlines():
        if (line.startswith("✘ Test ") and not line.startswith(("✘ Test run ", "✘ Test case "))
                and re.search(r" (failed after|recorded an issue)", line)
                and not any(line.startswith(f"✘ Test {label} ") for label in labels)):
            raise NoRetry(f"a failure in the log is not in the event stream: {line}")

    for test_case, result in XCTEST_LINE.findall(log):
        if result != "failed":
            continue
        match = XCTEST_NAME.fullmatch(test_case)
        if not match:
            raise NoRetry(f"unrecognised XCTest name: {test_case}")
        name = f"{match[1]}/{match[2]}"
        failed[name] = (f"^{escape(name)}$", None, test_case)

    if not failed:
        raise NoRetry("no failed test is named")
    if len(failed) > MAX_TESTS:
        raise NoRetry(f"{len(failed)} tests failed, more than {MAX_TESTS}")
    return failed


def escape(text):
    """`text` as a literal in a Swift regular expression."""
    return re.sub(r"([\\^$.|?*+()\[\]{}])", r"\\\1", text)


def second_command(command, filters, events_path):
    """The first command, serial, selecting only `filters`."""
    result, drop_value = [], False
    for argument in command:
        if drop_value:
            drop_value = False
        elif argument in ("--filter", "--event-stream-output-path", "--event-stream-version"):
            drop_value = True
        elif not argument.startswith(("--filter=", "--event-stream-")) and argument not in ("--parallel", "--no-parallel"):
            result.append(argument)
    result.append("--no-parallel")
    for regex in filters:
        result += ["--filter", regex]
    return result + ["--event-stream-output-path", events_path, "--event-stream-version", "0"]


def sample_processes():
    if not shutil.which("sample"):
        return
    found = subprocess.run(["pgrep", "-f", "PackageTests|swiftpm-testing-helper|swift-test"],
                           capture_output=True, text=True)
    for pid in found.stdout.split():
        print(f"=== sample of PID {pid} ===", flush=True)
        subprocess.run(["sample", pid, "5"], check=False)


def run_logged(command, log_path, timeout=None):
    """Run `command` with its output in `log_path`, followed live; its exit status.

    The output goes to a file, not a pipe, so a helper a killed run leaves behind cannot hold
    this step open.
    """
    deadline = timeout and time.monotonic() + timeout
    with open(log_path, "wb") as log, open(log_path, "rb") as follow:
        process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
        while True:
            status = process.poll()
            sys.stdout.buffer.write(follow.read())
            sys.stdout.flush()
            if status is not None:
                return status
            if deadline and time.monotonic() > deadline:
                print(f"::warning::swift test still running after {timeout} seconds - sampling process tree", flush=True)
                sample_processes()
                process.kill()
                process.wait()
                sys.stdout.buffer.write(follow.read())
                sys.stdout.flush()
                return 124
            time.sleep(0.2)


def check_second_run(status, failed, log_path, events_path):
    if status != 0:
        raise NoRetry(f"the second run failed (status {status})")
    _, events = read_events(events_path)
    log = read(log_path)
    counts = [int(n) for n in RUN_LINE.findall(log) + XCTEST_COUNT.findall(log)]
    if not any(counts):
        raise NoRetry("the second run ran no test")
    if any(map(is_failure, events)):
        raise NoRetry("the second run recorded an issue")
    seen = {(e.get("kind"), e.get("testID")) for e in events}
    # A test or test case that cancels itself still starts and ends.
    cancelled = {test_id for kind, test_id in seen if kind in ("testCancelled", "testCaseCancelled")}
    passed_xctests = {name for name, result in XCTEST_LINE.findall(log) if result == "passed"}
    for name, (_, test_id, test_case) in failed.items():
        ran = (test_case in passed_xctests if test_case else
               ("testStarted", test_id) in seen and ("testEnded", test_id) in seen
               and test_id not in cancelled)
        if not ran:
            raise NoRetry(f"the second run did not run {name}")


def retried_tests_name(env):
    """Per run, job and attempt: a host runner can share RUNNER_TEMP between jobs and runs."""
    run = env.get("GITHUB_RUN_ID", "0")
    job = env.get("GITHUB_JOB", "job")
    attempt = env.get("GITHUB_RUN_ATTEMPT", "1")
    return f"retried-tests-{run}-{job}-{attempt}.txt"


def report(names, command):
    """A warning per test, the list in the job's summary, and a line per test for the job's last step."""
    for name in names:
        escaped = name.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
        print(f"::warning title=Passed on a second run::{escaped}", flush=True)
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(f"### {SUMMARY_HEADING}\n\n" + "".join(f"- `{name}`\n" for name in names) + "\n")
    path = os.environ.get("MC1_RETRIED_TESTS_FILE")
    if not path and os.environ.get("RUNNER_TEMP"):
        path = os.path.join(os.environ["RUNNER_TEMP"], retried_tests_name(os.environ))
    if path:
        label = shlex.join(command)
        with open(path, "a", encoding="utf-8") as f:
            for name in names:
                f.write(f"- `{label}`: `{' '.join(name.splitlines())}`\n")


def load_note():
    """The host's load, for a failed run: when every test is slow, the host was busy, and a
    timing-bound test can fail for that alone."""
    try:
        one, five, fifteen = os.getloadavg()
    except OSError:
        return "Host load: not available."
    return f"Host load average (1, 5, 15 min): {one:.1f}, {five:.1f}, {fifteen:.1f} on {os.cpu_count() or '?'} CPUs."


def retry(command, status, log_path, events_path, timeout):
    """0 when every failed test passes a second time, else `status`."""
    try:
        failed = failed_tests(status, log_path, events_path)
        print(f"\n===== Second run of {len(failed)} failed test(s), serially =====", flush=True)
        for name in failed:
            print(name)
        with tempfile.TemporaryDirectory() as tmp:
            log, events = os.path.join(tmp, "log"), os.path.join(tmp, "events.jsonl")
            filters = [regex for regex, _, _ in failed.values()]
            second = run_logged(second_command(command, filters, events), log, timeout)
            check_second_run(second, failed, log, events)
    except NoRetry as why:
        print(f"Failed: {why}.", flush=True)
        print(load_note(), flush=True)
        return status
    report(failed, command)
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("mode", choices=("run", "retry"))
    parser.add_argument("--status", type=int)
    parser.add_argument("--log")
    parser.add_argument("--events")
    parser.add_argument("--timeout", type=float, default=TIMEOUT)
    split = argv.index("--") if "--" in argv else len(argv)
    args, command = parser.parse_args(argv[:split]), argv[split + 1:]
    if not command:
        parser.error("the test command follows --")
    if args.mode == "retry":
        if args.status is None or not args.log or not args.events:
            parser.error("retry needs --status, --log and --events")
        return retry(command, args.status, args.log, args.events, args.timeout) if args.status else 0

    with tempfile.TemporaryDirectory() as tmp:
        log, events = os.path.join(tmp, "log"), os.path.join(tmp, "events.jsonl")
        first = command + ["--event-stream-output-path", events, "--event-stream-version", "0"]
        status = run_logged(first, log)
        if status == 0 or retry(command, status, log, events, args.timeout) == 0:
            return 0
        subprocess.run(["bash", SUMMARY_SCRIPT, "print", log], check=False)
        return status if status > 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
