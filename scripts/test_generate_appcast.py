import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

from generate_appcast import build_appcast_xml

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


class GenerateAppcastTests(unittest.TestCase):
    def test_generates_valid_sparkle_rss(self):
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / "WhisperFlow-0.2.0-arm64.zip"
            archive.write_bytes(b"zipdata12345")
            xml_str = build_appcast_xml(
                version="0.2.0",
                build_number="2",
                archive_path=archive,
                download_url="https://github.com/argon4ik902/whisperflow/releases/download/v0.2.0/WhisperFlow-0.2.0-arm64.zip",
                ed_signature="abc123==",
                min_macos="14.0",
                release_notes_url="https://github.com/argon4ik902/whisperflow/releases/tag/v0.2.0",
            )
            root = ET.fromstring(xml_str)
            item = root.find("./channel/item")
            self.assertIsNotNone(item)
            self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}version"), "2")
            self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}shortVersionString"), "0.2.0")
            self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}minimumSystemVersion"), "14.0")
            self.assertEqual(
                item.findtext(f"{{{SPARKLE_NS}}}releaseNotesLink"),
                "https://github.com/argon4ik902/whisperflow/releases/tag/v0.2.0",
            )
            enc = item.find("enclosure")
            self.assertIsNotNone(enc)
            self.assertEqual(enc.attrib["length"], "12")
            self.assertEqual(enc.attrib["type"], "application/octet-stream")
            self.assertEqual(enc.attrib[f"{{{SPARKLE_NS}}}edSignature"], "abc123==")

    def test_rejects_empty_signature_or_missing_archive(self):
        with self.assertRaises(ValueError):
            build_appcast_xml(
                version="0.2.0",
                build_number="2",
                archive_path=Path("/nonexistent/file.zip"),
                download_url="https://example.com/app.zip",
                ed_signature="sig",
            )

        with tempfile.TemporaryDirectory() as tmp:
            empty_archive = Path(tmp) / "empty.zip"
            empty_archive.write_bytes(b"")
            with self.assertRaises(ValueError):
                build_appcast_xml(
                    version="0.2.0",
                    build_number="2",
                    archive_path=empty_archive,
                    download_url="https://example.com/app.zip",
                    ed_signature="sig",
                )

            archive = Path(tmp) / "a.zip"
            archive.write_bytes(b"x")
            with self.assertRaises(ValueError):
                build_appcast_xml(
                    version="0.2.0",
                    build_number="2",
                    archive_path=archive,
                    download_url="https://example.com/app.zip",
                    ed_signature="   ",
                )


if __name__ == "__main__":
    unittest.main()
