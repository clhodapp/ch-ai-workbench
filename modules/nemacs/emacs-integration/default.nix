# SPDX-License-Identifier: MIT
#
# The init that the home-manager module `emacs-integration` of this
# layer adds to bundles of the editor: the agent-shell command of each
# agent the home-manager configuration installs, and the programs and
# switches claude-queue dispatches with. The home-manager configuration
# writes the init of each bundle to `ch-ai-workbench/bundles/<name>.el`
# in its XDG configuration directory (`bundleInits`), and this module
# loads that file at the end of the init of the bundle.
#
# The init names the agents by store path, and the agents' packages can
# depend on the configurations declared inside the home-manager
# configuration, which the editor is one of. The editor therefore reads
# only the names of the bundles and the configuration directory from
# the home-manager configuration, and the file carries the store paths
# of the home-manager configuration as it is activated. A missing file
# loads nothing: the sandboxed child Emacs of the MCP server runs the
# same init without the configuration directory of the user.
#
# The module reads the home-manager configuration through the manifest
# of the nemacs configuration, so it can only be imported by a nemacs
# configuration that has a home-manager configuration above it, which
# the home-manager module `emacs-integration` arranges.
{ ... }:
{ lib, ... }:
let
  parent =
    (lib.caisson.integrations.nearestOf [ "home-manager" ] lib.caisson.evalManifest).value.config;
  fileOf = name: "${parent.xdg.configHome}/ch-ai-workbench/bundles/${name}.el";
in
{
  bundles = lib.genAttrs (lib.attrNames parent.ch-ai-workbench.emacs-integration.bundleInits) (name: {
    init = lib.mkAfter ''
      (load ${builtins.toJSON (fileOf name)} t t)
    '';
  });
}
