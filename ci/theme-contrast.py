#!/usr/bin/env python3
"""WCAG contrast of every foreground-on-background pair the MeshContinuum theme draws.

Reads the colorsets under MC1/Resources/Assets.xcassets (Theme/MeshContinuum/* and
AppAccentColor), resolves each in light, dark, light+increased-contrast and
dark+increased-contrast, and prints the ratio of each pair the theme code uses
(MC1/Theme/Theme.swift, MC1Tests/Theme/ThemeContrastTests.swift):

  outgoing text on the accent       the outgoing bubble (text, 4.5:1)
  hashtag on the incoming bubble    incoming bubble = the Card colour (text, 4.5:1)
  hashtag on the canvas             (text, 4.5:1)
  accent on canvas / card           links and tinted controls, text-sized (4.5:1)
  accent on canvas                  the accent as a UI element or large text (3:1)
  AppAccentColor on the system backgrounds, the global accent and default tint (4.5:1)

Exits 1 when a pair is below its floor. Python standard library only.
Usage: ci/theme-contrast.py [path to Assets.xcassets]
"""
import json
import os
import sys

DEFAULT_ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "MC1", "Resources", "Assets.xcassets")
TRAITS = [("light", False, False), ("dark", True, False), ("light+hc", False, True), ("dark+hc", True, True)]
SYSTEM_BACKGROUNDS = {  # iOS systemBackground / systemGroupedBackground
    "light": [("system white", (1.0, 1.0, 1.0)), ("system grouped", (242 / 255, 242 / 255, 247 / 255))],
    "dark": [("system black", (0.0, 0.0, 0.0)), ("system secondary", (28 / 255, 28 / 255, 30 / 255))],
}


def load(path):
    with open(os.path.join(path, "Contents.json")) as handle:
        return json.load(handle)["colors"]


def resolve(entries, dark, high_contrast):
    """The entry Xcode picks: every appearance it names holds, most specific first."""
    want = {("luminosity", "dark")} if dark else set()
    if high_contrast:
        want.add(("contrast", "high"))
    best = None
    for entry in entries:
        have = {(a["appearance"], a["value"]) for a in entry.get("appearances", [])}
        if have <= want and (best is None or len(have) > best[0]):
            best = (len(have), entry)
    comps = best[1]["color"]["components"]
    return tuple(float(comps[k]) for k in ("red", "green", "blue"))


def luminance(rgb):
    def lin(v):
        return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
    r, g, b = map(lin, rgb)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def ratio(a, b):
    hi, lo = sorted((luminance(a), luminance(b)), reverse=True)
    return (hi + 0.05) / (lo + 0.05)


def hexof(rgb):
    return "#" + "".join(f"{round(v * 255):02X}" for v in rgb)


def main():
    root = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else DEFAULT_ROOT)
    theme = {n: load(os.path.join(root, "Theme", "MeshContinuum", n + ".colorset"))
             for n in ("Accent", "Canvas", "Card", "Hashtag", "OutgoingText")}
    app_accent = load(os.path.join(root, "AppAccentColor.colorset"))

    failures = 0
    print(f"{'pair':<44}{'mode':<10}{'foreground':<12}{'background':<12}{'ratio':>6}  floor")
    for name, dark, hc in TRAITS:
        def color(key, d=dark, h=hc):
            return resolve(theme[key], d, h)
        pairs = [
            ("outgoing text on accent (bubble)", "OutgoingText", "Accent", 4.5),
            ("hashtag on incoming bubble (card)", "Hashtag", "Card", 4.5),
            ("hashtag on canvas", "Hashtag", "Canvas", 4.5),
            ("accent on canvas (link text)", "Accent", "Canvas", 4.5),
            ("accent on card (link text)", "Accent", "Card", 4.5),
            ("accent on canvas (UI element)", "Accent", "Canvas", 3.0),
        ]
        rows = [(label, color(fg), color(bg), floor) for label, fg, bg, floor in pairs]
        accent = resolve(app_accent, dark, hc)
        for bg_name, bg in SYSTEM_BACKGROUNDS["dark" if dark else "light"]:
            rows.append((f"AppAccentColor on {bg_name}", accent, bg, 4.5))
        for label, fg, bg, floor in rows:
            value = ratio(fg, bg)
            ok = value >= floor
            failures += not ok
            print(f"{label:<44}{name:<10}{hexof(fg):<12}{hexof(bg):<12}{value:>6.2f}  {floor}{'' if ok else '  FAIL'}")
    print(f"\n{failures} pair(s) below their floor")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
