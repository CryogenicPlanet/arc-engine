"""Exercise both the normal getter comparison and the optional setter comparison."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class InputEventDiff(unittest.TestCase):
    def compare(self, golden, ours, *, cls="ArcWebContents", boundary=True):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name, payload in (("golden", golden), ("ours", ours)):
                rows = []
                for sel, caller in (("setInputEvent:", "engine"), ("inputEvent", "app")):
                    event = {"dir": "->engine", "kind": "-", "cls": cls, "sel": sel, "from": caller,
                             "self": "<ArcWebContents#1>", "thread": "main", "depth": 1}
                    rows.append(dict(event, ev="call", args=[payload] if caller == "engine" else []))
                    rows.append(dict(event, ev="ret", ret=payload if caller == "app" else None))
                (root / name).write_text("".join(json.dumps(row) + "\n" for row in rows))
            command = [sys.executable, Path(__file__).with_name("diff.py"), root / "golden",
                       root / "ours", "--json", root / "report"]
            if boundary:
                command.append("--compare-boundary-arguments")
            subprocess.run(command, stdout=subprocess.DEVNULL, check=True)
            report = json.loads((root / "report").read_text())
            return len(report["return_mismatch"]), len(report["arg_mismatch"])

    typed = '{"input":{"id":9,"value":"synthetic"}}'
    empty = '{"input":{"id":9,"value":""}}'

    def test_golden_edit_getter(self):
        self.assertEqual(self.compare(self.typed, self.empty, boundary=False), (0, 0))

    def test_golden_edit_setter(self):
        self.assertEqual(self.compare(self.typed, self.empty), (0, 0))

    def test_other_differences_remain_visible(self):
        for actual in (self.typed, self.empty.replace("9", "8"), '{"input":{"id":9}}',
                       '{"input":{"id":9,"value":null}}', self.empty.replace('""', '"unexpected"'),
                       self.empty.replace('""', '"","more":0')):
            with self.subTest(actual=actual):
                self.assertEqual(self.compare(self.typed, actual), (1, 1))
        self.assertEqual(self.compare(self.typed.replace("input", "click"),
                                      self.empty.replace("input", "click")), (1, 1))
        self.assertEqual(self.compare(self.typed, self.empty, cls="Other"), (1, 0))


if __name__ == "__main__":
    unittest.main()
