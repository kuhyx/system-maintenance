# This repo keeps an `Arch` PC in good shape

This repo runs the main care tasks of an `Arch` PC on a timer.
This repo got its code from the `testsAndMisc` repo.
It kept its git log when it moved here.

```
bin/          periodic-system-maintenance.sh, auto-system-update.sh,
              hosts-file-monitor.sh, shutdown-timer-monitor.sh,
              browser-preexec-wrapper.sh, gpu-hang-recover.sh, x-guard.sh,
              boot-tries-reset.sh, x-boot-check.sh, planned-reboot.sh,
              changebrightness.sh (the brightness keys of sxhkd),
              BetterDiscord.sh (starts the BetterDiscord installer),
              session_resume.py + _session_resume_core.py,
              the usage_report Python modules,
              and home_tidy.py + its _home_tidy_* modules
bin/lib/      catchup_timer, distro_detect, nvidia_pmon, packages,
              system_services
systemd/      the units and timers, and system.conf.d/90-watchdog.conf
pacman-hooks/ linux-mainline-boot-tries.hook
rescue/       restore.sh, README.txt, AI-HELP.txt for the SystemRescue stick
logrotate/    log rotation for the maintenance log
```

## A GPU fault no longer ends the session

Sometimes `nouveau` kills the GPU channel of the X server.
Then the screen stops, but the PC runs on.
`gpu-hang-recover.sh` sees this in the kernel log.
It saves the open windows with `session_resume.py`.
It turns on a one-time auto login and restarts the display manager.
After the new login it turns the auto login off again.
Then `session_resume.py` opens the windows again on their workspaces.
Each terminal comes back in its folder.
So does its Claude session, with a note to go on.
A user unit, `session-resume-snapshot`, saves the windows each minute too.
So a fault that stops `i3` still leaves a fresh list.
The night lockdown only hides the desktop.
It saves the windows too, for a crash or a reboot.

## A bad Mesa build no longer leaves you with no screen

X needs Mesa for each draw (`glamor` on `zink` and `NVK`).
A bad `mesa-git` build would stop the X server.
`x-guard.sh` checks X each time `lightdm` starts.
When X works, the script saves the Mesa packages as the last good set.
When X fails after a Mesa change, the script puts that set back.
First it checks that the set still loads.
If the set does not load, the script puts the repo Mesa back.
It does the same when it has no saved set.
Then the script starts `lightdm` once more and checks the X log.
If X still fails, the script starts Claude on `tty9`.
Claude reads the logs and finds the fault.

## A bad new kernel boots the old one instead

The PC boots `linux-mainline`, the newest kernel, by default.
`linux` stays in the boot menu as the fallback.
The boot entry starts with 3 boot tries.
Each boot uses one try.
A boot that gets all the way up marks the entry as good.
After 3 failed boots, `systemd-boot` moves the entry to the end.
Then `linux` boots by itself.
Each update of `linux-mainline` runs `boot-tries-reset.sh` from a pacman hook.
That gives the new kernel its 3 tries back.
`linux` has 3 boot tries too, and `linux-lts` comes last.
A boot counts as good only once X works.
`x-boot-check.sh` waits up to 8 minutes for `x-guard.sh` to see a working X.
If X does not work by then, the PC reboots into the next try.
A kernel panic reboots the PC after 10 seconds.
A hard hang stops the hardware watchdog, and the board resets after 2 minutes.

If all of that fails, the SystemRescue stick (label `RESCUE1102`) helps.
Its first boot menu item runs `rescue/restore.sh` by itself.
That script makes `linux` the default kernel.
If `mesa-git` is in place, it puts the repo Mesa back from the stick.
To update the stick, copy the `rescue/` files to `kuhy-rescue/` on it.
Copy them to `/boot/rescue/` too.

## A planned reboot keeps the session

Run `sudo planned-reboot.sh now` to reboot on purpose.
It saves the open windows to their own file.
Each Claude session gets a note that the PC reboots soon.
After 2 minutes it saves the windows again and turns on a one-time auto login.
Then it stops the Claude sessions and reboots.
After the reboot, `session-resume-after-reboot.service` waits for the login.
It turns the auto login off and opens the saved windows again.
Each Claude session gets a note to go on.

## The `home-tidy` tool keeps `~` clean and clear

`home-tidy.toml` lists the top folders that `~` may hold, and no more.
That list holds `src vendor services data media games sdk archive inbox Downloads Documents`.
A user timer moves each other thing to `~/inbox` once an hour.
A short note shows the last sweep log each time you sign in.
That note starts no new process.
The tool never wipes a file for good.

