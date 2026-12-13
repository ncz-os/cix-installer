#!/usr/bin/env python3
"""Render a docs/releases/*.md notes file into release-page text: relative links become
absolute GitLab blob/raw links on main (the form tools/sync-release-pages.sh expects).
Usage: render-release-page.py docs/releases/26.10-cygnus-preview5.md > NOTES.md"""
import os, re, sys
src = sys.argv[1]
base = "https://gitlab.com/ncz-os/cix-installer/-"
text = open(src, encoding="utf-8").read()
root = os.getcwd()
def target(rel):
    path, _, frag = rel.partition("#")
    full = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(src)), path))
    r = os.path.relpath(full, root)
    if r.startswith(".."): sys.exit("link leaves the repository: " + rel)
    kind = "raw" if re.search(r"\.(png|jpg|jpeg|gif|svg)$", r) else "blob"
    return "%s/%s/main/%s%s" % (base, kind, r, "#" + frag if frag else "")
text = re.sub(r'<p align="center">\s*<img src="([^"]+)" alt="([^"]*)"[^>]*>\s*</p>',
              lambda m: "![%s](%s)" % (m.group(2), target(m.group(1))), text)
text = re.sub(r'\]\((?!https?://|#|mailto:)([^)\s]+)\)', lambda m: "](%s)" % target(m.group(1)), text)
sys.stdout.write(text)
