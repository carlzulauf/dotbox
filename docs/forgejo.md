# Forgejo on nax

Plan for a self-hosted Forgejo for non-GitHub projects. It runs entirely on
nax. blyt (the mrks.io dokku server) proxies the web UI over the tailnet, the
same way it proxies overbee, jellyfin and jellyseerr. SSH goes straight to nax
over the tailnet for now. [ssh-proxy.md](ssh-proxy.md) looks at serving it from
`git@mrks.io` later.

## Summary

| Piece | Decision |
| --- | --- |
| Host | nax, NixOS `services.forgejo` (package `forgejo-lts`, currently 15.0.12) |
| State | `/var/lib/forgejo` on nax's NVMe. Not on `/mnt/files`, so SnapRAID never sees it |
| Database | SQLite (module default) |
| Web | `https://git.mrks.io`: dokku nginx on blyt, then the tailnet, then `nax:3400` |
| SSH | `git@nax:carl/<repo>.git`, using nax's existing sshd and a `git` system user |
| Off-tailnet access | HTTPS through git.mrks.io with an access token |
| Backups | Daily `forgejo dump` built on nax's NVMe, then shipped to `blyt:/mnt/files/carl/backups/forgejo` |
| Accounts | Just carl. Registration disabled |

## Current state (checked 2026-12-06)

- `git@mrks.io` is a regular unix account on blyt, with a bash shell and one
  authorized key. It holds about 60 bare repos at `/home/git/<name>`, with no
  `.git` suffix and no namespaces, so remotes look like `git@mrks.io:overbee`.
  This is the "cheap git server" Forgejo replaces.
- `dokku@mrks.io` is for app deploys and is out of scope here. Nothing in this
  plan touches it.
- nax already trusts `tailscale0` (`nix/includes/defaults.nix`) and runs
  openssh with password auth off.
- In use on nax: 3336 (overbee), 4141 (ai.nix), 5055 (seerr), 8096 (jellyfin).
  This plan takes **3400** for Forgejo HTTP.

## Phase 1: Forgejo service on nax

Add to `nix/machines/nax.nix`, or to a new `nix/includes/forgejo.nix` imported
by nax:

```nix
{ config, pkgs, ... }:

let
  forgejo = config.services.forgejo;
in
{
  services.forgejo = {
    enable = true;
    # package defaults to pkgs.forgejo-lts. pkgs.forgejo (17.x) is the
    # faster-moving alternative.

    # Run as `git` so clone URLs are git@nax:... (and git@mrks.io:... if the
    # blyt SSH proxy happens). The module only creates the user itself when
    # it's named "forgejo", so it's declared below.
    user = "git";
    group = "git";

    lfs.enable = true;

    settings = {
      server = {
        DOMAIN = "git.mrks.io";
        ROOT_URL = "https://git.mrks.io/";
        HTTP_ADDR = "0.0.0.0"; # reachable on the tailnet. The firewall keeps the LAN out
        HTTP_PORT = 3400;
        SSH_DOMAIN = "nax"; # shown in clone URLs. Change to mrks.io if the proxy lands
        # SSH_PORT = 22 and START_SSH_SERVER = false (defaults): use nax's sshd
      };
      service.DISABLE_REGISTRATION = true;
      session.COOKIE_SECURE = true; # web logins only via https://git.mrks.io
      repository = {
        DEFAULT_PRIVATE = "private";
        # `git push` to a repo that doesn't exist creates it, private.
        # This makes migration (phase 4) a loop of pushes.
        ENABLE_PUSH_CREATE_USER = true;
        DEFAULT_PUSH_CREATE_PRIVATE = true;
      };
      actions.ENABLED = false; # revisit later (see "Later")
    };

    dump = {
      enable = true;
      type = "tar.zst";
      interval = "03:30";
      # backupDir defaults to /var/lib/forgejo/dump (NVMe)
      age = "7d"; # tmpfiles cleans local dumps older than this
    };
  };

  users.users.git = {
    isSystemUser = true;
    group = "git";
    home = forgejo.stateDir;
    useDefaultShell = true; # sshd needs a real shell to run Forgejo's forced command
  };
  users.groups.git = { };
}
```

Notes:

- The module adds `Match User git` / `AcceptEnv GIT_PROTOCOL` to nax's sshd,
  so git protocol v2 works over SSH.
