from pathlib import Path
import tempfile
import unittest

from utils.book_names import output_path, rename_capture, safe_title


class BookNameTests(unittest.TestCase):
    def test_title_is_safe_and_keeps_korean(self):
        self.assertEqual(safe_title('  구름을 재는 사람들 / 개정판: "새판"? '), "구름을 재는 사람들 개정판 새판")
        self.assertEqual(safe_title("../.."), "제목 없는 책")
        self.assertEqual(safe_title("CON"), "_CON")
        self.assertLessEqual(len(safe_title("책" * 200).encode("utf-8")), 180)

    def test_duplicate_titles_do_not_overwrite_existing_files_or_capture_folders(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            first = root / "capture-a"
            second = root / "capture-b"
            first.mkdir()
            second.mkdir()
            first = rename_capture(first, "같은 책")
            second = rename_capture(second, "같은 책")
            self.assertEqual(first.name, "같은 책")
            self.assertEqual(second.name, "같은 책 (2)")
            output = root / "output"
            output.mkdir()
            unrelated = output / "같은 책.epub"
            unrelated.write_bytes(b"existing user file")
            first_path, _, _ = output_path(first, output, "같은 책")
            second_path, _, _ = output_path(second, output, "같은 책")
            self.assertEqual(first_path.name, "같은 책 (2).epub")
            self.assertEqual(second_path.name, "같은 책 (3).epub")
            self.assertEqual(output_path(first, output, "같은 책")[0], first_path)
            self.assertEqual(unrelated.read_bytes(), b"existing user file")


if __name__ == "__main__":
    unittest.main()
