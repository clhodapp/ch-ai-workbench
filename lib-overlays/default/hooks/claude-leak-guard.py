# SPDX-License-Identifier: MIT
"""Keep the names of a private setup out of what an agent publishes.

The policy (a JSON file the home-manager module renders) holds:

  account           the GitHub account whose repositories are named
  repoNames         the names of that account's repositories
  terms             category -> words that never leave the exempt repos
                    (hostnames, home paths, personal email addresses, ...)
  exemptRepos       OWNER/REPO entries that may name all of it
  allowedIdentities names and email addresses allowed in the author and
                    committer of a commit
  allowedNames      OWNER or OWNER/REPO -> repository names of `account`
                    and words of `terms` that the repositories it covers
                    may name

The rules, for a target repository OWNER/REPO:

  - an exempt repository is not checked;
  - a repository of `account` may name itself and the repositories it
    depends on (every node of the account in any flake.lock of its
    tree, direct or transitive, at the commit being published), never
    the other repositories of the account;
  - any other repository, whether it belongs to an organization, a
    third party or is a fork, names none of the account's repositories;
  - an `allowedNames` entry for the target's owner or for the target
    lets the target name the repository names and terms it lists;
  - the `terms` are banned everywhere but the exempt repositories.

Matching is whole-word and case-insensitive: a term starts after a
character that is not a letter, digit, `_` or backslash, and ends before
one that is not a letter, digit or `_` (see Matcher).

Subcommands:

  hook       PreToolUse hook on Bash (payload on stdin): a `git push`
             in the command, and a `gh` call in the command or in a
             script the command runs that writes a pull request, issue,
             comment, release or API body.
  pre-push   git pre-push hook: `pre-push <remote> <url>`, ref updates
             on stdin.
  scan-text  audit text on stdin for --target.
  scan-git   audit the history of --git-dir (all branches and tags)
             for --target.
  refresh-repo-names
             write the repository names of --account to --out, through
             `gh repo list`. Forks are left out, since a fork carries
             the name of its upstream project.
"""

import json
import os
import re
import shlex
import subprocess
import sys

MAX_FINDINGS = 20
MAX_SCRIPT_BYTES = 1 << 20


# ---------------------------------------------------------------- policy


class Policy:
    def __init__(self, data):
        self.account = data.get("account", "").lower()
        self.repo_names = sorted({n for n in data.get("repoNames", []) if n})
        self.terms = {k: sorted(set(v)) for k, v in data.get("terms", {}).items() if v}
        self.exempt = {r.lower() for r in data.get("exemptRepos", [])}
        self.allowed_identities = [i for i in data.get("allowedIdentities", []) if i]
        self.allowed_names = {
            k.lower(): {n.lower() for n in v} for k, v in data.get("allowedNames", {}).items()
        }

    def without_identities(self, text):
        for allowed in self.allowed_identities:
            text = re.sub(re.escape(allowed), " ", text, flags=re.IGNORECASE)
        return text

    def is_exempt(self, target):
        return target is not None and target.lower() in self.exempt

    def owns(self, target):
        return bool(target) and target.lower().split("/")[0] == self.account

    def matcher(self, target, deps=()):
        """The Matcher for `target` (OWNER/REPO, or None when unknown)."""
        allowed = {d.lower() for d in deps}
        if self.owns(target):
            allowed.add(target.lower().split("/", 1)[1])
        if target:
            allowed |= self.allowed_names.get(target.lower().split("/")[0], set())
            allowed |= self.allowed_names.get(target.lower(), set())
        categories = {}
        for category, words in self.terms.items():
            for word in words:
                categories[word.lower()] = None if word.lower() in allowed else category
        for name in self.repo_names:
            categories.setdefault(
                name.lower(), None if name.lower() in allowed else "repository name"
            )
        return Matcher(categories)


