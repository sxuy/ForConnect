#!/usr/bin/env python3
"""Keep local SPM dependencies; omit duplicate navigator folder containers.

Xcode 27.1 opens XcodeGen's folder references before its package references,
then refuses to load the same directory as a Swift package. Only the redundant
PBXFileReference and its navigator child are removed; XCLocalSwiftPackageReference
and every XCSwiftPackageProductDependency remain intact.
"""
from pathlib import Path
import re

project = Path(__file__).resolve().parent.parent / "ForConnect.xcodeproj/project.pbxproj"
text = project.read_text()
pattern = r'^\s*([A-F0-9]{24}) /\* [^\n]+? \*/ = \{isa = PBXFileReference; lastKnownFileType = folder; name = [^;]+; path = Packages/ForConnectCore; sourceTree = SOURCE_ROOT; \};\n'
ids = re.findall(pattern, text, flags=re.M)
text = re.sub(pattern, '', text, flags=re.M)
for identifier in ids:
    text = re.sub(r'^\s*' + identifier + r' /\* [^\n]+? \*/,\n', '', text, flags=re.M)
for path in ['Packages/ForConnectCore']:
    if f'relativePath = {path};' not in text:
        raise SystemExit(f'Missing local package reference: {path}')
project.write_text(text)
