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

# GoFile's automatic upload router can answer 500 "Error selecting upload
# server" while the direct storage hosts keep working. The /servers endpoint
# now often returns noServer, so keep explicit store hosts as the primary
# fallback, then the global/regional routers as a last resort.
GOFILE_UPLOAD_STORES = tuple(
    f"https://store{index}.gofile.io/uploadfile" for index in range(1, 5)
)
GOFILE_UPLOAD_REGIONS = (
    "https://upload-na-phx.gofile.io/uploadfile",
    "https://upload-na-nyc.gofile.io/uploadfile",
    "https://upload-eu-par.gofile.io/uploadfile",
    "https://upload-ap-sgp.gofile.io/uploadfile",
    "https://upload-ap-hkg.gofile.io/uploadfile",
    "https://upload-ap-tyo.gofile.io/uploadfile",
    "https://upload-ap-syd.gofile.io/uploadfile",
    "https://upload-sa-sao.gofile.io/uploadfile",
)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(8 * 1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def upload_urls() -> list[str]:
    """Return upload endpoints in the order they should be tried.

    The /servers endpoint is deprecated and may answer ``noServer`` even when
    uploads work, so always fall back to direct store hosts, then the global
    and pinned regional routers.
    """
    urls: list[str] = []

    override = os.environ.get("GOFILE_UPLOAD_URL")
    if override:
        urls.append(override)

    try:
        req = urllib.request.Request(GOFILE_SERVERS_URL, method="GET")
        with urllib.request.urlopen(req, timeout=15) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        if payload.get("status") == "ok":
            data = payload.get("data", {})
            servers = data.get("servers") or data.get("serversAllZone") or []
            for server in servers:
                name = server.get("name") if isinstance(server, dict) else None
                if name:
                    url = f"https://{name}.gofile.io/uploadfile"
                    if url not in urls:
                        urls.append(url)
        else:
            print(
                f"[UPLOAD] Server lookup returned {payload.get('status')!r}; "
                "using direct store hosts"
            )
    except Exception as exc:
        print(f"[UPLOAD] Server lookup failed ({exc}); using direct store hosts")

    for url in (*GOFILE_UPLOAD_STORES, GOFILE_UPLOAD_URL, *GOFILE_UPLOAD_REGIONS):
        if url not in urls:
            urls.append(url)

    return urls


def upload_one_file(
    file_path: Path,
    token: str | None,
    folder_id: str | None,
    max_retries: int = 3,
) -> dict:
    if not file_path.is_file() or file_path.stat().st_size == 0:
        raise RuntimeError(f"Release file missing or empty: {file_path}")

    urls = upload_urls()
    last_error = None

    for attempt in range(1, max_retries + 1):
        # Rotate through endpoints: GoFile's auto router may be the only broken
        # one, and retrying the exact same URL three times cannot recover.
        upload_url = urls[(attempt - 1) % len(urls)]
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
