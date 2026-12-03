import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import gitea_comment  # noqa: E402
from gitea_comment import ensure_marker, find_marker_comments  # noqa: E402


class FindMarkerCommentsTest(unittest.TestCase):
    def test_returns_ids_of_every_comment_carrying_the_marker(self):
        comments = [
            {"id": 1, "body": "x <!-- m -->"},
            {"id": 2, "body": "y"},
            {"id": 3, "body": "<!-- m -->"},
        ]
        self.assertEqual(find_marker_comments(comments, "<!-- m -->"), [1, 3])

    def test_no_comments_gives_no_ids(self):
        self.assertEqual(find_marker_comments([], "<!-- m -->"), [])

    def test_comment_with_null_body_is_skipped(self):
        self.assertEqual(find_marker_comments([{"id": 4, "body": None}], "<!-- m -->"), [])


class EnsureMarkerTest(unittest.TestCase):
    def test_body_without_marker_gets_it_as_first_line(self):
        self.assertEqual(ensure_marker("## Report", "<!-- m -->"), "<!-- m -->\n## Report")

    def test_body_with_marker_is_unchanged(self):
        self.assertEqual(ensure_marker("x <!-- m --> y", "<!-- m -->"), "x <!-- m --> y")


class ListCommentsTest(unittest.TestCase):
    def test_returns_once_when_the_api_ignores_paging(self):
        # Gitea's issue-comments endpoint has no paging: every call returns
        # the full list. Listing must still terminate, with each comment once.
        calls = []
        full = [{"id": 1, "body": "a"}, {"id": 2, "body": "b"}]

        def fake_request(method, url, token, payload=None):
            calls.append(url)
            if len(calls) > 5:
                raise AssertionError("still requesting: " + url)
            return list(full)

        original = gitea_comment._request
        gitea_comment._request = fake_request
        try:
            got = gitea_comment._list_comments("http://g/api/v1", "o/r", "7", "t")
        finally:
            gitea_comment._request = original
        self.assertEqual(got, full)
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
