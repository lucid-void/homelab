import hashlib
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from ci_tools import expected_sha256, file_matches  # noqa: E402

SUMS = (
    "1111111111111111111111111111111111111111111111111111111111111111  other.tar.gz\n"
    "2222222222222222222222222222222222222222222222222222222222222222 *tool_linux_amd64.tar.gz\n"
    "3333333333333333333333333333333333333333333333333333333333333333  ./osv-scanner_linux_amd64\n"
    f"SHA512 (yq_linux_amd64) = {'5' * 128}\n"
    f"SHA256 (yq_linux_amd64) = {'4' * 64}\n"
)


class ExpectedSha256Test(unittest.TestCase):
    def test_finds_the_named_file(self):
        self.assertEqual(expected_sha256(SUMS, "other.tar.gz"), "1" * 64)

    def test_accepts_binary_mode_star_prefix(self):
        self.assertEqual(expected_sha256(SUMS, "tool_linux_amd64.tar.gz"), "2" * 64)

    def test_accepts_dot_slash_prefix(self):
        self.assertEqual(expected_sha256(SUMS, "osv-scanner_linux_amd64"), "3" * 64)

    def test_reads_the_sha256_line_of_a_bsd_style_file(self):
        self.assertEqual(expected_sha256(SUMS, "yq_linux_amd64"), "4" * 64)

    def test_missing_name_raises(self):
        with self.assertRaises(KeyError):
            expected_sha256(SUMS, "absent.tar.gz")

    def test_does_not_match_a_name_that_only_ends_the_same(self):
        with self.assertRaises(KeyError):
            expected_sha256(SUMS, "linux_amd64.tar.gz")


class FileMatchesTest(unittest.TestCase):
    def test_true_only_for_the_right_content(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "f"
            p.write_bytes(b"payload")
            good = hashlib.sha256(b"payload").hexdigest()
            self.assertTrue(file_matches(p, good))
            self.assertFalse(file_matches(p, "0" * 64))

    def test_missing_file_does_not_match(self):
        self.assertFalse(file_matches(Path("/nonexistent/ci-tools-test"), "0" * 64))


if __name__ == "__main__":
    unittest.main()
