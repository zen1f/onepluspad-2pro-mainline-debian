#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Fetch distro-independent and compatible erhai packages from the official APT release."""
import hashlib
import pathlib
import sys
import urllib.request

BASE_URL = "https://github.com/yzddmr6/onepluspad-2pro-mainline/releases/download/apt/"
REUSABLE = {
    "erhai-kernel",
    "erhai-kernel-image-7.4.0-rc2-erhai-dev-ge87020348141-af979cf31",
    "erhai-firmware",
    "erhai-npu-firmware",
    "qcom-npu-runtime",
    "qcom-npu-demo-model",
    "erhai-video-defaults",
    "erhai-debug",
    "erhai-audio",
}


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_packages(text: str) -> dict[str, dict[str, str]]:
    pkgs: dict[str, dict[str, str]] = {}
    cur: dict[str, str] = {}
    for line in text.splitlines():
        if not line.strip():
            if "Package" in cur:
                pkgs[cur["Package"]] = cur
            cur = {}
            continue
        if ": " in line and not line.startswith(" "):
            k, v = line.split(": ", 1)
            cur[k] = v
    if "Package" in cur:
        pkgs[cur["Package"]] = cur
    return pkgs


def main() -> None:
    out_dir = pathlib.Path(sys.argv[1]).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(BASE_URL + "Packages") as resp:
        index = parse_packages(resp.read().decode("utf-8"))

    for name in sorted(REUSABLE):
        if name not in index:
            raise SystemExit(f"Missing package in official APT index: {name}")
        entry = index[name]
        filename = entry["Filename"].removeprefix("./")
        expected = entry["SHA256"]
        dest = out_dir / filename
        if dest.exists() and sha256_file(dest) == expected:
            print(f"[cached] {filename}")
            continue
        url = BASE_URL + filename
        print(f"[fetch]  {filename} ({int(entry['Size']) // 1024} KiB)")
        tmp = dest.with_suffix(".part")
        urllib.request.urlretrieve(url, tmp)
        got = sha256_file(tmp)
        if got != expected:
            tmp.unlink(missing_ok=True)
            raise SystemExit(f"SHA256 mismatch for {filename}: got {got}, expected {expected}")
        tmp.rename(dest)
    print("All reusable official packages verified.")


if __name__ == "__main__":
    main()