```bash
bin/home_tidy.py check                 # it checks the rules and gives exit 1 if one fails
bin/home_tidy.py sweep [--dry-run]     # it moves each odd top thing to ~/inbox and logs it
bin/home_tidy.py undo [last|all|<ts>]  # it rolls back sweeps, last first, but never the big move
bin/home_tidy.py layout [--check]      # it sets up the tool paths and user folders of a new PC
bin/home_tidy.py migrate --plan        # it shows the plan of the big move and just reads
bin/home_tidy.py migrate --apply --yes # it makes the big move, logs each step, and checks its work
bin/install_home_tidy.sh               # it sets up the timer and the note in ~/.zshrc
```

The `layout` command gives a new PC the same paths as the main PC.
It writes its block of paths to `~/.zshenv` when that file has none.
That block puts the files of Go, Flutter and the Android `SDK` in `~/sdk`.
The command sets each `XDG` folder that is not as `home-tidy.toml` says.
The install stage of `run_all.sh` runs that command as its first step.
The `--remove` flag of `install_home_tidy.sh` takes the timer and the note out.
The tool keeps its state in `~/.local/state/home-tidy/`.
`DOCS_HOME_TIDY.md` tells what the big move does.

## Each PC keeps the same packages

The `packages/` folder holds one list for each package tool.
Each of `pacman`, `aur`, `flatpak`, `pipx`, `uv-tool` and `cargo` has a list.
Each line names one package, with its source when it needs one.
The `packages/host-only.txt` file holds names that never sync, with `*` as a wild card.
A package like `nvidia` or `linux-lts` fits only one PC, so it stays out.

The `pkgsync` user timer runs `bin/pkgsync.py sync` each hour.
It finds what came on or off this PC since the last run.
It writes that to the lists, then it runs `git commit` and `git push`.
Its `git pull` gets the news from the other PCs too.
It adds each package on the list that this PC lacks.
It asks `pacman` for all of them in one go.
When that fails, it tries each half of the names.
It splits a half that fails, down to the one name at fault.
It leaves out a name that a package here has in its `provides`.
A name from the AUR that failed waits three days for its next try.
It starts nothing while the lock file of `pacman` is there.
It skips a run while `yay` runs or that lock is from this boot.
Else the list would get a name from a half-done job.
It skips a tool from a folder that this PC lacks.
It drops a package here when some other PC took it off the list.
If some other package needs it, `pacman -D --asdeps` keeps it.
The first run on a PC adds packages but drops none.
It only names the packages that just that PC has.
The `~/.local/state/pkgsync/report.txt` file says what the last run did.

- `bin/pkgsync.py diff` shows what this PC lacks and what only it has.
- `bin/pkgsync.py save` writes the lists from this PC.
- `bin/install_pkgsync.sh` sets up the timer; `scripts/deploy.sh` does it too.
- A new PC needs just this one line.
  It gets this repo, sets up the timer and runs it once:
  `curl -fsSL https://raw.githubusercontent.com/kuhyx/system-maintenance/main/scripts/pkgsync_bootstrap.sh | bash`

## One line sets up a whole new PC

```bash
curl -fsSL https://raw.githubusercontent.com/kuhyx/system-maintenance/main/run_all.sh | bash
```

The `run_all.sh` script works on a fresh `Arch` PC and on the `Arch` USB stick.
Each step first checks what is there.
It acts only on what is missing, so you can run it again at any time.
It works in these stages, in this order.

- `disk` runs only on the USB stick, as `root`.
  It asks which disk to erase, and you type the name of the disk in full.
  It asks for a password, puts `Arch` on the disk and makes the user.
  It copies the Wi-Fi you joined with `iwctl`.
  Then you pull the stick out and reboot.
  The rest runs by itself the first time you log in.
- `base` gets `git`, `gh`, `yay`, the build tools and the `claude` CLI.
  In a terminal it then starts the `GitHub` sign-in and the `Claude` sign-in.
  You sign in, and the same run goes on.
  Press `Ctrl-C` to skip a sign-in.
- `repos` gets each new repo and brings the rest up to date.
  With no `GitHub` sign-in it gets the public ones.
  A folder that holds files already still gets its repo.
  The repo puts its files there.
  The script keeps each old file in `~/.local/state/run_all/replaced`.
- `tune` sets the PC up for the parts it has.
  It reads the RAM size, the count of `CPU` threads and the `GPU`.
  It sets up `zram` swap at the size that fits the RAM.
  It adds `~/.local/bin` to the `PATH` that each new shell gets.
  It adds the same path for each job that `systemd` runs for the user.
  A PC with less than 12 `GB` of RAM also gets `systemd-oomd`.
  That ends the one app that eats the RAM before the whole PC stalls.
- `packages` turns on `multilib`, brings the packages up to date and runs `pkgsync`.
  First it clears a `pacman` lock file that this boot did not make.
  Then it adds `DownloadUser = alpm` to `pacman.conf` when no such line is there.
  With none, a `pacman-git` build gets a file and then hangs.
  Next it brings the packages up to date, at most once a day.
  When that step fails, the stage installs no package.
  Each step waits out a `pacman` lock.
  The `setup/pins.conf` file lists the packages that must keep one version.
  The script gets that version from `archive.archlinux.org` and holds it.
  Each game repo needs `Godot 4.7.2`, so the file lists it.
