# The big move of `home-tidy` puts each part of `~` in its new place

The `migrate` command of `bin/home_tidy.py` makes the big move.
`README.md` lists each command of the tool.

The big move puts each part of `~` in its new place at once.
You run it just once.
A crash may stop the `migrate --apply` step part way.
Then the next run picks up the work where it left off.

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
