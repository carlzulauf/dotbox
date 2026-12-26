# Workarounds for upstream breakage, all in one place. Every entry is temporary:
# each says what broke, so it can be deleted once nixpkgs fixes it. A fix whose
# --replace-fail or patch stops applying fails the build loudly, which is the
# signal to delete it.
#
# flake.nix applies `nixpkgs` to pkgs (nixos-unstable) on every system, and
# `nixpkgs-master` to the nixpkgs-master import that includes reach for.
#
# Not here, because they patch a package another flake builds:
#  - includes/dictation.nix: voxtype's missing oniguruma/sqlite inputs and two
#    flaky tests
#
# Customizations (vscode extensions, steam -pipewire, ollama ROCm/Vulkan, ...)
# stay with the include that wants them. This file is only for things that
# don't build or don't work as shipped.
{
  nixpkgs = final: prev: {
    pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
      (pyfinal: pyprev: {
        # 2026-12-25, for solaar. pyproject pins flit_core <4, nixpkgs ships
        #  flit-core 4.x. Drop the upper bound
        hid-parser = pyprev.hid-parser.overridePythonAttrs (old: {
          postPatch = (old.postPatch or "") + ''
            substituteInPlace pyproject.toml \
              --replace-fail "flit_core >=3.2,<4" "flit_core >=3.2"
          '';
        });

        # 2026-12-25, for gnome-secrets. Its OTP test uses a secret shorter
        #  than the 80 bits pyotp 2.12.5 requires. Test-only, so skip it
        pykeepass = pyprev.pykeepass.overridePythonAttrs (old: {
          postPatch = (old.postPatch or "") + ''
            substituteInPlace tests/tests.py \
              --replace-fail "    def test_find_entries_by_otp(self):" \
                "    @unittest.skip('short OTP secret rejected by pyotp')
                def test_find_entries_by_otp(self):"
          '';
        });
      })

      # 2026-12-25, for open-webui. Test suites that can't run, so skip them:
      #  - opentelemetry-python-contrib 0.64b0 lags nixpkgs: the sqlalchemy
      #    instrumentor declares sqlalchemy <2.1 (nixpkgs ships 2.1) and the
      #    fastapi one doesn't know FastAPI's new middleware stack, so both
      #    skip instrumenting. open-webui only uses them with ENABLE_OTEL (off)
      #  - chromadb's conftest sets item._nodeid, which pytest 9.2 removed, so
      #    its test collection crashes
      (pyfinal: pyprev: prev.lib.genAttrs [
        "opentelemetry-instrumentation-sqlalchemy"
        "opentelemetry-instrumentation-fastapi"
        "chromadb"
      ] (name: pyprev.${name}.overridePythonAttrs { doCheck = false; }))
    ];

    # 2026-12-25, every host: python3 is in systemPackages and NixOS installs
    #  its passthru.doc (documentation.doc.enable). sphinx 9.2 opens conf.py's
    #  html_search_scorer relative to the working directory, not Doc/, so the
    #  docs build can't find tools/static/search_scorer.js. Build from Doc/.
    #  Only passthru changes, so python3 itself keeps its cached hash
    python314 = prev.python314.overrideAttrs (old: {
      passthru = old.passthru // {
        doc = old.passthru.doc.overrideAttrs {
          sphinxRoot = ".";
          postUnpack = ''sourceRoot="$sourceRoot/Doc"'';
          # Doc/ has a Makefile; the sphinx hook does the install
          dontInstall = true;
        };
      };
    });

    # 2026-12-25, phx. Upstream's pyproject names the project "hhd", so the new
    #  python metadata check can't find "handheld-daemon" and fails the build
    handheld-daemon = prev.handheld-daemon.overridePythonAttrs {
      dontCheckPythonMetadata = true;
    };

    # 2026-12-25, for openrct2 (via unar). configure decides clang can't do
    #  -fconstant-string-class. nixpkgs master carries these two upstream
    #  patches (libs-base#589 is the configure fix, #809 a follow-up)
    gnustep-base = prev.gnustep-base.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [
        (final.fetchpatch {
          url = "https://github.com/gnustep/libs-base/commit/bace6f54fd5fb882cb3adc79c87cc82d5c6d9c70.patch";
          hash = "sha256-+dYOpMulyB2A4O2yILrE0EhrerEmhmN1jY4xwgdxcYo=";
        })
        (final.fetchpatch {
          url = "https://github.com/gnustep/libs-base/commit/4a61eee44f537e5f83f68d447c29a6e5b6e40fdc.patch";
          hash = "sha256-f3v4JxHnUnIoyfecXx4B051OKyWXLLpHrUZbP9N4WYI=";
        })
      ];
    });

    # nixpkgs puts gtk2 (marked broken ahead of its removal) in Horizon's FHS
    #  env, but the client only links GTK3, so leave it out
    omnissa-horizon-client = prev.omnissa-horizon-client.override {
      buildFHSEnv = args: final.buildFHSEnv (args // {
        targetPkgs = p: builtins.filter (d: (d.pname or "") != "gtk+") (args.targetPkgs p);
      });
    };
  };

  nixpkgs-master = final: prev: {
    # cargo-setup-hook now has zstd-sys use the system libzstd, which nixpkgs
    #  doesn't declare for herdr-desktop
    herdr-desktop = prev.herdr-desktop.overrideAttrs (old: {
      buildInputs = (old.buildInputs or [ ]) ++ [ final.zstd ];
    });
  };
}
