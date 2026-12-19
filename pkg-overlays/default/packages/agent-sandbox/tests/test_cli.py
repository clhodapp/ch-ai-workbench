# SPDX-License-Identifier: MIT
"""The CLI against a registry on disk: listing and showing the profile,
printing it, the owned credential copies and the session-start hook."""

import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from fixtures import WORK, WORK_FRAGMENT, write_registry

from agent_sandbox import cli

TOOLS = {
    "description": "more tools",
    "extraAllowRead": ["/etc/tools"],
    "allowedDomains": ["example.org"],
}


class CliTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        tmp = Path(self._tmp.name)
        self.config = tmp / "config"
        self.parts = write_registry(self.config, {"work": WORK, "tools": TOOLS})
        self.state = tmp / "state"
        self.cache = tmp / "cache"
        patcher = mock.patch.dict(
            os.environ,
            {
                "AGENT_SANDBOX_CONFIG": str(self.config),
                "AGENT_SANDBOX_STATE": str(self.state),
                "AGENT_SANDBOX_CACHE": str(self.cache),
            },
        )
        patcher.start()
        self.addCleanup(patcher.stop)

    def output_of(self, *argv):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = cli.main(list(argv))
        return rc, buf.getvalue()

    def test_list_names_modules_with_notes(self):
        write_registry(
            self.config,
            {
                "work": WORK,
                "tools": {**TOOLS, "requires": ["work"]},
                "nix": {"description": "the nix daemon"},
                "agent": {"description": "the agent itself"},
            },
            extra={"agents": {"coder": {"modules": ["agent"]}}},
        )
        rc, out = self.output_of("list")
        self.assertEqual(rc, 0)
        self.assertEqual(
            out.splitlines(),
            [
                "agent (for coder): the agent itself",
                "nix: the nix daemon",
                "tools (requires work): more tools",
                "work: the work tools",
            ],
        )

    def test_profile_prints_the_composed_profile(self):
        write_registry(self.config, {"work": WORK}, extra={"guards": ["/state/agent-sandbox"]})
        rc, out = self.output_of("profile")
        self.assertEqual(rc, 0)
        expected = json.loads(json.dumps(WORK_FRAGMENT))
        expected["sandbox"]["filesystem"]["denyWrite"] = ["/state/agent-sandbox"]
        self.assertEqual(json.loads(out), expected)

    def test_show_describes_every_profile_module_and_the_services(self):
        write_registry(
            self.config,
            {"work": WORK, "tools": TOOLS, "agent": {"description": "the agent itself"}},
            extra={"agents": {"coder": {"modules": ["agent"]}}},
        )
        rc, out = self.output_of("show")
        self.assertEqual(rc, 0)
        self.assertIn("tools: more tools\nNetwork domains reachable: example.org\nReadable in addition: /etc/tools", out)
        self.assertIn("Network domains reachable: example.org", out)
        self.assertIn("work: the work tools", out)
        self.assertNotIn("agent: the agent itself", out)
        self.assertIn("Added only for agent runs: agent (coder)", out)
        self.assertTrue(out.rstrip().endswith("Shared services: none"))

    def test_show_names_the_state_of_a_shared_service(self):
        write_registry(
            self.config,
            {"work": WORK},
            extra={"services": {"filter": {"description": "filters lookups", "unit": "filter.service"}}},
        )
        result = mock.Mock(stdout="active\n")
        with mock.patch("agent_sandbox.report.subprocess.run", return_value=result) as run:
            rc, out = self.output_of("show")
        self.assertEqual(rc, 0)
        run.assert_called_once()
        self.assertEqual(run.call_args.args[0], ["systemctl", "--user", "is-active", "filter.service"])
        self.assertIn("Shared services:\n  filter: active (filter.service), filters lookups", out)

    def test_show_of_named_modules_only(self):
        rc, out = self.output_of("show", "tools")
        self.assertEqual(rc, 0)
        self.assertNotIn("work: the work tools", out)
        self.assertNotIn("Shared services", out)
        self.assertIn("In the profile of every sandboxed session.", out)

    def test_show_of_an_unknown_module_fails_cleanly(self):
        self.assertEqual(cli.main(["show", "nope"]), 1)

    def test_enrollment_verbs_are_gone(self):
        for verb in ("enroll", "add", "drop", "abandon", "sync", "decline", "undecline", "expire", "scan", "status"):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                cli.main([verb])

    def _write_registry_with_credentials(self, creds):
        write_registry(self.config, {"work": WORK, "tools": TOOLS}, credentials=creds)

    def test_provision_creds_copies_owned_content(self):
        src = Path(self._tmp.name) / "src_ssh_config"
        src.write_text("Host example\n  User me\n")
        self._write_registry_with_credentials({"ssh-config": {"source": str(src), "target": "ssh_config"}})
        self.assertEqual(cli.provision_creds(), ["ssh_config"])
        dest = self.state / "creds" / "ssh_config"
        self.assertEqual(dest.read_text(), "Host example\n  User me\n")
        self.assertEqual(dest.stat().st_mode & 0o777, 0o600)
        # Idempotent: an unchanged source writes nothing.
        self.assertEqual(cli.provision_creds(), [])
        src.write_text("Host changed\n")
        self.assertEqual(cli.main(["provision"]), 0)
        self.assertEqual(dest.read_text(), "Host changed\n")

    def test_provision_creds_skips_absent_source(self):
        self._write_registry_with_credentials({"ssh-config": {"source": "/no/such/file", "target": "ssh_config"}})
        self.assertEqual(cli.provision_creds(), [])
        self.assertFalse((self.state / "creds" / "ssh_config").exists())

    def test_provision_creds_null_source_is_empty_droppoint(self):
        self._write_registry_with_credentials({"token": {"source": None, "target": "token"}})
        self.assertEqual(cli.provision_creds(), ["token"])
        dest = self.state / "creds" / "token"
        self.assertEqual(dest.read_text(), "")
        # A provisioner fills it; a later hook run must not clobber it.
        dest.write_text("delegated-secret")
        self.assertEqual(cli.provision_creds(), [])
        self.assertEqual(dest.read_text(), "delegated-secret")

    def test_hook_redirects_job_tmp_into_the_cache(self):
        # Background jobs are told to write under $CLAUDE_JOB_DIR/tmp,
        # which is read-only inside the sandbox; the hook replaces it
        # with a symlink into the user's job scratch, preserving anything
        # already present, pruning scratch of jobs that no longer exist,
        # and is idempotent. It acts in any working directory.
        tmp = Path(self._tmp.name)
        job = tmp / "jobs" / "abc123"
        (job / "tmp").mkdir(parents=True)
        (job / "tmp" / "keep.txt").write_text("x")
        scratch = self.cache / "jobs"
        (scratch / "gone-job" / "tmp").mkdir(parents=True)  # its job dir does not exist
        with mock.patch.dict(os.environ, {"CLAUDE_JOB_DIR": str(job)}):
            self.assertEqual(self.output_of("hook-session-start")[0], 0)
            self.assertEqual(self.output_of("hook-session-start")[0], 0)
        link = job / "tmp"
        target = scratch / "abc123" / "tmp"
        self.assertTrue(link.is_symlink())
        self.assertEqual(link.resolve(), target.resolve())
        self.assertEqual((link / "keep.txt").read_text(), "x")
        self.assertFalse((scratch / "gone-job").exists())

    def test_hook_provisions_creds_and_leaves_job_tmp_alone_without_job_dir(self):
        src = Path(self._tmp.name) / "src_ssh_config"
        src.write_text("Host example\n")
        self._write_registry_with_credentials({"ssh-config": {"source": str(src), "target": "ssh_config"}})
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CLAUDE_JOB_DIR", None)
            rc, out = self.output_of("hook-session-start")
        self.assertEqual(rc, 0)
        self.assertIn("ssh_config", out)
        self.assertEqual((self.state / "creds" / "ssh_config").read_text(), "Host example\n")
        self.assertFalse((self.cache / "jobs").exists())

    def test_hook_never_fails_a_session(self):
        (self.config / "registry.json").write_text("not json")
        rc, out = self.output_of("hook-session-start")
        self.assertEqual(rc, 0)
        self.assertIn("hook error (advisory)", out)


if __name__ == "__main__":
    unittest.main()
