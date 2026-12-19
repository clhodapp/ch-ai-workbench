# SPDX-License-Identifier: MIT
# What the build can check without mounting: option parsing, and that a
# caller in the namespaces of the broker is refused. tests/fuse-vm.nix
# mounts for real, from inside a sandbox.
import os
import subprocess
import sys
import time
from pathlib import Path

import broker

parsed = broker.parse_options(r"ro,noatime,fsname=a\,b,subtype=sshfs,default_permissions,allow_other,auto_unmount,x-gvfs-show")
assert parsed["fsname"] == "a,b", parsed
assert parsed["strings"] == {"subtype": "sshfs"}, parsed
assert parsed["flags"] == ["allow_other", "default_permissions"], parsed
assert parsed["superblock"] == ["ro"], parsed
attrs = parsed["attrs"]
assert attrs & broker.MOUNT_ATTR_NOSUID and attrs & broker.MOUNT_ATTR_NODEV and attrs & broker.MOUNT_ATTR_RDONLY
assert attrs & broker.MOUNT_ATTR__ATIME == broker.MOUNT_ATTR_NOATIME
assert broker.parse_options("")["flags"] == ["allow_other"]
for refused in ("suid", "dev", "blkdev", "fd=3", "user_id=0", "rootmode=40000", "context=x", "subtype=a/b", "max_read=x"):
    try:
        broker.parse_options(refused)
    except broker.Refused:
        pass
    else:
        raise AssertionError(f"{refused} was accepted")
assert broker.unescape(r"a\040b\134c") == "a b\\c"

version = subprocess.run([sys.executable, "fusermount.py", "--version"], capture_output=True, text=True, check=True)
assert "agent-sandbox" in version.stdout, version.stdout

path = str(Path(os.environ["TMPDIR"]) / "fuse.sock")
mountpoint = Path(os.environ["TMPDIR"]) / "mnt"
mountpoint.mkdir()
server = subprocess.Popen([sys.executable, "broker.py", "--listen", path])
try:
    for _ in range(100):
        if Path(path).exists():
            break
        time.sleep(0.02)
    env = dict(os.environ, AGENT_SANDBOX_FUSE_SOCKET=path, _FUSE_COMMFD="0")
    for args in (["-o", "", "--", str(mountpoint)], ["-u", "--", str(mountpoint)]):
        result = subprocess.run([sys.executable, "fusermount.py", *args], env=env, capture_output=True, text=True)
        assert result.returncode == 1, result
        assert "not in an agent sandbox" in result.stderr, result.stderr
    result = subprocess.run(
        [sys.executable, "fusermount.py", "-o", "", "--", str(mountpoint)],
        env=dict(env, AGENT_SANDBOX_FUSE_SOCKET=path + ".absent"),
        capture_output=True,
        text=True,
    )
    assert result.returncode == 1 and "fuse = true" in result.stderr, result.stderr
finally:
    server.terminate()
    server.wait(timeout=5)
print("fuse-mount-broker: tests passed")
