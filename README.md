# SSM Connect

A lightweight CLI wrapper around AWS Systems Manager for connecting to EC2 instances, managing aliases, and copying files — without opening SSH ports.

> Version **2.0.0** introduces SSO-based AWS authentication and `scp`-compatible file transfer syntax. See [Migrating from 1.x](#migrating-from-1x) if upgrading.

---

## Install

**Linux**
```bash
curl -fsSL https://raw.githubusercontent.com/muhammadsemeer/ssm-connect/refs/heads/master/install.sh | sudo bash
```

**macOS**
```bash
curl -fsSL https://raw.githubusercontent.com/muhammadsemeer/ssm-connect/refs/heads/master/install.sh | bash
```

Verify:
```bash
ssm-connect --help
```

---

## First-time setup (AWS SSO)

On the first run, `ssm-connect` auto-launches the AWS SSO setup flow:

```bash
ssm-connect
[INFO] AWS profile 'ssm-session-manager' not found. Starting SSO setup...
[⚠️ ] When prompted for a role, choose: ssm-session-<your-name>

SSO session name (Recommended): ssm
SSO start URL [None]: https://<your-org>.awsapps.com/start
SSO region [None]: ap-south-1
SSO registration scopes [sso:account:access]: [Press ENTER]
...
```

You'll be redirected to your browser to authenticate. After authentication:

- **When prompted for a role**, choose the permission set matching **`ssm-session-<your-name>`** — this is the role that has SSM/Session-Manager access.
- **Default region**: `ap-south-1`
- **Output format**: `json`
- **Profile name**: leave as default (will be `ssm-session-manager`)

You can also run the setup explicitly at any time, instead of waiting for the first connect to trigger it:

```bash
ssm-connect --configure-sso
```

Use it to **re-run** the wizard when the profile already exists — e.g. it's pinned to the wrong role, region or start URL — rather than hand-editing `~/.aws/config`. Press ENTER at any prompt to keep the current value. When it finishes, it signs you in if needed and prints the account and role you actually ended up with, so a wrong-role setup surfaces immediately:

```bash
ssm-connect --configure-sso
[🔁] Reconfiguring AWS profile 'ssm-session-manager'.
...
[✅] SSO configured for profile 'ssm-session-manager'.
     Account:  111122223333
     Identity: arn:aws:sts::111122223333:assumed-role/ssm-access-semeer/semeer
     Region:   ap-south-1
```

### Subsequent runs

Every command checks your SSO session. If it's expired, `ssm-connect` automatically runs `aws sso login` for you — no manual re-auth needed.

```bash
ssm-connect addons
[🔐] SSO session expired or not signed in. Launching 'aws sso login'...
# browser opens, you sign in, then the command proceeds
```

> ⚠️ Legacy key-based profiles (`aws_access_key_id` / `aws_secret_access_key` in `~/.aws/credentials`) from older versions are automatically detected and removed on first run of 2.0.0.

---

## Aliases

Map short names to EC2 instance IDs so you never have to type them:

```bash
# add / update (group is optional)
ssm-connect -a webserver i-67849xxxx
ssm-connect -a api-1 i-67849xxxx api

# list — sectioned by group
ssm-connect -l

# remove
ssm-connect -r webserver
```

Aliases are stored in `~/.ssm-connect/aliases`.

---

## Alias groups

Group related instances under a shared name (e.g. `api`, `tiles`, `workers`) so you can pick from the group without remembering individual aliases.

```bash
# attach an existing alias to a group (no need to re-enter the instance id)
ssm-connect --set-group api-1 api

# clear an alias's group
ssm-connect --unset-group api-1
```

The group is stored as an optional third column in `~/.ssm-connect/aliases`. Aliases without a group still work exactly as before and show up under `ungrouped` in `--list-aliases`.

---

## Connect to an instance

**Interactive selector** (fuzzy search, sorted by group then recent usage):
```bash
ssm-connect
```

**Direct connect by alias:**
```bash
ssm-connect addons
```

**Pick from a group** — if the argument matches a group name (and isn't an alias), an fzf picker opens scoped to that group:
```bash
ssm-connect api
# api › api-1   i-aaaaaaa
#       api-2   i-bbbbbbb
```

---

## Copy files (scp)

Version 2.0.0 replaces the old `--scp <alias> <src> <dest>` syntax with native `scp`-style `alias:path` notation.

### Upload (local → remote)

```bash
# explicit destination filename
ssm-connect --scp ./config.yaml addons:/home/ubuntu/config.yaml

# trailing slash preserves original filename
ssm-connect --scp ./config.yaml addons:/home/ubuntu/
# → /home/ubuntu/config.yaml
```

### Download (remote → local)

```bash
# explicit destination filename
ssm-connect --scp addons:/var/log/app.log ./app.log

# directory / trailing slash preserves original filename
ssm-connect --scp addons:/var/log/app.log ./
# → ./app.log
```

### How it works

Transfers go through an S3 bucket (`ssm-scp`) as an intermediary:

1. **Upload**: local file → S3 → SSM command pulls it to the instance → S3 cleanup
2. **Download**: SSM command pushes instance file → S3 → local download → S3 cleanup

Requirements on the instance:
- AWS CLI installed (used as user `ubuntu`)
- An AWS profile named `ssm` with access to the `ssm-scp` bucket, **or** an attached IAM role with equivalent permissions

### Timeouts

| Variable | Default | What it bounds |
|---|---|---|
| `SSM_PENDING_TIMEOUT` | `600` (10m) | Seconds to wait for the instance's SSM agent to pick up the command |
| `SSM_EXECUTION_TIMEOUT` | `172800` (48h, the AWS maximum) | Seconds the copy may run on the instance before SSM stops it |

```bash
SSM_PENDING_TIMEOUT=1800 ssm-connect --scp ./big.tar.gz addons:/home/ubuntu/
ssm-connect --info   # show the values currently in effect
```

---

## Updates

```bash
# see what version you're on
ssm-connect --version

# check for a new version
ssm-connect --check-update

# upgrade
ssm-connect --update

# release notes for the installed version
ssm-connect --whats-new

# install AWS's latest session-manager-plugin (asks for sudo)
ssm-connect --update-plugin
```

The script also runs a background version check once per day and shows an update hint at the top of any command when a new release is available.

`--update` downloads the release from its git tag and checks each file's signature against the release key built into `ssm-connect`. It refuses anything that doesn't verify, so a change pushed to the repository can't reach you unless it was released and signed. Verifying needs `ssh-keygen`, which comes with OpenSSH on macOS and Linux.

**session-manager-plugin 1.2.764.0 or later is required from 28 May 2027.** AWS refuses sessions from older plugins after that date. If yours is older, connecting (and `--update`) warns and offers to update it on the spot, and `--update-plugin` does the same at any time. `--scp` doesn't use the plugin.

---

## Shell completion

`ssm-connect` ships **bash** and **zsh** completion scripts (both complete flags, alias names, group names, and `alias:` targets for `--scp`). `install.sh` sets up both, and `--update` refreshes whichever matches your `$SHELL`. You can also (re)install them on demand:

```bash
ssm-connect --install-bash-completion
ssm-connect --install-zsh-completion
```

A completion file only loads if your shell's startup file turns completion on. After installing, `install.sh`, these commands and `--update` start your shell the way a new terminal would and check that ssm-connect's completion loads. If it doesn't, they show the lines your startup file needs and ask before adding them:

```text
[ℹ️] New terminals won't load completion until ~/.zshrc has:
       FPATH="/opt/homebrew/share/zsh/site-functions:$FPATH"
       autoload -Uz compinit && compinit
[❓] Add these lines to ~/.zshrc now? [Y/n]
```

The lines go between `# >>> ssm-connect completion >>>` and `# <<< ssm-connect completion <<<` markers, and `--uninstall` removes them. If your setup already loads completion (oh-my-zsh and similar run `compinit` for you), nothing is changed. Without a terminal to ask on, they only print the lines.

### bash

**Linux** — works out of the box.

**macOS** — completion needs the `bash-completion@2` package, which `install.sh`, `--install-bash-completion` and `--update` install with Homebrew, and bash 4.2 or later (macOS's own `/bin/bash` is 3.2; `brew install bash` for a newer one). The line that loads it goes in `~/.bash_profile`, or in `~/.bash_login` or `~/.profile` if you use one of those instead:

```bash
[ -r "$(brew --prefix)/etc/profile.d/bash_completion.sh" ] && . "$(brew --prefix)/etc/profile.d/bash_completion.sh"
```

### zsh

The completion (`_ssm-connect`) installs to `$(brew --prefix)/share/zsh/site-functions` on macOS, or `/usr/local/share/zsh/site-functions` or `/usr/share/zsh/site-functions` on Linux. It loads once that directory is on your `$fpath` and `compinit` has run, so `~/.zshrc` needs, with the `FPATH` line **before** `compinit`:

```bash
FPATH="$(brew --prefix)/share/zsh/site-functions:$FPATH"   # macOS
autoload -Uz compinit && compinit
```

If it still doesn't complete in a new terminal, clear the completion cache: `rm -f ~/.zcompdump*`, then open a new terminal.

---

## Uninstall

```bash
ssm-connect --uninstall
```

Removes the CLI, the completion files, `~/.ssm-connect/`, the SSO profile block from `~/.aws/config` and `~/.aws/credentials`, and any completion lines ssm-connect added to your shell's startup file.

---

## Migrating from 1.x

| 1.x | 2.0.0 |
| --- | --- |
| Access keys via `aws configure` | AWS SSO via `aws configure sso` |
| `ssm-connect --scp <alias> <src> <dest>` | `ssm-connect --scp <src> <dest>` with `alias:path` colon notation |
| Manual re-auth on expiry | Automatic `aws sso login` refresh |

On first run after upgrade, the legacy key-based profile is detected and removed, and you'll be walked through SSO setup.

---

## Troubleshooting

**`ForbiddenException: No access` when calling `GetRoleCredentials`**
The role pinned in your profile doesn't have access to the SSO account. Fix:
```bash
ssm-connect --configure-sso    # re-run the wizard and pick the correct role
# or patch just the role in place:
aws configure set sso_role_name "<correct-role>" --profile ssm-session-manager
```

**SSM command fails during scp**
- Instance must have AWS CLI installed under user `ubuntu`
- Instance must have access (via IAM role or a local `ssm` profile) to the `ssm-scp` S3 bucket

**More help**
```bash
ssm-connect --help
```

> ⚠️ Ensure you have the required IAM permissions for Systems Manager / Session Manager. See the [AWS docs](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-getting-started.html) for details. Avoid granting admin-level permission sets to the `ssm-session-*` role.
