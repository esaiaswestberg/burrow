#!/usr/bin/env python3
"""Writes the Sparkle appcast for one release.

The appcast is published as a release asset, so the app's feed URL
(releases/latest/download/appcast.xml) always points at the newest release.
It lists only that release, which is all Sparkle needs to offer the update.

Usage:
  scripts/make-appcast.py --dmg Burrow-1.2.0.dmg --version 1.2.0 --build 345 \\
      --sign-update path/to/sign_update --key-file sparkle-private-key.txt \\
      [--notes notes.md] --output appcast.xml
"""

import argparse
import email.utils
import html
import re
import subprocess
import sys

REPO = "https://github.com/esaiaswestberg/burrow"
MINIMUM_SYSTEM = "14.0"


def inline(text: str) -> str:
    """Escapes text and turns Markdown links, code and bold into HTML."""
    text = html.escape(text, quote=False)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    text = re.sub(r"\*\*([^*]+)\*\*", r"<b>\1</b>", text)
    text = re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', text)
    # GitHub's generated notes end with bare links ("Full Changelog: https://…").
    text = re.sub(r'(?<!href=")(https?://[^\s<]+)', r'<a href="\1">\1</a>', text)
    return text


def notes_html(markdown: str) -> str:
    """Just enough Markdown for release notes: headings, bullets, paragraphs."""
    out, in_list = [], False
    for line in markdown.splitlines():
        line = line.rstrip()
        bullet = re.match(r"^\s*[-*] (.*)", line)
        if bullet and not in_list:
            out.append("<ul>")
            in_list = True
        elif not bullet and in_list:
            out.append("</ul>")
            in_list = False
        if bullet:
            out.append(f"<li>{inline(bullet.group(1))}</li>")
        elif heading := re.match(r"^#+ (.*)", line):
            out.append(f"<h3>{inline(heading.group(1))}</h3>")
        elif line.startswith("<!--") or not line:
            continue
        else:
            out.append(f"<p>{inline(line)}</p>")
    if in_list:
        out.append("</ul>")
    return "\n".join(out)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dmg", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--sign-update", required=True)
    parser.add_argument("--key-file", required=True)
    parser.add_argument("--notes")
    parser.add_argument("--output", required=True)
    args = parser.parse_args()

    # sign_update prints: sparkle:edSignature="…" length="…"
    signed = subprocess.run([args.sign_update, "--ed-key-file", args.key_file, args.dmg],
                            check=True, capture_output=True, text=True).stdout
    signature = re.search(r'sparkle:edSignature="([^"]+)"', signed)
    length = re.search(r'length="(\d+)"', signed)
    if not signature or not length:
        print(f"unexpected sign_update output: {signed!r}", file=sys.stderr)
        return 1

    tag = f"v{args.version}"
    url = f"{REPO}/releases/download/{tag}/Burrow-{args.version}.dmg"
    notes = ""
    if args.notes:
        with open(args.notes, encoding="utf-8") as file:
            notes = notes_html(file.read())
    notes += f'\n<p><a href="{REPO}/releases/tag/{tag}">Release notes on GitHub</a></p>'

    feed = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Burrow</title>
    <link>{REPO}</link>
    <item>
      <title>Burrow {html.escape(args.version)}</title>
      <pubDate>{email.utils.formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{html.escape(args.build)}</sparkle:version>
      <sparkle:shortVersionString>{html.escape(args.version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{MINIMUM_SYSTEM}</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>{REPO}/releases</sparkle:fullReleaseNotesLink>
      <description><![CDATA[{notes.replace("]]>", "]]&gt;")}]]></description>
      <enclosure url="{url}" type="application/octet-stream"
                 sparkle:edSignature="{signature.group(1)}" length="{length.group(1)}"/>
    </item>
  </channel>
</rss>
"""
    with open(args.output, "w", encoding="utf-8") as file:
        file.write(feed)
    print(args.output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
