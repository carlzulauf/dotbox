# SSH proxy: git@mrks.io to Forgejo on nax

An exploration, not a commitment. [forgejo.md](forgejo.md) ships with SSH going
straight to `git@nax` over the tailnet. This doc looks at making
`git@mrks.io:carl/<repo>.git` reach Forgejo on nax too, so clones and pushes
work from anywhere, not just the tailnet.

## Requirements

1. Same host and port as today: `mrks.io:22`, user `git`.
2. `dokku@mrks.io` deploys are untouched, along with carl's own logins to blyt.
3. Traffic to nax goes over the tailnet. nax isn't exposed to the internet.
4. Nice to have: existing `git@mrks.io:<name>` remotes for the ~60 legacy bare
   repos in `/home/git` keep working, both before and after each repo moves to
   Forgejo.

## The core constraint

SSH can't be routed by username at the TCP level. The username is sent inside
the encrypted session, after key exchange. HAProxy, nginx `stream` and DNAT
only see an IP and port, so on a single `ip:22` they can't send `git` one way
and `dokku` another.

That leaves three ways to do it:

- **Let blyt's sshd authenticate the user** and run a forced command for `git`
  that relays to nax (options A and B). sshd already handles each user
  separately, so dokku is unaffected by design.
- **Put an SSH-aware proxy in front of sshd**, one that terminates the
  connection, reads the username and opens a new connection upstream (options
  C and D). Every login to blyt then goes through it.
- **Avoid a single `ip:22`**: route on the client, or use a different address
  (options E and F).

## Option A: forced-command router in blyt's sshd (recommended)

blyt's `git` account keeps its authorized keys, but each key line gets a forced
command. The command is a small script that looks at `SSH_ORIGINAL_COMMAND`:

| Request path | Action |
| --- | --- |
| `owner/repo(.git)` | Relay to Forgejo: `ssh git@nax "git-upload-pack 'owner/repo.git'"` |
| `name`, and `/home/git/name` exists | Legacy repo, not migrated yet: serve it locally with `git-shell -c` |
| `name`, no local repo | Legacy name that has moved: relay to `carl/name.git` on nax |
| Anything else (shell, scp, odd paths) | Refuse |

The third row means old `git@mrks.io:overbee` remotes keep working after
migration with no client changes. Forgejo paths always contain a slash and
legacy ones never do, so the rules can't overlap.

### Why it meets the requirements

- **Port 22 is still plain sshd.** Nothing new listens anywhere.
- **dokku is unaffected.** sshd uses `/home/dokku/.ssh/authorized_keys` for
  dokku and `/home/git/.ssh/authorized_keys` for git. The router only exists
  in the second file.
- **nax stays tailnet-only.** blyt already reaches it at
  `nax` (100.87.126.116), the same way the overbee proxy does.
- **It's plain OpenSSH:** a ~40-line script, one key pair, and a `Match`
  block. blyt runs OpenSSH 8.9 (Ubuntu 22.04), which has everything needed.

### Identity: everything acts as carl

Forgejo works out who you are from the key that reached nax's sshd. Through
the router, that's always blyt's relay key, not the key on your laptop. So:

- Register blyt's relay key (`forgejo-relay@blyt`) on carl's Forgejo account
  as an ordinary SSH key. Every operation through mrks.io then acts as carl
  with carl's permissions.
- Who can use git@mrks.io is decided by `/home/git/.ssh/authorized_keys` on
  blyt, not by the keys in Forgejo's UI. That means two key lists: Forgejo
  for direct `git@nax`, blyt's file for `git@mrks.io`.
- That's fine with one user. Anyone who can use git@mrks.io today already has
  a full shell on every repo, so it's no looser than now. With more users it
  breaks down; see option B.

### Sketch

`/usr/local/bin/git-router` on blyt (not hardened; a starting point):