- Forgejo writes `/var/lib/forgejo/.ssh/authorized_keys` itself. Each key you
  add in the web UI becomes a forced `forgejo serv key-N` line, so the `git`
  user can't get a shell.
- With `COOKIE_SECURE`, `http://nax:3400` serves pages but can't keep you
  signed in. That's fine: the UI is meant to be used at git.mrks.io, and
  git-over-SSH doesn't use the UI.
- `git add` the new include if you make one (the flake only sees tracked files).

Bring-up:

1. Rebuild nax (`bin/install_nix` on nax, or `--target-host` from xps).
2. Create the admin account:
   `sudo -u git forgejo admin user create --admin --username carl --email <email> --random-password`
   (on nax the `forgejo` CLI needs the same `FORGEJO_WORK_DIR` / `FORGEJO_CUSTOM`
   environment as the service. `systemctl cat forgejo` shows them).
3. In the UI, add SSH keys for each machine (`id_ed25519` per the key rotation)
   and set up 2FA (TOTP), since the login page will be public.

## Phase 2: web proxy on blyt

Same as overbee's proxy setup, on blyt:

```sh
dokku apps:create git
dokku builder:set git selected null
dokku scheduler:set git selected null
dokku network:set git static-web-listener nax:3400
dokku ports:set git http:80:3400
dokku domains:set git git.mrks.io
dokku nginx:set git client-max-body-size 1g     # large pushes and LFS over HTTPS
dokku nginx:set git proxy-read-timeout 600s     # slow clones of big repos
dokku proxy:build-config git
dokku letsencrypt:set git email <email>
dokku letsencrypt:enable git
```

Plus a `git.mrks.io` DNS record if mrks.io has no wildcard.

Check: `https://git.mrks.io` loads and you can sign in. Then
`git clone https://git.mrks.io/carl/<repo>.git` works with a token (from a
network off the tailnet, if one is handy).

## Phase 3: daily dumps to blyt

Goal: the archive is built on nax's NVMe and copied to
`blyt:/mnt/files/carl/backups/forgejo`. It never touches `/mnt/files` on nax,
so SnapRAID never sees it.

### Approach: build locally, then ship (recommended)

`forgejo-dump` (from the module) writes `forgejo-dump-<ts>.tar.zst` into
`/var/lib/forgejo/dump`. When it succeeds, it triggers a second unit that
rsyncs that directory to blyt over the tailnet.

```nix
systemd.services.forgejo-dump.onSuccess = [ "forgejo-dump-ship.service" ];

systemd.services.forgejo-dump-ship = {
  description = "Ship Forgejo dumps to blyt";
  after = [ "network-online.target" "tailscaled.service" ];
  wants = [ "network-online.target" ];
  path = [ pkgs.rsync pkgs.openssh ];
  serviceConfig = {
    Type = "oneshot";
    User = "git";
  };
  script = ''
    rsync -a --ignore-existing --partial-dir=.partial \
      -e "ssh -i /var/lib/forgejo-ship/id_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=accept-new" \
      ${config.services.forgejo.dump.backupDir}/ carl@blyt:
  '';
};

systemd.tmpfiles.rules = [
  "d /var/lib/forgejo-ship 0700 git git - -"
];
```

One-time setup:

1. On nax: `sudo -u git ssh-keygen -t ed25519 -N "" -C forgejo-ship@nax -f /var/lib/forgejo-ship/id_ed25519`
2. On blyt: `mkdir -m 700 /mnt/files/carl/backups/forgejo`. The dumps contain
   Forgejo's secrets (`custom/conf`, `app.ini`) and every repo, so keep the
   directory private. `/mnt/files/carl/backups` itself is currently 0775.
3. On blyt, append to `~carl/.ssh/authorized_keys`:

   ```
   restrict,command="/usr/bin/rrsync -wo -no-del /mnt/files/carl/backups/forgejo" ssh-ed25519 AAAA... forgejo-ship@nax
   ```

   `rrsync` (already at `/usr/bin/rrsync` on blyt, rsync 3.2.8) limits that
   key to writing new files into that one directory. `-wo` means it can't read
   older dumps back, and `-no-del` means it can't delete them. A compromised
   nax can't wipe its own backups.
