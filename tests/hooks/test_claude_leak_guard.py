# SPDX-License-Identifier: MIT
"""Drive the leak guard with synthetic PreToolUse payloads and pre-push
calls against throwaway repositories.

usage: test_claude_leak_guard.py <package>   (the claude-leak-guard package)

The policy names a made-up account, alice, whose repositories are
alice-app, alice-lib, alice-secret, alice-secret-tool, alice-workspace,
notes-tool and secret-tool; alice-workspace is exempt. Remotes point
at github.com URLs; nothing is fetched, since each checkout has the
remote-tracking refs of what "the remote" holds.
"""

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile

PACKAGE = sys.argv[1]
HOOK = os.path.join(PACKAGE, "bin", "claude-leak-guard")
WORK = tempfile.mkdtemp()
POLICY = os.path.join(WORK, "policy.json")
with open(POLICY, "w") as handle:
    json.dump({
        "account": "alice",
        "repoNames": ["alice-app", "alice-lib", "alice-secret", "alice-secret-tool", "alice-workspace",
                      "notes-tool", "secret-tool"],
        "terms": {
            "hostname": ["alice-desktop-1"],
            "home path": ["/home/alice"],
            "email address": ["alice@example.org", "alice.private@example.net"],
        },
        "exemptRepos": ["alice/alice-workspace"],
        "allowedIdentities": ["Alice Example", "alice@example.org"],
        "allowedNames": {"Some-Org": ["alice-lib"], "other-org/docs": ["alice-app"],
                         "alice/alice-app": ["alice-desktop-1"]},
    }, handle)

ENV = {
    **os.environ,
    "HOME": WORK,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "Alice Example",
    "GIT_AUTHOR_EMAIL": "alice@example.org",
    "GIT_COMMITTER_NAME": "Alice Example",
    "GIT_COMMITTER_EMAIL": "alice@example.org",
}
FAILURES = []


def git(cwd, *args, env=None):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True,
                          text=True, env={**ENV, **(env or {})}).stdout.strip()


def repo(name, remote_url, lock=None):
    """A checkout on main whose first commit is what the remote holds."""
    path = os.path.join(WORK, name)
    os.makedirs(path)
    git(path, "init", "-q", "-b", "main")
    with open(os.path.join(path, "README"), "w") as handle:
        handle.write("hello\n")
    for rel, nodes in (lock or {}).items():
        os.makedirs(os.path.join(path, os.path.dirname(rel)), exist_ok=True)
        with open(os.path.join(path, rel), "w") as handle:
            json.dump({"nodes": nodes, "root": "root", "version": 7}, handle)
    git(path, "add", "-A")
    git(path, "commit", "-q", "-m", "initial")
    git(path, "remote", "add", "origin", remote_url)
    git(path, "update-ref", "refs/remotes/origin/main", "HEAD")
    return path


def commit(path, message, files=None, env=None):
    for rel, text in (files or {"change.txt": message}).items():
        with open(os.path.join(path, rel), "a") as handle:
            handle.write(text + "\n")
    git(path, "add", "-A")
    git(path, "commit", "-q", "-m", message, env=env)


def reset(path):
    git(path, "reset", "-q", "--hard", "origin/main")


def hook(command, cwd):
    payload = json.dumps({"session_id": "s", "cwd": cwd, "hook_event_name": "PreToolUse",
                          "tool_name": "Bash", "tool_input": {"command": command}})
    result = subprocess.run([HOOK, "--policy", POLICY, "hook"], input=payload,
                            capture_output=True, text=True, env=ENV, check=False)
    if result.returncode != 0:
        raise RuntimeError(f"hook exited {result.returncode}: {result.stderr}")
    return result.stdout.strip()


def expect_deny(name, command, cwd, *needles):
    out = hook(command, cwd)
    if not out:
        FAILURES.append(f"{name}: allowed, expected a deny")
        return
    decision = json.loads(out)["hookSpecificOutput"]
    if decision["permissionDecision"] != "deny" or decision["hookEventName"] != "PreToolUse":
        FAILURES.append(f"{name}: unexpected output {out}")
    reason = decision["permissionDecisionReason"]
    for needle in ("leak-guard: blocked", *needles):
        if needle not in reason:
            FAILURES.append(f"{name}: reason lacks {needle!r}:\n{reason}")
    print(f"ok deny  {name}")


