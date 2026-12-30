#!/bin/sh
# Open a Terminator window by asking the running Terminator over D-Bus: ~70 ms,
# against 190-560 ms for the `terminator` command, which first loads Python and
# GTK only to send the same request (measured 2026-12-30).
# With no Terminator running the call fails at once and a normal start follows.
name="net.tenshu.Terminator2$(printf %s "$DISPLAY" | md5sum | cut -d' ' -f1)"
busctl --user --auto-start=no --timeout=10 call \
	"$name" /net/tenshu/Terminator2 "$name" new_window >/dev/null 2>&1 ||
	exec terminator "$@"
