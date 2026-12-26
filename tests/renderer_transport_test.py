"""Guard the IPC boundary. DOM tests alone cannot detect excess delivery."""
from pathlib import Path
import re
import unittest


def parameters(method):
    path = Path(__file__).resolve().parents[1] / "arc/common/renderer.mojom"
    schema = re.sub(r"//[^\n]*", "", path.read_text())
    (arguments,) = re.findall(rf"\b{method}\s*\(([^)]*)\)", schema)
    return [arg.split()[0] for arg in arguments.split(",")]


class RendererTransport(unittest.TestCase):
    def test_input_has_no_value_channel(self):
        self.assertEqual(parameters("ReportUserInput"), ["int32", "bool"])

    def test_effects_are_one_host_or_reset(self):
        self.assertEqual(parameters("ConfigureEffects"), ["HostEffectsConfiguration?"])


if __name__ == "__main__":
    unittest.main()
