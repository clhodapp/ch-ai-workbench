// SPDX-License-Identifier: MIT
//
// Runs one command under sandbox-runtime, as `srt --settings FILE --
// COMMAND...` does, through the library's SandboxManager rather than the
// srt CLI. `agent-sandbox run` calls it with the settings it composed.
//
// The library is used directly for one rule the CLI cannot express: a
// bare "*" in network.allowedDomains, which the `internet` kind of module
// grants. The settings schema refuses "*" there, and the CLI starts the
// sandbox with no ask callback, so it denies every host its lists do not
// name. Here "*" is taken out of allowedDomains and becomes an ask
// callback that allows every host, which the library consults only after
// deniedDomains and allowedDomains have not decided.

import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { constants } from "node:os";
import { pathToFileURL } from "node:url";

const library = "@sandboxRuntime@";

function refuse(message) {
  console.error(`agent-sandbox-srt: ${message}`);
  process.exit(1);
}

const args = process.argv.slice(2);
if (args[0] !== "--settings" || args.length < 4 || args[2] !== "--") {
  refuse("usage: agent-sandbox-srt --settings FILE -- COMMAND [ARG...]");
}
const [, settingsFile, , ...command] = args;

let raw;
try {
  raw = JSON.parse(readFileSync(settingsFile, "utf8"));
} catch (error) {
  refuse(`cannot read the settings in ${settingsFile}: ${error.message}`);
}
const allowed = raw?.network?.allowedDomains ?? [];
const allowEveryHost = allowed.includes("*");
if (allowEveryHost) {
  raw.network.allowedDomains = allowed.filter((entry) => entry !== "*");
}

const { SandboxManager, SandboxRuntimeConfigSchema } = await import(
  pathToFileURL(`${library}/dist/index.js`).href
);

const parsed = SandboxRuntimeConfigSchema.safeParse(raw);
if (!parsed.success) {
  const problems = parsed.error.issues
    .map((issue) => `${issue.path.join(".")}: ${issue.message}`)
    .join("; ");
  refuse(`${settingsFile} does not hold a valid config: ${problems}`);
}

// Only `true` allows; see the ask callback in sandbox-runtime's README.
const ask = allowEveryHost ? async () => true : undefined;

// The wrapped command runs through a shell, so each argument is quoted.
const quote = (arg) => `'${arg.replaceAll("'", `'\\''`)}'`;

let child;
try {
  await SandboxManager.initialize(parsed.data, ask);
  const wrapped = await SandboxManager.wrapWithSandbox(command.map(quote).join(" "));
  child = spawn(wrapped, { shell: true, stdio: "inherit" });
} catch (error) {
  refuse(error instanceof Error ? error.message : String(error));
}

for (const signal of ["SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM"]) {
  process.on(signal, () => child.kill(signal));
}
child.on("error", (error) => refuse(`cannot run the command: ${error.message}`));
child.on("exit", async (code, signal) => {
  SandboxManager.cleanupAfterCommand();
  await SandboxManager.reset();
  process.exit(signal ? 128 + constants.signals[signal] : (code ?? 0));
});