class Matcher:
    """Whole-word, case-insensitive matching of `categories` (term ->
    category). A hyphen bounds a term on either side, so a term
    matches as a whole part of a hyphenated name ("laptop-1" matches
    in "laptop-1-vm", "my-laptop-1" and "laptop-1-laptop-1-vm"). A
    letter, digit or underscore does not bound a term ("laptop-1" does
    not match in "laptop-10" or "xlaptop-1"). A term right after a
    backslash does not match, since its first letter may end an escape
    ("notes" in the JSON string "a\\notes"). A term whose category is
    None is allowed: it is matched, so that a banned term at its start
    or end does not match inside it, and then skipped. Matches do not
    overlap and the earliest start wins, so an allowed term takes its
    whole span before a banned term that ends it can match."""

    def __init__(self, categories):
        self.categories = categories
        self.regex = None
        if any(c is not None for c in categories.values()):
            alternation = "|".join(
                re.escape(str(t)) for t in sorted(categories, key=len, reverse=True)
            )
            self.regex = re.compile(
                rf"(?<![\\A-Za-z0-9_])(?:{alternation})(?![A-Za-z0-9_])", re.IGNORECASE
            )

    def find(self, text):
        if self.regex is None or not text:
            return []
        found = []
        for m in self.regex.finditer(text):
            category = self.categories[m.group(0).lower()]
            if category is not None:
                found.append((m.group(0), category))
        return found


class Findings:
    def __init__(self):
        self.items = []
        self.seen = set()

    def add(self, term, category, where):
        key = (term.lower(), where)
        if key not in self.seen:
            self.seen.add(key)
            self.items.append((term, category, where))

    def scan(self, matcher, text, where):
        for term, category in matcher.find(text):
            self.add(term, category, where)

    def __bool__(self):
        return bool(self.items)


# ---------------------------------------------------------------- repos


GITHUB_URL = re.compile(
    r"^(?:https?://(?:[^@/]+@)?github\.com/|(?:ssh://)?(?:[^@/]+@)?github\.com[:/])"
    r"([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?$"
)
REPO_IN_TEXT = re.compile(r"github\.com[/:]([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?(?:[/?#]|$)")


def repo_of_url(url):
    """OWNER/REPO of a GitHub URL, "" for a local remote, None otherwise."""
    if url is None:
        return None
    url = url.strip()
    m = GITHUB_URL.match(url)
    if m:
        return f"{m.group(1)}/{m.group(2)}"
    if url.startswith(("/", "./", "../", "file://")) or not re.search(r"[:@]", url):
        return ""
    return None


def repo_of_gh_arg(value):
    """OWNER/REPO of a gh --repo value ([HOST/]OWNER/REPO or a URL)."""
    value = (value or "").strip()
    if "://" in value or value.startswith("git@"):
        return repo_of_url(value) or None
    parts = [p for p in value.split("/") if p]
    return f"{parts[-2]}/{parts[-1]}" if len(parts) >= 2 else None


def git(args, cwd, stdin=None, check=True, timeout=None):
    result = subprocess.run(
        ["git", *args],
        cwd=cwd,
        input=stdin,
        capture_output=True,
        text=True,
        errors="replace",
        timeout=timeout,
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
        check=False,
    )
    if check and result.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)}: {result.stderr.strip()}")
    return result


def lock_deps(account, lock_texts):
    """Repository names of `account` among the nodes of flake.lock files."""
    deps = set()
    for text in lock_texts:
        try:
            nodes = json.loads(text).get("nodes", {})
        except (ValueError, AttributeError):
            continue
        for node in nodes.values():
            for spec in (node.get("locked"), node.get("original")):
                if not isinstance(spec, dict):
                    continue
                if str(spec.get("owner", "")).lower() == account and spec.get("repo"):
                    deps.add(str(spec["repo"]).lower())
                m = REPO_IN_TEXT.search(str(spec.get("url", "")))
                if m and m.group(1).lower() == account:
                    deps.add(m.group(2).lower())
    return deps


def deps_at(policy, git_dir, rev):
    """Dependencies of the tree at `rev` in a local repository."""
    listing = git(["ls-tree", "-r", "-z", "--name-only", rev], git_dir, check=False)
    if listing.returncode != 0:
        return set()
    texts = []
    for path in listing.stdout.split("\0"):
        if path == "flake.lock" or path.endswith("/flake.lock"):
            shown = git(["show", f"{rev}:{path}"], git_dir, check=False)
            if shown.returncode == 0:
                texts.append(shown.stdout)
    return lock_deps(policy.account, texts)


