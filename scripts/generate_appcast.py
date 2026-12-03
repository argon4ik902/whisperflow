#!/usr/bin/env python3
"""Generate a Sparkle 2 appcast.xml file for a WhisperFlow release."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
from pathlib import Path
import xml.etree.ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"

ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)


def build_appcast_xml(
    *,
    version: str,
    build_number: str,
    archive_path: Path,
    download_url: str,
    ed_signature: str,
    min_macos: str = "14.0",
    release_notes_url: str | None = None,
    pub_date: datetime | None = None,
) -> str:
    clean_version = version.strip()
    clean_build = str(build_number).strip()
    clean_url = download_url.strip()
    clean_sig = ed_signature.strip()

    if not clean_version:
        raise ValueError("version must not be empty")
    if not clean_build:
        raise ValueError("build_number must not be empty")
    if not clean_url:
        raise ValueError("download_url must not be empty")
    if not clean_sig:
        raise ValueError("ed_signature must not be empty")
    if not archive_path.is_file():
        raise ValueError(f"archive does not exist: {archive_path}")

    archive_size = archive_path.stat().st_size
    if archive_size <= 0:
        raise ValueError(f"archive is empty: {archive_path}")

    timestamp = pub_date or datetime.now(timezone.utc)

    rss = ET.Element(
        "rss",
        {
            "version": "2.0",
        },
    )
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "WhisperFlow Updates"
    ET.SubElement(channel, "language").text = "en"

    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Version {clean_version}"
    ET.SubElement(item, "pubDate").text = format_datetime(timestamp)
    ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = clean_build
    ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = clean_version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = min_macos

    if release_notes_url and release_notes_url.strip():
        ET.SubElement(item, f"{{{SPARKLE_NS}}}releaseNotesLink").text = release_notes_url.strip()

    ET.SubElement(
        item,
        "enclosure",
        {
            "url": clean_url,
            "length": str(archive_size),
            "type": "application/octet-stream",
            f"{{{SPARKLE_NS}}}edSignature": clean_sig,
        },
    )

    ET.indent(rss, space="  ")
    return ET.tostring(rss, encoding="unicode", xml_declaration=True) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate Sparkle 2 appcast.xml")
    parser.add_argument("--version", required=True, help="Semantic version, e.g. 0.2.0")
    parser.add_argument("--build-number", required=True, help="Monotonic CFBundleVersion, e.g. 2")
    parser.add_argument("--archive", required=True, type=Path, help="Path to release .zip archive")
    parser.add_argument("--download-url", required=True, help="Public HTTPS download URL")
    parser.add_argument("--ed-signature", required=True, help="Sparkle EdDSA signature")
    parser.add_argument("--min-macos", default="14.0", help="Minimum macOS version")
    parser.add_argument("--release-notes-url", default=None, help="Release notes URL")
    parser.add_argument("--output", required=True, type=Path, help="Output appcast.xml path")
    args = parser.parse_args()

    xml_str = build_appcast_xml(
        version=args.version,
        build_number=args.build_number,
        archive_path=args.archive,
        download_url=args.download_url,
        ed_signature=args.ed_signature,
        min_macos=args.min_macos,
        release_notes_url=args.release_notes_url,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(xml_str, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
