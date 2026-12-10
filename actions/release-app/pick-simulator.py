#!/usr/bin/env python3
"""Name an iPhone simulator to run the tests on, read from `simctl` on stdin.

Which iPhones exist depends on the Xcode a machine happens to carry, so naming
one in a workflow breaks the day the image moves: `xcodebuild` then fails with
"Unable to find a destination", which reads like a broken project rather than a
renamed simulator.

The choice is deterministic rather than merely available, because this app's
rendering tests compare screens against each other and a device with unusual
metrics is a confusing place to read a failure. Plain `iPhone <n>` and
`iPhone <n> Pro` come first, newest number first; anything else — Air, Duo, a
numbered "e" — is a fallback.

    xcrun simctl list devices available -j | pick-simulator.py
"""

import json
import re
import sys


def rank(name: str) -> tuple:
    plain = re.fullmatch(r"iPhone (\d+)( Pro)?", name)
    number = int(plain.group(1)) if plain else -1
    return (0 if plain else 1, -number, name)


def iphones(payload: dict) -> list:
    found = []
    for runtime, devices in payload.get("devices", {}).items():
        if "iOS" not in runtime:
            continue
        for device in devices:
            if device.get("isAvailable") and device.get("name", "").startswith("iPhone"):
                found.append(device["name"])
    return found


def pick(payload: dict) -> str:
    names = iphones(payload)
    return sorted(names, key=rank)[0] if names else ""


def main() -> int:
    chosen = pick(json.load(sys.stdin))
    if not chosen:
        print("no available iPhone simulator in this Xcode", file=sys.stderr)
        return 1
    print(chosen)
    return 0


def demo() -> None:
    """The check this file leaves behind: `pick-simulator.py --check`.

    A flag and not "no stdin": isatty() is false in any non-interactive shell,
    so testing for it made the check hang on a pipe that was never going to
    deliver anything.
    """
    sample = {
        "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                {"name": "iPhone Duo", "isAvailable": True},
                {"name": "iPhone 17e", "isAvailable": True},
                {"name": "iPhone 18 Pro", "isAvailable": True},
                {"name": "iPhone 17", "isAvailable": True},
                {"name": "iPhone 19 Pro", "isAvailable": False},
            ],
            "com.apple.CoreSimulator.SimRuntime.watchOS-11-0": [
                {"name": "iPhone wrong", "isAvailable": True},
            ],
        }
    }
    assert pick(sample) == "iPhone 18 Pro", pick(sample)
    assert pick({"devices": {}}) == ""
    # An image with nothing conventional on it still answers.
    odd = {"devices": {"iOS-27-2": [{"name": "iPhone Air", "isAvailable": True}]}}
    assert pick(odd) == "iPhone Air", pick(odd)
    # watchOS runtimes are skipped even when they hold something iPhone-shaped.
    only_watch = {"devices": {"watchOS-11-0": [{"name": "iPhone wrong", "isAvailable": True}]}}
    assert pick(only_watch) == ""
    print("pick-simulator: ok")


if __name__ == "__main__":
    if "--check" in sys.argv[1:]:
        demo()
    else:
        sys.exit(main())
