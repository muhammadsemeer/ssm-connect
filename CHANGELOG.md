# Changelog

## [1.0.0] - 2025-07-03
### Added
- Initial release of `ssm-connect` with basic functionality to connect to AWS SSM instances
- Support for creating aliases for instances
- Interactive connection setup
- Basic help and usage instructions
- Installation script for Linux and Mac
- Support for AWS CLI configuration during first use
- Documentation for installation and usage in README.md
- Basic error handling for missing AWS profile

## [1.1.0] - 2025-08-05
### Added
- Added scp functionality to copy files to and from instances

### Changed
- Improved SSM connection handling

## [1.2.0] - 2025-08-12
### Changed
- Improved Instance Id retrieval
- Refactored update logic

### Fixed
- Changelog file missing

## [1.3.0] - 2025-08-13
### Added
- Usage tracking for instance selection in ssm-connect script and sort by usage in interactive mode

## [1.4.0] - 2025-08-13
### Added
- command to check for updates

## [1.4.1] - 2025-08-13
### Fixed
- Showing duplicate update info in --check-update

## [1.5.0] - 2025-09-23
### Added
- add AWS CLI profile option for S3 commands in ssm-connect script

## [1.6.0] - 2026-04-22
### Changed
- Same usage like original scp

### Fixed
- Scp Upload issues

## [2.0.0] - 2026-04-24
### Changed
- AWS profile management to SSO

## [2.0.1] - 2026-04-28
### Fixed
- Auto-trigger SSO login for `--scp` when session is expired or missing

## [2.1.0] - 2026-05-06
### Added
- Alias groups: optional third column in the aliases file lets you tag aliases with a group name (e.g. `api`, `web`)
- `ssm-connect --add-alias` accepts an optional group: `ssm-connect -a <alias> <id> [group]`
- `ssm-connect --set-group <alias> <group>` and `ssm-connect --unset-group <alias>` to manage the group of an existing alias without re-entering the instance id
- `ssm-connect <group>` opens an fzf picker scoped to instances in that group when the argument isn't an alias

### Changed
- `--list-aliases` now renders sectioned by group, with bold-cyan group headers and a dim `ungrouped` section for aliases without a group
- Interactive picker shows a `GROUP` column (when any alias has a group), pinned aligned header, and sorts by group then recent usage
- Usage tracking is now keyed by alias name instead of the full alias-file line (existing usage data will rebuild from the next few interactive picks)

## [2.2.0] - 2026-06-05
### Added
- Bash completion: completes flags, alias names, group names, and `alias:` targets for `--scp`, driven by `~/.ssm-connect/aliases`
- `install.sh` installs the completion script to the platform's bash-completion directory
- `ssm-connect --update` now installs/refreshes bash completion for existing users

## [2.3.0] - 2026-06-09
### Added
- `ssm-connect --install-bash-completion` installs or refreshes bash completion on demand

### Changed
- Update checks now use proper semantic-version comparison, so they're correct across multi-digit versions (e.g. `2.10.0` is newer than `2.9.0`) and tolerant of stray whitespace or a leading `v`
- `--update` verifies the remote version itself and downloads to temporary files first, swapping them into place only after every download succeeds — a failed update can no longer leave a half-written install
- `--check-update` now reports when the update server is unreachable instead of silently treating it as up to date

### Fixed
- A failed network call during the daily update check no longer counts as that day's check, so the next run retries

## [2.4.0] - 2026-06-09
### Fixed
- Aliases containing regex/glob metacharacters (e.g. a `.` or `/`) no longer match or delete the wrong entry — all alias lookups now use exact matching
- `--whats-new` and `--update` now work on macOS (replaced a GNU-only `head` invocation that fails on BSD)
- Interactive picker no longer drops the first alias on the very first run (before any usage history exists)
- Alias edits no longer leave `.bak` files behind in `~/.ssm-connect`

### Changed
- Hardened `--scp`: remote paths are validated and safely quoted before being run on the instance, preventing command injection
- Alias and group names containing whitespace (which would corrupt the alias file) are now rejected with a clear error; instance IDs that don't look like `i-xxxxxxxx` produce a warning
- `--uninstall` now also removes the installed bash-completion file
- All scripts restructured into functions behind a single dispatch entry point; `--help`/`--version`/alias management no longer require `fzf` to be installed

## [2.4.1] - 2026-06-09
### Fixed
- Bash completion now works on macOS: the `bash-completion@2` package (which loads completions there) is installed automatically by `install.sh`, `--install-bash-completion`, and `--update`, and the completion file is written to its lazy-load directory (`$(brew --prefix)/share/bash-completion/completions`) instead of the legacy compat path
- `--install-bash-completion`/`--update` no longer abort silently on macOS when Homebrew is absent (a non-zero return from completion-dir detection tripped `set -e`)

### Note
- macOS defaults to zsh; completion applies to bash sessions and needs `~/.bash_profile` to source `bash-completion@2` (the installer prints the exact line)