```bash
#!/bin/bash
# Forced command for git@mrks.io: serve legacy flat repos from /home/git,
# relay everything else to Forgejo on nax over the tailnet.
set -euo pipefail

die() { echo "git-router: $*" >&2; exit 1; }

cmd=${SSH_ORIGINAL_COMMAND:-}
re="^git[ -](upload-pack|receive-pack|upload-archive) '?/?([A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)?)'?$"
[[ $cmd =~ $re ]] || die "only git fetch/push is allowed here"
verb="git-${BASH_REMATCH[1]}"
path="${BASH_REMATCH[2]%.git}"
[[ $path == *..* || $path == .* ]] && die "bad path"

if [[ $path != */* ]]; then
  if [[ -d $HOME/$path ]]; then
    exec git-shell -c "$verb '$path'"   # legacy, not migrated yet
  fi
  path="carl/$path"                     # legacy name, now on Forgejo
fi

ssh_opts=(-T -i "$HOME/.ssh/forgejo_relay_ed25519" -o BatchMode=yes -o ConnectTimeout=10)
[[ -n ${GIT_PROTOCOL:-} ]] && ssh_opts+=(-o "SetEnv=GIT_PROTOCOL=$GIT_PROTOCOL")
exec ssh "${ssh_opts[@]}" git@nax "$verb '$path.git'"
```

Git LFS over SSH (`git-lfs-authenticate`, `git-lfs-transfer`) would need its
own match that relays to nax. Legacy repos don't use LFS, and HTTPS through
git.mrks.io already covers LFS, so leave it out at first.

blyt changes:

```
# /etc/ssh/sshd_config.d/git-router.conf
Match User git
    AcceptEnv GIT_PROTOCOL    # git protocol v2. Without it, git falls back to v0
    DisableForwarding yes
    PermitTTY no
```

```
# /home/git/.ssh/authorized_keys, one line per client key
restrict,command="/usr/local/bin/git-router" ssh-ed25519 AAAA... carl@xps
```

