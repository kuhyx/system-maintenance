# This repo keeps an `Arch` PC in good shape

This repo runs the main care tasks of an `Arch` PC on a timer.
This repo got its code from the `testsAndMisc` repo.
That repo holds lots of tools.
It kept its git log when it moved here.
This tree shows the parts of the repo.

```
bin/          periodic-system-maintenance.sh, auto-system-update.sh,
              hosts-file-monitor.sh, shutdown-timer-monitor.sh,
              browser-preexec-wrapper.sh, gpu-hang-recover.sh, x-guard.sh,
              boot-tries-reset.sh, x-boot-check.sh, planned-reboot.sh,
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
So does its Claude session.
One that was at work gets a note to go on.
A user unit, `session-resume-snapshot`, saves the windows each minute too.
So a fault that stops `i3` still leaves a fresh list.
The night lockdown saves them too, and the next login opens them.

## A bad Mesa build no longer leaves you with no screen

The X server draws through Mesa (glamor on zink and NVK).
A broken `mesa-git` build would stop X from starting.
`x-guard.sh` checks X each time the display manager starts.
When X works, it saves the Mesa packages as the last good set.
When X fails after a Mesa change, it puts the last good set back.
With no saved files it puts the repo Mesa back.
Then it restarts the display manager and checks X once more.
If X still fails, it opens Claude on `tty9` with a report of the logs.
You see Claude on the screen, and it asks to fix X.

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
bin/home_tidy.py migrate --plan        # it shows the plan of the big move and just reads
bin/home_tidy.py migrate --apply --yes # it makes the big move, logs each step, and checks its work
bin/install_home_tidy.sh               # it sets up the timer and the note in ~/.zshrc
```

The big move puts each part of `~` in its new place at once.
You run it just once.
A crash may stop the `migrate --apply` step part way.
Then the next run picks up the work where it left off.
The `--remove` flag of `install_home_tidy.sh` takes the timer and the note out.

The scan found each link to an old path that it could.
The big move points each such link to the new path.

- It does that in the `systemd` files, in `/usr/local/bin`, and in `i3`.
- It does that in `~/.claude`, `~/.claude.json`, and the `#!` lines in each `venv`.
- It does that in the `editable` installs and the git hooks.
- It does that in the `compose` files too.
- It does that in code like `Path.home() / "name"` too.

In each repo, it commits the files that it changed and that git tracks.
The `pre-commit` gate of that repo checks each such commit.
It leaves a `symlink` at each old path as a bridge for 14 days.
Then it moves each bridge out of the way.
It checks all paths once more.
If that check comes back clean, it drops each bridge at once.
The tool keeps its state in `~/.local/state/home-tidy/`.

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
When that fails, it asks for each half, down to the one name that fails.
It leaves out a name that a package on this PC provides.
It starts nothing while the lock file of `pacman` is there.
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
- `RUN_ALL_WIPE_DISK=/dev/sda` and `RUN_ALL_PASSWORD` make the `disk` stage ask nothing.

## The main PC sets up a new PC through a door

The main PC has no way into a new PC.
So a door on the main PC lets one new PC in.
You run this line on the main PC.

```bash
bash bin/install_yoga_door.sh
```

The script starts the door as a job that `systemd` runs for the user.
It prints one line with a code.
You type that line on the new PC as your own user.

```bash
curl 192.168.1.10:7411/y | sudo bash -s 123456
```

The line does these things on the new PC.

- It turns `sshd` on and lets the key of the main PC log in.
- It gives your user `sudo` with no password while the main PC works.
- It keeps the PC on with the lid shut.
- It proves that it has the code, and it never sends the code.

The door then pins the `ssh` host key of the new PC and shuts.
It lets one PC in, and ten wrong codes lock it.
It starts one `Claude` session on the main PC.
That session runs `run_all.sh` on the new PC and checks each stage.
It copies the `GitHub` sign-in and the `Claude` sign-in with `setup/yoga_signin_copy.sh`.
The script sends each sign-in through a pipe into `ssh`.
It puts no sign-in in a command line.
It keeps no sign-in in a file on the main PC.
It prints no sign-in.
At the end the session shuts the door on the new PC.
Then it writes its notes to `~/.local/state/yoga-door/report.txt`.
The new PC also shuts the door on its own after 24 hours.

The new PC makes the first call through plain `http`.
So you use the door on your home network only.
The main PC may use `nftables` to block each call from your home network.
Then the door adds one rule to `nftables`.
The rule lets your home network reach the port of the door.
The door takes the rule out when it shuts.

- `python3 setup/yoga_door.py status` prints the state of the door.
- `python3 setup/yoga_door.py reset` makes a new code and a new key.
- `bin/install_yoga_door.sh --remove` takes the door off the main PC.
- `sudo /var/lib/yoga-door/undo.sh` puts the new PC back as it was.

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
