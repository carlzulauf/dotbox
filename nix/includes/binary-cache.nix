# A binary cache of our own, for what cache.nixos.org and cache.numtide.com
# don't have (our own flakes, unfree packages, local overrides), so one
# machine's build serves the rest. Imported on every host by flake.nix.
#
# Serving (dotbox.binaryCache.serve, on nax): harmonia serves the machine's
# whole /nix/store on port 5000, signing on the fly. Its firewall port stays
# closed, so it's reachable over the tailnet only (a trusted interface, see
# defaults.nix). What it holds is whatever got built or copied there:
#
#   bin/install_nix --nax                  build on nax, as other hosts do
#   nix copy --no-check-sigs --to ssh-ng://nax <path>
#                                          push something built elsewhere (local
#                                          builds are unsigned, and nax refuses
#                                          those without the flag)
#
# Its weekly `nh clean` garbage-collects whatever no generation of nax's own
# refers to, so other machines' builds only stay until then.
#
# The signing key is generated on the serving machine at its first switch, in
# /var/lib/harmonia-key, and the secret half never leaves it. bin/install_nix,
# run there again afterwards, checks the public half in as
# binary-cache/<host>.pub (commit it). Every other machine then trusts it and
# substitutes from http://<host>:5000.
#
# Clients: harmonia advertises priority 50, behind cache.nixos.org's 40, so a
# path is only asked for here when the public caches don't have it. A short
# connect timeout keeps an unreachable cache (off the tailnet, or nax down)
# from stalling a rebuild; Nix also stops asking it for a while after a
# failure.
{ config, lib, ... }:
let
  cfg = config.dotbox.binaryCache;
  host = config.networking.hostName;
  keyDir = "/var/lib/harmonia-key";

  # host -> public key, from the checked-in binary-cache/<host>.pub files
  keysDir = ../binary-cache;
  servers =
    if builtins.pathExists keysDir then
      lib.mapAttrs'
        (name: _: lib.nameValuePair
          (lib.removeSuffix ".pub" name)
          (lib.trim (builtins.readFile (keysDir + "/${name}"))))
        (lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".pub" name)
          (builtins.readDir keysDir))
    else { };
  others = removeAttrs servers [ host ];
in
{
  options.dotbox.binaryCache.serve =
    lib.mkEnableOption "serving this machine's Nix store as a binary cache to the others";

  config = lib.mkMerge [
    (lib.mkIf (others != { }) {
      nix.settings = {
        extra-substituters = lib.mapAttrsToList (name: _: "http://${name}:5000") others;
        extra-trusted-public-keys = lib.attrValues others;
        connect-timeout = 5;
      };
    })

    (lib.mkIf cfg.serve {
      services.harmonia.cache = {
        enable = true;
        signKeyPaths = [ "${keyDir}/secret" ];
      };

      systemd.services.harmonia-key = {
        description = "Generate the binary cache's signing key";
        # at boot or switch, not on harmonia's first request, so the public
        # key is there for bin/install_nix right away
        wantedBy = [ "multi-user.target" ];
        unitConfig.ConditionPathExists = "!${keyDir}/secret";
        path = [ config.nix.package ];
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "harmonia-key";
          StateDirectoryMode = "0755";
        };
        script = ''
          umask 077
          nix key generate-secret --key-name ${host}-1 > ${keyDir}/secret.tmp
          nix key convert-secret-to-public < ${keyDir}/secret.tmp > ${keyDir}/public.tmp
          chmod 644 ${keyDir}/public.tmp
          mv ${keyDir}/public.tmp ${keyDir}/public
          mv ${keyDir}/secret.tmp ${keyDir}/secret
        '';
      };

      systemd.services.harmonia = {
        requires = [ "harmonia-key.service" ];
        after = [ "harmonia-key.service" ];
      };
    })
  ];
}
