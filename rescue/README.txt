RESCUE FOR KUHY'S DESKTOP (written 2026-12-05, updated 2026-12-07 for linux-mainline + mesa-git)

1. Plug in the SystemRescue USB, power on, press F11 (ASRock boot menu), pick the
   "UEFI: <your USB>" entry (it must be UEFI, not legacy). Boot the default option.
2. At the root prompt type:

     mkdir -p /mnt/esp && mount /dev/nvme0n1p1 /mnt/esp && bash /mnt/esp/rescue/restore.sh

   This checks/repairs the disk, clears the one-time boot and makes "Arch Linux (linux)"
   the default (linux-mainline stays in the menu). If mesa-git is installed it puts the
   repo Mesa back (copy on the stick, kuhy-rescue/good-mesa/). Nothing else changes.
3. Still not booting? Run it again with one word added:
     bash /mnt/esp/rescue/restore.sh rebuild   rebuilds every initramfs + the bootloader
     bash /mnt/esp/rescue/restore.sh boot      copies back /boot as saved on 2026-12-05
   Try "rebuild" first: the kernel was updated after 2026-12-05, so "boot" is a last resort.
4. umount -R /mnt/kuhy-root; reboot, and pull the USB out while it restarts.

Boot loader as it was before linux-mainline (2026-12-07): /var/backups/boot-loader-2026-12-07/
  on the disk, and kuhy-rescue/boot-loader-2026-12-07/ on the stick.
Saved state (on the main disk): /var/backups/known-good-2026-12-05/
  boot/ (copy of /boot), SHA256SUMS, etc.tar.zst (all of /etc), packages.txt (pacman -Q)
Restore one /etc file by hand, e.g.:
  tar --zstd -xf /mnt/kuhy-root/var/backups/known-good-2026-12-05/etc.tar.zst -C /mnt/kuhy-root etc/X11/xorg.conf
Add DRY=1 in front of any command above to see what it would do without changing anything.

THE RESCUE USB STICK (rebuilt 2026-12-05, label RESCUE1102, SystemRescue 11.02)
  Plug it in, power on, F11, pick the USB's UEFI entry. The first menu item
  "RESTORE kuhy desktop: boot linux, repo Mesa ... (safe, automatic)" starts after 10 s and runs
  restore.sh by itself; when it says Finished, pull the stick and press Enter.
  The second item also copies back the known-good /boot (from the disk, or from
  the copy on the stick in /kuhy-rescue/known-good/). The normal SystemRescue
  items follow; the script is at /run/archiso/bootmnt/kuhy-rescue/restore.sh there.

AI HELP (third menu item on the stick): boots a desktop with Firefox open on this
help file, Gemini and claude.ai (wired network connects by itself). Copy the text of
AI-HELP.txt into Gemini or Claude and follow it one command at a time.
For Claude Code in a terminal: double-click "Claude Code (terminal)" on the desktop
(if Xfce asks, choose "Launch Anyway"), or open a terminal and run
bash /run/archiso/bootmnt/kuhy-rescue/start-claude.sh ; log in when asked.