4. On blyt, retention lives on blyt itself (nax isn't allowed to delete), for
   example in carl's crontab:

   ```
   15 6 * * * find /mnt/files/carl/backups/forgejo -name 'forgejo-dump-*' -mtime +30 -delete
   ```

Why this approach:

- A failed or interrupted ship leaves a complete local dump. The next run (or a
  manual `systemctl start forgejo-dump-ship`) sends whatever is missing.
  `--ignore-existing` skips dumps already on blyt.
- A recent dump stays on the NVMe for fast restores (`age = "7d"`).
- Dumps should be small (repos plus a SQLite DB) next to the 4TB NVMe.
- It goes over the tailnet (`blyt` resolves to 100.123.141.58), not the public
  internet.

### Alternative: stream straight to blyt

`forgejo dump --type tar.zst --file -` writes the archive to stdout, so it
could go straight into `ssh carl@blyt` with nothing written on nax. The
drawbacks:

- The forced command on blyt has to be a small receive script (write to
  `.partial`, check with `zstd -t`, then rename) instead of stock `rrsync`.
- If the tailnet blips mid-dump, the whole dump has to be redone, and there's
  no local copy to restore from.
- The dump still needs temp space for the SQL export. Pass `--tempdir`
  pointing at the NVMe either way.

Only worth it if NVMe space ever becomes a problem.

### Restore (write this down properly once tested)

1. Stop forgejo and extract the dump into a scratch directory.
2. `repos/` goes to `/var/lib/forgejo/repositories`, `data/` to
   `/var/lib/forgejo/data`, `custom/` to `/var/lib/forgejo/custom`.
3. Rebuild the SQLite DB: `sqlite3 /var/lib/forgejo/data/forgejo.db < forgejo-db.sql`.
4. `chown -R git:git /var/lib/forgejo`, start forgejo, then
   `forgejo admin regenerate hooks` and `forgejo admin regenerate keys`.

Test a restore once (into nirvm, or a throwaway `stateDir`) before trusting
the backups.

## Phase 4: migrate repos from git@mrks.io

There are about 60 repos, many untouched since 2012–2018. Suggested order:

1. **Inventory** on blyt (`sudo ls -la /home/git`). Most are bare repos, but a
   few aren't: `feed_fetcher` has a working tree (`.git/`), and `lyconic`,
   `personal_ops`, `pixelmon-forge` and `pleather` look unusual (3–6 entries
   instead of the 7–8 a bare repo has). Decide what to do with those by hand.
2. **Push-create each repo** from a machine with access to both servers (xps,
   or blyt as carl with sudo):

   ```sh
   for name in $(cat repos.txt); do
     git clone --mirror git@mrks.io:$name /tmp/mig/$name &&
     git -C /tmp/mig/$name push --mirror git@nax:carl/$name.git
   done
   ```

   `ENABLE_PUSH_CREATE_USER` creates each one as private. Check the default
   branch and description in the UI afterwards. Push-create doesn't copy
   `description` files, and `HEAD` may need fixing for repos still on `master`.
3. **Repoint working copies** as you touch them:
   `git remote set-url origin git@nax:carl/<name>.git`.
4. **Freeze the old copy** once a repo moves. Rename it on blyt
   (`/home/git/<name>` to `/home/git/.migrated/<name>`) so a stale remote fails
   loudly instead of quietly diverging. The SSH proxy idea in
   [ssh-proxy.md](ssh-proxy.md) could instead make old `git@mrks.io:<name>`
   remotes keep working, sent to `carl/<name>` on Forgejo.

Watch out for:

- **dotbox-private** is pulled in by `bin/install_dotfiles` on new machines.
  If it moves to `git@nax:`, a new machine needs tailscale up before it can
  clone it, or clone over HTTPS from git.mrks.io with a token. Maybe move it
  last.
- **overbee** and anything else with `bin/deploy` scripts that read the origin
  URL. Check those scripts before repointing.

## Open questions

- Keep `/home/git` on blyt as a read-only archive once everything is migrated,
  or delete it after a few verified dump/restore cycles?
- Forgejo 15 LTS or 17 stable? LTS is the module default and changes less
  often. Upgrades are one-way (the DB schema migrates), so pick before
  importing.
- Sign in with underbee (OIDC login source) or keep a local password plus 2FA?

## Later

- **Actions:** `services.gitea-actions-runner` with
  `package = pkgs.forgejo-runner`, running jobs in podman on nax. It needs
  care with nax's limits (`max-jobs = 2`, jellyfin priority).
- **Push mirrors** to GitHub for projects that should be public.
- **SSH through blyt:** see [ssh-proxy.md](ssh-proxy.md).