def expect_allow(name, command, cwd):
    out = hook(command, cwd)
    if out:
        FAILURES.append(f"{name}: denied, expected to pass:\n{out}")
    else:
        print(f"ok allow {name}")


def pre_push(cwd, url, local_ref="refs/heads/main"):
    sha = git(cwd, "rev-parse", "HEAD")
    remote_sha = git(cwd, "rev-parse", "origin/main")
    line = f"{local_ref} {sha} refs/heads/main {remote_sha}\n"
    return subprocess.run([HOOK, "--policy", POLICY, "pre-push", "origin", url], cwd=cwd,
                          input=line, capture_output=True, text=True, env=ENV, check=False)


lib_node = {"locked": {"type": "github", "owner": "alice", "repo": "alice-lib", "rev": "0" * 40}}
nested_node = {"locked": {"type": "git", "url": "https://github.com/alice/alice-secret-tool.git"}}

org = repo("org-repo", "https://github.com/some-org/tool")
app = repo("alice-app", "https://github.com/alice/alice-app",
           lock={"flake.lock": {"root": {"inputs": {"alice-lib": "alice-lib"}}, "alice-lib": lib_node}})
app2 = repo("alice-app-nested", "git@github.com:alice/alice-app",
            lock={"flake.lock": {"root": {}}, "tests/x/flake.lock": {"root": {}, "t": nested_node}})
workspace = repo("alice-workspace", "https://github.com/alice/alice-workspace")
local = repo("local-only", os.path.join(WORK, "bare.git"))

# --- git push in the command
commit(org, "Add a generic feature")
expect_allow("clean push to an organization repository", "git push origin main", org)
expect_allow("clean push through cd and -C", f"cd {WORK} && git -C {org} push", WORK)
reset(org)

commit(org, "Port the module from alice-secret-tool")
expect_deny("repository name in a commit message", "git push origin HEAD:main", org,
            '"alice-secret-tool" (repository name)', "message")
expect_deny("the same through git -C after cd", f"cd /tmp && git -C {org} push -u origin main", WORK,
            '"alice-secret-tool"')
reset(org)

commit(org, "Add a host example", {"example.nix": "networking.hostName = \"Alice-Desktop-1\";"})
expect_deny("hostname in an added line, any case", "git push", org,
            '"Alice-Desktop-1" (hostname)', "file example.nix")
reset(org)

commit(org, "Document paths", {"doc.md": "Put it under /home/alice/src."})
expect_deny("home path in an added line", "git push origin main", org, '"/home/alice" (home path)')
reset(org)

commit(org, "Name a dependency", {"doc.md": "It builds on alice-lib."})
expect_allow("an allowedNames entry for the owner (keys match in any case)", "git push", org)
reset(org)

commit(org, "Name another repository", {"doc.md": "It builds on alice-app."})
expect_deny("an organization repository names no other repository of the account", "git push", org,
            '"alice-app" (repository name)')
reset(org)

expect_deny("an organization without an allowedNames entry",
            "gh pr create -R other-org/tool --title x --body 'Uses alice-lib'", org, '"alice-lib"')
expect_allow("an allowedNames entry for one repository",
             "gh pr create -R other-org/docs --title x --body 'Uses alice-app'", org)
expect_deny("that entry covers only its repository",
            "gh pr create -R other-org/tool --title x --body 'Uses alice-app'", org, '"alice-app"')

commit(org, "Mention alice, alice-desktop-10 and xalice-lib")
expect_allow("whole words only, and the bare account name passes", "git push", org)
reset(org)

commit(org, "Add a record", {"record.json": '{"usage": "run it\\notes-tool.txt"}'})
expect_allow("a term whose first letter ends an escape sequence", "git push", org)
reset(org)

commit(org, "Add a record", {"record.json": '{"usage": "run notes-tool"}'})
expect_deny("the same term as a word", "git push", org, '"notes-tool" (repository name)')
reset(org)

commit(org, "Reach the VM at alice-desktop-1-vm.local")
expect_deny("a hostname running on into a longer hyphenated name", "git push", org,
            '"alice-desktop-1" (hostname)')
reset(org)

commit(org, "Build alice-desktop-1-alice-desktop-1-toplevel")
expect_deny("a hostname repeated in one hyphenated name", "git push", org,
            '"alice-desktop-1" (hostname)')
reset(org)

commit(org, "Deploy colmenaHive-alice-desktop-1-alice-desktop-1")
expect_deny("a hostname right after a hyphen", "git push", org, '"alice-desktop-1" (hostname)')
reset(org)

