# shellcheck shell=bash
# Prints "<folder><TAB><WorkspacePath>" for each of this project's DerivedData folders. The path is
# empty when the folder has no readable info.plist, so nothing says which checkout built it.
derived_data_workspaces() {
  python3 -c 'import glob, os, plistlib, sys
for d in sorted(glob.glob(os.path.join(sys.argv[1], "WorkoutTracker-*"))):
    try:
        with open(os.path.join(d, "info.plist"), "rb") as f: path = plistlib.load(f)["WorkspacePath"]
    except Exception: path = ""
    if not isinstance(path, str) or "\t" in path or "\n" in path: path = ""
    print(d, path, sep="\t")' ~/Library/Developer/Xcode/DerivedData
}
