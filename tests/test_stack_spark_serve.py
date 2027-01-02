import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("spark_serve_llm", ROOT / "stacks/dgx-spark/serve/llm.py")
serve = importlib.util.module_from_spec(spec)
spec.loader.exec_module(serve)


class MergedModelTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.merges = 0

    def snapshot(self, name: str, commit: str, files: dict[str, str]) -> Path:
        path = self.root / name / "snapshots" / commit
        path.mkdir(parents=True)
        for file, content in files.items():
            (path / file).parent.mkdir(exist_ok=True)
            (path / file).write_text(content)
        return path

    def model(self, commit: str) -> Path:
        index = json.dumps({"weight_map": {"lm_head.weight": "b.safetensors", "other": "a.safetensors"}})
        return self.snapshot("model", commit, {
            "model.safetensors.index.json": index, "a.safetensors": "a", "b.safetensors": "b", "config.json": "{}"})

    def merge(self, base: Path, shard: str, adapter: Path, destination: Path) -> None:
        self.merges += 1
        destination.write_text("merged " + (base / shard).read_text())

    def prepare(self, base: Path, adapter: Path) -> Path:
        return serve.prepare(base, adapter, self.root / "cache/merged", self.merge)

    def test_replaces_only_the_shard_with_the_output_layer(self) -> None:
        base = self.model("a" * 40)
        adapter = self.snapshot("adapter", "c" * 40, {"peft/adapter_config.json": "{}"}) / "peft"
        merged = self.prepare(base, adapter)
        self.assertEqual((merged / "b.safetensors").read_text(), "merged b")
        self.assertEqual((base / "b.safetensors").read_text(), "b")
        self.assertTrue((merged / "a.safetensors").is_symlink())
        self.assertEqual((merged / "a.safetensors").read_text(), "a")
        self.assertEqual(self.prepare(base, adapter), merged)
        self.assertEqual(self.merges, 1, "an unchanged pair is reused")

    def test_new_revision_replaces_the_previous_merge(self) -> None:
        adapter = self.snapshot("adapter", "c" * 40, {"peft/adapter_config.json": "{}"}) / "peft"
        first = self.prepare(self.model("a" * 40), adapter)
        second = self.prepare(self.model("b" * 40), adapter)
        self.assertFalse(first.exists())
        self.assertEqual(list(second.parent.iterdir()), [second])

    def test_interrupted_merge_is_not_served(self) -> None:
        base = self.model("a" * 40)
        adapter = self.snapshot("adapter", "c" * 40, {"peft/adapter_config.json": "{}"}) / "peft"

        def fail(*_: object) -> None:
            raise RuntimeError("interrupted")
        with self.assertRaises(RuntimeError):
            serve.prepare(base, adapter, self.root / "cache/merged", fail)
        self.assertEqual((self.prepare(base, adapter) / "b.safetensors").read_text(), "merged b")


if __name__ == "__main__":
    unittest.main()
