"""The Python half of terminator-fast (bin/terminator_fast.c tells the whole).

It runs inside that program: `terminator_fast.py TERMINATOR LOOK take|make`.
With `take`, the C half shows a window with a shell already. The unchanged
Terminator starts here and gets that window and that terminal where it would
make its own. With `make` Terminator makes them itself, as always.

After each start the look (font, colours, scroll bar) goes to the file LOOK,
from which the C half draws the next first window.
"""

import configparser
import ctypes
import ctypes.util
import functools
import importlib
import os
import runpy
import sys
import traceback
import uuid
from pathlib import Path
from typing import Any

# The slow imports of Terminator, one at a time: the window lives in between.
SLOW = (
    "logging",
    "asyncio",
    "gi.repository.GLib",
    "gi.repository.Gdk",
    "gi.repository.Gtk",
    "psutil",
    "dbus.service",
    "dbus.glib",
    "configobj",
    "terminatorlib.config",
)


def stamp(path: Path) -> int:
    """The time of a file as the C half counts it, 0 with no file."""
    try:
        return path.stat().st_mtime_ns // 1000
    except OSError:
        return 0


def color(rgba: Any) -> str:
    return f"rgb({round(rgba.red * 255)},{round(rgba.green * 255)},{round(rgba.blue * 255)})"


def is_plain(terminator: Any) -> bool:
    """One window with one terminal and nothing the C half cannot draw."""
    if len(terminator.windows) != 1 or len(terminator.terminals) != 1:
        return False
    config, terminal = terminator.config, terminator.terminals[0]
    return bool(
        config["window_state"] == "normal"
        and not config["borderless"]
        and not config["always_on_top"]
        and not config["sticky"]
        and terminal.config["background_type"] == "solid"
        and not (
            terminal.config["use_custom_command"]
            or terminal.config["login_shell"]
            or terminal.config["http_proxy"]
            or terminal.layout_command
            or terminal.directory
        )
    )


def look_of(terminator: Any, program: Path) -> dict[str, str]:
    from gi.repository import Gtk
    from terminatorlib.util import get_config_dir, shell_lookup

    terminal = terminator.terminals[0]
    config, settings = terminal.config, Gtk.Settings.get_default()
    bar = config["scrollbar_position"]
    return {
        "simple": str(is_plain(terminator)).lower(),
        "config": str(stamp(Path(get_config_dir()) / "config")),
        "program": str(stamp(program)),
        "shell": shell_lookup() or "/bin/sh",
        "term": config["term"],
        "colorterm": config["colorterm"],
        "theme": settings.get_property("gtk-theme-name"),
        "dark": str(settings.get_property("gtk-application-prefer-dark-theme")).lower(),
        "font": terminal.vte.get_font().to_string(),
        "cell_height": str(terminal.vte.get_cell_height_scale()),
        "cell_width": str(terminal.vte.get_cell_width_scale()),
        "fg": color(terminal.fgcolor_active),
        "bg": color(terminal.bgcolor),
        "palette": "".join(f"{color(c)};" for c in terminal.palette_active[:16]),
        "cursor_shape": str(int(terminal.vte.get_cursor_shape())),
        "cursor_blink": str(config["cursor_blink"]).lower(),
        "scrollbar": bar if bar in ("left", "right") else "",
    }


def save_look(path: Path, values: dict[str, str]) -> None:
    parser = configparser.RawConfigParser()
    parser["look"] = values
    path.parent.mkdir(parents=True, exist_ok=True)
    new = path.with_suffix(f".{os.getpid()}")
    with new.open("w") as out:
        parser.write(out, space_around_delimiters=False)
    new.replace(path)


class ReadyVte:
    """The Vte module, whose first Terminal() is the one on the screen."""

    def __init__(self, real: Any, ready: Any) -> None:
        self._real, self._ready = real, ready

    def __getattr__(self, name: str) -> Any:
        return getattr(self._real, name)

    def Terminal(self) -> Any:
        return self._ready


def claim_name() -> bool:
    """Take the D-Bus name of Terminator now, False when another one has it.

    In one step, so of two that start at the same moment only one gets it.
    """
    try:
        from terminatorlib import ipc

        bus = ipc.dbus.SessionBus().get_object(
            "org.freedesktop.DBus", "/org/freedesktop/DBus"
        )
        # The flags of Terminator itself, which is happy to own it already.
        return bus.RequestName(ipc.BUS_NAME, ipc.dbus.UInt32(1 | 4)) in {1, 4}
    except Exception:  # noqa: BLE001 - no D-Bus, or it is off in the config
        return True


