#!/usr/bin/env python3
"""Prepare an ignored simulator-only official WebRTC binary for local probe builds.

No download, publication or shared package-cache mutation. Caller supplies the official ZIP.
"""
import argparse
import hashlib
import json
import plistlib
from pathlib import Path
import zipfile

SOURCE = "https://github.com/webrtc-sdk/Specs/releases/download/150.7871.04/WebRTC.xcframework.zip"
CHECKSUM = "9532fe3ce47507c304f37a4355b907be1e89967971d614a04603005a546249be"
LIBRARY = "ios-arm64_x86_64-simulator"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--remove-archive", action="store_true", help="Remove verified downloaded ZIP after extracting the candidate")
    args = parser.parse_args()
    checksum = hashlib.sha256()
    with args.archive.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    if checksum.hexdigest() != CHECKSUM:
        raise SystemExit("Official archive SHA256 mismatch; no extraction performed")
    root = Path(__file__).resolve().parent.parent / "ios/Frameworks/official-webrtc150"
    root.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(args.archive) as archive:
        selected = [item for item in archive.infolist() if item.filename.startswith("WebRTC.xcframework/" + LIBRARY + "/") and "/dSYMs/" not in item.filename]
        if not selected or any(".." in Path(item.filename).parts for item in selected):
            raise SystemExit("Official archive has an invalid simulator layout")
        for item in selected:
            archive.extract(item, root)
        info = plistlib.loads(archive.read("WebRTC.xcframework/Info.plist"))
        info["AvailableLibraries"] = [lib for lib in info["AvailableLibraries"] if lib["LibraryIdentifier"] == LIBRARY]
        if len(info["AvailableLibraries"]) != 1:
            raise SystemExit("Official archive does not describe the required simulator slice")
        for lib in info["AvailableLibraries"]:
            lib.pop("DebugSymbolsPath", None)
            lib.pop("BitcodeSymbolMapsPath", None)
        (root / "WebRTC.xcframework/Info.plist").write_bytes(plistlib.dumps(info))
    (root / "WebRTC-SDK.podspec").write_text("""Pod::Spec.new do |s|
  s.name = 'WebRTC-SDK'
  s.version = '150.7871.04'
  s.summary = 'Official checksum-verified simulator slice, local validation only'
  s.homepage = 'https://github.com/webrtc-sdk/Specs'
  s.license = { :type => 'BSD' }
  s.author = { 'WebRTC SDK' => 'https://github.com/webrtc-sdk' }
  s.source = { :http => '%s' }
  s.vendored_frameworks = 'WebRTC.xcframework'
  s.ios.deployment_target = '13.0'
  s.libraries = 'c++'
end
""" % SOURCE)
    (root / "provenance.json").write_text(json.dumps({"source": SOURCE, "archiveSha256": CHECKSUM, "selectedLibrary": LIBRARY, "debugSymbolsOmitted": True, "distribution": False}, indent=2) + "\n")
    if args.remove_archive:
        args.archive.unlink()
    print(root)


if __name__ == "__main__":
    main()
