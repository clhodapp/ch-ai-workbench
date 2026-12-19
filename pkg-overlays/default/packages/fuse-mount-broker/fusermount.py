# SPDX-License-Identifier: MIT
"""fusermount3 for agent sandboxes: asks fuse-mount-broker to mount.

libfuse runs fusermount3 when it cannot mount by itself, with the
mountpoint, a -o option string, and a socket in _FUSE_COMMFD on which
fusermount3 hands back the /dev/fuse descriptor of the mount. This
program speaks that protocol to libfuse (and to go-fuse and others that
copy it) and asks the broker at $AGENT_SANDBOX_FUSE_SOCKET for the
mount. The broker mounts into the mount namespace of this sandbox only;
see broker.py for what it refuses.
"""

from __future__ import annotations

import array
import json
import os
import socket
import sys

VERSION = "3.18.2"
NAME = os.path.basename(sys.argv[0]) or "fusermount3"
USAGE = f"""usage: {NAME} [options] mountpoint
Mount or unmount a FUSE filesystem through agent-sandbox's broker.

Options:
 -h, --help          print help
 -V, --version       print version
 -o opt[,opt...]     mount options
 -u, --unmount       unmount
 -q, --quiet         quiet
 -z, --lazy          lazy unmount (every unmount here is lazy)
 --auto-unmount      unmount when the caller closes _FUSE_COMMFD
"""


class Failure(Exception):
    pass


def request(message: dict, fd: int) -> int | None:
    path = os.environ.get("AGENT_SANDBOX_FUSE_SOCKET")
    if not path:
        raise Failure("AGENT_SANDBOX_FUSE_SOCKET is not set")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM | socket.SOCK_CLOEXEC) as connection:
        try:
            connection.connect(path)
        except OSError as error:
            raise Failure(
                f"cannot reach the FUSE broker at {path}: {error.strerror}; "
                "the sandbox needs a module with fuse = true"
            ) from None
        connection.sendmsg(
            [json.dumps(message).encode() + b"\n"],
            [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))],
        )
        data, received = b"", []
        while not data.endswith(b"\n"):
            chunk, ancillary, _, _ = connection.recvmsg(65536, socket.CMSG_SPACE(4), socket.MSG_CMSG_CLOEXEC)
            for level, kind, payload in ancillary:
                if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                    fds = array.array("i")
                    fds.frombytes(payload[: len(payload) - len(payload) % fds.itemsize])
                    received.extend(fds)
            if not chunk:
                break
            data += chunk
    try:
        answer = json.loads(data)
    except ValueError:
        raise Failure("the FUSE broker closed the connection without an answer") from None
    if "error" in answer:
        raise Failure(answer["error"])
    return received[0] if received else None


def mount(mountpoint: str, options: list[str]) -> int:
    try:
        target = os.open(mountpoint, os.O_PATH | os.O_DIRECTORY | os.O_CLOEXEC)
    except OSError as error:
        raise Failure(f"{mountpoint}: {error.strerror}") from None
    try:
        device = request({"op": "mount", "options": ",".join(options)}, target)
    finally:
        os.close(target)
    if device is None:
        raise Failure("the FUSE broker sent no /dev/fuse descriptor")
    return device


def unmount(mountpoint: str) -> None:
    path = os.path.abspath(mountpoint)
    parent, name = os.path.split(path)
    if not name:
        raise Failure(f"{mountpoint}: cannot unmount /")
    try:
        directory = os.open(parent, os.O_PATH | os.O_DIRECTORY | os.O_CLOEXEC)
    except OSError as error:
        raise Failure(f"{parent}: {error.strerror}") from None
    try:
        request({"op": "unmount", "name": name}, directory)
    finally:
        os.close(directory)


def commfd() -> int:
    value = os.environ.get("_FUSE_COMMFD")
    if value is None or not value.isdigit():
        raise Failure("old style mounting is not supported; run the filesystem program, which runs this")
    return int(value)


def wait_for_close(fd: int) -> None:
    """Block until the filesystem process closes its end of _FUSE_COMMFD,
    which happens when it exits."""
    try:
        while os.read(fd, 1024):
            pass
    except OSError:
        pass


def split_escaped(text: str) -> list[str]:
    """Split a -o list on commas, keeping escaped commas escaped."""
    options, current, escaped = [], [], False
    for char in text:
        if escaped:
            current.append(char)
            escaped = False
        elif char == "\\":
            current.append(char)
            escaped = True
        elif char == ",":
            options.append("".join(current))
            current = []
        else:
            current.append(char)
    options.append("".join(current))
    return [option for option in options if option]


def main(argv: list[str]) -> int:
    options: list[str] = []
    unmounting = quiet = watch_only = False
    positional: list[str] = []
    args = iter(argv)
    for arg in args:
        if arg == "--":
            positional.extend(args)
        elif arg in ("-h", "--help"):
            print(USAGE, end="")
            return 0
        elif arg in ("-V", "--version"):
            print(f"{NAME} version: {VERSION} (agent-sandbox)")
            return 0
        elif arg in ("-u", "--unmount"):
            unmounting = True
        elif arg in ("-q", "--quiet"):
            quiet = True
        elif arg in ("-z", "--lazy"):
            pass
        elif arg == "--auto-unmount":
            # libfuse mounted by itself and wants only the watcher.
            watch_only = True
        elif arg == "-o":
            options.extend(split_escaped(next(args, "")))
        elif arg.startswith("-o"):
            options.extend(split_escaped(arg[2:]))
        elif arg.startswith("-") and len(arg) > 1:
            print(f"{NAME}: unknown option {arg}", file=sys.stderr)
            return 1
        else:
            positional.append(arg)
    if len(positional) != 1:
        print(USAGE, end="", file=sys.stderr)
        return 1
    mountpoint = positional[0]
    auto_unmount = watch_only or "auto_unmount" in options
    options = [option for option in options if option != "auto_unmount"]
    try:
        if unmounting:
            unmount(mountpoint)
            return 0
        channel = commfd()
        if not watch_only:
            device = mount(mountpoint, options)
            with socket.socket(fileno=os.dup(channel)) as connection:
                connection.sendmsg(
                    [b"\0"],
                    [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [device]))],
                )
            os.close(device)
        if auto_unmount:
            wait_for_close(channel)
            unmount(mountpoint)
        return 0
    except Failure as error:
        if not quiet:
            print(f"{NAME}: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
