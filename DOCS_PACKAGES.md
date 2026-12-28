# Each PC keeps the same packages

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
A name that failed in `aur` waits three days for its next try.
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
