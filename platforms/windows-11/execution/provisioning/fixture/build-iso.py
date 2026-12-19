#!/usr/bin/env python3
"""Build the fixture answer ISO (unattend.iso) for the QEMU Windows 11 fixture.

Reads autounattend.xml and setup.ps1, and writes a plain ISO9660 image
with AUTOUNATTEND.XML;1 and fixture-setup.ps1 at the root — the layout
Windows Setup expects on removable media. The specialize pass locates
fixture-setup.ps1 by drive-letter scan because RunSynchronousCommand
Path is limited to 259 characters (an inlined EncodedCommand exceeds it
and invalidates the whole answer file).

Requires: pip install pycdlib
Usage:    python build-answer-iso.py [output.iso]
"""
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

xml_path = HERE / "_build" / "autounattend.xml"
xml_path.parent.mkdir(exist_ok=True)
xml_path.write_bytes(TEMPLATE.read_bytes())

iso = pycdlib.PyCdlib()
iso.new(vol_ident="UNATTEND", interchange_level=3)
iso.add_file(str(xml_path), iso_path="/AUTOUNATTEND.XML;1")
iso.add_file(str(SCRIPT), iso_path="/fixture-setup.ps1;1")
iso.write(str(OUT))
iso.close()

print(f"wrote {OUT} ({OUT.stat().st_size} bytes)")
