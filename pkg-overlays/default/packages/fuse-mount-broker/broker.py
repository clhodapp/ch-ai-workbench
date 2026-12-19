# SPDX-License-Identifier: MIT
"""Mount FUSE filesystems into the mount namespace of an agent sandbox.

A sandboxed command holds no capabilities, so it cannot call mount(2),
and fusermount3 loses its setuid bit under no_new_privs. This broker runs
outside the sandbox as the user. The user owns the user namespace of
every sandbox, so the broker can join that namespace and its mount
namespace and mount there, and only there.

One connection carries one request: a JSON line and one file descriptor.

- ``{"op": "mount", "options": "<fusermount -o string>"}`` with an
  O_PATH descriptor of the mountpoint. The reply carries the /dev/fuse
  descriptor of the new mount.
- ``{"op": "unmount", "name": "<last path component>"}`` with an O_PATH
  descriptor of the directory that holds the mountpoint.

The reply is ``{"ok": true}`` or ``{"error": "<message>"}``.

What the broker refuses, and why:

- A caller whose mount namespace is not owned by its user namespace or
  an ancestor of it below the broker's. Such a namespace is less
  privileged than the user's: the kernel turned its shared mounts into
  slave mounts when it was created, so nothing mounted in it propagates
  to the user's mounts.
- A mountpoint that is not a directory owned by the user, that is on a
  read-only mount, or that is the root of a mount. The last rule keeps a
  FUSE mount off the sandbox's own mounts: the read-only binds and the
  empty mounts that hide denied paths are each the root of a mount.
- Mount options outside a fixed list. Every mount is nosuid and nodev.
  Every mount is also allow_other. For a filesystem whose user namespace
  is not the initial one, allow_other admits only processes inside that
  namespace, so a process of the user outside the sandbox (one that
  walks /proc/<pid>/root, say) gets EACCES instead of waiting on the
  sandbox's FUSE server.
- Unmounting anything but a FUSE mount this broker made. Its source
  starts with ``agent-sandbox-fuse``. Because mounts only ever land on a
  directory that is not a mount root, unmounting one only uncovers that
  directory or another mount of this broker, never a mount the sandbox
  was built with.

The broker resolves no path of the caller's: the mountpoint is the
descriptor the caller opened, and an unmount resolves one name inside the
descriptor of its parent, without following a symlink.
"""

from __future__ import annotations

import array
import ctypes
import fcntl
import json
import os
import signal
import socket
import stat
import struct
import sys

SOURCE = "agent-sandbox-fuse"
MAX_REQUEST = 65536

SO_PEERPIDFD = 77
PIDFD_GET_MNT_NAMESPACE = 0xFF03
PIDFD_GET_USER_NAMESPACE = 0xFF09
NS_GET_USERNS = 0xB701
NS_GET_PARENT = 0xB702
NS_GET_OWNER_UID = 0xB704

AT_EMPTY_PATH = 0x1000
AT_STATX_DONT_SYNC = 0x4000
STATX_TYPE = 0x1
STATX_MODE = 0x2
STATX_UID = 0x8
STATX_MNT_ID = 0x1000
STATX_ATTR_MOUNT_ROOT = 0x2000

FSOPEN_CLOEXEC = 0x1
FSCONFIG_SET_FLAG = 0
FSCONFIG_SET_STRING = 1
FSCONFIG_CMD_CREATE = 6
FSMOUNT_CLOEXEC = 0x1
MOUNT_ATTR_RDONLY = 0x1
MOUNT_ATTR_NOSUID = 0x2
MOUNT_ATTR_NODEV = 0x4
MOUNT_ATTR_NOEXEC = 0x8
MOUNT_ATTR__ATIME = 0x70
MOUNT_ATTR_RELATIME = 0x0
MOUNT_ATTR_NOATIME = 0x10
MOUNT_ATTR_STRICTATIME = 0x20
MOUNT_ATTR_NODIRATIME = 0x80
MOVE_MOUNT_F_EMPTY_PATH = 0x4
MOVE_MOUNT_T_EMPTY_PATH = 0x40
MNT_DETACH = 0x2
UMOUNT_NOFOLLOW = 0x8

libc = ctypes.CDLL(None, use_errno=True)


class Refused(Exception):
    pass


def check(result: int, what: str) -> int:
    if result < 0:
        number = ctypes.get_errno()
        raise Refused(f"{what}: {os.strerror(number)}")
    return result


