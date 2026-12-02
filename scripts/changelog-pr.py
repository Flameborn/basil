#!/usr/bin/env python3
"""Adds a merged pull request's changelog entries to docs/changelog.md, crediting its author.

The entries come from the "## Changelog" section of the pull request's description (see
.github/pull_request_template.md). Each line that starts with "- " is one entry; other text
becomes one entry per paragraph. When the section is missing, the pull request's title is
used. "None" in the section, or the label "no changelog", adds nothing.

Each entry gets "([#12](link), thanks to [@user](link))". The repository owner and bots get
the link without thanks. A pull request already named in the changelog is not added again,
so running this twice for the same pull request is safe.

    scripts/changelog-pr.py 12              add pull request 12 (read with gh)
    scripts/changelog-pr.py 12 --dry-run    print what would be added
    scripts/changelog-pr.py --event FILE    add the pull request of a GitHub event (the workflow)
    scripts/changelog-pr.py --check --event FILE
                                            fail when the description has no usable Changelog
                                            section and no "no changelog" label

Prints the added entries. Exit code 0 on success (also when nothing was added), 1 on errors
and failed checks.
"""

import argparse
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHANGELOG = os.path.join(ROOT, "docs", "changelog.md")
SKIP_LABEL = "no changelog"
SKIP_WORDS = {"none", "n/a", "na", "skip", "nothing", "no changelog"}


class PullRequest:
    def __init__(self, number, title, body, author, author_is_bot, labels, url, repo_url, owner):
        self.number = number
        self.title = (title or "").strip()
        self.body = body or ""
        self.author = author
        self.author_is_bot = author_is_bot
        self.labels = [label.lower() for label in labels]
        self.url = url
        self.repo_url = repo_url.rstrip("/")
        self.owner = owner

    @classmethod
    def from_event(cls, path):
        with open(path, encoding="utf-8") as handle:
            event = json.load(handle)
        pr = event["pull_request"]
        user = pr.get("user") or {}
        repo = event["repository"]
        return cls(
            number=pr["number"],
            title=pr.get("title"),
            body=pr.get("body"),
            author=user.get("login", ""),
            author_is_bot=user.get("type") == "Bot",
            labels=[label["name"] for label in pr.get("labels", [])],
            url=pr["html_url"],
            repo_url=repo["html_url"],
            owner=repo["owner"]["login"],
        )

    @classmethod
    def from_gh(cls, number):
        def gh(*args):
            return subprocess.run(["gh", *args], check=True, capture_output=True, text=True, cwd=ROOT).stdout
        pr = json.loads(gh("pr", "view", str(number), "--json", "number,title,body,author,labels,url"))
        repo = json.loads(gh("repo", "view", "--json", "url,owner"))
        author = pr.get("author") or {}
        return cls(
            number=pr["number"],
            title=pr.get("title"),
            body=pr.get("body"),
            author=author.get("login", ""),
            author_is_bot=bool(author.get("is_bot")),
            labels=[label["name"] for label in pr.get("labels", [])],
            url=pr["url"],
            repo_url=repo["url"],
            owner=repo["owner"]["login"],
        )

    @property
    def skipped(self):
        return SKIP_LABEL in self.labels

    def credit(self):
        link = f"[#{self.number}]({self.url})"
        login = self.author
        if not login or self.author_is_bot or login.endswith("[bot]") or login.lower() == self.owner.lower():
            return f"({link})"
        return f"({link}, thanks to [@{login}](https://github.com/{login}))"


def changelog_section(body):
    """The text under a "Changelog" heading, without HTML comments, or None when there is none."""
    body = re.sub(r"<!--.*?-->", "", body.replace("\r\n", "\n"), flags=re.S)
    lines = body.split("\n")
    start = None
    for index, line in enumerate(lines):
        if re.match(r"^\s{0,3}#{1,6}\s*changelog\s*:?\s*#*\s*$", line, re.I):
            start = index + 1
            break
    if start is None:
        return None
    section = []
    for line in lines[start:]:
        if re.match(r"^\s{0,3}#{1,6}\s", line):
            break
        section.append(line)
    return "\n".join(section).strip()