def deps_remote(policy, target, cwd):
    """Dependencies of `target` at its default branch: read from the
    checkout at `cwd` when that is a clone of the target, else through
    `gh api`."""
    if cwd and os.path.isdir(cwd):
        for remote in git(["remote"], cwd, check=False).stdout.split():
            url = git(["remote", "get-url", remote], cwd, check=False).stdout.strip()
            if (repo_of_url(url) or "").lower() == target.lower():
                return deps_at(policy, cwd, "HEAD")
    try:
        tree = subprocess.run(
            ["gh", "api", f"repos/{target}/git/trees/HEAD?recursive=1",
             "--jq", '.tree[] | select(.type == "blob") | .path'],
            capture_output=True, text=True, timeout=20, check=False,
        )
        if tree.returncode != 0:
            return set()
        texts = []
        for path in tree.stdout.split("\n"):
            if path == "flake.lock" or path.endswith("/flake.lock"):
                blob = subprocess.run(
                    ["gh", "api", f"repos/{target}/contents/{path}",
                     "-H", "Accept: application/vnd.github.raw"],
                    capture_output=True, text=True, timeout=20, check=False,
                )
                if blob.returncode == 0:
                    texts.append(blob.stdout)
        return lock_deps(policy.account, texts)
    except (OSError, subprocess.SubprocessError):
        return set()


# ---------------------------------------------------------------- git history


def scan_commits(policy, matcher, git_dir, revs, excludes, findings):
    """Scan the commits reachable from `revs` and not from `excludes`:
    the message, author and committer of each, and each line its diff
    adds. A merge commit contributes its message and identities."""
    rev_input = "\n".join([*revs, "--not", *excludes]) + "\n"
    meta = git(
        ["log", "--stdin", "-z", "--format=%H%x1f%an <%ae>%x1f%cn <%ce>%x1f%B"],
        git_dir, stdin=rev_input,
    ).stdout
    count = 0
    for record in meta.split("\0"):
        if not record.strip():
            continue
        count += 1
        sha, author, committer, message = (record.lstrip("\n").split("\x1f", 3) + ["", "", ""])[:4]
        short = sha[:12]
        for role, ident in (("author", author), ("committer", committer)):
            findings.scan(matcher, policy.without_identities(ident), f"commit {short} {role}")
        findings.scan(matcher, message, f"commit {short} message")
    if count == 0 or matcher.regex is None:
        return count
    diff = subprocess.Popen(
        ["git", "log", "--stdin", "--format=\x1eC%H", "-p", "-U0", "--no-color",
         "--no-ext-diff", "--no-textconv", "--no-renames"],
        cwd=git_dir, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        errors="replace",
    )
    assert diff.stdin is not None and diff.stdout is not None
    diff.stdin.write(rev_input)
    diff.stdin.close()
    short, path = "", ""
    for line in diff.stdout:
        if line.startswith("\x1eC"):
            short, path = line[2:14], ""
        elif line.startswith("diff --git "):
            path = line.rstrip("\n").rsplit(" b/", 1)[-1]
        elif line.startswith("+++ "):
            if line.startswith("+++ b/"):
                path = line[6:].rstrip("\n")
        elif line.startswith("+"):
            added = line[1:]
            if AUTHOR_HEADER.match(added):
                added = policy.without_identities(added)
            for term, category in matcher.find(added):
                findings.add(term, category, f"commit {short} file {path}")
    diff.wait()
    return count


ZERO = re.compile(r"^0+$")
# An author, maintainer or copyright header line of a source file (an
# Emacs package header, a license notice), where the allowed identities
# may appear.
AUTHOR_HEADER = re.compile(r"^\W*(?:Author|Authors|Maintainer|Copyright)\b", re.IGNORECASE)


def check_push(policy, git_dir, remote, url, updates, findings, ls_remote=False):
    """Scan the ref updates [(local_sha, remote_sha or None)] of a push
    to `remote` (a remote name or a URL) at `url`; returns the target."""
    target = repo_of_url(url)
    if target == "" or policy.is_exempt(target):
        return target
    excludes = []
    if remote and remote != url:
        tracking = git(["for-each-ref", "--format=%(objectname)", f"refs/remotes/{remote}/"], git_dir, check=False)
        if tracking.stdout.strip():
            excludes.append(f"--remotes={remote}")
    known = [r for _, r in updates if r and not ZERO.match(r)]
    if not excludes and not known and ls_remote:
        try:
            listed = git(["ls-remote", url], git_dir, check=False, timeout=20)
            known = [line.split()[0] for line in listed.stdout.splitlines() if line.strip()]
        except subprocess.TimeoutExpired:
            known = []
    for sha in known:
        if git(["cat-file", "-e", f"{sha}^{{commit}}"], git_dir, check=False).returncode == 0:
            excludes.append(sha)
    for local, _ in updates:
        if not local or ZERO.match(local):
            continue
        deps = deps_at(policy, git_dir, local) if policy.owns(target) else set()
        scan_commits(policy, policy.matcher(target, deps), git_dir, [local], excludes, findings)
    return target


# ---------------------------------------------------------------- shell parsing


