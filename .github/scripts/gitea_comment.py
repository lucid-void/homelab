#!/usr/bin/env python3
"""Upsert a marked PR comment on Gitea, from a Gitea Actions job.

    gitea_comment.py upsert --marker '<!-- manifest-scan-result -->' --body-file f.md

Deletes every comment on the PR whose body contains the marker, then posts the
file's content as a new comment, so a PR pushed twice keeps one comment per
marker. Standard library only: the runner image has no pip packages.

Environment (set by the workflow):
  GITEA_TOKEN         the job token (secrets.GITHUB_TOKEN)
  GITHUB_API_URL      Gitea's API base, <server>/api/v1 (set by Gitea Actions)
  GITHUB_REPOSITORY   owner/repo
  PR_NUMBER           the pull request number
"""
import argparse
import json
import os
import sys
import urllib.request


def find_marker_comments(comments, marker):
    """Ids of the comments whose body contains the marker, in order."""
    return [c["id"] for c in comments if marker in (c.get("body") or "")]


def ensure_marker(body, marker):
    """The body, with the marker as its first line if it does not carry it."""
    return body if marker in body else f"{marker}\n{body}"


def _request(method, url, token, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"token {token}")
    req.add_header("Accept", "application/json")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as resp:
        body = resp.read()
    return json.loads(body) if body else None


def _list_comments(api, repo, pr, token):
    comments, page = [], 1
    while True:
        batch = _request(
            "GET", f"{api}/repos/{repo}/issues/{pr}/comments?page={page}&limit=50", token
        )
        if not batch:
            return comments
        comments.extend(batch)
        page += 1


def upsert(marker, body_file):
    api = os.environ["GITHUB_API_URL"].rstrip("/")
    repo = os.environ["GITHUB_REPOSITORY"]
    pr = os.environ["PR_NUMBER"]
    token = os.environ["GITEA_TOKEN"]
    with open(body_file, encoding="utf-8") as f:
        body = ensure_marker(f.read(), marker)

    for cid in find_marker_comments(_list_comments(api, repo, pr, token), marker):
        _request("DELETE", f"{api}/repos/{repo}/issues/comments/{cid}", token)
    _request("POST", f"{api}/repos/{repo}/issues/{pr}/comments", token, {"body": body})


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    up = sub.add_parser("upsert")
    up.add_argument("--marker", required=True)
    up.add_argument("--body-file", required=True)
    args = parser.parse_args(argv)
    upsert(args.marker, args.body_file)
    return 0


if __name__ == "__main__":
    sys.exit(main())
