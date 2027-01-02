"""Embed the same bilingual summaries as Settings before signing the final feed."""
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", sparkle)
feed = Path(sys.argv[1])
tree = ET.parse(feed)
item, = tree.findall("./channel/item")
version = item.findtext(f"{{{sparkle}}}shortVersionString")
source = (Path(__file__).resolve().parents[1] / "src/ui/preferences_info.blood").read_text()
versions = re.search(r'fn release_versions\(\).*?\{\s*(\[.*?\])', source, re.S)
details = source.partition("fn release_details(")[2]
block = re.search(r'\b0\s*=>\s*\[(.*?)\n\s*\]', details, re.S)
if not versions or not block or not version or json.loads(versions[1])[0] != version:
    sys.exit("Update the current version and summary in preferences_info.blood first.")

pairs = []
for line in block[1].strip().splitlines():
    match = re.fullmatch(r'tr\((.*)\),?', line.strip())
    if not match:
        sys.exit("Expected one bilingual tr() per release note.")
    zh, en = json.loads("[" + match[1] + "]")
    if not all(isinstance(text, str) and text.strip() for text in (zh, en)):
        sys.exit("Missing translation in release notes.")
    pairs.append((en, zh))

if not pairs or item.findall("description") or item.findall(f"{{{sparkle}}}releaseNotesLink"):
    sys.exit("Expected release notes and a fresh appcast without existing notes.")
for language, lines in zip(("en", "zh-Hans"), zip(*pairs)):
    node = ET.SubElement(item, "description", {
        "{http://www.w3.org/XML/1998/namespace}lang": language,
        f"{{{sparkle}}}format": "plain-text",
    })
    node.text = "\n\n".join("• " + line for line in lines)

# Rewriting drops the old XML signature. The caller must sign the result.
tree.write(feed, encoding="utf-8", xml_declaration=True)