HEREDOC = re.compile(r"(?<!<)<<(-?)[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")
HEREDOC_WORD = re.compile(r"__LEAK_GUARD_HEREDOC_(\d+)__")
ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.DOTALL)
VAR = re.compile(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))")
CAT_SUBST = re.compile(r"\$\(\s*cat\s+([^()|;&]+?)\s*\)")
OPERATOR_CHARS = set(";&|()\n")


def heredoc_placeholder(pending, first):
    """A re.sub replacement that records each heredoc operator of a line
    in `pending` and numbers its placeholder from `first`."""

    def replace(m):
        pending.append((m.group(1) == "-", m.group(3)))
        return f" __LEAK_GUARD_HEREDOC_{first + len(pending) - 1}__ "

    return replace


def extract_heredocs(text):
    """Replace each heredoc operator with a placeholder word and cut its
    body out of the text; returns (text, bodies)."""
    lines = text.split("\n")
    out, bodies, i = [], [], 0
    while i < len(lines):
        pending = []
        out.append(HEREDOC.sub(heredoc_placeholder(pending, len(bodies)), lines[i]))
        i += 1
        for strip_tabs, delim in pending:
            body = []
            while i < len(lines):
                candidate = lines[i].lstrip("\t") if strip_tabs else lines[i]
                i += 1
                if candidate == delim:
                    break
                body.append(candidate)
            bodies.append("\n".join(body) + "\n")
    return "\n".join(out), bodies


def strip_comments(text):
    """Drop shell comments: a `#` that starts a word outside quotes, up
    to the end of its line."""
    out, quote, i, n = [], None, 0, len(text)
    while i < n:
        c = text[i]
        if quote == "'":
            out.append(c)
            if c == "'":
                quote = None
        elif quote == '"':
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 1
            elif c == '"':
                quote = None
        elif c == "\\" and i + 1 < n:
            out.append(c + text[i + 1])
            i += 1
        elif c in "'\"":
            quote = c
            out.append(c)
        elif c == "#" and (i == 0 or text[i - 1] in " \t\n;&|()"):
            while i < n and text[i] != "\n":
                i += 1
            continue
        else:
            out.append(c)
        i += 1
    return "".join(out)


def tokenize(text):
    """Split shell text into simple commands (lists of words)."""
    text = strip_comments(re.sub(r"\\\n", " ", text))
    lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|()<>\n")
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    lexer.commenters = ""
    commands, current = [], []
    for token in lexer:
        if token and set(token) <= OPERATOR_CHARS:
            if current:
                commands.append(current)
            current = []
        else:
            current.append(token)
    if current:
        commands.append(current)
    return commands


class Shell:
    """Just enough of a shell to follow `cd`, assignments and the files
    heredocs write, across the commands of one Bash call or script."""

    def __init__(self, cwd, variables=None, files=None):
        self.cwd = cwd
        self.vars = dict(variables or {})
        self.files = files if files is not None else {}

    def expand(self, word):
        def cat(m):
            text = self.read(self.path(self.expand(m.group(1).strip().strip("'\""))))
            return text if text is not None else m.group(0)

        def var(m):
            name = m.group(1) or m.group(2)
            if name in self.vars:
                return self.vars[name]
            if name in ("HOME", "TMPDIR", "USER") and name in os.environ:
                return os.environ[name]
            return m.group(0)

        return VAR.sub(var, CAT_SUBST.sub(cat, word))

    @staticmethod
    def resolved(word):
        return "$" not in word and "`" not in word

    def path(self, value):
        if value.startswith("~/"):
            value = os.path.join(os.environ.get("HOME", "/"), value[2:])
        return os.path.normpath(os.path.join(self.cwd or "/", value))

    def read(self, path):
        if path in self.files:
            return self.files[path]
        try:
            with open(path, "r", errors="replace") as handle:
                return handle.read(MAX_SCRIPT_BYTES)
        except OSError:
            return None


def split_redirections(words, heredocs):
    """Return (argv, stdin_text, stdin_file, stdout_file)."""
    argv, stdin_text, stdin_file, stdout_file = [], None, None, None
    i = 0
    while i < len(words):
        w = words[i]
        m = HEREDOC_WORD.fullmatch(w)
        nxt = words[i + 1] if i + 1 < len(words) else None
        if m:
            stdin_text = heredocs[int(m.group(1))]
        elif w == "<" and nxt is not None:
            stdin_file, i = nxt, i + 1
        elif w in (">", ">>", ">|") and nxt is not None:
            stdout_file, i = nxt, i + 1
        elif re.fullmatch(r"\d+", w) and nxt in (">", ">>", "<"):
            pass
        elif w in (">&", "<&", "&>") and nxt is not None:
            i += 1
        else:
            argv.append(w)
        i += 1
    return argv, stdin_text, stdin_file, stdout_file


