# SPDX-License-Identifier: MIT
"""Run by real Codex inside its native command sandbox, by OpenCode inside
sandbox-runtime and by real Claude Code inside its Bash sandbox, under
Nix check: a unix socket no module of the profile lists is refused.

The test listens on /build/home/forbidden.sock outside the sandbox."""

import errno
import os
import socket
from pathlib import Path

path = Path("/build/home/forbidden.sock")
client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    client.connect(str(path))
except OSError as error:
    # Landlock and seccomp refuse the connect; a sandbox that also hides
    # the socket file reports it missing.
    assert error.errno in (errno.EACCES, errno.EPERM, errno.ENOENT), error
    refusal = errno.errorcode[error.errno]
else:
    raise AssertionError(
        f"the sandbox allowed a connection to {path}; "
        f"SHELL={os.environ.get('SHELL')} SANDBOX_RUNTIME={os.environ.get('SANDBOX_RUNTIME')!r} "
        f"AGENT_SANDBOX_UNIX_SOCKETS={os.environ.get('AGENT_SANDBOX_UNIX_SOCKETS')!r}")

(Path.cwd() / "socket-denied-passed").write_text("passed")
print(f"a socket outside the profile is refused ({refusal})")
