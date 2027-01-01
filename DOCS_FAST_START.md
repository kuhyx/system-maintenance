# Six programs show a window at once

## Helium shows a window at once

```bash
bash setup/helium_resident.sh
```

This script keeps Helium in RAM, with no window.
So a click shows a window at once.
The first window brings back your last tabs.
It takes some RAM all the time.

## Terminator shows a window at once

```bash
bash setup/terminator_fast.sh
```

This script builds `terminator-fast`, which `i3` starts on `super+Return`.
It shows the window first, and then it loads Terminator into it.
It takes no RAM while you have no such window.
It shows the small sum window on `super+c` too.

## `KeePassXC`, `PCManFM`, `Thunar` and `Evince` show a window at once

```bash
bash setup/fast_apps.sh
```

This script puts a small start file for each of them in `~/.local/bin`.
The `super+p` key and other programs then use that file.
KeePassXC shows an empty window first.
You can type your password at once.
The other three show an empty window first too.
They keep each small image on the disk.
They take no RAM while they are closed.
