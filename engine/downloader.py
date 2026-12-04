
#!/usr/bin/env python3

import argparse
import http.cookiejar
import os
import sys
import urllib.parse
import urllib.request
from html.parser import HTMLParser
from pathlib import Path


USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 Chrome/120.0 Safari/537.36"
)


class OTAFormParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.forms = []
        self.current_form = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)

        if tag == "form":
            self.current_form = {
                "id": attrs.get("id", ""),
                "action": attrs.get("action", ""),
                "method": attrs.get("method", "get").lower(),
                "fields": {},
            }
            return

        if tag == "input" and self.current_form is not None:
            name = attrs.get("name")
            if name:
                self.current_form["fields"][name] = attrs.get("value", "")

    def handle_endtag(self, tag):
        if tag == "form" and self.current_form is not None:
            self.forms.append(self.current_form)
            self.current_form = None


def make_opener():
    cookies = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(cookies)
    )
    opener.addheaders = [("User-Agent", USER_AGENT)]
    return opener


def download(url, destination):
    opener = make_opener()

    print("[1/3] Fetching OTA page...")
    request = urllib.request.Request(url)

    with opener.open(request, timeout=60) as response:
        page_url = response.geturl()
        html = response.read().decode("utf-8", errors="replace")

    parser = OTAFormParser()
    parser.feed(html)

    form = next(
        (
            item for item in parser.forms
            if item["id"] == "otaPackageForm"
        ),
        None,
    )

    if not form:
        raise RuntimeError("OTA download form was not found.")

    if form["method"] != "post":
        raise RuntimeError("Unexpected OTA form method.")

    for required in ("k", "csrf"):
        if not form["fields"].get(required):
            raise RuntimeError(f"Missing form field: {required}")

    action = urllib.parse.urljoin(page_url, form["action"])
    data = urllib.parse.urlencode(form["fields"]).encode()

    print("[2/3] Requesting a fresh download URL...")

    request = urllib.request.Request(
        action,
        data=data,
        headers={
            "User-Agent": USER_AGENT,
            "Referer": page_url,
            "Content-Type": "application/x-www-form-urlencoded",
        },
        method="POST",
    )

    # urllib follows the server's 303 redirect automatically.
    response = opener.open(request, timeout=60)

    content_type = response.headers.get("Content-Type", "")
    final_url = response.geturl()

    if "text/html" in content_type.lower():
        response.close()
        raise RuntimeError(
            "Server returned HTML instead of the OTA package. "
            "The download request may have been rejected."
        )

    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)

    temporary = destination.with_suffix(destination.suffix + ".part")
    total = int(response.headers.get("Content-Length", "0") or 0)
    downloaded = 0

    print("[3/3] Downloading OTA package...")
    print(f"Final URL: {final_url[:100]}...")
    
    try:
        with response, temporary.open("wb") as output:
            while True:
                chunk = response.read(8 * 1024 * 1024)
                if not chunk:
                    break

                output.write(chunk)
                downloaded += len(chunk)

                if total:
                    percent = downloaded * 100 / total
                    print(
                        f"\r{downloaded / 1024**3:.2f} / "
                        f"{total / 1024**3:.2f} GB "
                        f"({percent:.1f}%)",
                        end="",
                        flush=True,
                    )
                else:
                    print(
                        f"\r{downloaded / 1024**3:.2f} GB",
                        end="",
                        flush=True,
                    )

        print()

        if downloaded == 0:
            raise RuntimeError("Downloaded file is empty.")

        with temporary.open("rb") as check:
            if check.read(4) != b"PK\x03\x04":
                raise RuntimeError(
                    "Downloaded file does not look like a ZIP archive."
                )

        os.replace(temporary, destination)

    except Exception:
        temporary.unlink(missing_ok=True)
        raise

    print(f"Download complete: {destination}")
    print(f"Size: {downloaded / 1024**3:.2f} GB")


def main():
    parser = argparse.ArgumentParser(
        description="NeptuneOS ColorOS OTA downloader"
    )
    parser.add_argument("--url", required=True)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()

    try:
        download(args.url, args.output)
    except Exception as error:
        print(f"\nERROR: {error}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