## [2.4.2] - 2026-06-09
### Fixed
- `--update` no longer ends with a spurious `tmp_script: unbound variable` error. The updater's temp-file cleanup used a `RETURN` trap, which (being global without functrace) re-fired on the caller's return where those locals are out of scope, tripping `set -u`. The trap now self-clears, and `--update` exits immediately after replacing the on-disk script so bash can't re-read the just-overwritten (longer) file. The update itself always succeeded; only the trailing error was new.

## [2.5.0] - 2026-06-09
### Added
- Native **zsh** completion (`_ssm-connect`): completes flags, alias names, group names, and `alias:` targets for `--scp`, driven by `~/.ssm-connect/aliases` — so completion now works in zsh (the macOS default shell), not just bash
- `ssm-connect --install-zsh-completion` installs/refreshes the zsh completion; `install.sh` now installs both bash and zsh completions, and `--update` refreshes whichever matches your `$SHELL`
- `--uninstall` now also removes the installed zsh completion

## [2.6.0] - 2026-09-08
### Added
- `ssm-connect --configure-sso` runs the AWS SSO setup wizard on demand for the `ssm-session-manager` profile. Previously setup only happened implicitly, on the first connect with no profile present — so a profile pinned to the wrong role, region or start URL had to be fixed by hand in `~/.aws/config`. The command works for both first-time setup and reconfiguring an existing profile, drops a leftover legacy key-based profile first, signs you in if the wizard didn't leave a usable session, and prints the resulting account and role so a wrong-role setup surfaces right away instead of as an access error on the next connect
- Bash and zsh completion for `--configure-sso`

## [2.6.1] - 2026-09-09
### Fixed
- `--scp` now reports why a transfer actually failed. Polling used `list-command-invocations`, which returns only a status, so the failure was always reported as a bare `SSM command failed with status: Failed` followed by the same three setup hints regardless of cause. It now uses `get-command-invocation` and prints the remote command's exit code and its captured stderr/stdout — the real error — and falls back to the exact `aws` command to inspect the invocation when the instance captured no output
- The setup hints are matched against the reported stderr (missing AWS CLI, `AccessDenied`, `NoSuchBucket`, missing path or profile, permission denied), so only the relevant one is shown
- Local failures on the `--scp` path no longer abort with no explanation: staging the file in S3, a rejected `send-command` (including an empty command id), and the post-transfer download from S3 each say which step failed and what to check
- A failed S3 cleanup after a successful download now warns and names the leftover object instead of failing the whole transfer
- `--scp` no longer waits forever when the SSM agent never picks up a command. Only the Pending phase is bounded (120s, override with `SSM_PENDING_TIMEOUT`); once the command is running the wait stays unbounded, so large transfers aren't cut short

## [2.7.0] - 2026-10-14
### Added
- `ssm-connect --info` prints the settings in effect: version, AWS profile and region, the SSO session, start URL, account and role from `~/.aws/config`, the `--scp` bucket and both `--scp` timeouts, and the alias file and install paths. It reads the config file directly, so it's instant and works offline; with no SSO profile set up it says so and points to `--configure-sso`
- Bash and zsh completion for `--info`

### Fixed
- `--scp` works again with roles that aren't allowed `ssm:GetCommandInvocation`. 2.6.1 read the command's status with `get-command-invocation`, which those roles can't call, and ignored the error — so a transfer that had already succeeded on the instance looked like it never started. The wait ran out with `Command is still unregistered after 120s`, and a download never fetched the file. Status now comes from `list-command-invocations --details`, which the roles can call and which carries the same exit code and output for failure reports
- If the status check itself fails (e.g. an expired SSO session or a missing permission), `--scp` now stops with the AWS error instead of waiting on a status it can't read
- A failed transfer's real error is no longer cut off. The instance-side `aws s3 cp`/`rm` now run with `--only-show-errors`: their progress lines filled the 2,500 characters of output SSM returns before the error was reached
- Long `--scp` transfers are no longer killed after 1 hour. The SSM command now gets a 48-hour execution limit (the most `AWS-RunShellScript` allows) instead of the 1-hour default; override with `SSM_EXECUTION_TIMEOUT`

### Changed
- The wait for the SSM agent to pick up an `--scp` command now defaults to 10 minutes (was 120s); override with `SSM_PENDING_TIMEOUT`

## [2.8.0] - 2026-12-01
### Note
- **Action needed before 28 May 2027:** run `ssm-connect --update-plugin` (or check with `session-manager-plugin --version`) so your `session-manager-plugin` is 1.2.764.0 or later. From that date AWS refuses Session Manager sessions from older plugins, because they don't sign the `ssmmessages:OpenDataChannel` call that opens the session. `--scp` doesn't use the plugin and is unaffected

### Added
- `ssm-connect --update-plugin` installs AWS's latest `session-manager-plugin`: the `.pkg` on macOS, the AUR package on Arch, the `.deb` on other Linux. It asks for your sudo password, and warns if the result is still too old (the Arch AUR package can lag AWS's release)
- Connecting with a plugin older than 1.2.764.0 now warns and offers to update it on the spot. Answer `n`, or let the update fail, and it still connects: until 28 May 2027 an older plugin works. From this version on, `--update` makes the same offer