def strip_prefix(argv, shell):
    """Drop leading assignments and `env`, `command`, `exec` and the
    like; record the assignments of a command that is only those."""
    env, i = {}, 0
    while i < len(argv):
        m = ASSIGN.match(argv[i])
        if m:
            env[m.group(1)] = shell.expand(m.group(2))
        elif argv[i] not in ("env", "command", "exec", "time", "nohup", "builtin", "export", "local"):
            break
        i += 1
    rest = argv[i:]
    if not rest:
        shell.vars.update(env)
    return rest, env


# ---------------------------------------------------------------- gh


TEXT_FLAGS = {
    "pr": {"-b": "body", "--body": "body", "-t": "title", "--title": "title", "--subject": "subject"},
    "issue": {"-b": "body", "--body": "body", "-t": "title", "--title": "title"},
    "release": {"-n": "notes", "--notes": "notes", "-t": "title", "--title": "title"},
}
FILE_FLAGS = {
    "pr": {"-F": "body file", "--body-file": "body file"},
    "issue": {"-F": "body file", "--body-file": "body file"},
    "release": {"-F": "notes file", "--notes-file": "notes file"},
}
WRITE_VERBS = {
    "pr": {"create", "edit", "comment", "review", "merge"},
    "issue": {"create", "edit", "comment"},
    "release": {"create", "edit"},
}
API_VALUE_FLAGS = {
    "-X", "--method", "-f", "--raw-field", "-F", "--field", "--input", "-H", "--header",
    "-q", "--jq", "-t", "--template", "--hostname", "--cache", "-p", "--preview",
}
PATH_REPO = re.compile(r"^/?repos/([^/]+)/([^/?]+)")


class Unverifiable(Exception):
    pass


def split_flag(word):
    if word.startswith("--") and "=" in word:
        flag, value = word.split("=", 1)
        return flag, value
    return word, None


def gh_write(argv, shell, env, stdin_text, stdin_file):
    """For a gh call that writes text to GitHub, return
    (target, [(label, text)]); None for any other gh call."""
    args = argv[1:]
    repo = env.get("GH_REPO") or shell.vars.get("GH_REPO")
    while args and args[0].startswith("-"):
        if args[0] in ("-R", "--repo") and len(args) > 1:
            repo, args = args[1], args[2:]
        else:
            args = args[1:]
    if not args:
        return None
    group, texts = args[0], []

    def stdin_content(label):
        if stdin_text is not None:
            return stdin_text
        if stdin_file is not None:
            content = shell.read(shell.path(shell.expand(stdin_file)))
            if content is not None:
                return content
        raise Unverifiable(f"the {label} comes from standard input, which the guard cannot read")

    def file_content(value, label):
        value = shell.expand(value)
        if value == "-":
            return stdin_content(label)
        if not shell.resolved(value):
            raise Unverifiable(f"the {label} path {value!r} holds a variable the guard cannot resolve")
        content = shell.read(shell.path(value))
        if content is None:
            raise Unverifiable(f"the {label} {value!r} does not exist yet or cannot be read")
        return content

    if group in WRITE_VERBS:
        if len(args) < 2 or args[1] not in WRITE_VERBS[group]:
            return None
        rest = args[2:]
        text_flags, file_flags = TEXT_FLAGS[group], FILE_FLAGS[group]
        i = 0
        while i < len(rest):
            flag, value = split_flag(rest[i])
            if (flag in text_flags or flag in file_flags or flag in ("-R", "--repo")) and value is None:
                if i + 1 >= len(rest):
                    break
                value, i = rest[i + 1], i + 1
            if flag in ("-R", "--repo"):
                repo = shell.expand(value)
            elif flag in text_flags:
                texts.append((text_flags[flag], shell.expand(value)))
            elif flag in file_flags:
                texts.append((file_flags[flag], file_content(value, file_flags[flag])))
            elif not flag.startswith("-") and repo is None:
                m = REPO_IN_TEXT.search(flag)
                if m:
                    repo = f"{m.group(1)}/{m.group(2)}"
            i += 1
        target = repo_of_gh_arg(shell.expand(repo)) if repo else cwd_repo(shell.cwd)
        return target, texts

    if group == "api":
        rest = args[1:]
        method, path, fields, inputs = None, None, [], []
        i = 0
        while i < len(rest):
            flag, value = split_flag(rest[i])
            if flag in API_VALUE_FLAGS:
                if value is None:
                    if i + 1 >= len(rest):
                        break
                    value, i = rest[i + 1], i + 1
                if flag in ("-X", "--method"):
                    method = value.upper()
                elif flag in ("-f", "--raw-field"):
                    fields.append(("raw", value))
                elif flag in ("-F", "--field"):
                    fields.append(("typed", value))
                elif flag == "--input":
                    inputs.append(value)
            elif not flag.startswith("-") and path is None:
                path = shell.expand(flag)
            i += 1
        if method is None:
            method = "POST" if (fields or inputs) else "GET"
        if method == "GET":
            return None
        for kind, field in fields:
            key, _, value = field.partition("=")
            if kind == "typed" and value.startswith("@"):
                texts.append((f"field {key}", file_content(value[1:], f"field {key} file")))
            else:
                texts.append((f"field {key}", shell.expand(value)))
        for value in inputs:
            texts.append(("input", file_content(value, "input")))
        if path == "graphql":
            if not any("mutation" in t.lower() for _, t in texts):
                return None
            return None, texts
        m = PATH_REPO.match(path or "")
        return (f"{m.group(1)}/{m.group(2)}" if m else None), texts
    return None


