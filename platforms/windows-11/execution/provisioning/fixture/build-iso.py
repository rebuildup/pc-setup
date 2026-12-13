#!/usr/bin/env python3
"""Build the fixture answer ISO (unattend.iso) for the QEMU Windows 11 fixture.

Reads autounattend.xml (template with __FIXTURE_SETUP_ENCODED__ placeholder)
and setup.ps1, injects the script as a UTF-16LE EncodedCommand, and
writes a plain ISO9660 image with AUTOUNATTEND.XML;1 at the root — the same
layout Windows Setup expects on removable media.

Requires: pip install pycdlib
Usage:    python build-answer-iso.py [output.iso]
"""
import base64
import re
import sys
from pathlib import Path

try:
    import pycdlib
except ImportError:
    sys.exit("pycdlib not installed: pip install pycdlib")

HERE = Path(__file__).resolve().parent
TEMPLATE = HERE / "autounattend.xml"
SCRIPT = HERE / "setup.ps1"
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "unattend.iso"
PLACEHOLDER = "__FIXTURE_SETUP_ENCODED__"

xml = TEMPLATE.read_text(encoding="utf-8")
if PLACEHOLDER not in xml:
    sys.exit(f"placeholder {PLACEHOLDER} not found in {TEMPLATE}")

script = SCRIPT.read_text(encoding="utf-8")
encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
xml = xml.replace(PLACEHOLDER, encoded)

work = HERE / "_build"
work.mkdir(exist_ok=True)
xml_path = work / "autounattend.xml"
xml_path.write_text(xml, encoding="utf-8", newline="")

iso = pycdlib.PyCdlib()
iso.new(vol_ident="UNATTEND", interchange_level=3)
iso.add_file(str(xml_path), iso_path="/AUTOUNATTEND.XML;1")
iso.write(str(OUT))
iso.close()

# verify round-trip
iso = pycdlib.PyCdlib()
iso.open(str(OUT))
import io

buf = io.BytesIO()
iso.get_file_from_iso_fp(buf, iso_path="/AUTOUNATTEND.XML;1")
data = buf.getvalue()
iso.close()
decoded = base64.b64decode(
    re.search(rb"EncodedCommand ([A-Za-z0-9+/=]+)", data).group(1)
).decode("utf-16-le")
if decoded != script:
    sys.exit("verification failed: embedded command does not match setup.ps1")

print(f"wrote {OUT} ({OUT.stat().st_size} bytes)")
