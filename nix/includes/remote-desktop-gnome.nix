# Remote desktop between my machines over the tailnet, using RDP. This is the
# GNOME side, imported by gnome.nix; khoa's Plasma gets
# remote-desktop-plasma.nix instead.
#
# Port 3389 (the standard RDP port) shares the desktop that is already
# running on the physical display, exactly as it was left. It only listens
# while that user is logged in, so an open 3389 means "there is a session to
# share". Nothing else is served: no Remote Login, so a machine sitting at
# the GDM greeter can't be reached, and RDP never starts a new session.
#
# Clients connect with GNOME Connections, with each host added by hand.
#
# One-time setup per machine: put the RDP password (the secret for the RDP
# connection itself, not an account password) in
# ~/.config/remote-desktop/rdp-password. Without it the daemon doesn't run.
#
# Sharing a live session needs that session unlocked: mutter closes and
# refuses screen-share sessions while the lock screen is up ("Session
# creation inhibited"), so an idle machine stops answering - which is
# exactly when it's usually being connected to. The Allow Locked Remote
# Desktop extension installed below lifts that restriction (it runs in the
# "unlock-dialog" session mode); connecting to a locked host then shows its
# lock screen, which still wants the account password. It has to be enabled
# by hand once per machine, and gnome-shell skips it as OUT OF DATE whenever
# its metadata doesn't list the running shell version. Until it runs, a
# locked host can be opened up with:
#
#   ssh -t <host> sudo loginctl unlock-session <id>   # id from loginctl
#
# VNC is not used: it is slower, and gnome-remote-desktop only offers
# password auth for it. SPICE is a QEMU guest protocol with no server for a
# physical desktop.
{ config, lib, pkgs, ... }:
let
  port = 3389;
in
{
  # Provides the per-user daemon below. It also brings the system daemon,
  # which serves Remote Login by handing connections to a headless GDM
  # greeter. Masked, so it can't be started (GDM asks for it over D-Bus)
  # or hold 3389, and switching to this config stops a running one.
  services.gnome.gnome-remote-desktop.enable = true;
  systemd.services.gnome-remote-desktop.enable = false;

  # Installed, but left switched off: enable it by hand once per machine,
  # like the other extensions. Nothing here can do it, because gnome-shell
  # only scans for extensions when it starts, so a freshly installed one
  # doesn't exist as far as any tool or setting is concerned until the
  # next login anyway. See the header for why it is worth turning on.
  #
  #   gnome-extensions enable allowlockedremotedesktop@kamens.us
  environment.systemPackages = [ pkgs.gnomeExtensions.allow-locked-remote-desktop ];

  # Gated on the password file so it only runs for the user who set one
  # up, and not for the gdm greeter or other accounts.
  systemd.user.services.gnome-remote-desktop = {
    wantedBy = [ "gnome-session.target" ];
    unitConfig.ConditionPathExists = "%h/.config/remote-desktop/rdp-password";
  };

  # Screen-share mode keeps its settings in the user's dconf. Reapplied
  # every login so a change in GNOME Settings doesn't stick.
  #
  # Its credentials it only ever reads through libsecret, and `grdctl rdp
  # set-credentials` writes them to the login keyring - which autologin and
  # fingerprint logins leave locked, so the daemon then denies every client
  # ("Credentials are not set"). Instead the credentials go, from the
  # password file, into gnome-keyring's in-memory "session" collection: it
  # is always unlocked, never written to disk, and gone at logout. The
  # daemon's lookup matches on the schema name alone, so it finds the item
  # there. Any old copy is cleared first so a stale password in the login
  # keyring can't win the lookup.
  #
  # Port negotiation is off so a taken port is an error, not a silent move
  # to some other port.
  #
  # RDP is switched on through gsettings, not `grdctl rdp enable`: grdctl
  # (and the toggle in GNOME Settings) also runs `systemctl --user enable`,
  # which links the unit from the package's store path into
  # ~/.config/systemd/user. Those links override the NixOS unit, and once
  # the weekly GC removes that package version the unit is "not found" and
  # the daemon never starts. Any such links left over are removed here, with
  # a reload so systemd stops using them before the daemon starts.
  systemd.user.services.gnome-remote-desktop-setup = {
    description = "Configure GNOME Remote Desktop to share the live session";
    wantedBy = [ "gnome-session.target" ];
    before = [ "gnome-remote-desktop.service" ];
    unitConfig.ConditionPathExists = "%h/.config/remote-desktop/rdp-password";
    path = [ pkgs.openssl pkgs.gnome-remote-desktop pkgs.libsecret pkgs.glib pkgs.systemd ];
    environment.GSETTINGS_SCHEMA_DIR = pkgs.glib.getSchemaPath pkgs.gnome-remote-desktop;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    # Self-signed is fine: RDP clients pin the fingerprint on first connect.
    script = ''
      units="''${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
      stale=0
      for link in "$units/gnome-remote-desktop.service" \
                  "$units/gnome-session.target.wants/gnome-remote-desktop.service"; do
        if [ -L "$link" ]; then
          rm -f "$link"
          stale=1
        fi
      done
      rmdir --ignore-fail-on-non-empty "$units/gnome-session.target.wants" 2>/dev/null || true
      if [ "$stale" = 1 ]; then
        systemctl --user daemon-reload
      fi

      certs="$HOME/.local/share/gnome-remote-desktop/certificates"
      if [ ! -s "$certs/rdp-tls.key" ] || [ ! -s "$certs/rdp-tls.crt" ]; then
        mkdir -p "$certs"
        openssl req -x509 -newkey rsa:4096 -nodes -days 3650 -sha256 \
          -subj "/CN=${config.networking.hostName}" \
          -keyout "$certs/rdp-tls.key" -out "$certs/rdp-tls.crt" 2>/dev/null
        chmod 600 "$certs/rdp-tls.key"
      fi
      grdctl rdp set-tls-cert "$certs/rdp-tls.crt"
      grdctl rdp set-tls-key "$certs/rdp-tls.key"
      grdctl rdp set-port ${toString port}
      grdctl rdp disable-port-negotiation
      grdctl rdp disable-view-only
      # The item's secret is the GVariant text grdctl itself would store.
      gvariant_string() {
        local s=''${1//\\/\\\\}
        s=''${s//\'/\\\'}
        printf "'%s'" "$s"
      }
      schema=org.gnome.RemoteDesktop.RdpCredentials
      secret-tool clear xdg:schema "$schema" || true
      printf "{'username': <%s>, 'password': <%s>}" \
        "$(gvariant_string "$USER")" \
        "$(gvariant_string "$(< "$HOME/.config/remote-desktop/rdp-password")")" |
        secret-tool store --collection=/org/freedesktop/secrets/collection/session \
          --label="GNOME Remote Desktop RDP credentials" xdg:schema "$schema"
      gsettings set org.gnome.desktop.remote-desktop.rdp enable true
    '';
  };
}
