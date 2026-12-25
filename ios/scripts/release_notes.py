#!/usr/bin/env python3
"""Write the release page's notes, and put them in SideStore's source.json.

What is new is every CHANGELOG.md section that the last release did not have. Without one, the titles of the commits
since then are listed instead, so a release never goes out without notes.
"""
import argparse
import json
import re
import subprocess


def git(*args):
    r = subprocess.run(["git", *args], capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None


def sections(text):
    """[(heading, body)] in order, for each "## " heading."""
    text = re.sub(r"<!--.*?-->", "", text or "", flags=re.S)
    parts = re.split(r"^## +(.+)$", text, flags=re.M)
    return [(h.strip(), b.strip()) for h, b in zip(parts[1::2], parts[2::2])]


def commit_titles(previous, sha):
    out = git("log", "--no-merges", "--format=%s", f"{previous}..{sha}" if previous else "-1", *([] if previous else [sha]))
    return [t for t in (out or "").splitlines() if t and "[skip ci]" not in t]


def plain(markdown):
    """SideStore shows the text as it is, without Markdown."""
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", markdown)
    text = re.sub(r"^#+ *", "", text, flags=re.M)
    return re.sub(r"^- ", "• ", text.replace("**", "").replace("`", ""), flags=re.M).strip()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--version", required=True)
    p.add_argument("--sha", required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--previous", default="", help="commit of the last release")
    p.add_argument("--source", required=True, help="source.json to update")
    p.add_argument("--out", required=True, help="release notes to write")
    a = p.parse_args()

    previous = a.previous if a.previous and git("cat-file", "-t", a.previous) else ""
    with open("CHANGELOG.md", encoding="utf-8") as f:
        every = sections(f.read())
    if previous:
        had = {h for h, _ in sections(git("show", f"{previous}:CHANGELOG.md"))}
        # The first release with a changelog: only its top section is new.
        new = [s for s in every if s[0] not in had] if had else every[:1]
    else:
        new = every[:1]

    if new:
        whats_new = "\n\n".join(f"### {h}\n\n{b}" for h, b in new)
    else:
        print("::warning::CHANGELOG.md has no new section; using commit titles for the release notes")
        titles = commit_titles(previous, a.sha) or ["Rebuilt without changes to the app"]
        whats_new = "\n".join(f"- {t}" for t in titles)
    earlier = [s for s in every if s not in new][:3]

    notes = f"## What's new in {a.version}\n\n{whats_new}\n"
    if earlier:
        notes += "\n<details>\n<summary>Earlier improvements</summary>\n\n"
        notes += "\n\n".join(f"### {h}\n\n{b}" for h, b in earlier) + "\n\n</details>\n"
    notes += "\n## Install\n\n"
    notes += f"Download **MacRunner.ipa** below, or update in SideStore. The [README](https://github.com/{a.repo}#readme) has the setup steps.\n\n"
    notes += "This is an early experimental build. Expect bugs, and keep backups of important files.\n\n"
    if previous and git("rev-parse", previous) != git("rev-parse", a.sha):
        notes += f"[All code changes](https://github.com/{a.repo}/compare/{previous[:12]}...{a.sha[:12]}) · "
    notes += f"Built from commit {a.sha}\n"
    with open(a.out, "w", encoding="utf-8") as f:
        f.write(notes)

    with open(a.source, encoding="utf-8") as f:
        source = json.load(f)
    source["apps"][0]["versions"][0]["localizedDescription"] = plain(whats_new)
    with open(a.source, "w", encoding="utf-8") as f:
        json.dump(source, f, indent=2, ensure_ascii=False)
        f.write("\n")


if __name__ == "__main__":
    main()
