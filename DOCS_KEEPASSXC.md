# KeePassXC can sign you in

```bash
bash setup/keepassxc_browser.sh
```

This script lets each browser talk to KeePassXC.
It adds one part to Helium and Chromium.
Then you do two things, once.

- You press `Ctrl+Q` in KeePassXC, then `super+p`.
- You start each browser again, click the KeePassXC button and pick `Connect`.
  Then you type a name for it.

Chromium can not get a new version of that part on its own.
You run the script again to get it.

The `super+p` key shows KeePassXC, and the same key hides it.
It puts the window on the screen to the right.
If a film fills that screen, the window takes the left one.
If a film fills each screen, you get a note and no window.
`bin/keepassxc_key.sh` does this for the `i3` config of `testsAndMisc`.

KeePassXC shows an empty window first.
You can type your password at once.
`setup/fast_apps.sh` sets that up.
