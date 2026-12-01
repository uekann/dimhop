"""Install the pinned rclone release and its notices into a staged macOS app."""

import hashlib
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile


RELEASE = "v1.76.0"
GO_RELEASE = "go1.27.3"
DOWNLOADS = f"https://downloads.rclone.org/{RELEASE}"
CACHE = Path(__file__).resolve().parents[1] / ".build" / "rclone"

# From the release's signed SHA256SUMS (https://rclone.org/release_signing/).
MACOS_BUILDS = {
    "arm64": ("arm64", "e72dc90b70f4947a7b72b61bde4a4fbba5777b2874fb448951ffdde67ebd0ab7"),
    "x86_64": ("amd64", "4f5835733d52b818340f97b1fc0348a70461534d123363a183ca2b660219595a"),
}
VENDOR_SHA256 = "7706e9d6b11971a096406a1e876db3946c73f11a64327a7457545443b13f4cc0"


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fetch(name, expected, url):
    destination = CACHE / name
    if destination.is_file() and sha256(destination) == expected:
        return destination
    print(f"Fetching {name}", file=sys.stderr, flush=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as directory:
        download = Path(directory) / name
        subprocess.run(["/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
                        "--proto", "=https", "--proto-redir", "=https", "--retry", "3",
                        "--connect-timeout", "15", "--max-time", "300", "--output", download, url], check=True)
        if sha256(download) != expected:
            raise SystemExit(f"SHA-256 mismatch for {name}")
        download.replace(destination)
    return destination


def architectures(binary):
    return subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).split()


def install_binary(app, work):
    macos = app / "Contents" / "MacOS"
    archs = architectures(macos / "dimhop")
    slices = []
    for arch in archs:
        if arch not in MACOS_BUILDS:
            raise SystemExit(f"No pinned rclone for {arch}")
        upstream_arch, checksum = MACOS_BUILDS[arch]
        stem = f"rclone-{RELEASE}-osx-{upstream_arch}"
        archive = fetch(stem + ".zip", checksum, f"{DOWNLOADS}/{stem}.zip")
        binary = work / arch
        with zipfile.ZipFile(archive) as files, files.open(f"{stem}/rclone") as source, binary.open("wb") as target:
            shutil.copyfileobj(source, target)
        slices.append(binary)
    target = macos / "rclone"
    if len(slices) == 1:
        slices[0].replace(target)
    else:
        subprocess.run(["/usr/bin/lipo", "-create", *slices, "-output", target], check=True)
    if set(architectures(target)) != set(archs):
        raise SystemExit("rclone architectures do not match dimhop")
    target.chmod(0o755)


def install_notices(app):
    name = f"rclone-{RELEASE}-vendor.tar.gz"
    vendor = fetch(name, VENDOR_SHA256, f"{DOWNLOADS}/{name}")
    upstream = [
        (f"rclone-{RELEASE}-COPYING", f"https://raw.githubusercontent.com/rclone/rclone/{RELEASE}/COPYING",
         "8cd2e9e750b90a04b7d82dbbca3930c696ae0309d7c10464f90a44f45754cd04"),
        (f"{GO_RELEASE}-LICENSE", f"https://raw.githubusercontent.com/golang/go/{GO_RELEASE}/LICENSE",
         "911f8f5782931320f5b8d1160a76365b83aea6447ee6c04fa6d5591467db9dad"),
        (f"{GO_RELEASE}-PATENTS", f"https://raw.githubusercontent.com/golang/go/{GO_RELEASE}/PATENTS",
         "96f408bfae65bf137fc2525d3ecb030271c50c1e90799f87abf8846d8dd505cc"),
    ]
    directory = app / "Contents" / "Resources" / "Licenses"
    directory.mkdir(exist_ok=True)
    with (directory / "rclone.txt").open("w", encoding="utf-8") as notices:
        notices.write(f"rclone {RELEASE}\nSource: {DOWNLOADS}/rclone-{RELEASE}.tar.gz\n"
                      f"Dependencies: {DOWNLOADS}/{name}\nGo: https://go.dev/dl/#{GO_RELEASE}\n")
        for filename, url, checksum in upstream:
            source = fetch(filename, checksum, url)
            notices.write(f"\n---- {filename} ----\n")
            notices.write(source.read_text(encoding="utf-8"))
        with tarfile.open(vendor, "r|gz") as files:
            for member in files:
                basename = PurePosixPath(member.name).name.lower()
                notice = basename.startswith(("license", "licence", "notice", "copying", "copyright", "patents", "authors"))
                if not member.isfile() or not (notice or basename == "go_license" or basename.endswith(".license")
                                               or member.name == "vendor/modules.txt"):
                    continue
                with files.extractfile(member) as source:
                    data = source.read()
                try:
                    body = data.decode("utf-8")
                except UnicodeDecodeError:
                    body = data.decode("cp1252")  # go-nfs-client's BSD notice
                notices.write(f"\n---- {member.name} ----\n{body}")


if __name__ == "__main__":
    app = Path(sys.argv[1]).resolve()
    CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=app.parent) as directory:
        install_binary(app, Path(directory))
    install_notices(app)
