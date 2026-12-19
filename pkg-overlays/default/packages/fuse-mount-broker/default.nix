# SPDX-License-Identifier: MIT
# Both sides of FUSE mounts in agent sandboxes: the broker, a
# socket-activated user service that mounts into the mount namespace of
# the sandbox that asks, and the fusermount3 that sandboxed programs run,
# which asks it. See broker.py for what the broker refuses.
{
  lib,
  stdenvNoCC,
  python3,
}:
stdenvNoCC.mkDerivation {
  pname = "fuse-mount-broker";
  version = "0.1.0";
  src = lib.cleanSource ./.;
  doCheck = true;
  dontBuild = true;
  checkPhase = ''
    runHook preCheck
    ${python3.interpreter} test.py
    runHook postCheck
  '';
  installPhase = ''
    runHook preInstall
    install -Dm0644 broker.py $out/lib/fuse-mount-broker/broker.py
    install -Dm0644 fusermount.py $out/lib/fuse-mount-broker/fusermount.py
    mkdir -p $out/bin
    for name in fuse-mount-broker:broker fusermount3:fusermount; do
      printf '#!%s -I\nimport runpy, sys\nsys.path.pop(0)\nrunpy.run_path("%s", run_name="__main__")\n' \
        ${python3.interpreter} "$out/lib/fuse-mount-broker/''${name#*:}.py" > "$out/bin/''${name%%:*}"
      chmod +x "$out/bin/''${name%%:*}"
    done
    ln -s fusermount3 $out/bin/fusermount
    runHook postInstall
  '';
  meta = {
    description = "Mount FUSE filesystems into the mount namespace of an agent sandbox";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "fuse-mount-broker";
  };
}