def cwd_repo(cwd):
    """The repository gh resolves from `cwd`: its upstream, github or
    origin remote, in that order; None when there is none."""
    if not cwd or not os.path.isdir(cwd):
        return None
    remotes = git(["remote"], cwd, check=False).stdout.split()
    for name in ("upstream", "github", "origin", *remotes):
        if name in remotes:
            target = repo_of_url(git(["remote", "get-url", name], cwd, check=False).stdout.strip())
            if target:
                return target
    return None


# ---------------------------------------------------------------- git push


PUSH_VALUE_FLAGS = {"-o", "--push-option", "--receive-pack", "--exec", "--repo"}


def parse_push(argv, shell):
    """For `git [globals] push ...`, return (dir, remote, refspecs, flags)."""
    i, cwd = 1, shell.cwd
    while i < len(argv) and argv[i].startswith("-"):
        if argv[i] == "-C" and i + 1 < len(argv):
            cwd = shell.path(shell.expand(argv[i + 1]))
            i += 2
        elif argv[i] in ("-c", "--git-dir", "--work-tree", "--namespace") and i + 1 < len(argv):
            i += 2
        else:
            i += 1
    if i >= len(argv) or argv[i] != "push":
        return None
    positional, flags = [], set()
    j = i + 1
    while j < len(argv):
        w = argv[j]
        if w.startswith("-"):
            name = w.split("=", 1)[0]
            flags.add(name)
            if name in PUSH_VALUE_FLAGS and "=" not in w:
                j += 1
        else:
            positional.append(shell.expand(w))
        j += 1
    remote = positional[0] if positional else None
    return cwd, remote, positional[1:], flags


def resolve_push(cwd, remote, refspecs, flags):
    """Return (remote name or URL, push URL, [local commit])."""
    branch = git(["symbolic-ref", "--quiet", "--short", "HEAD"], cwd, check=False).stdout.strip()
    if remote is None:
        keys = [f"branch.{branch}.pushRemote", "remote.pushDefault", f"branch.{branch}.remote"] if branch else ["remote.pushDefault"]
        for key in keys:
            value = git(["config", "--get", key], cwd, check=False).stdout.strip()
            if value:
                remote = value
                break
        remote = remote or "origin"
    got = git(["remote", "get-url", "--push", remote], cwd, check=False)
    url = got.stdout.strip() if got.returncode == 0 else remote
    if "--delete" in flags or "-d" in flags:
        return remote, url, []
    sources = []
    if flags & {"--all", "--branches", "--mirror"}:
        sources += git(["for-each-ref", "--format=%(objectname)", "refs/heads/"], cwd).stdout.split()
    if flags & {"--tags", "--mirror"}:
        sources += git(["for-each-ref", "--format=%(objectname)", "refs/tags/"], cwd).stdout.split()
    for spec in refspecs:
        src = spec.lstrip("+").split(":", 1)[0]
        if src:
            sources.append(src)
    if not sources and not refspecs:
        sources.append("HEAD")
    shas = []
    for src in sources:
        sha = git(["rev-parse", "--verify", "--quiet", f"{src}^{{commit}}"], cwd, check=False).stdout.strip()
        if sha:
            shas.append(sha)
    return remote, url, shas


