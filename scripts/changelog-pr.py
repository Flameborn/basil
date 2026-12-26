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
    scripts/changelog-pr.py --push OLD NEW  add the pull requests that a push from commit OLD to
                                            commit NEW merged (the workflow; needs both commits)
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
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHANGELOG = os.path.join(ROOT, "docs", "changelog.md")
SKIP_LABEL = "no changelog"
SKIP_WORDS = {"none", "n/a", "na", "skip", "nothing", "no changelog"}
BRANCH = "master"
# GitHub may need a moment after a push until it calls a pull request merged.
TRIES = 6
WAIT = 10


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True, cwd=ROOT).stdout


def api(path):
    """An answer of GitHub about this repository."""
    return json.loads(run("gh", "api", f"repos/{{owner}}/{{repo}}/{path}".rstrip("/")))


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
    def from_api(cls, pr, repo):
        """From GitHub's own form of a pull request and its repository, as in events."""
        user = pr.get("user") or {}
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
    def from_event(cls, path):
        with open(path, encoding="utf-8") as handle:
            event = json.load(handle)
        return cls.from_api(event["pull_request"], event["repository"])

    @classmethod
    def from_gh(cls, number):
        return cls.from_api(api(f"pulls/{number}"), api(""))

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
    else:
        lines.append("")  # The file ends with a line break.
    return "\n".join(lines)


def add(pr, dry_run):
    entries = entries_for(pr)
    if not entries:
        print(f"Pull request #{pr.number}: nothing for the changelog.")
        return
    with open(CHANGELOG, encoding="utf-8") as handle:
        changelog = handle.read()
    if f"/pull/{pr.number})" in changelog:
        print(f"Pull request #{pr.number} is already in the changelog.")
        return
    if not dry_run:
        with open(CHANGELOG, "w", encoding="utf-8") as handle:
            handle.write(insert(changelog, entries))
    print("\n".join(entries))


def merged_by_push(old, new):
    """The pull requests that the commits after `old`, up to `new`, merged into the branch.

    A commit only hints at a pull request, by its message or by GitHub's list; what counts is
    that GitHub calls the pull request merged, and by one of these commits. That holds for
    every way to merge, also locally.
    """
    commits = run("git", "rev-list", f"{old}..{new}").split()
    named = set()
    for subject in run("git", "log", "--format=%s", f"{old}..{new}").splitlines():
        match = re.match(r"Merge pull request #(\d+) from ", subject) or re.search(r" \(#(\d+)\)$", subject)
        if match:
            named.add(int(match.group(1)))
    for attempt in range(TRIES):
        numbers = set(named)
        for commit in commits:
            numbers.update(pr["number"] for pr in api(f"commits/{commit}/pulls"))
        merged, waiting = [], []
        for number in sorted(numbers):
            try:
                pr = api(f"pulls/{number}")
            except subprocess.CalledProcessError as error:
                if "HTTP 404" in error.stderr:  # The number of an issue.
                    continue
                raise
            if pr["base"]["ref"] != BRANCH:
                continue
            if pr["merged"]:
                if pr["merge_commit_sha"] in commits or pr["head"]["sha"] in commits:
                    merged.append(pr)
            elif pr["state"] == "open" and (number in named or pr["head"]["sha"] in commits):
                waiting.append(number)
        if not waiting:
            break
        if attempt < TRIES - 1:
            time.sleep(WAIT)
    for number in waiting:
        print(f"Pull request #{number} is still open: not added.")
    merged.sort(key=lambda pr: pr["merged_at"])
    repo = api("") if merged else None
    return [PullRequest.from_api(pr, repo) for pr in merged]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("number", nargs="?", type=int, help="pull request number (read with gh)")
    parser.add_argument("--push", nargs=2, metavar=("OLD", "NEW"), help="the commits before and after a push")
    parser.add_argument("--event", help="a GitHub pull_request event file")
    parser.add_argument("--check", action="store_true", help="only check the description")
    parser.add_argument("--dry-run", action="store_true", help="print the entries, change nothing")
    args = parser.parse_args()
    if [bool(args.number), bool(args.event), bool(args.push)].count(True) != 1:
        parser.error("give a pull request number, --push or --event")
    if args.push:
        if args.check:
            parser.error("--check needs a pull request number or --event")
        prs = merged_by_push(*args.push)
        if not prs:
            print("No pull requests were merged.")
        for pr in prs:
            add(pr, args.dry_run)
        return 0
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

    add(pr, args.dry_run)
    return 0


if __name__ == "__main__":
    sys.exit(main())
