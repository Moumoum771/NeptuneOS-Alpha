#!/usr/bin/env python3
"""NeptuneOS GoFile release uploader."""

import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

GOFILE_UPLOAD_URL = "https://upload.gofile.io/uploadfile"
GOFILE_SERVERS_URL = "https://api.gofile.io/servers"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(8 * 1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def select_upload_url() -> str:
    """Query GoFile servers endpoint if available, falling back to global upload URL."""
    try:
        req = urllib.request.Request(GOFILE_SERVERS_URL, method="GET")
        with urllib.request.urlopen(req, timeout=15) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        if payload.get("status") == "ok":
            servers = payload.get("data", {}).get("servers", [])
            if servers and servers[0].get("name"):
                return f"https://{servers[0]['name']}.gofile.io/uploadfile"
    except Exception as exc:
        print(f"[UPLOAD] Server lookup fallback ({exc}); using {GOFILE_UPLOAD_URL}")
    return GOFILE_UPLOAD_URL


def upload_one_file(
    file_path: Path,
    token: str | None,
    folder_id: str | None,
    max_retries: int = 3,
) -> dict:
    if not file_path.is_file() or file_path.stat().st_size == 0:
        raise RuntimeError(f"Release file missing or empty: {file_path}")

    upload_url = select_upload_url()
    last_error = None

    for attempt in range(1, max_retries + 1):
        print(
            f"[UPLOAD] Uploading {file_path.name} "
            f"({file_path.stat().st_size / (1024 ** 3):.2f} GiB) "
            f"[attempt {attempt}/{max_retries}] -> {upload_url}"
        )
        cmd = [
            "curl",
            "-sS",
            "--fail-with-body",
            "-X",
            "POST",
            upload_url,
            "-F",
            f"file=@{file_path}",
        ]
        if token:
            cmd.extend(["-H", f"Authorization: Bearer {token}"])
        if folder_id:
            cmd.extend(["-F", f"folderId={folder_id}"])

        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            last_error = (
                f"curl exited {proc.returncode}: {proc.stderr.strip()} {proc.stdout.strip()}"
            )
            print(f"[UPLOAD] Attempt {attempt} failed: {last_error}", file=sys.stderr)
            if attempt < max_retries:
                time.sleep(5 * attempt)
                upload_url = GOFILE_UPLOAD_URL
            continue

        try:
            response = json.loads(proc.stdout)
        except json.JSONDecodeError as exc:
            last_error = f"Invalid JSON response from GoFile: {exc} ({proc.stdout[:300]})"
            print(f"[UPLOAD] Attempt {attempt} failed: {last_error}", file=sys.stderr)
            if attempt < max_retries:
                time.sleep(5 * attempt)
            continue

        if response.get("status") != "ok":
            last_error = f"GoFile API error: {response}"
            print(f"[UPLOAD] Attempt {attempt} failed: {last_error}", file=sys.stderr)
            if attempt < max_retries:
                time.sleep(5 * attempt)
            continue

        data = response.get("data", {})
        download_page = data.get("downloadPage")
        if not download_page:
            last_error = f"GoFile response missing downloadPage: {response}"
            print(f"[UPLOAD] Attempt {attempt} failed: {last_error}", file=sys.stderr)
            if attempt < max_retries:
                time.sleep(5 * attempt)
            continue

        print(f"[UPLOAD] Uploaded {file_path.name}: {download_page}")
        return {
            "file": str(file_path),
            "filename": file_path.name,
            "size_bytes": file_path.stat().st_size,
            "sha256": sha256_file(file_path),
            "download_page": download_page,
            "file_id": data.get("id", ""),
            "parent_folder": data.get("parentFolder", ""),
            "md5": data.get("md5", ""),
        }

    raise RuntimeError(f"Failed to upload {file_path.name} after {max_retries} attempts: {last_error}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Upload NeptuneOS release packages to GoFile")
    parser.add_argument("--file", action="append", required=True, help="Package file to upload")
    parser.add_argument("--manifest", required=True, help="Output JSON release manifest path")
    parser.add_argument("--retries", type=int, default=3, help="Max retries per file")
    args = parser.parse_args()

    token = os.environ.get("GOFILE_TOKEN") or None
    folder_id = os.environ.get("GOFILE_FOLDER_ID") or None

    results = []
    # Reuse parent folder across files if GoFile created a guest folder on the first upload
    current_folder = folder_id

    for raw_path in args.file:
        info = upload_one_file(
            Path(raw_path),
            token=token,
            folder_id=current_folder,
            max_retries=args.retries,
        )
        results.append(info)
        if not current_folder and info.get("parent_folder") and token:
            current_folder = info["parent_folder"]

    manifest_path = Path(args.manifest)
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_payload = {
        "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "uploads": results,
    }
    manifest_path.write_text(json.dumps(manifest_payload, indent=2) + "\n", encoding="utf-8")

    text_manifest = manifest_path.with_suffix(".txt")
    lines = ["NeptuneOS GoFile Release Manifest", f"Generated: {manifest_payload['generated_utc']}", ""]
    for item in results:
        lines.append(f"File: {item['filename']}")
        lines.append(f"  Size: {item['size_bytes']} bytes")
        lines.append(f"  SHA-256: {item['sha256']}")
        lines.append(f"  URL: {item['download_page']}")
        lines.append("")
    text_manifest.write_text("\n".join(lines), encoding="utf-8")

    print(f"[UPLOAD] Release manifest written to {manifest_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
