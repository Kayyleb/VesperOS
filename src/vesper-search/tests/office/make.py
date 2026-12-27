#!/usr/bin/env python3
# make.py
#
# Makes the test documents of tests/office.rs that come from LibreOffice: a letter, a table and a
# presentation, each written here in OpenDocument's one-file form and saved by LibreOffice in its
# own formats and Microsoft's. Run by hand, on Debian 13, when they have to change:
#   sudo apt install libreoffice-writer-nogui libreoffice-calc-nogui libreoffice-impress-nogui
#   python3 make.py
#
# Author: Kayyleb
# Created: 2026-12-27
# License: GPL-3.0-or-later
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
NAMES = " ".join(
    f'xmlns:{prefix}="urn:oasis:names:tc:opendocument:xmlns:{name}:1.0"'
    for prefix, name in {
        "office": "office", "text": "text", "table": "table", "style": "style",
        "draw": "drawing", "svg": "svg-compatible", "fo": "xsl-fo-compatible",
        "presentation": "presentation",
    }.items()
) + ' xmlns:dc="http://purl.org/dc/elements/1.1/"'

LETTER = """
<office:master-styles><style:master-page style:name="Standard" style:page-layout-name="page">
 <style:header><text:p>Header with a heron</text:p></style:header>
 <style:footer><text:p>Footer with a flamingo</text:p></style:footer>
</style:master-page></office:master-styles>
<office:body><office:text>
 <text:h text:outline-level="1">Grüße aus dem Zoo</text:h>
 <text:p>The arma<text:span>dillo</text:span><text:tab/>sleeps<text:line-break/>until noon &amp; later.<office:annotation>
  <dc:creator>Somebody</dc:creator><dc:date>2026-12-27T12:00:00</dc:date>
  <text:p>A comment about a capybara</text:p></office:annotation></text:p>
 <text:p>A pangolin<text:note text:note-class="footnote"><text:note-citation>1</text:note-citation>
  <text:note-body><text:p>A note about a numbat</text:p></text:note-body></text:note> walks by.</text:p>
 <table:table table:name="Animals"><table:table-column table:number-columns-repeated="2"/>
  <table:table-row><table:table-cell><text:p>Animal</text:p></table:table-cell>
   <table:table-cell><text:p>Legs</text:p></table:table-cell></table:table-row>
  <table:table-row><table:table-cell><text:p>Okapi</text:p></table:table-cell>
   <table:table-cell><text:p>four</text:p></table:table-cell></table:table-row>
 </table:table>
 <text:p>動物園へようこそ</text:p>
</office:text></office:body>"""

TABLE = """
<office:body><office:spreadsheet>
 <table:table table:name="Feeding">
  <table:table-row><table:table-cell office:value-type="string"><text:p>Animal</text:p></table:table-cell>
   <table:table-cell office:value-type="string"><text:p>Kilograms</text:p></table:table-cell></table:table-row>
  <table:table-row><table:table-cell office:value-type="string"><text:p>Wombat</text:p></table:table-cell>
   <table:table-cell office:value-type="float" office:value="12.5"><text:p>12.5</text:p></table:table-cell></table:table-row>
 </table:table>
 <table:table table:name="Keepers">
  <table:table-row><table:table-cell office:value-type="string"><text:p>Quokka house</text:p></table:table-cell></table:table-row>
 </table:table>
</office:spreadsheet></office:body>"""

SLIDES = """
<office:body><office:presentation>
 <draw:page draw:name="one"><draw:frame svg:width="20cm" svg:height="3cm" svg:x="1cm" svg:y="1cm">
  <draw:text-box><text:p>Plans for the aviary</text:p></draw:text-box></draw:frame></draw:page>
 <draw:page draw:name="two"><draw:frame svg:width="20cm" svg:height="3cm" svg:x="1cm" svg:y="1cm">
  <draw:text-box><text:p>More room for the kakapo</text:p></draw:text-box></draw:frame>
  <presentation:notes><draw:frame svg:width="10cm" svg:height="3cm" svg:x="1cm" svg:y="9cm" presentation:class="notes">
   <draw:text-box><text:p>Say something about the budget</text:p></draw:text-box></draw:frame></presentation:notes></draw:page>
</office:presentation></office:body>"""

SOURCES = {
    "letter": ("fodt", "text", LETTER, ["odt", "fodt", "docx"]),
    "table": ("fods", "spreadsheet", TABLE, ["ods", "fods", "xlsx"]),
    "slides": ("fodp", "presentation", SLIDES, ["odp", "fodp", "pptx"]),
}

with tempfile.TemporaryDirectory() as work:
    for name, (kind, mime, body, wanted) in SOURCES.items():
        source = Path(work) / f"{name}.{kind}"
        source.write_text(
            f'<?xml version="1.0" encoding="UTF-8"?>\n<office:document {NAMES} office:version="1.3" '
            f'office:mimetype="application/vnd.oasis.opendocument.{mime}">{body}</office:document>\n'
        )
        for to in wanted:
            subprocess.run(
                ["soffice", f"-env:UserInstallation=file://{work}/profile", "--headless",
                 "--convert-to", to, "--outdir", str(HERE), str(source)],
                check=True, stdout=subprocess.DEVNULL,
            )
            print(f"{name}.{to}: {(HERE / f'{name}.{to}').stat().st_size} bytes")