commit(org, "Mention x-alice-desktop-10, xalice-desktop-1, x_alice-desktop-1, alice-desktop-1x,"
       " x-xalice-lib and alice-lib_x")
expect_allow("a term run into a letter, digit or underscore still passes, after a hyphen too",
             "git push", org)
reset(org)

commit(org, "Fix a typo", env={"GIT_AUTHOR_EMAIL": "alice.private@example.net"})
expect_deny("personal email in the author line", "git push", org, "author")
reset(org)

commit(org, "Fix a typo")
expect_allow("the allowed author identity passes", "git push", org)
reset(org)

commit(org, "Add a package", {"pkg.el": ";; Author: Alice Example <alice@example.org>"})
expect_allow("the allowed identity in an author header of a file", "git push", org)
reset(org)

commit(org, "Add a contact", {"doc.md": "Write to alice@example.org."})
expect_deny("the same email elsewhere in a file", "git push", org,
            '"alice@example.org" (email address)')
reset(org)

commit(app, "Bump alice-lib", {"doc.md": "Uses alice-lib."})
expect_allow("a repository names its flake.lock dependency and itself (alice-app)", "git push", app)
reset(app)

commit(app, "Configure alice-desktop-1", {"host.nix": "networking.hostName = \"alice-desktop-1\";"})
expect_allow("an allowedNames entry lets one repository name a term", "git push", app)
reset(app)

commit(app, "Configure alice-desktop-1", {"host.nix": "home = \"/home/alice\";"})
expect_deny("the other terms still apply to that repository", "git push", app, '"/home/alice" (home path)')
reset(app)

expect_deny("the term stays banned in other repositories of the account",
            "gh pr create -R alice/alice-lib --title x --body 'on alice-desktop-1'", org, '"alice-desktop-1"')

commit(app, "Borrow from alice-secret-tool")
expect_deny("a repository names an account repository it does not depend on", "git push", app,
            '"alice-secret-tool"')
reset(app)

commit(app2, "Test against alice-secret-tool")
expect_allow("a nested flake.lock counts as a dependency, and a banned name it starts with"
             " (alice-secret) does not match inside it", "git push origin main", app2)
reset(app2)

commit(app2, "Test against x-alice-secret-tool")
expect_allow("an allowed name after a hyphen, and a banned name it ends with (secret-tool)"
             " does not match inside it", "git push origin main", app2)
reset(app2)

commit(app2, "Test against x-secret-tool")
expect_deny("the banned name that ends it on its own, after a hyphen", "git push origin main", app2,
            '"secret-tool" (repository name)')
reset(app2)

commit(app2, "Test against alice-secret")
expect_deny("the shorter banned name on its own", "git push origin main", app2,
            '"alice-secret" (repository name)')
reset(app2)

commit(workspace, "Deploy to alice-desktop-1 from alice-secret-tool")
expect_allow("an exempt repository is not checked", "git push", workspace)
reset(workspace)

commit(local, "Deploy to alice-desktop-1")
expect_allow("a local remote is not checked", "git push origin main", local)

expect_allow("a git command that is not a push", "git commit -m 'push alice-desktop-1 later'", org)
expect_allow("no push or gh at all", "ls -la", org)

# --- gh writes in the command
expect_deny("gh pr create --body with a hostname",
            "gh pr create -R some-org/tool --title 'Add x' --body 'Tested on alice-desktop-1.'", org,
            '"alice-desktop-1" (hostname)', "body", "some-org/tool")
expect_deny("gh pr create title, repository from the checkout",
            "gh pr create --title 'Port alice-secret-tool' --body ok", org, "title", "some-org/tool")
expect_allow("gh pr create with clean text",
            "gh pr create -R some-org/tool --title 'Add x' --body 'Tested on a workstation.'", org)
expect_allow("gh pr create to an exempt repository",
            "gh pr create -R alice/alice-workspace --body 'alice-desktop-1'", org)
expect_allow("gh pr create naming a dependency of the target, read from its checkout",
            "gh pr create --title 'Bump alice-lib' --body ok", app)
expect_deny("gh issue comment to a third-party repository",
            "gh issue comment 5 --repo NixOS/nixpkgs --body 'see alice-app'", org, '"alice-app"')

body = os.path.join(WORK, "body.md")
with open(body, "w") as handle:
    handle.write("Summary\n\nVerified with /home/alice/checkout.\n")