# --- the caller -------------------------------------------------------


def same_inode(a: os.stat_result, b: os.stat_result) -> bool:
    return (a.st_dev, a.st_ino) == (b.st_dev, b.st_ino)


def user_namespace_chain(userns: int) -> list[os.stat_result]:
    """The user namespace and its ancestors, up to the broker's or the
    first one the broker cannot see."""
    chain, fd = [], os.dup(userns)
    while True:
        chain.append(os.fstat(fd))
        try:
            parent = fcntl.ioctl(fd, NS_GET_PARENT)
        except OSError:
            os.close(fd)
            return chain
        os.close(fd)
        fd = parent


def caller_namespaces(connection: socket.socket) -> tuple[int, int, int, int]:
    """The pid and pidfd of the peer, the user namespace that owns its
    mount namespace, and that mount namespace. The namespaces come from
    the peer's pidfd, so a recycled pid cannot stand in for the caller.

    bubblewrap runs the command in a user namespace nested inside the one
    that owns the sandbox's mount namespace, so the owner is the caller's
    user namespace or one of its ancestors. It must not be the broker's:
    then the mount namespace is the user's, or shares mounts with it."""
    pid, uid, _ = struct.unpack("3i", connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    if uid != os.getuid():
        raise Refused("the caller is another user")
    try:
        pidfd = connection.getsockopt(socket.SOL_SOCKET, SO_PEERPIDFD)
    except OSError as error:
        raise Refused(f"cannot identify the caller (SO_PEERPIDFD needs Linux 6.5): {error}") from None
    try:
        userns = fcntl.ioctl(pidfd, PIDFD_GET_USER_NAMESPACE)
        mntns = fcntl.ioctl(pidfd, PIDFD_GET_MNT_NAMESPACE)
    except OSError as error:
        raise Refused(f"cannot read the caller's namespaces (needs Linux 6.11): {error}") from None
    own = os.stat("/proc/self/ns/user")
    owner = fcntl.ioctl(mntns, NS_GET_USERNS)
    try:
        owner_stat = os.fstat(owner)
        chain = user_namespace_chain(userns)
        if same_inode(owner_stat, own):
            raise Refused("the caller is not in an agent sandbox: its mount namespace belongs to the user's session")
        position = next((i for i, link in enumerate(chain) if same_inode(owner_stat, link)), None)
        if position is None:
            raise Refused("the caller's mount namespace is not owned by its user namespace or an ancestor of it")
        if not any(same_inode(own, link) for link in chain[position + 1 :]):
            raise Refused("the caller's mount namespace is owned by a user namespace outside the broker's")
        owner_uid = bytearray(4)
        fcntl.ioctl(owner, NS_GET_OWNER_UID, owner_uid, True)
        if struct.unpack("I", owner_uid)[0] != os.getuid():
            raise Refused("the caller's user namespace belongs to another user")
    except BaseException:
        os.close(owner)
        raise
    finally:
        os.close(userns)
    # Keep the pidfd open until the reply: while it is open, the pid in
    # SO_PEERCRED names the caller and nothing else.
    return pid, pidfd, owner, mntns


def caller_mountinfo(pid: int, pidfd: int, mntns: int) -> dict[int, tuple[str, str]]:
    """Mount id to (filesystem type, source) for the caller's mount
    namespace, read from the broker's /proc."""
    directory = os.open(f"/proc/{pid}", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        namespace = os.open("ns/mnt", os.O_RDONLY | os.O_CLOEXEC, dir_fd=directory)
        try:
            matches = same_inode(os.fstat(namespace), os.fstat(mntns))
        finally:
            os.close(namespace)
        with open(os.open("mountinfo", os.O_RDONLY | os.O_CLOEXEC, dir_fd=directory), encoding="utf-8") as f:
            text = f.read()
    finally:
        os.close(directory)
    # The pid could have been recycled before /proc/<pid> was opened;
    # the pidfd still being live afterwards rules that out.
    signal.pidfd_send_signal(pidfd, 0)
    if not matches:
        raise Refused("the caller changed mount namespace")
    mounts = {}
    for line in text.splitlines():
        fields = line.split(" ")
        separator = fields.index("-")
        mounts[int(fields[0])] = (unescape(fields[separator + 1]), unescape(fields[separator + 2]))
    return mounts


def unescape(field: str) -> str:
    out, i = [], 0
    while i < len(field):
        if field[i] == "\\" and i + 4 <= len(field) and field[i + 1 : i + 4].isdigit():
            out.append(chr(int(field[i + 1 : i + 4], 8)))
            i += 4
        else:
            out.append(field[i])
            i += 1
    return "".join(out)


# --- the target -------------------------------------------------------


class Statx(ctypes.Structure):
    _fields_ = [
        ("mask", ctypes.c_uint32),
        ("blksize", ctypes.c_uint32),
        ("attributes", ctypes.c_uint64),
        ("nlink", ctypes.c_uint32),
        ("uid", ctypes.c_uint32),
        ("gid", ctypes.c_uint32),
        ("mode", ctypes.c_uint16),
        ("_pad0", ctypes.c_uint16),
        ("ino", ctypes.c_uint64),
        ("size", ctypes.c_uint64),
        ("blocks", ctypes.c_uint64),
        ("attributes_mask", ctypes.c_uint64),
        ("_times", ctypes.c_uint8 * 64),
        ("rdev_major", ctypes.c_uint32),
        ("rdev_minor", ctypes.c_uint32),
        ("dev_major", ctypes.c_uint32),
        ("dev_minor", ctypes.c_uint32),
        ("mnt_id", ctypes.c_uint64),
        ("_spare", ctypes.c_uint8 * 104),
    ]


def statx(fd: int) -> Statx:
    """statx of a descriptor from the attribute cache: a FUSE inode gets
    no request, so neither a hung nor a dead filesystem blocks the
    broker."""
    buffer = Statx()
    check(
        libc.statx(
            fd,
            b"",
            AT_EMPTY_PATH | AT_STATX_DONT_SYNC,
            STATX_TYPE | STATX_MODE | STATX_UID | STATX_MNT_ID,
            ctypes.byref(buffer),
        ),
        "statx",
    )
    if not buffer.attributes_mask & STATX_ATTR_MOUNT_ROOT or not buffer.mask & STATX_MNT_ID:
        raise Refused("the kernel does not report mount roots")
    return buffer


def is_mount_root(info: Statx) -> bool:
    return bool(info.attributes & STATX_ATTR_MOUNT_ROOT)


# --- options ----------------------------------------------------------

ATIME = {
    "relatime": MOUNT_ATTR_RELATIME,
    "atime": MOUNT_ATTR_RELATIME,
    "noatime": MOUNT_ATTR_NOATIME,
    "strictatime": MOUNT_ATTR_STRICTATIME,
}
SUPERBLOCK_FLAGS = {"sync", "async", "dirsync", "lazytime", "nolazytime"}
# Options libfuse or mount(8) pass along that mean nothing to the kernel
# here. auto_unmount is the client's: the mount ends with the sandbox's
# mount namespace in any case.
# allow_other and allow_root ask for what every mount here gets.
IGNORED = {
    "auto_unmount",
    "nonempty",
    "nosuid",
    "nodev",
    "allow_other",
    "allow_root",
    "auto",
    "noauto",
    "nofail",
    "_netdev",
    "defaults",
    "user",
    "nouser",
}
# A setuid file or a device node would act outside what the sandbox
# grants.
FORBIDDEN = {
    "suid": "FUSE mounts in an agent sandbox are always nosuid",
    "dev": "FUSE mounts in an agent sandbox are always nodev",
    "blkdev": "fuseblk mounts are not available in an agent sandbox",
}


def split_options(text: str) -> list[str]:
    """fusermount's -o list: commas separate, a backslash escapes."""
    options, current, escaped = [], [], False
    for char in text:
        if escaped:
            current.append(char)
            escaped = False
        elif char == "\\":
            escaped = True
        elif char == ",":
            options.append("".join(current))
            current = []
        else:
            current.append(char)
    options.append("".join(current))
    return [option for option in options if option]


def parse_options(text: str) -> dict:
    parsed = {
        "attrs": MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV,
        "atime": None,
        "readonly": False,
        "superblock": [],
        "flags": ["allow_other"],
        "strings": {},
        "fsname": None,
    }
    for option in split_options(text):
        name, has_value, value = option.partition("=")
        if "\0" in option:
            raise Refused("an option contains a NUL byte")
        if name.startswith("x-") or (name in IGNORED and not has_value):
            continue
        if name == "user" and has_value:
            continue
        if name in FORBIDDEN:
            raise Refused(FORBIDDEN[name])
        if has_value:
            if name == "fsname":
                parsed["fsname"] = value
            elif name == "subtype":
                if not value or not all(c.isalnum() or c in "._+-" for c in value):
                    raise Refused(f"invalid subtype {value!r}")
                parsed["strings"]["subtype"] = value
            elif name == "max_read":
                if not value.isdigit() or int(value) >= 2**32:
                    raise Refused(f"invalid max_read {value!r}")
                parsed["strings"]["max_read"] = str(int(value))
            else:
                raise Refused(f"option {name}= is not available in an agent sandbox")
        elif name == "ro":
            parsed["readonly"] = True
        elif name == "rw":
            parsed["readonly"] = False
        elif name == "noexec":
            parsed["attrs"] |= MOUNT_ATTR_NOEXEC
        elif name == "exec":
            parsed["attrs"] &= ~MOUNT_ATTR_NOEXEC
        elif name == "nodiratime":
            parsed["attrs"] |= MOUNT_ATTR_NODIRATIME
        elif name == "diratime":
            parsed["attrs"] &= ~MOUNT_ATTR_NODIRATIME
        elif name in ATIME:
            parsed["atime"] = ATIME[name]
        elif name in SUPERBLOCK_FLAGS:
            parsed["superblock"].append(name)
        elif name == "default_permissions":
            parsed["flags"].append(name)
        else:
            raise Refused(f"option {name} is not available in an agent sandbox")
    if parsed["readonly"]:
        parsed["attrs"] |= MOUNT_ATTR_RDONLY
        parsed["superblock"].append("ro")
    if parsed["atime"] is not None:
        parsed["attrs"] = (parsed["attrs"] & ~MOUNT_ATTR__ATIME) | parsed["atime"]
    return parsed


# --- the operations ---------------------------------------------------


def fsconfig(fsfd: int, command: int, key: bytes | None, value: bytes | None) -> None:
    if libc.fsconfig(fsfd, command, key, value, 0) < 0:
        number = ctypes.get_errno()
        detail = kernel_log(fsfd)
        what = key.decode() if key else "create"
        raise Refused(f"fsconfig {what}: {os.strerror(number)}{': ' + detail if detail else ''}")


def kernel_log(fsfd: int) -> str:
    messages = []
    while True:
        try:
            messages.append(os.read(fsfd, 1024).decode(errors="replace").strip())
        except OSError:
            return "; ".join(messages)


def mount(request: dict, target: int, caller) -> int:
    _, _, userns, mntns = caller
    options = parse_options(request.get("options") or "")
    # The checks run inside the user namespace that owns the sandbox's
    # mounts: a FUSE filesystem of the sandbox answers only processes
    # there, and ownership reads in its mapping.
    os.setns(userns, os.CLONE_NEWUSER)
    info = statx(target)
    if is_mount_root(info):
        raise Refused("the mountpoint is the root of a mount; mount on a plain directory")
    if not stat.S_ISDIR(info.mode):
        raise Refused("the mountpoint is not a directory")
    if info.uid != os.getuid():
        raise Refused("the mountpoint is not owned by the user")
    if os.fstatvfs(target).f_flag & os.ST_RDONLY:
        raise Refused("the mountpoint is on a read-only mount")

    # The host's /dev/fuse, opened inside the user namespace: the kernel
    # requires that of the descriptor of a FUSE filesystem there.
    device = os.open("/dev/fuse", os.O_RDWR | os.O_CLOEXEC)
    os.setns(mntns, os.CLONE_NEWNS)
    # Mapped into the user namespace, where the filesystem lives.
    uid, gid = os.getuid(), os.getgid()
    fsfd = check(libc.fsopen(b"fuse", FSOPEN_CLOEXEC), "fsopen fuse")
    source = SOURCE if not options["fsname"] else f"{SOURCE}:{options['fsname']}"
    strings = {
        "source": source,
        "fd": str(device),
        "rootmode": format(stat.S_IFMT(info.mode), "o"),
        "user_id": str(uid),
        "group_id": str(gid),
        **options["strings"],
    }
    for key, value in strings.items():
        fsconfig(fsfd, FSCONFIG_SET_STRING, key.encode(), value.encode())
    for flag in options["flags"] + options["superblock"]:
        fsconfig(fsfd, FSCONFIG_SET_FLAG, flag.encode(), None)
    fsconfig(fsfd, FSCONFIG_CMD_CREATE, None, None)
    mounted = check(libc.fsmount(fsfd, FSMOUNT_CLOEXEC, options["attrs"]), "fsmount")
    check(
        libc.move_mount(mounted, b"", target, b"", MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH),
        "move_mount",
    )
    return device


def unmount(request: dict, parent: int, caller) -> None:
    pid, pidfd, userns, mntns = caller
    name = request.get("name")
    if not isinstance(name, str) or not name or "/" in name or "\0" in name or name in (".", ".."):
        raise Refused("the unmount request needs one path component")
    mounts = caller_mountinfo(pid, pidfd, mntns)
    os.setns(userns, os.CLONE_NEWUSER)
    try:
        target = os.open(name, os.O_PATH | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent)
    except OSError as error:
        raise Refused(f"{name}: {error.strerror}") from None
    try:
        info = statx(target)
    finally:
        os.close(target)
    if not is_mount_root(info):
        raise Refused(f"{name} is not a mountpoint")
    fstype, source = mounts.get(info.mnt_id, ("", ""))
    if not (fstype == "fuse" or fstype.startswith("fuse.")) or not (
        source == SOURCE or source.startswith(SOURCE + ":")
    ):
        raise Refused(f"{name} is not a FUSE mount made through agent-sandbox")
    os.setns(mntns, os.CLONE_NEWNS)
    os.fchdir(parent)
    check(libc.umount2(name.encode(), MNT_DETACH | UMOUNT_NOFOLLOW), f"umount {name}")


# --- the connection ---------------------------------------------------


def receive(connection: socket.socket) -> tuple[dict, list[int]]:
    data, fds = b"", []
    while not data.endswith(b"\n"):
        chunk, ancillary, _, _ = connection.recvmsg(
            MAX_REQUEST, socket.CMSG_SPACE(4 * 4), socket.MSG_CMSG_CLOEXEC
        )
        for level, kind, payload in ancillary:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                received = array.array("i")
                received.frombytes(payload[: len(payload) - len(payload) % received.itemsize])
                fds.extend(received)
        if not chunk:
            break
        data += chunk
        if len(data) > MAX_REQUEST:
            break
    if not data.endswith(b"\n") or len(data) > MAX_REQUEST:
        raise Refused("malformed request")
    request = json.loads(data)
    if not isinstance(request, dict):
        raise Refused("malformed request")
    return request, fds


def reply(connection: socket.socket, message: dict, fd: int | None = None) -> None:
    payload = [json.dumps(message).encode() + b"\n"]
    ancillary = [] if fd is None else [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))]
    connection.sendmsg(payload, ancillary)


