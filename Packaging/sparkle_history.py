# SPDX-License-Identifier: GPL-3.0-only
"""Read current and legacy Sparkle RSS items when carrying release history forward."""

import re
import xml.etree.ElementTree as ET
from pathlib import Path

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DISALLOWED_XML_RE = re.compile(r"<!(?:DOCTYPE|ENTITY)\b", flags=re.IGNORECASE)


def item_value(item, name):
    key = f"{{{SPARKLE_NS}}}{name}"
    value = (item.findtext(key) or "").strip()
    enclosure = item.find("enclosure")
    if not value and enclosure is not None:
        value = enclosure.get(key, "").strip()
    return value


def previous_items(path):
    try:
        xml = Path(path).read_text(encoding="utf-8")
        if DISALLOWED_XML_RE.search(xml):
            raise ValueError("disallowed XML declaration")
        items = ET.fromstring(xml).findall("./channel/item")
        if not items or any(not re.fullmatch(r"[0-9]+", item_value(item, "version")) for item in items):
            raise ValueError("expected a nonempty channel with numeric build numbers")
        return items
    except (OSError, ValueError, ET.ParseError) as error:
        raise SystemExit(f"Invalid previous appcast {path}: {error}") from error
