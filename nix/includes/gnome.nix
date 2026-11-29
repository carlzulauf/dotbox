{ config, lib, pkgs, ... }:

{
  # RDP between machines over the tailnet
  imports = [ ./remote-desktop-gnome.nix ];

  # gnome-secrets needs pykcs11, whose SWIG typemap still calls Python 2's
  # PyInt_FromLong. SWIG 4.5 dropped the compat macro, so the generated
  # wrapper no longer compiles. Drop this once pykcs11 > 1.5.18 fixes it.
  nixpkgs.overlays = [
    (final: prev: {
      pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
        (pyFinal: pyPrev: {
          pykcs11 = pyPrev.pykcs11.overridePythonAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/pykcs11.i \
                --replace-fail PyInt_FromLong PyLong_FromLong
            '';
          });
        })
      ];
    })
  ];

  environment.systemPackages = with pkgs; [
    transmission_4-gtk
    gnome-secrets eog gnome-boxes gnome-sound-recorder gnome-music
    gnome-firmware gnome-tweaks dconf-editor
    gnome-themes-extra

    gnomeExtensions.appindicator
    gnomeExtensions.caffeine
    gnomeExtensions.desktop-cube
    gnomeExtensions.freon
    gnomeExtensions.screen-rotate
    # not clipboard-history: it crashes gnome-shell when the lock screen
    # toggles it mid-load (SUPERCILEX/gnome-clipboard-history#180)
    gnomeExtensions.clipboard-indicator
    gnomeExtensions.paperwm
    # window snapping: Super+arrows to halves/quarters, Super+Return for a grid
    gnomeExtensions.tiling-assistant
    gnomeExtensions.gtile

    gparted resources

    pavucontrol # advanced audio device control GUI
    solaar # logitech control
    # deskflow # open source synergy w/wayland support
  ];

  # Dark theme defaults. color-scheme is what libadwaita/GTK4 apps (and Electron
  # apps via the xdg portal) follow, but GTK3 client-side decorations ignore it,
  # so gtk-theme has to name a dark theme explicitly or Slack et al. get a light
  # titlebar. Adwaita-dark comes from gnome-themes-extra above
  programs.dconf.profiles.user.databases = [
    {
      settings."org/gnome/desktop/interface" = {
        color-scheme = "prefer-dark";
        gtk-theme = "Adwaita-dark";
      };

      # Without this, a fractional monitor scale makes mutter run Xwayland at the
      # next integer scale up and downscale the result: at 2560x1600 / 1.25 the X
      # screen is 2048x1280 * 2 = 4096x2560. X11 apps that report their own size
      # to something else then report that inflated number -- the Omnissa Horizon
      # client asks the VDI agent for 4096x2560, a no-GPU Windows VM can't
      # allocate that framebuffer, refuses every resize, and the session sticks at
      # a fixed resolution. Native scaling skips the upscale/downscale round trip.
      # Undocumented in the schema description but present in the flags enum.
      settings."org/gnome/mutter".experimental-features = [ "xwayland-native-scaling" ];

      # Super+Up/Down on a left/right half moves it to that side's top/bottom
      # quarter. The dynamic behavior only applies to the tile-* shortcuts, and
      # Super+Down defaults to restore-window, so move it to tile-bottom-half (which
      # still restores a maximized window). No popup offering to fill the rest
      settings."org/gnome/shell/extensions/tiling-assistant" = {
        dynamic-keybinding-behavior = lib.gvariant.mkInt32 2;
        tile-bottom-half = [ "<Super>Down" "<Super>KP_2" ];
        restore-window = lib.gvariant.mkEmptyArray lib.gvariant.type.string;
        enable-tiling-popup = false;
      };
    }
  ];

  # if I'm using gnome, I want to support my peripherials I guess
  hardware.logitech.wireless.enable = true;

  # open port for deskflow server
  networking.firewall.allowedTCPPorts = [ 24800 ];

  programs.kdeconnect = {
    enable = true;
    package = pkgs.gnomeExtensions.gsconnect;
  };

  services = {
    # Enable GDM display manager, the preferred one for GNOME
    displayManager.gdm = {
      enable = true;
      autoSuspend = false;
    };
    # Enable the GNOME Desktop Environment.
    desktopManager.gnome.enable = true;
  };

  # Configure GNOME
  services.gnome.games.enable = true;

  programs.gnome-terminal.enable = true;

  virtualisation.libvirtd = {
    enable = true;
    qemu = {
      package = pkgs.qemu_kvm;
      swtpm.enable = true;
      vhostUserPackages = with pkgs; [ virtiofsd ];
    };
  };

  # desktop applications list: ll /run/current-system/sw/share/applications/
  xdg.mime.defaultApplications = {
    "text/html" = "firefox.desktop";
    "text/plain" = "org.gnome.TextEditor.desktop";

    "application/pdf" = "org.gnome.Evince.desktop";
    "application/ogg" = "vlc.desktop";
    "application/x-ogg" = "vlc.desktop";
    "application/rdf+xml" = "org.gnome.TextEditor.desktop";
    "application/rss+xml" = "org.gnome.TextEditor.desktop";
    "application/xhtml+xml" = "firefox.desktop";
    "application/xhtml_xml" = "firefox.desktop";
    "application/xml" = "org.gnome.TextEditor.desktop";

    "image/jpeg" = "org.gnome.eog.desktop";
    "image/png" = "org.gnome.eog.desktop";
    "image/tiff" = "org.gnome.eog.desktop";
    "image/gif" = "org.gnome.eog.desktop";
    "image/svg+xml" = "org.gnome.eog.desktop";
    "image/svg+xml-compressed" = "org.gnome.eog.desktop";

    "audio/ac3" = "vlc.desktop";
    "audio/mp4" = "vlc.desktop";
    "audio/mpeg" = "vlc.desktop";
    "audio/ogg" = "vlc.desktop";
    "audio/x-flac" = "vlc.desktop";
    "audio/x-matroska" = "vlc.desktop";
    "audio/x-mp2" = "vlc.desktop";
    "audio/x-mp3" = "vlc.desktop";
    "audio/x-mpeg" = "vlc.desktop";
    "audio/x-vorbis" = "vlc.desktop";

    "video/mp4" = "vlc.desktop";
    "video/mpeg" = "vlc.desktop";
    "video/x-matroska" = "vlc.desktop";
    "video/ogg" = "vlc.desktop";
    "video/vnd.divx" = "vlc.desktop";

    "x-scheme-handler/http" = "firefox.desktop";
    "x-scheme-handler/https" = "firefox.desktop";
  };
}