# ---------------------------------------------------------------- hook


SCRIPT_RUNNERS = {"bash", "sh", "zsh", "source", "."}


def script_paths(argv, shell):
    """The files a command runs as shell scripts."""
    if argv[0] in SCRIPT_RUNNERS:
        for w in argv[1:]:
            if not w.startswith("-"):
                return [shell.path(shell.expand(w))]
        return []
    if "/" in argv[0] and argv[0].endswith((".sh", ".bash")):
        return [shell.path(shell.expand(argv[0]))]
    return []


def analyse(policy, text, shell, findings, depth=0, origin="command"):
    """Walk the commands of `text`, checking pushes and gh writes."""
    text, heredocs = extract_heredocs(text)
    for words in tokenize(text):
        argv, stdin_text, stdin_file, stdout_file = split_redirections(words, heredocs)
        argv, env = strip_prefix(argv, shell)
        if not argv:
            continue
        cmd = argv[0]
        if cmd == "cd":
            target = shell.expand(argv[1]) if len(argv) > 1 else os.environ.get("HOME", "/")
            if shell.resolved(target) and target != "-":
                shell.cwd = shell.path(target)
        elif cmd in ("cat", "tee") and stdin_text is not None and (stdout_file or len(argv) > 1):
            outputs = [stdout_file] if stdout_file else []
            if cmd == "tee":
                outputs += [w for w in argv[1:] if not w.startswith("-")]
            for out in outputs:
                shell.files[shell.path(shell.expand(out))] = stdin_text
        elif cmd == "git":
            check_git_push(policy, argv, shell, findings, depth, origin)
        elif cmd == "gh":
            check_gh(policy, argv, shell, env, stdin_text, stdin_file, findings, origin)
        elif depth == 0:
            for path in script_paths(argv, shell):
                content = shell.read(path)
                if content is not None and re.search(r"\bgh\b|\bpush\b", content):
                    inner = Shell(shell.cwd, shell.vars, shell.files)
                    analyse(policy, content, inner, findings, depth=1, origin=f"script {path}")


def check_git_push(policy, argv, shell, findings, depth, origin):
    push = parse_push(argv, shell)
    if push is None:
        return
    cwd, remote, refspecs, flags = push
    if depth > 0:
        # A push inside a script reaches the pre-push hook with its exact
        # ref updates; here only the switch that skips that hook is refused.
        if "--no-verify" in flags:
            findings.add("--no-verify", "skipped pre-push check", f"git push in {origin}")
        return
    if not cwd or not os.path.isdir(cwd):
        return
    name, url, shas = resolve_push(cwd, remote, refspecs, flags)
    check_push(policy, cwd, name, url, [(s, None) for s in shas], findings, ls_remote=True)


def check_gh(policy, argv, shell, env, stdin_text, stdin_file, findings, origin):
    try:
        write = gh_write(argv, shell, env, stdin_text, stdin_file)
    except Unverifiable as error:
        findings.add("(unverifiable)", str(error), f"gh call in {origin}")
        return
    if write is None:
        return
    target, texts = write
    if policy.is_exempt(target):
        return
    deps = deps_remote(policy, target, shell.cwd) if policy.owns(target) else set()
    matcher = policy.matcher(target, deps)
    verb = " ".join(w for w in argv[1:3] if not w.startswith("-"))
    for label, content in texts:
        findings.scan(matcher, content, f"gh {verb} {label} (to {target or 'an unknown repository'}) in {origin}")


TRIGGER = re.compile(r"\bpush\b|\bgh\b|\.sh\b|\bbash\b|\bsh\b|\bsource\b|\bzsh\b")
WRITES = re.compile(r"\bgit\b[^\n;&|]*\bpush\b|\bgh\b[^\n;&|]*\b(pr|issue|release|api)\b")


