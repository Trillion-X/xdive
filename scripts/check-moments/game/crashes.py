"""Brings the crash reports of the test programs to a folder, and says what the thread that crashed was doing. crashes.py <folder>"""
import json, pathlib, shutil, sys, time
time.sleep(15)  # macOS writes them a while after
for file in sorted((pathlib.Path.home() / "Library/Logs/DiagnosticReports").glob("*.ips")):
    if not file.name.startswith(("xctest", "swiftpm", "desk", "xdive")): continue
    shutil.copy(file, sys.argv[1])
    text = file.read_text(); one = json.loads(text[text.index("\n"):])
    print("== crashed:", file.name, one.get("exception"), one.get("asi"))
    for frame in one["threads"][one["faultingThread"]]["frames"][:24]:
        print("  ", one["usedImages"][frame["imageIndex"]].get("name"), frame.get("symbol"), frame.get("sourceFile", ""), frame.get("sourceLine", ""))
