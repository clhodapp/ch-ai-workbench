# SPDX-License-Identifier: MIT
# FUSE mounts from inside a real sandbox-runtime sandbox, through the
# profile's bwrap wrapper and the socket-activated broker, and the mounts
# the broker refuses.
{
  pkgs,
  lib,
  self,
  home-manager,
  llmAgents,
}:
let
  home = "/home/alice";
  socket = "${home}/.local/state/agent-sandbox/fuse.sock";
  broker = self.packages.${pkgs.stdenv.hostPlatform.system}.fuse-mount-broker;
  bindfs = lib.getExe' pkgs.bindfs "bindfs";
  srt = lib.getExe' llmAgents.sandbox-runtime "srt";
  settings = pkgs.writeText "srt-settings.json" (
    builtins.toJSON {
      bwrapPath = "/etc/profiles/per-user/alice/bin/bwrap";
      network = {
        allowedDomains = [ ];
        deniedDomains = [ ];
        allowAllUnixSockets = true;
      };
      filesystem = {
        denyRead = [ "${home}/work/secret" ];
        allowRead = [ ];
        allowWrite = [ "${home}/work" ];
        denyWrite = [ "${home}/work/guarded" ];
      };
    }
  );
in
pkgs.testers.runNixOSTest {
  name = "agent-sandbox-fuse";
  nodes.machine = { ... }: {
    imports = [ home-manager.nixosModules.home-manager ];
    # SO_PEERPIDFD and the pidfd namespace ioctls need Linux 6.11.
    boot.kernelPackages = pkgs.linuxPackages_latest;
    virtualisation.memorySize = 2048;
    users.users.alice = {
      isNormalUser = true;
      uid = 1000;
      linger = true;
    };
    # The setuid fusermount3 that the sandbox's copy replaces.
    programs.fuse.enable = true;
    environment.systemPackages = [ pkgs.python3 ];
    home-manager.useGlobalPkgs = true;
    home-manager.useUserPackages = true;
    home-manager.users.alice = {
      imports = [ self.modules.homeManager.agent-sandbox ];
      home.stateVersion = "25.05";
      ch-ai-workbench.agent-sandbox = {
        enable = true;
        emacsMcpCommand = [ ];
        runtime.sandboxRuntimePackage = llmAgents.sandbox-runtime;
        modules.mounts.fuse = true;
      };
    };
  };
  testScript = ''
    import shlex

    # What the composed profile puts in the environment of the process
    # that builds sandboxes, for a module with fuse.
    GRANT = "AGENT_SANDBOX_DEVICES=/dev/fuse AGENT_SANDBOX_FUSE=1 "

    def as_alice(command):
        return "su - alice -c " + shlex.quote("export XDG_RUNTIME_DIR=/run/user/1000; " + command)

    def alice(command):
        return machine.succeed(as_alice(command))

    def alice_output(command):
        return machine.execute(as_alice(command + " 2>&1; echo rc=$?"))[1]

    def sandboxed(script):
        return alice_output(GRANT + "${srt} -s ${settings} -c " + shlex.quote(script))

    machine.start()
    machine.wait_for_unit("home-manager-alice.service")
    machine.wait_for_unit("user@1000.service")
    machine.wait_until_succeeds("test -S ${socket}")
    alice("mkdir -p work/src work/mnt work/secret work/guarded work/other && echo hello > work/src/file && echo key > work/secret/key")

    with subtest("the sandbox has /dev/fuse and runs the broker's fusermount3"):
        out = sandboxed("fusermount3 --version && test -c /dev/fuse && echo has-dev-fuse")
        assert "agent-sandbox" in out and "has-dev-fuse" in out, out

    with subtest("a sandboxed command mounts, reads and unmounts a FUSE filesystem"):
        out = sandboxed(
            "set -e; ${bindfs} ${home}/work/src ${home}/work/mnt; cat ${home}/work/mnt/file; "
            "grep ' ${home}/work/mnt ' /proc/self/mountinfo; fusermount3 -u ${home}/work/mnt; "
            "! grep -q ' ${home}/work/mnt ' /proc/self/mountinfo && echo unmounted"
        )
        print(out)
        assert "hello" in out and "agent-sandbox-fuse:" in out and "unmounted" in out, out
        assert "nosuid,nodev" in out and "allow_other" in out, out

    with subtest("the mount is absent from the user's mounts, and processes outside the sandbox cannot read it"):
        machine.execute(
            as_alice(GRANT + "${srt} -s ${settings} -c " + shlex.quote("${bindfs} ${home}/work/src ${home}/work/mnt && sleep 31"))
            + " >&2 &"
        )
        machine.wait_until_succeeds("pgrep -u alice -x sleep")
        holder = machine.succeed("pgrep -u alice -x sleep").split()[0]
        machine.wait_until_succeeds(f"grep -q agent-sandbox-fuse /proc/{holder}/mountinfo")
        alice("! grep -q agent-sandbox-fuse /proc/self/mountinfo")
        alice("test ! -e ${home}/work/mnt/file")
        out = alice_output(f"ls /proc/{holder}/root${home}/work/mnt")
        assert "Permission denied" in out, out
        machine.succeed(f"kill {holder}")

    with subtest("the broker refuses to cover what the sandbox hides or guards"):
        for target, reason in (
            ("${home}/work/secret", "root of a mount"),
            ("${home}/work/guarded", "root of a mount"),
            ("${home}", "read-only mount"),
            ("/tmp", "not owned by the user"),
        ):
            out = sandboxed(f"${bindfs} ${home}/work/src {target}")
            assert reason in out and "rc=0" not in out, (target, out)

    with subtest("the broker unmounts only FUSE mounts it made"):
        out = sandboxed("fusermount3 -u ${home}/work/secret")
        assert "not a FUSE mount made through agent-sandbox" in out and "rc=1" in out, out
        out = sandboxed("ls ${home}/work/secret | wc -l")
        assert out.split()[0] == "0", out

    with subtest("setuid and device files stay off"):
        out = sandboxed("_FUSE_COMMFD=1 fusermount3 -o suid -- ${home}/work/other")
        assert "always nosuid" in out, out
        out = sandboxed("_FUSE_COMMFD=1 fusermount3 -o dev -- ${home}/work/other")
        assert "always nodev" in out, out

    with subtest("a caller outside a sandbox gets no mount"):
        out = alice_output(
            "AGENT_SANDBOX_FUSE_SOCKET=${socket} _FUSE_COMMFD=0 ${broker}/bin/fusermount3 -o \"\" -- ${home}/work/other"
        )
        assert "not in an agent sandbox" in out, out
  '';
}