def own_cwd(pid: int | None = None) -> str | None:
    try:
        return os.readlink(f"/proc/{pid or 'self'}/cwd")
    except OSError:
        return None


def quicker_windows() -> None:
    """Two things Terminator does for each new window, without the detour."""
    from terminatorlib import terminal

    # psutil reads all there is to know of a process, 35-70 ms, for its folder.
    terminal.get_pid_cwd = own_cwd
    # Each window looks up libX11 by running ldconfig, 13-30 ms.
    cached: Any = functools.cache(ctypes.util.find_library)
    ctypes.util.find_library = cached


def take_over(lib: Any, done: list[Any]) -> None:
    """Terminator's first window and terminal are the ones on the screen."""
    from gi.repository import Gtk, Vte
    from terminatorlib import terminal as terminal_module
    from terminatorlib.factory import Factory
    from terminatorlib.util import shell_lookup
    from terminatorlib.window import Window

    make_window, make_terminal = Factory.make_window, Factory.make_terminal

    def ready_window(self: Any, **kwargs: Any) -> Any:
        Factory.make_window = make_window
        if not lib.tf_adopt_window(hash(Window.__gtype__)):
            raise RuntimeError("the window class of Terminator is not a plain one")
        window = next(w for w in Gtk.Window.list_toplevels() if isinstance(w, Window))
        window.__init__()
        window.on_window_realize(window)
        done.append(window)
        return window

    def ready_terminal(self: Any, **kwargs: Any) -> Any:
        Factory.make_terminal = make_terminal
        vte = done[0].get_child().get_children()
        vte = next(w for w in vte if isinstance(w, Vte.Terminal))
        lib.tf_release_terminal()
        # Its size is right already: another one for a moment redraws the shell.
        vte.set_size = lambda *_: None
        terminal_module.Vte = ReadyVte(Vte, vte)
        try:
            terminal = terminal_module.Terminal()
        finally:
            terminal_module.Vte = Vte
            del vte.set_size
        terminal.uuid = uuid.UUID(lib.tf_uuid().decode())
        terminal.pid = lib.tf_pid()
        terminal.command = shell_lookup()
        done.append(terminal)
        return terminal

    Factory.make_window, Factory.make_terminal = ready_window, ready_terminal


def after_layout(look: Path, program: Path, done: list[Any]) -> None:
    """What to do once Terminator has its windows: save the look."""
    from gi.repository import GLib
    from terminatorlib.terminator import Terminator

    original = Terminator.layout_done

    def layout_done(self: Any) -> None:
        Terminator.layout_done = original
        if done:
            # The window has been there for a while. Terminator would now call
            # it to the front, also when the user went elsewhere meanwhile.
            self.prelayout_windows = self.last_active_window = None
        original(self)
        if done:
            window, terminal = done
            terminal.vte.grab_focus()
            terminal.emit("title-change", terminal.get_window_title())
            if window.is_active():
                self.last_active_window = window.uuid

        def save() -> bool:
            try:
                save_look(look, look_of(self, program))
            except Exception:  # noqa: BLE001 - the next start is only slower
                traceback.print_exc()
            return False

        GLib.idle_add(save, priority=GLib.PRIORITY_LOW)

    Terminator.layout_done = layout_done


def main() -> None:
    program, look, mode = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
    lib = ctypes.CDLL(None)
    lib.tf_uuid.restype = ctypes.c_char_p
    lib.tf_adopt_window.argtypes = [ctypes.c_size_t]
    done: list[Any] = []
    sys.argv = [str(program)]
    sys.path[0] = str(program.parent)  # as if Python had started it
    try:
        import gi

        for name, version in (
            ("Gdk", "3.0"),
            ("Gtk", "3.0"),
            ("Pango", "1.0"),
            ("Vte", "2.91"),
        ):
            gi.require_version(name, version)
        if mode == "take":
            for name in SLOW:
                importlib.import_module(name)
                lib.tf_pump()
            if not claim_name():
                # Another one started at the same moment. Terminator would give
                # its window to that one and end, and this shell with it.
                sys.argv.append("--no-dbus")
            take_over(lib, done)
        quicker_windows()
        after_layout(look, program, done)
        runpy.run_path(str(program), run_name="__main__")
    except Exception:
        if mode != "take" or len(done) == 2:
            raise
        traceback.print_exc()
        look.unlink(missing_ok=True)
        lib.tf_plain()


main()
