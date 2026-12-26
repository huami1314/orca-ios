#!/bin/sh
# Lets a CI machine build on what an earlier one built. A checkout gives every file the time of the checkout and a
# new inode, and the build system takes either for a change: files get a time made from their content instead, the
# same on every machine until the content changes, and Xcode is told to leave inodes out of it.
set -eu
cd "$(dirname "$0")/.."
defaults write com.apple.dt.XCBuild IgnoreFileSystemDeviceInodeChanges -bool YES
git ls-files -s -z | python3 -c '
import os, sys
for entry in sys.stdin.buffer.read().split(b"\0"):
    if not entry:
        continue
    meta, path = entry.split(b"\t", 1)
    stamp = 1_500_000_000 + int(meta.split()[1][:8], 16) % 100_000_000
    try:
        os.utime(path, (stamp, stamp), follow_symlinks=False)
    except OSError:
        pass
'
