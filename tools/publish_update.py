#!/usr/bin/env python3
"""Safely add a verified SingeeIche release to the legacy-compatible update.json."""
import argparse
import hashlib
import json
import pathlib
import re
import sys

REPO = "alex-rek/SingeeIche"
APP_ID = "app.singeiche.mobile"
ABIS = ("arm64-v8a", "armeabi-v7a", "x86", "universal")


def notes_for(body, heading):
    match = re.search(rf"^###+\s*{re.escape(heading)}\s*$\n(.*?)(?=^###+\s|\Z)", body,
                      flags=re.I | re.M | re.S)
    if not match:
        return []
    return [re.sub(r"^[-*]\s*", "", line).strip() for line in match.group(1).splitlines()
            if line.strip() and not line.strip().startswith("<!--")][:12]


def update_manifest(tag, dist, notes_path, badging_path, manifest_path):
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
        raise ValueError("release tag must use vMAJOR.MINOR.PATCH")
    version = tag[1:]
    dist = pathlib.Path(dist)
    manifest_path = pathlib.Path(manifest_path)
    data = json.loads(manifest_path.read_text(encoding="utf-8"))
    badging = pathlib.Path(badging_path).read_text(encoding="utf-8")
    match = re.search(r"package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'", badging)
    if not match or match.group(1) != APP_ID or match.group(3) != version:
        raise ValueError("universal APK metadata does not match SingeeIche tag and application ID")
    code = int(match.group(2))
    old_codes = [int(entry["versionCode"]) for key, entry in data.items()
                 if key != "package" and isinstance(entry, dict) and "versionCode" in entry]
    old_code = max(old_codes, default=0)
    if code < old_code:
        raise ValueError(f"refusing downgrade: APK versionCode {code} < update.json {old_code}")

    checksums = {}
    for abi in ABIS:
        name = f"SingeeIche_{version}_{abi}.apk"
        path = dist / name
        if not path.is_file() or path.stat().st_size == 0:
            raise ValueError(f"required APK is missing or empty: {name}")
        hasher = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                hasher.update(chunk)
        digest = hasher.hexdigest()
        checksums[name] = digest
        sidecar = dist / f"{name}.badging"
        if sidecar.exists():
            other = re.search(r"package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'",
                              sidecar.read_text(encoding="utf-8"))
            if not other or other.group(1) != APP_ID or int(other.group(2)) != code or other.group(3) != version:
                raise ValueError(f"APK metadata differs from universal APK: {name}")
    sums_file = dist / "SHA256SUMS"
    if not sums_file.is_file():
        raise ValueError("SHA256SUMS is missing")
    listed = {}
    for line in sums_file.read_text(encoding="utf-8").splitlines():
        m = re.fullmatch(r"([0-9a-fA-F]{64})\s+\*?(.+)", line.strip())
        if m:
            listed[m.group(2)] = m.group(1).lower()
    if any(listed.get(name) != digest for name, digest in checksums.items()):
        raise ValueError("SHA256SUMS does not match all required APKs")

    body = pathlib.Path(notes_path).read_text(encoding="utf-8")
    url = f"https://github.com/{REPO}/releases/download/{tag}/SingeeIche_{version}_universal.apk"
    if code == old_code:
        existing = data.get(version, {})
        if existing.get("versionCode") == code and data.get("package", {}).get("downloadUrl") == url:
            return False
        raise ValueError("versionCode is already used by another manifest entry")
    data.setdefault("package", {})["downloadUrl"] = url
    entry = {"versionCode": code, "changelog": notes_for(body, "What's new")}
    russian = notes_for(body, "Что нового (RU)") or notes_for(body, "Что нового")
    if not entry["changelog"] or not russian:
        raise ValueError("release notes must include What's new and Что нового (RU) sections")
    entry["changelog_ru"] = russian
    data[version] = entry
    manifest_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--dist", required=True)
    parser.add_argument("--notes", required=True)
    parser.add_argument("--badging", required=True)
    parser.add_argument("--manifest", default="update.json")
    args = parser.parse_args()
    try:
        changed = update_manifest(args.tag, args.dist, args.notes, args.badging, args.manifest)
    except (ValueError, OSError, json.JSONDecodeError) as exc:
        sys.exit(f"update manifest validation failed: {exc}")
    print("update.json updated" if changed else "update.json already contains this release")


if __name__ == "__main__":
    main()