def serve(connection: socket.socket) -> None:
    connection.settimeout(10)
    fds: list[int] = []
    try:
        caller = caller_namespaces(connection)
        request, fds = receive(connection)
        if len(fds) != 1:
            raise Refused("the request needs exactly one file descriptor")
        op = request.get("op")
        if op == "mount":
            reply(connection, {"ok": True}, mount(request, fds[0], caller))
        elif op == "unmount":
            unmount(request, fds[0], caller)
            reply(connection, {"ok": True})
        else:
            raise Refused(f"unknown operation {op!r}")
    except (Refused, OSError, ValueError) as error:
        message = str(error)
        print(f"fuse-mount-broker: {message}", file=sys.stderr, flush=True)
        try:
            reply(connection, {"error": message})
        except OSError:
            pass


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == "--listen":
        # For tests: serve each connection in a child, as socket
        # activation with Accept=yes does, since a request joins
        # namespaces for the rest of the process.
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(sys.argv[2])
        os.chmod(sys.argv[2], 0o600)
        listener.listen(16)
        signal.signal(signal.SIGCHLD, signal.SIG_IGN)
        while True:
            connection, _ = listener.accept()
            if os.fork() == 0:
                listener.close()
                serve(connection)
                os._exit(0)
            connection.close()
    elif len(sys.argv) == 1:
        # Socket activation with Accept=yes: the connection is stdin.
        serve(socket.socket(fileno=0))
    else:
        raise SystemExit("usage: fuse-mount-broker [--listen PATH]")


if __name__ == "__main__":
    main()
