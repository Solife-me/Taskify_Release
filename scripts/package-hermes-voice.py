"""Build the opt-in voice edition without adding binary wheels to DM-only installs."""
from pathlib import Path
import argparse
from zipfile import ZIP_DEFLATED, ZipFile

plugin = Path(__file__).resolve().parents[1] / "integrations/hermes"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("output", type=Path)
args = parser.parse_args()
manifest = (plugin / "plugin.yaml").read_text()
requirements = (plugin / "requirements-voice.txt").read_text().splitlines()
deps = "".join(f'  - "{spec}; sys_platform != \'android\'"\n' for spec in requirements if spec)
assert manifest.count("\nrequires_env:") == 1
manifest = manifest.replace("\nrequires_env:", "\n" + deps + "requires_env:")
prefix = "nostr-dm-platform/"
with ZipFile(args.output, "x", compression=ZIP_DEFLATED) as archive:
    for path in sorted(plugin.glob("*.py")) + [
        plugin / "README.md", plugin / ".env.example", plugin / "requirements-voice.txt",
    ]:
        archive.write(path, prefix + path.name)
    archive.writestr(prefix + "plugin.yaml", manifest)
