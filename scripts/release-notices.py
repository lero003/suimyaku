"""Collect license files for the packages used by the release worker."""
import argparse
import os
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--go", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    worker = Path(__file__).resolve().parents[1] / "worker"
    go = str(Path(args.go).resolve()) if "/" in args.go else args.go

    def run_go(*arguments):
        return subprocess.check_output(
            [go, *arguments], cwd=worker,
            env={**os.environ, "CGO_ENABLED": "0"}, text=True,
        ).strip()

    goroot = Path(run_go("env", "GOROOT"))
    version = run_go("env", "GOVERSION")
    template = (
        '{{if .Standard}}std\t{{.Dir}}'
        '{{else if not .Module.Main}}{{with .Module}}'
        '{{if .Replace}}REPLACED{{end}}{{.Path}}\t{{.Version}}\t{{.Dir}}{{end}}\t{{.Dir}}{{end}}'
    )
    packages = run_go("list", "-mod=readonly", "-tags", "nowebtorrent",
                      "-deps", "-f", template, "./cmd/suimyaku-worker")
    components = {}
    for package in filter(None, packages.splitlines()):
        fields = package.split("\t")
        if fields[0] == "std":
            name, root, directory = "Go " + version, goroot, Path(fields[1])
            source = f"https://go.dev/dl/{version}.src.tar.gz"
        else:
            module, mod_version, mod_root, pkg_dir = fields
            if module.startswith("REPLACED"):
                raise ValueError(f"Review the source URL for the replaced module {module[8:]}")
            name, root, directory = f"{module} {mod_version}", Path(mod_root), Path(pkg_dir)
            # Uppercase letters in Go module proxy paths are escaped with '!'.
            escaped = re.sub(r"[A-Z]", lambda m: "!" + m[0].lower(), module)
            source = f"https://proxy.golang.org/{escaped}/@v/{mod_version}.zip"

        files = components.setdefault((name, source, root), set())
        # A compiled subpackage can carry notices in addition to its module's.
        for relative in (directory.relative_to(root), *directory.relative_to(root).parents):
            for path in (root / relative).iterdir():
                if path.is_file() and path.name.upper().startswith(
                    ("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "NOTICE", "PATENTS", "UNLICENSE")
                ):
                    files.add(path)

    with args.output.open("w", encoding="utf-8") as output:
        output.write("Suimyaku — third-party software in the Go transfer worker\n")
        output.write("Suimyaku modifies anacrolix/torrent at build time. The modified engine is "
                     "available under the Mozilla Public License 2.0 (MPL-2.0).\n"
                     "Modified source: Suimyaku.app/Contents/Resources/TorrentSource.zip\n"
                     "In Finder, choose Show Package Contents on Suimyaku.app. "
                     "Source URLs below refer to the upstream packages.\n")
        for (name, source, root), files in sorted(components.items()):
            if not files:
                raise ValueError(f"No license file found for {name}")
            output.write(f"\n{'=' * 72}\n{name}\nSource: {source}\n")
            for path in sorted(files):
                output.write(f"\n--- {path.relative_to(root)} ---\n{path.read_text(encoding='utf-8')}\n")


if __name__ == "__main__":
    main()