### Changed
- `install.sh` now upgrades a `session-manager-plugin` older than 1.2.764.0 instead of skipping it because one is installed. It prints the plugin version it ends up with, and warns if that is still too old

## [2.9.0] - 2026-12-01
### Note
- **Apple Silicon Macs:** `--update` may not have been updating you. The installer put ssm-connect in `/opt/homebrew/bin`, but `--update` always wrote to `/usr/local/bin`, so wherever `/opt/homebrew/bin` comes first on your `PATH` the old copy kept running. Check with `which -a ssm-connect`: if `/opt/homebrew/bin/ssm-connect` is listed first, re-run the installer once: `curl -fsSL https://raw.githubusercontent.com/muhammadsemeer/ssm-connect/master/install.sh | bash`

### Added
- Completion setup now finishes the job. `install.sh`, `--install-zsh-completion`, `--install-bash-completion` and `--update` check whether a new terminal would load completion. If it wouldn't, they show the lines your shell's startup file needs and offer to add them: `~/.zshrc` for zsh, `~/.bash_profile` (or the login file you already have) for bash on macOS. The lines go in a marked block that `--uninstall` removes, and setups that already load completion, like oh-my-zsh, are left alone. Before, the macOS hint asked only for the `FPATH` line, so if nothing else ran `compinit`, completion didn't work in new terminals

### Security
- `--update` and the completion installers now download from the release's git tag instead of `master`, and refuse any file whose SSH signature doesn't verify against the release key built into ssm-connect. A change pushed to the repository, or a hijacked GitHub account, can't reach you unless it was released and signed. Verifying uses `ssh-keygen`, which comes with OpenSSH
- `--scp` no longer lets a crafted local file name run commands on the instance. Uploading into a directory (`alias:/path/`) appended the file's name after the remote path was checked, so a name containing a quote broke out of the command that runs as root
- `--scp` stages files in S3 under a random 128-bit name instead of a timestamp and a 15-bit number, since the bucket is shared with many instance roles. Each transfer is now checksummed (SHA-256) where the file starts and checked where it lands. An upload is written beside the destination and only renamed over it once the checksum matches. The staged copy is removed however the transfer ends, including when it fails
- `install.sh` downloads into a private temporary directory instead of fixed `/tmp` paths. It runs as root on Linux, so another local user could swap the AWS CLI installer it ran from `/tmp/aws`
- The update banner and last-check files moved from the shared `/tmp` to `~/.cache/ssm-connect/`, so another account on the same machine can't plant the banner text or block it

### Fixed
- `--update` and `--uninstall` now act on the copy of ssm-connect that actually runs, so Apple Silicon Macs (installed to `/opt/homebrew/bin`) update correctly. `--uninstall` removes every installed copy, and `install.sh` updates the copy that runs and removes the other one
- `--uninstall` no longer damages `~/.aws/config`. It deleted the header of the section after its profile, usually `[sso-session …]`, which broke every other profile using that session
- `--scp` uploading to an existing directory without a trailing `/` now says so, instead of leaving an oddly named file inside it. `~/` in a remote path means `/home/ubuntu/`, and a remote path may no longer start with `-`
- `--update-plugin` and `install.sh` detect Arch from `/etc/os-release`'s `ID`/`ID_LIKE` instead of any mention of "arch" in that file. They install the `.rpm` on RPM-based distributions and the ARM builds on ARM Linux, instead of assuming a Debian x86 machine
- `install.sh` installs the latest tagged release rather than whatever is on `master`. It finds the user's home with `getent`/`dscl` instead of `eval`, and sets ownership to the user's own login group instead of assuming a group with the same name

## [3.0.0] - 2026-12-01
### Note
- **No AWS account's settings are built in any more.** If `--scp` worked for you before, set the bucket once: `ssm-connect --config scp-bucket <bucket>`. If your instances' copy relied on an AWS profile, also run `ssm-connect --config scp-aws-profile ssm`, since earlier versions always passed `--profile=ssm` on the instance. The region now comes from your AWS profile, which the SSO setup already filled in

### Added
- `ssm-connect --config` shows and changes settings, saved in `~/.ssm-connect/config`: `region`, `scp-bucket`, `scp-user` and `scp-aws-profile`. Each can also be set with an environment variable (`SSM_CONNECT_REGION`, `SSM_CONNECT_SCP_BUCKET`, …). Values are checked before use, since they end up in commands run as root on instances
- `--scp` asks for its S3 bucket the first time it runs and saves it
- README: an "AWS setup" section listing what instances, the sign-in role and the bucket need

### Changed
- The region comes from `--config region`, else the AWS profile's region, else `AWS_REGION`, instead of a fixed region
- On the instance, the copy uses the instance's IAM role unless `scp-aws-profile` is set, instead of always passing `--profile=ssm`. It runs as `scp-user` (default `ubuntu`), and `~/` in a remote path is that user's home
- The SSO setup explains which role, region and output format to pick, instead of naming one organisation's roles