Plus a relay key pair at `/home/git/.ssh/forgejo_relay_ed25519` (registered on
carl's Forgejo account), and nax's host key in `/home/git/.ssh/known_hosts`.

nax changes: none beyond forgejo.md. The NixOS module already adds
`AcceptEnv GIT_PROTOCOL` for the `git` user. Once this is live, switch
`SSH_DOMAIN` from `nax` to `mrks.io` so the UI shows `git@mrks.io:carl/x.git`.
Tailnet machines can keep using `git@nax` directly.

### Costs and failure modes

- **The interactive shell for git@mrks.io goes away.** Admin work on legacy
  repos becomes `sudo -u git -i` from carl's account. You can check
  `/home/git/.bash_history` first to see what that shell has been used for.
- **If nax is down,** relayed operations fail with an ssh connect error after
  10 seconds. Unmigrated legacy repos still work.
- **Latency:** an extra SSH handshake (blyt to nax, already measured at about
  60ms for overbee). Only noticeable on many small fetches.
- **Two places to manage keys** (see Identity). A small script could build
  blyt's file from Forgejo's API if it gets annoying.
- **Validate the script carefully:** it's the only thing between the internet
  and a shell on blyt as `git`. Keep the regex strict, never `eval`, and
  quote everything.

### Test plan

1. Install the router with an extra key first, leaving the current key line as
   it is, so a mistake can't lock out the existing setup.
2. `git ls-remote git@mrks.io:overbee` (legacy, served locally) and
   `git ls-remote git@mrks.io:carl/<migrated>.git` (relayed).
3. A push to each, a push to a renamed legacy repo (rewritten to `carl/<name>`),
   and `ssh git@mrks.io` / `ssh git@mrks.io 'ls'` both refused.
4. `GIT_TRACE_PACKET=1 git ls-remote ...` shows `version 2` (GIT_PROTOCOL gets
   through).
5. `git push dokku@mrks.io:<app>` still deploys.
6. Then swap the real key lines over to `restrict,command=...`.

## Option B: per-key identity via AuthorizedKeysCommand

This is how Gitea's docs set up "SSH passthrough" for Gitea in a container,
applied across hosts. blyt asks Forgejo which key is connecting and relays it
as that key, so Forgejo sees the real user.

- blyt sshd: `Match User git` → `AuthorizedKeysCommand /usr/local/bin/forgejo-keys %u %t %k`.
  The script SSHes to a restricted relay account on nax that runs
  `forgejo keys -e git -u %u -t %t -k %k`. It returns Forgejo's
  `command="… serv key-N"` line, rewritten to point at a blyt relay
  (`/usr/local/bin/forgejo-relay key-N`).
- The relay forwards `key-N` plus the original command to nax. There, a forced
  command on the relay account runs `forgejo serv key-N` with that original
  command.

Gains: keys live only in Forgejo, with real per-user identity and permissions.

Costs:

- **blyt can act as any Forgejo key**, so nax has to fully trust it.
- **Every SSH auth attempt for `git`,** including internet scanners, triggers a
  round trip to nax. The script has to be fast, time out, and deny access if
  it fails.
- **Two custom scripts plus a nax account,** more than option A.
- **The legacy routing** from option A still has to be added on top.

Only worth it if other people get Forgejo accounts and push through mrks.io.

## Option C: sshpiper in front of blyt's sshd (not recommended)

[sshpiper](https://github.com/tg123/sshpiper) is an SSH reverse proxy that
routes by username. It would take `:22`, move sshd to something like
`127.0.0.1:2222`, and route `git` to `nax:22` and everyone else to local sshd.

This breaks requirement 2. Every dokku push and every admin login to blyt
would go through it, and it terminates SSH. That means it needs its own key
mapping to re-authenticate upstream, it changes the host key situation, and a
bug or bad config locks you out of blyt. It's also an extra daemon with no
Ubuntu package. Far too big a change for one git user.

## Option D: build a custom proxy (not recommended)

A Go daemon using `golang.org/x/crypto/ssh` can't share `:22` with sshd unless
it sits in front, which makes it option C written from scratch. It would also
have to handle PTYs, agent forwarding and port forwards for carl's own logins.
A narrower version that only speaks git would have to run on a different port
or IP, and then options E/F do the same job with no code.

## Option E: route on the client (no server work)

If your SSH config is managed by your dotfiles (dotbox-private?), every
machine can send `git@mrks.io` to nax itself:

```
Match host mrks.io user git
    HostName nax
    ProxyJump carl@mrks.io   # only needed off the tailnet. Drop it to connect directly
```

- Auth goes end to end against nax's sshd, so Forgejo sees the real key and
  identity is per key.
- No change on blyt beyond carl being able to reach nax, which it already can.
- It only works on machines with that config. Any `git@mrks.io:<flat name>`
  remote (legacy repos) goes to nax too, so it only fits once migration is
  done. `ProxyJump` also opens a second SSH session through blyt as carl.

A good stopgap, and possibly all that's needed for one user.

## Option F: a second address for git (DNAT)

Give git its own name pointing at a second IP on blyt, for example
`git.mrks.io` on an extra IPv6 or failover IPv4. DNAT `that-ip:22` to
`nax:22` over the tailnet. blyt's sshd never sees the traffic.

- Port 22, end-to-end auth with nax, real per-key identity, no scripts.
- Downsides: the clone host becomes `git@git.mrks.io`, not `git@mrks.io`. It
  needs an extra IP from blyt's provider (IPv6-only would fail on IPv4-only
  networks), and blyt needs `ip_forward` plus MASQUERADE rules. nax's sshd
  would then take internet traffic through blyt, so lock it down with a
  `Match Address 100.123.141.58` (blyt's tailnet IP) → `AllowUsers git` block
  on nax.
- Doesn't meet requirement 1 as written, but it's the cleanest option if the
  hostname can change.

## Recommendation

1. **Now:** SSH straight to `git@nax` (forgejo.md). Add the option E
   client-side `Match` once the legacy repos have moved, if remote hostnames
   matter.
2. **If git@mrks.io needs to work from anywhere,** including machines without
   your dotfiles: option A. It's a small script on stock sshd, can't affect
   dokku, and the legacy rewrite lets the migration run gradually with no
   remote changes.
3. **Option B only if Forgejo gets more users.** Skip C and D.

## Open questions

- What is git@mrks.io's interactive shell used for today? Check
  `/home/git/.bash_history` before option A takes it away.
- After migration, should the router keep serving any legacy repos locally, or
  should every flat name go to `carl/<name>`?
- Does blyt's provider give a free IPv6 range (needed for option F)?