expect_deny("gh pr edit --body-file", f"gh pr edit 3 -R some-org/tool --body-file {body}", org,
            '"/home/alice"', "body file")
expect_deny("gh pr comment -F with a PR URL as the target",
            f"gh pr comment https://github.com/some-org/tool/pull/3 -F {body}", WORK, "some-org/tool")
expect_deny("heredoc written to a file, then --body-file",
            "cat > /tmp/b.md <<'EOF'\nRan on alice-desktop-1\nEOF\ngh pr create -R some-org/tool -t x -F /tmp/b.md",
            org, '"alice-desktop-1"')
expect_deny("heredoc on standard input", "gh pr create -R some-org/tool -t x -F - <<EOF\nalice-secret-tool\nEOF", org,
            '"alice-secret-tool"')
expect_deny("a body file that does not exist", "gh pr create -R some-org/tool -t x -F /nonexistent/b.md", org,
            "cannot check")
expect_deny("gh api writing a body field",
            "gh api repos/some-org/tool/issues/1/comments -f body='from alice-desktop-1'", org,
            '"alice-desktop-1"', "field body")
expect_deny("gh api reading a body field from a file",
            f"gh api -X PATCH repos/some-org/tool/pulls/1 -F body=@{body}", org, '"/home/alice"')
expect_allow("gh api read", "gh api repos/some-org/tool/pulls/1 --jq .body", org)
expect_allow("gh pr view", "gh pr view 1 -R some-org/tool", org)

# --- scripts the command runs
script = os.path.join(WORK, "publish.sh")
with open(script, "w") as handle:
    handle.write(f"set -e\nD={WORK}\n# comment naming alice-desktop-1\n"
                 f"gh pr create -R some-org/tool --title 'Add x' --body-file \"$D/body.md\"\n")
expect_deny("a script's gh call, through a variable", f"bash {script}", org, '"/home/alice"', "script")
with open(script, "w") as handle:
    handle.write("cd /tmp\ngit push --no-verify origin main\n")
expect_deny("a script that skips the pre-push hook", f"bash {script}", org, "--no-verify")
with open(script, "w") as handle:
    handle.write("gh pr create -R some-org/tool --title 'Add x' --body '# Summary\n\nclean'\n")
expect_allow("a clean script, markdown heading in a quoted body", f"bash {script}", org)

# --- pre-push hook
commit(org, "Port the module from alice-secret-tool")
result = pre_push(org, "https://github.com/some-org/tool")
if result.returncode == 0 or "alice-secret-tool" not in result.stderr:
    FAILURES.append(f"pre-push leak: exit {result.returncode} {result.stderr}")
else:
    print("ok deny  pre-push with a repository name")
reset(org)
commit(org, "Add a generic feature")
result = pre_push(org, "https://github.com/some-org/tool")
if result.returncode != 0:
    FAILURES.append(f"pre-push clean: exit {result.returncode} {result.stderr}")
else:
    print("ok allow pre-push clean")

# --- the matcher, every occurrence (the hook reports a term once per place)
loader = importlib.machinery.SourceFileLoader("claude_leak_guard",
                                              os.path.join(PACKAGE, "bin", "claude-leak-guard"))
guard = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(guard)
with open(POLICY) as handle:
    matcher = guard.Policy(json.load(handle)).matcher("some-org/tool")
for text, want in [
    ("alice-desktop-1-alice-desktop-1-toplevel", ["alice-desktop-1", "alice-desktop-1"]),
    ("colmenaHive-alice-desktop-1-alice-desktop-1", ["alice-desktop-1", "alice-desktop-1"]),
    ("x-alice-desktop-10 xalice-desktop-1 x_alice-desktop-1 alice-desktop-1x x-xalice-lib", []),
    ("run it\\notes-tool", []),
]:
    got = [term for term, _ in matcher.find(text)]
    if got != want:
        FAILURES.append(f"matcher on {text!r}: {got}, expected {want}")
    else:
        print(f"ok match {text!r} -> {got}")

# --- malformed input
result = subprocess.run([HOOK, "--policy", POLICY, "hook"], input="not json",
                        capture_output=True, text=True, env=ENV, check=False)
if result.returncode != 0 or result.stdout:
    FAILURES.append("non-JSON input should pass silently")

if FAILURES:
    print("\n".join(FAILURES), file=sys.stderr)
    sys.exit(1)
print("all leak-guard cases passed")