def entries_from(text):
    """Bullets are entries; other paragraphs are one entry each. Continuation lines are joined."""
    entries = []
    current = None
    for raw in text.split("\n"):
        line = raw.strip()
        bullet = re.match(r"^[-*+]\s+(.*)$", line)
        if bullet:
            if current:
                entries.append(current)
            current = bullet.group(1).strip()
        elif not line:
            if current:
                entries.append(current)
            current = None
        else:
            current = f"{current} {line}" if current else line
    if current:
        entries.append(current)
    return [entry for entry in entries if entry]


def entries_for(pr):
    """The entries to add, None when the pull request has nothing for the changelog."""
    if pr.skipped:
        return None
    section = changelog_section(pr.body)
    if section is not None and section.strip().strip(".").lower() in SKIP_WORDS:
        return None
    entries = entries_from(section) if section else []
    if not entries:
        title = pr.title[:1].upper() + pr.title[1:]
        entries = [title]
    credit = pr.credit()
    result = []
    for entry in entries:
        entry = entry.rstrip()
        if not entry.endswith((".", "!", "?", ")")):
            entry += "."
        result.append(f"- {entry} {credit}")
    return result


def insert(changelog, entries):
    lines = changelog.split("\n")
    try:
        heading = next(i for i, line in enumerate(lines) if re.match(r"^## Unreleased\s*$", line))
    except StopIteration:
        raise SystemExit(f"error: {CHANGELOG} has no '## Unreleased' section")
    end = next((i for i in range(heading + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
    last = end
    while last > heading + 1 and not lines[last - 1].strip():
        last -= 1
    block = entries
    if last == heading + 1:
        block = [""] + entries
    lines[last:last] = block
    # One blank line between the section and the next heading.
    after = last + len(block)
    while after < len(lines) and not lines[after].strip():
        del lines[after]
    if after < len(lines):
        lines.insert(after, "")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("number", nargs="?", type=int, help="pull request number (read with gh)")
    parser.add_argument("--event", help="a GitHub pull_request event file")
    parser.add_argument("--check", action="store_true", help="only check the description")
    parser.add_argument("--dry-run", action="store_true", help="print the entries, change nothing")
    args = parser.parse_args()
    if bool(args.number) == bool(args.event):
        parser.error("give a pull request number or --event")
    pr = PullRequest.from_event(args.event) if args.event else PullRequest.from_gh(args.number)

    if args.check:
        if pr.skipped:
            print(f'Pull request #{pr.number} has the "{SKIP_LABEL}" label: nothing goes into the changelog.')
            return 0
        section = changelog_section(pr.body)
        if section is None or (not entries_from(section) and section.strip().strip(".").lower() not in SKIP_WORDS):
            print(
                "The description has no Changelog section with an entry.\n"
                'Add a "## Changelog" heading with one line per user-visible change, for example:\n\n'
                "## Changelog\n\n"
                "- Fixed: VoiceOver read each switch in Settings twice.\n\n"
                'Write "None" under the heading when nothing changes for users (tests, docs, refactoring).\n'
                "See CONTRIBUTING.md.",
                file=sys.stderr,
            )
            return 1
        entries = entries_for(pr)
        print("Changelog entries when merged:" if entries else "Nothing goes into the changelog.")
        for entry in entries or []:
            print(entry)
        return 0

    entries = entries_for(pr)
    if not entries:
        print(f"Pull request #{pr.number}: nothing for the changelog.")
        return 0
    with open(CHANGELOG, encoding="utf-8") as handle:
        changelog = handle.read()
    if f"/pull/{pr.number})" in changelog:
        print(f"Pull request #{pr.number} is already in the changelog.")
        return 0
    if args.dry_run:
        print("\n".join(entries))
        return 0
    with open(CHANGELOG, "w", encoding="utf-8") as handle:
        handle.write(insert(changelog, entries))
    print("\n".join(entries))
    return 0


if __name__ == "__main__":
    sys.exit(main())
