<p align="center"><img src="docs/icon.png" width="128" alt=""></p>
<h1 align="center">GPUTally</h1>
<p align="center">Your GPU supercomputer usage, in the macOS menu bar.</p>
<p align="center">
  <a href="https://github.com/dritoshi/GPUTally/releases/latest"><img src="https://img.shields.io/github/v/release/dritoshi/GPUTally?style=flat-square&amp;color=0a0a0c" alt="Latest release"></a>
  <a href="https://github.com/dritoshi/GPUTally/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/dritoshi/GPUTally/ci.yml?branch=main&amp;style=flat-square&amp;label=build%20%26%20test" alt="Build and test status"></a>
  <a href="#install"><img src="https://img.shields.io/badge/macOS-14%2B-0a0a0c?style=flat-square" alt="macOS 14 or later"></a>
  <a href="https://github.com/dritoshi/homebrew-tap"><img src="https://img.shields.io/badge/brew-dritoshi%2Ftap%2Fgputally-orange?style=flat-square" alt="Homebrew: dritoshi/tap/gputally"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/dritoshi/GPUTally?style=flat-square&amp;color=6e5aff" alt="License: MIT"></a>
</p>
<p align="center">English | <a href="README.ja.md">日本語</a></p>

<p align="center">
  <img src="docs/popover-light.png" width="300" alt="Menu bar popover, light mode">
  <img src="docs/popover-dark.png" width="300" alt="Menu bar popover, dark mode">
</p>

GPUTally logs in to your cluster over SSH and reads your usage with standard Slurm commands. The app is in English or Japanese, following your Mac's language. The names and numbers in the screenshots are made up.

What it shows:

- Cumulative GPU hours for a period (fiscal year, month, or since a date you choose), with your own usage next to the whole account's
- GPU hours today and this month, GPUs running now, and pending jobs, for you and for the account
- Daily and monthly charts, plus breakdowns by GPU type, account, and user, with your share in its own color
- Usage against a limit, compared with how much of the period has passed; the menu bar icon changes once you reach the limit
- Whether the cluster can be reached, when the data was last updated, and when the next update is due

## Install

