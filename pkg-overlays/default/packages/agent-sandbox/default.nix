# SPDX-License-Identifier: MIT
{
  python3Packages,
  lib,
  agent-config,
}:
python3Packages.buildPythonApplication {
  pname = "agent-sandbox";
  version = "0.1.0";
  pyproject = true;

  src = lib.cleanSource ./.;

  build-system = [ python3Packages.setuptools ];

  # Codex's permission profile, and its removal from a checkout by
  # `migrate`, go through agent-config; the tests run it.
  nativeCheckInputs = [ agent-config ];

  checkPhase = ''
    runHook preCheck
    python -m unittest discover -s tests -v
    runHook postCheck
  '';

  meta = {
    description = "One sandbox profile, composed from nix-declared modules, for every coding agent of the user";
    license = lib.licenses.mit;
    mainProgram = "agent-sandbox";
  };
}