- `install` runs the script that sets each repo up on this PC.
  The `setup/repos.conf` file holds one line for each repo.
  A repo with no line gets just what its lock files name.
  The stage skips each folder in `~/src` that has no `GitHub` repo.
  The stage also builds the page of each Flutter web app.
  It builds them one at a time.
  So the first start of such an app has no build to wait for.
  Some repos need a big `GPU`.
  The stage skips them on a PC with none.
  This stage keeps its scratch files on the disk, not in RAM.
- `verify` checks for failed units, free memory and free disk.

Some things just you can give: a sign-in, a session file, an answer.
The script does not fail on these.
It lists them at the end under "your turn", each with the command to run.
Do them, then run the script again.
A sign-in is on that list only when you skipped it, or when no terminal was there.

The script is in three files.
The `run_all.sh` file holds the first stages and loads the other two when it needs them.
The `setup/run_all_disk.sh` file holds the `disk` stage.
The `setup/run_all_stages.sh` file holds the stages from `tune` to `verify`.
It takes them from this repo when the repo is on the disk, and from `GitHub` when it is not.
The log at `~/.local/state/run_all/run.log` names each step before the output of that step.

These lines show the other ways to run it.

- `run_all.sh tune verify` runs just the stages you name.
- `run_all.sh --dry-run` changes nothing and says what is missing.
  It works with the pasted line too: add `-s -- --dry-run` after `bash`.
  On a new PC it lists each repo that this PC would install.
  On the USB stick it names the disks and erases none.
- `RUN_ALL_ROLE=main` also sets up the services that are tied to one account.
  Leave it out on a second PC, so that two PCs do not answer as one.
  A second PC also gets the `repos-follow` timer.
- `RUN_ALL_WIPE_DISK=/dev/sda` and `RUN_ALL_PASSWORD` make the `disk` stage ask nothing.

## A second PC gets each fix by itself

The `repos-follow` user timer runs `bin/repos-follow.sh` each hour.
It takes what was pushed to `GitHub` for each repo in `~/src`.
It leaves a repo with work of its own as it is.
When a pinned package or a unit file changed, it runs the installer of that repo too.
The line in `setup/repos.conf` says which one.
It never asks for a password.
When an installer needs one, a message on the desktop names the repo.
The hourly root job also renews the evening shutdown check from `digital-wellbeing`.
The main PC gets no such timer, since you do the work there.

- `bin/install_repos_follow.sh` sets up the timer.
- `bin/install_repos_follow.sh --remove` takes it off.

## The laptop runs three services while the main PC is off

`tutor`, `signal-bot` and `todoImplementer` each have one outside account.
So only one PC may run them at a time, and by default that is the main PC.
`bin/failover.py` runs on both PCs and moves the three services over.

- The main PC shuts down or sleeps: the laptop starts them 5 minutes later.
- The main PC loses its power or its network: the laptop starts them after 10 minutes.
- The main PC comes back: the laptop stops them and hands them over.

The state goes over as encrypted files in the private repo `failover-state`.
The key is in `~/.config/failover/key` on the two PCs and nowhere else.
A card that a PC has not finished stays with that PC.

The other PC still shows `tutor`: `tutor-peer.service` gets it from the main PC.
It also gets what you did there, so the locks know.
This PC stops the link before it runs `tutor`.

- `bin/failover.py status` says who runs them now.
- `sudo systemctl stop failover` hands them over at once.
- `setup/failover_install.sh` sets it up, and its head lists the files a laptop needs.

## The main PC sets up a new PC through a door

The main PC has no way into a new PC.
So a door on the main PC lets one new PC in.
You run this line on the main PC.
It prints the line that you type on the new PC.

```bash
bash bin/install_yoga_door.sh
```

`DOCS_YOGA_DOOR.md` tells what the door does and how you take it off.

## One script sets up the tool

```bash
sudo bash bin/install_usage_monitoring.sh
```

The script installs `atop`, `nvtop`, `netdata`, and `xclip`.
Then it sets up the timers.
It finds out on its own which kind of `distro` the PC runs.
It does not care where you keep this repo on the disk.

## These steps run the tests

```bash
python -m pytest tests -q          # it tests each `usage_report` and `home_tidy` module
for t in tests/test_*.sh; do bash "$t"; done
```

`tests/conftest.py` puts `bin/` on `sys.path`.
The `bin/` folder holds scripts that each run on their own.
You do not install those scripts as a package.

## The old repo kept one test

This repo did not get `test_shutdown_timer_monitor.sh` from the old repo.
It tests the part that hands out the jobs, with `setup_midnight_shutdown.sh`.
The `digital-wellbeing` part of the code owns that script.
So the old repo keeps the test with that half of the pair.