def deny_reason(findings):
    lines = []
    for term, category, where in findings.items[:MAX_FINDINGS]:
        if term == "(unverifiable)":
            lines.append(f"- cannot check the {where}: {category}")
        elif term == "--no-verify":
            lines.append(f"- the {where} passes --no-verify, which skips the pre-push leak check")
        else:
            lines.append(f'- "{term}" ({category}) in {where}')
    if len(findings.items) > MAX_FINDINGS:
        lines.append(f"- and {len(findings.items) - MAX_FINDINGS} more")
    return (
        "leak-guard: blocked\n"
        "This command would publish names from the user's private setup:\n"
        + "\n".join(lines)
        + "\n\nRewrite the text generically, then retry. A repository of the account "
        "may name the repositories of the account it depends on in its flake.lock, "
        "never the others; repositories of organizations and third parties name none "
        "of them. Machine hostnames, home paths, the workspace name and personal "
        "email addresses appear nowhere. Write 'a downstream flake', 'a workstation', "
        "'the home directory' instead. For commits, rewrite the messages and files "
        "(git commit --amend, git rebase) before pushing. For a body the guard cannot "
        "read, write it to a file with the Write tool and pass --body-file with a "
        "literal path. Do not route around this check."
    )


def run_hook(policy):
    try:
        payload = json.loads(sys.stdin.read())
    except ValueError:
        return 0
    command = (payload.get("tool_input") or {}).get("command") or ""
    if not TRIGGER.search(command):
        return 0
    findings = Findings()
    try:
        analyse(policy, command, Shell(payload.get("cwd") or os.getcwd()), findings)
    except Exception as error:  # noqa: BLE001 - a failing guard denies what it cannot check
        if WRITES.search(command):
            findings.add("(unverifiable)", f"the guard failed: {error}", "command")
    if findings:
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": deny_reason(findings),
        }}))
    return 0


def run_pre_push(policy, remote, url):
    updates = []
    for line in sys.stdin:
        parts = line.split()
        if len(parts) == 4:
            updates.append((parts[1], parts[3]))
    findings = Findings()
    target = check_push(policy, os.getcwd(), remote, url, updates, findings)
    if not findings:
        return 0
    sys.stderr.write(f"leak-guard: refusing to push to {target or url}:\n")
    for term, category, where in findings.items[:MAX_FINDINGS]:
        sys.stderr.write(f'  "{term}" ({category}) in {where}\n')
    if len(findings.items) > MAX_FINDINGS:
        sys.stderr.write(f"  and {len(findings.items) - MAX_FINDINGS} more\n")
    sys.stderr.write("Rewrite those commits generically, then push again.\n")
    return 1


def main(argv):
    import argparse

    parser = argparse.ArgumentParser(prog="claude-leak-guard")
    parser.add_argument("--policy", default=os.environ.get("CLAUDE_LEAK_GUARD_POLICY"))
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("hook")
    pre = sub.add_parser("pre-push")
    pre.add_argument("remote")
    pre.add_argument("url")
    for name in ("scan-text", "scan-git"):
        scan = sub.add_parser(name)
        scan.add_argument("--target", required=True)
        scan.add_argument("--git-dir", required=name == "scan-git",
                          help="repository whose HEAD flake.lock files give the target's dependencies")
        scan.add_argument("--count", action="store_true")
    refresh = sub.add_parser("refresh-repo-names")
    refresh.add_argument("--account", required=True)
    refresh.add_argument("--out", required=True)
    args = parser.parse_args(argv)

    if args.command == "refresh-repo-names":
        listed = subprocess.run(
            ["gh", "repo", "list", args.account, "--limit", "10000", "--json", "name,isFork"],
            capture_output=True, text=True, check=True,
        )
        names = sorted(r["name"] for r in json.loads(listed.stdout) if not r["isFork"])
        with open(args.out, "w") as handle:
            json.dump(names, handle, indent=2)
            handle.write("\n")
        print(f"{len(names)} repository names written to {args.out}")
        return 0

    try:
        with open(args.policy) as handle:
            policy = Policy(json.load(handle))
    except (OSError, TypeError, ValueError) as error:
        sys.stderr.write(f"claude-leak-guard: no usable policy ({error}); not checking\n")
        return 0

    if args.command == "hook":
        return run_hook(policy)
    if args.command == "pre-push":
        return run_pre_push(policy, args.remote, args.url)
    findings = Findings()
    deps = deps_at(policy, args.git_dir, "HEAD") if args.git_dir and policy.owns(args.target) else set()
    matcher = policy.matcher(args.target, deps)
    if args.command == "scan-text":
        findings.scan(matcher, sys.stdin.read(), "text")
    else:
        refs = git(["for-each-ref", "--format=%(objectname)", "refs/heads/", "refs/tags/"], args.git_dir).stdout.split()
        if refs:
            scan_commits(policy, matcher, args.git_dir, refs, [], findings)
    if args.count:
        print(len(findings.items))
    else:
        for term, category, where in findings.items:
            print(f"{term}\t{category}\t{where}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
