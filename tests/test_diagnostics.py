import io
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

from snail import cli, source
from snail.excepts import TypeCheckError, UserError
from snail.parser import ParseError, Parser

__all__ = ["DiagnosticTests"]


#
# Public API
#


class DiagnosticTests(unittest.TestCase):
    def test_location_link(self) -> None:
        loc = source.Loc(
            source.File(Path("dir/my file.snail"), ""),
            source.Span(source.Cursor(12, 2, 4), source.Cursor(15, 2, 7)),
        )
        self.assertEqual(loc.as_link(), "dir/my file.snail:3:5")
        self.assertEqual(loc.span.beg.line, 2)

    def test_cli_formats_user_error_subclasses(self) -> None:
        loc = source.Loc(
            source.File(Path("input.snail"), ""),
            source.Span(source.Cursor(0, 0, 0), source.Cursor(0, 0, 0)),
        )
        for error_type in (UserError, ParseError, TypeCheckError):
            error = error_type(loc, "type-mismatch", "example diagnostic")
            self.assertIs(error.loc, loc)
            self.assertEqual(error.id, "type-mismatch")
            stderr = io.StringIO()
            with (
                self.subTest(error_type=error_type),
                patch("sys.argv", ["snail", "build", "input.snail", "Main"]),
                patch.object(Path, "read_bytes", return_value=b""),
                patch.object(Parser, "parse", side_effect=error),
                redirect_stderr(stderr),
                self.assertRaises(SystemExit) as raised,
            ):
                cli.main()
            self.assertEqual(raised.exception.code, 1)
            self.assertEqual(
                stderr.getvalue(),
                "input.snail:1:1: error[type-mismatch]: example diagnostic\n",
            )


if __name__ == "__main__":
    unittest.main()