Requires macOS 14 or later. Install it with [Homebrew](https://brew.sh):

```bash
brew install dritoshi/tap/gputally
```

```bash
gputally
```

GPUTally lives in the menu bar and has no Dock icon. Homebrew builds it from source on your Mac, using the Command Line Tools.

To open it from the Applications folder as well:

```bash
ln -s "$(brew --prefix)/opt/gputally/GPUTally.app" /Applications/
```

Without Homebrew, clone this repository, run `./scripts/build-app.sh`, and move `dist/GPUTally.app` to `/Applications`.

### Update

Settings → About shows whether a new version is available. The daily automatic check can be turned off there.

```bash
brew update && brew upgrade gputally
```

After upgrading, run `gputally` again. If the old version is still open, it quits when the new one starts.

### Uninstall

Quit GPUTally first. To remove your settings too, delete `~/Library/Application Support/GPUTally`.

```bash
brew uninstall gputally
```

## Getting started

![Settings window](docs/settings.png)

GPUTally runs your own `/usr/bin/ssh`, with your usual keys and `~/.ssh/config`. It never asks for or stores passwords or keys.

1. Connect to the VPN if your cluster needs one.
2. Run `ssh your-host` in Terminal and check that you can log in without typing a password.
3. If your key has a passphrase, register it with `ssh-add --apple-use-keychain ~/.ssh/your-key`. To keep it working after a restart, add this to `~/.ssh/config`:

   ```
   Host *
     AddKeysToAgent yes
     UseKeychain yes
   ```

4. Enter the host in Settings and press Test Connection. It tells you which step failed: configuration, key, network, login, or fetching the data.
5. Once login works, GPUTally lists the Slurm accounts you belong to, and you can pick one or more from the Account menu under Usage. For a name that isn't listed, choose Type a Name.

If you use another ssh-agent such as 1Password's, set it with `IdentityAgent` in `~/.ssh/config`. An `SSH_AUTH_SOCK` set in your shell profile doesn't reach apps opened from Finder.

### Clusters that need a password or one-time code

Press Log In with Terminal and authenticate there. GPUTally reuses that connection (SSH ControlMaster) for as long as it lasts, and closes it when you quit. If you set `ControlPath` in `~/.ssh/config`, GPUTally uses that connection instead and leaves it open. Don't use this if your center forbids connection sharing.

## Your usage and the whole account

Every update fetches both your usage and that of the other people in the account. The Usage to show setting only chooses which of the two appears in the menu bar and is compared with the limit.

Some clusters hide other people's jobs (`PrivateData` in slurmdbd includes `jobs`), so regular users see only their own. GPUTally then gets the total for everyone else from `sreport`. It does the same when it finds no jobs from other people and can't tell whether they're hidden.

- "Others" is the account total from `sreport` minus your own usage from `sreport`. These are hourly rollups, so the most recent usage isn't included.
- "Account total" is your latest usage from `sacct` plus "others". It differs from the `sreport` account total only by your own most recent usage.
- Child accounts are included in the account total.
- Today, this month, charts, breakdowns, running, and pending cover only your own jobs.
- If the totals are hidden too (`PrivateData` includes `usage`), or `sreport` isn't available, the account total shows "—".

If the cluster doesn't use accounts (you belong to none, and none of your jobs has one), GPUTally adds up every user's jobs and shows them as "Cluster total". If jobs are private, it shows "—" and explains why.

If you don't pick an account, your own usage also includes accounts you no longer belong to.

## Settings and network access

Under Display you can follow the system appearance or always use light or dark mode. Changes to a cluster take effect only after you press Save.

The app uses English or Japanese, whichever comes first in your Mac's language list, and English if neither is there. Dates, times, and numbers follow your region.

Settings are stored in `~/Library/Application Support/GPUTally/config.json`. The `history` folder next to it holds the records of finished jobs (user name, account, number of GPUs, and times). They include other people's jobs, so only you can read them. Job names aren't kept. Removing a cluster also deletes its records.

GPUTally talks only to the clusters you set up (including jump hosts) and to GitHub, where it checks for new versions. It never sends your usage or settings to GitHub.

When it fetches usage from a cluster, it doesn't use ssh-agent, X11, or port forwarding, even if your `~/.ssh/config` turns them on.

## Connection status

| Status | Meaning | Automatic updates |
|---|---|---|
| Up to date | The last update succeeded | At the interval you set |
| Can't reach the cluster | The VPN is down, for example | Resume once it's reachable (checked every minute and when the network changes) |
| The cluster isn't responding | Connected, but the update didn't finish within the time limit | Retry at the interval you set |
| Login required | The key can't be used, or a password is needed | Stopped, so repeated failures don't get you blocked |
| Host key needs to be verified / has changed | New host, or its key differs from the saved one | Stopped |
| Couldn't get your usage | Login worked, but a command failed | Retry at the interval you set |

The menu bar item is dimmed while the data can't be updated. A value that couldn't be read from the cluster is shown as "—", not 0.

## How usage is calculated

GPU hours = allocated GPUs × elapsed time. There is no weighting by GPU model, so the result may differ from the points your center charges.

- Whole = you (`sacct -u you`) + others (`sacct -a -A account`, without you).
- All jobs from `sacct -X -D` are clipped to the period and added up. Requeued jobs count once per run.
- The number of GPUs is `gres/gpu` in `AllocTRES`. Time when a GPU was allocated but idle is included.
- A partitioned GPU (MIG, for example) counts as one, as Slurm records it.
- Suspended time is excluded. Slurm doesn't report when a job was suspended, so daily and monthly figures spread it evenly over the job's run.
- Jobs with no end time that are also missing from `squeue` are skipped, and the app shows how many.
- Days follow your Mac's time zone.
- The limit set in Slurm comes from `GrpTRESMins` and `GrpTRESRaw` in `sshare`. Depending on the configuration, that usage decays over time and won't match the cumulative value. QOS limits aren't supported.

### Keeping the load on clusters low

- **Refresh interval**: 2 hours by default, 1 hour at minimum. Set it for all clusters under General, or for one cluster in its own settings. Opening the app or waking your Mac doesn't trigger an update until the interval has passed. The Refresh button always updates right away.
- **Only what's new**: GPUTally keeps a record of finished jobs on your Mac. After the first update, it asks `sacct` only for jobs from 24 hours before the previous update onward. The 24-hour overlap catches jobs that Slurm records late.
- **Full reads**: Once a week, it reads everything since the start of the period again. It also does so when your settings, accounts, or job visibility change, or when a job that was running last time can't be found. Corrections that Slurm makes more than 24 hours late can take up to about a week to show up.
- **Compression**: Job lists are compressed before they're sent.

If fetching the whole account takes 60 seconds or more, GPUTally stops and shows only your usage. If the whole update takes more than 100 seconds, it also stops the commands still running on the cluster.

The only Slurm commands it runs are `sacct`, `squeue`, `sshare`, `sreport`, and `sacctmgr show`. The rest are standard tools such as `date`, `id`, and `awk`. It writes nothing on the cluster.

## Clusters without Slurm

Set Source to Other (custom command) to run any command and read numbers from its output with a regular expression. There are presets for ABCI 3.0 (`show_point`) and TSUBAME4.0 (`t4-user-info group point`). Both follow the sample output in the official documentation and haven't been tested on the real systems.

The usage command and the setup command run on the cluster with your own permissions. If someone gives you a command, check what it does before you enter it.

## Development

```bash
./scripts/check.sh
```

This builds the app, runs the tests, and checks that every piece of text has an English translation. You need only the Command Line Tools, not Xcode. The tests use a fake `ssh` and fake Slurm commands from `Tests/Fixtures` and never connect to a cluster. GitHub Actions runs the same checks on every push to `main` and on every pull request.

Text in the source code is Japanese, and the English is in `Resources/en.lproj/Localizable.strings`.

Redraw the icon with `swift scripts/make-icon.swift Resources/AppIcon.icns`. The version is set in `scripts/version.sh`.

## Acknowledgements

The idea of showing usage in the menu bar and the layout of the app were inspired by [CodexBar](https://github.com/steipete/CodexBar).

## License

[MIT](LICENSE)
