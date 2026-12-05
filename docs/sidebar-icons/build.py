"""Insert the searchable catalog and the Mac's symbol previews into the mdBook chapter."""

import hashlib
import html
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
MARKER = "<!-- dimhop-sidebar-symbol-data -->"


def previews(names):
    version = platform.mac_ver()[0]
    if not version or not shutil.which("swift"):
        return "", []

    renderer = HERE / "render.swift"
    encoded_names = json.dumps(names).encode()
    digest = hashlib.sha256(renderer.read_bytes() + encoded_names).hexdigest()[:16]
    cache = HERE.parents[1] / ".build" / "docs-sidebar-icons"
    cache.mkdir(parents=True, exist_ok=True)
    path = cache / f"{version}-{digest}.json"
    if not path.exists():
        # Rename a complete file so concurrent mdBook builds can share the cache.
        with tempfile.TemporaryDirectory(dir=cache) as staging:
            temp_path = Path(staging) / "sheet.json"
            with temp_path.open("wb") as output:
                subprocess.run(["swift", str(renderer)], input=encoded_names,
                               stdout=output, check=True)
            temp_path.replace(path)
    sheet = json.loads(path.read_bytes())
    return sheet["png"], sheet["unavailable"]


def catalog_markup():
    catalog = json.loads((HERE / "catalog.json").read_bytes())
    png, unavailable = previews([row[0] for row in catalog["symbols"]])
    catalog["unavailable"] = unavailable
    data = json.dumps(catalog, ensure_ascii=False, separators=(",", ":"))
    # Attributes keep the symbol names and image bytes out of mdBook's search index.
    escaped = html.escape(data, quote=False).replace("'", "&#39;")
    return f"<div id='sidebar-symbol-data' hidden data-catalog='{escaped}' data-png='{png}'></div>"


def add_gallery(items):
    for item in items:
        chapter = item.get("Chapter")
        if chapter:
            if chapter["path"] == "sidebar-icons.md":
                if MARKER not in chapter["content"]:
                    raise ValueError("Missing sidebar icon catalog marker")
                chapter["content"] = chapter["content"].replace(MARKER, catalog_markup())
                return True
            if add_gallery(chapter["sub_items"]):
                return True
    return False


if __name__ == "__main__":
    if sys.argv[1:2] == ["supports"]:
        sys.exit(0 if sys.argv[2] == "html" else 1)
    _, book = json.load(sys.stdin)
    if not add_gallery(book["items"] if "items" in book else book["sections"]):
        sys.exit("Missing sidebar icon chapter")
    json.dump(book, sys.stdout, ensure_ascii=False)
