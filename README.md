# SSM Connect

A lightweight CLI wrapper around AWS Systems Manager for connecting to EC2 instances, managing aliases, and copying files — without opening SSH ports.

> Version **3.0.0** has no AWS account's settings built in: the region comes from your AWS profile, and `--scp` asks for its S3 bucket the first time. See [Upgrading to 3.0.0](#upgrading-to-300) if you used an earlier version.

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
[ℹ️] When the wizard asks:
       role:           pick the one that gives you Session Manager access
       default region: the region your instances are in
       output format:  json

SSO session name (Recommended): my-sso
SSO start URL [None]: https://<your-org>.awsapps.com/start
SSO region [None]: <your IAM Identity Center region>
SSO registration scopes [sso:account:access]: [Press ENTER]
...
```

You'll be redirected to your browser to authenticate. After authentication:

- **When prompted for a role**, choose the permission set that gives you Session Manager access (see [AWS setup](#aws-setup)).
- **Default region**: the region your instances are in. ssm-connect uses it for every AWS call; `ssm-connect --config region <region>` overrides it.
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
     Identity: arn:aws:sts::111122223333:assumed-role/SessionManagerAccess/jane
     Region:   us-east-1
```

### Subsequent runs

Every command checks your SSO session. If it's expired, `ssm-connect` automatically runs `aws sso login` for you — no manual re-auth needed.

```bash
ssm-connect webserver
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

Group related instances under a shared name (e.g. `api`, `web`, `workers`) so you can pick from the group without remembering individual aliases.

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
ssm-connect webserver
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
ssm-connect --scp ./config.yaml webserver:/home/ubuntu/config.yaml

# trailing slash preserves original filename
ssm-connect --scp ./config.yaml webserver:/home/ubuntu/
# → /home/ubuntu/config.yaml
```

### Download (remote → local)

```bash
# explicit destination filename
ssm-connect --scp webserver:/var/log/app.log ./app.log

# directory / trailing slash preserves original filename
ssm-connect --scp webserver:/var/log/app.log ./
# → ./app.log
```

`~/` in a remote path is the home of the user the copy runs as (`ubuntu` unless you set `scp-user`).

### How it works

Transfers go through an S3 bucket you choose as an intermediary. The first `--scp` asks for its name and saves it; change it with `ssm-connect --config scp-bucket <bucket>`.

1. **Upload**: local file → S3 → SSM command pulls it to the instance → S3 cleanup
2. **Download**: SSM command pushes instance file → S3 → local download → S3 cleanup

Each file is checksummed (SHA-256) where it starts and checked where it lands. Staged copies get random names and are removed when the transfer ends.

Requirements on the instance:
- AWS CLI installed, usable by the user the copy runs as (`scp-user`, default `ubuntu`)
- An IAM role (instance profile) that can read and write the bucket. If that user's CLI should use a named AWS profile instead, set `scp-aws-profile`.

### Timeouts

| Variable | Default | What it bounds |
|---|---|---|
| `SSM_PENDING_TIMEOUT` | `600` (10m) | Seconds to wait for the instance's SSM agent to pick up the command |
| `SSM_EXECUTION_TIMEOUT` | `172800` (48h, the AWS maximum) | Seconds the copy may run on the instance before SSM stops it |

```bash
SSM_PENDING_TIMEOUT=1800 ssm-connect --scp ./big.tar.gz webserver:/home/ubuntu/
ssm-connect --info   # show the values currently in effect
```

---

## Configuration

ssm-connect has no AWS account's details built in. Settings are saved in `~/.ssm-connect/config`, and set with `--config`:

```bash
ssm-connect --config                          # show every setting and where its value comes from
ssm-connect --config scp-bucket my-bucket     # set one
ssm-connect --config scp-aws-profile ''       # clear one
```

| Key | Default | What it does | Environment override |
|---|---|---|---|
| `region` | the AWS profile's region | Region of your instances, used for every AWS call | `SSM_CONNECT_REGION` |
| `scp-bucket` | none; `--scp` asks on first use | S3 bucket `--scp` stages files in | `SSM_CONNECT_SCP_BUCKET` |
| `scp-user` | `ubuntu` | User on the instance that runs the copy and owns the files; `~` is its home | `SSM_CONNECT_SCP_USER` |
| `scp-aws-profile` | none, so the instance's IAM role | AWS CLI profile that user uses to reach the bucket | `SSM_CONNECT_SCP_AWS_PROFILE` |

An environment variable wins over the saved value. Values are checked before use, since they end up in commands that run on your instances.

---

## AWS setup

What an administrator needs to set up once:

**Instances**
- The SSM Agent running and registered with Systems Manager (an instance role with the `AmazonSSMManagedInstanceCore` managed policy).
- For `--scp`: the AWS CLI installed, and the instance role allowed `s3:GetObject` and `s3:PutObject` on the bucket's objects.

**The role people sign in with** (an IAM Identity Center permission set)
- `ssm:StartSession` on the instances and on the `SSM-SessionManagerRunShell` document.
- `ssm:TerminateSession` and `ssm:ResumeSession` on their own sessions.
- `ssmmessages:OpenDataChannel` on `arn:aws:ssm:*:*:session/*`. AWS requires this from **28 May 2027**.
- For `--scp`: `ssm:SendCommand` on the instances and on the `AWS-RunShellScript` document, `ssm:ListCommandInvocations`, and `s3:PutObject`, `s3:GetObject` and `s3:DeleteObject` on the bucket's objects.

**The `--scp` bucket**
- Any private bucket both of the above can reach. Staged files are deleted after each transfer; a lifecycle rule that expires objects after a day cleans up any an interrupted transfer leaves behind.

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

## Upgrading to 3.0.0

Earlier versions had one organisation's settings built in. If `--scp` worked for you before, set them once:

```bash
ssm-connect --config scp-bucket <the bucket you used>
# Only if your instances' copy relied on an AWS profile (earlier versions always passed --profile=ssm):
ssm-connect --config scp-aws-profile ssm
```

The region now comes from your AWS profile, which the SSO setup already filled in. If ssm-connect says no region is set, run `ssm-connect --config region <region>`.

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
- The instance needs the AWS CLI, usable by the copy's user (`ssm-connect --config scp-user <user>` to change it)
- The instance's IAM role (or the profile set with `scp-aws-profile`) needs read and write access to the bucket
- `ssm-connect --config` shows the values in use

**More help**
```bash
ssm-connect --help
```

> ⚠️ Ensure you have the required IAM permissions for Systems Manager / Session Manager. See the [AWS docs](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-getting-started.html) for details. Avoid granting an admin-level permission set to the role ssm-connect signs in with; [AWS setup](#aws-setup) lists what it needs.

---

## License

[MIT](LICENSE)
