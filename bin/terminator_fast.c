/* terminator-fast: a Terminator window in under 100 ms, also with none running.
 *
 * Terminator is Python. Python, GTK and the terminal widget alone need 120 ms
 * before the first line of Terminator runs, and a whole start took 330-540 ms
 * (measured 2026-12-30). The same window from C needs 40-60 ms. So:
 *
 * 1. A running Terminator gets the request over D-Bus.
 * 2. With none running, this program shows the window and starts the shell.
 *    Then it loads Python into this same process, and terminator_fast.py runs
 *    the unchanged /usr/bin/terminator, which takes over the window and the
 *    terminal in it. From then on this process is a normal Terminator.
 * 3. With any argument, or when the look of the last start is unknown or not a
 *    plain window, Terminator makes its own window as always.
 *
 * terminator-fast --popup ROLE TITLE WIDTHxHEIGHT COMMAND... shows one small
 * window with the same look for one command (the calculator of $mod+c). It stays
 * a plain one: no Python, no splits. Ctrl+Shift+C and Ctrl+Shift+V copy and paste.
 *
 * Nothing stays in RAM while no terminal is open.
 * setup/terminator_fast.sh builds and installs it.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <gdk/gdkx.h>
#include <glib/gstdio.h>
#include <signal.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <vte/vte.h>

#ifndef TERMINATOR
#define TERMINATOR "/usr/bin/terminator"
#endif
#define BUS_BASE "net.tenshu.Terminator2"
#define BUS_PATH "/net/tenshu/Terminator2"
#define EXPORT __attribute__((visibility("default")))

static GtkWidget *window, *box, *vte;
static GPid shell_pid;
static gboolean painted, spawned, released;
static gint64 changed; /* when the shell last wrote something */
static GTypeClass *plain_class;
static char *uuid, *bus_name;
static GKeyFile *look;
static char **popup; /* role, title, size, command... */

/* ---- what terminator_fast.py calls ---- */

/* Let GTK draw and read the shell between two slow imports. */
EXPORT void tf_pump(void) {
    for (int i = 0; i < 50 && gtk_events_pending(); i++) gtk_main_iteration_do(FALSE);
}

EXPORT int tf_pid(void) { return shell_pid; }
EXPORT const char *tf_uuid(void) { return uuid; }

/* The window becomes an instance of Terminator's own window class. That class
 * adds signals and properties to GtkWindow but no bytes, so only the pointer
 * to the class changes. Returns 0 when the class is not like that. */
EXPORT int tf_adopt_window(GType type) {
    GTypeQuery mine, theirs;
    g_type_query(G_OBJECT_TYPE(window), &mine);
    g_type_query(type, &theirs);
    if (!g_type_is_a(type, GTK_TYPE_WINDOW) || mine.instance_size != theirs.instance_size) return 0;
    plain_class = ((GTypeInstance *)window)->g_class;
    ((GTypeInstance *)window)->g_class = g_type_class_ref(type);
    return 1;
}

/* The end of gtk_main() hands copied text to the clipboard manager. */
static void leave(void) {
    if (!gtk_main_level()) _exit(0);
    gtk_main_quit();
}

static void on_exit_of_shell(VteTerminal *t, int status, gpointer data) { leave(); }

static gboolean on_close(GtkWidget *w, GdkEvent *e, gpointer data) {
    /* Like Terminator: the shell gets time to save its history. */
    if (shell_pid > 0) {
        siginfo_t info;
        kill(shell_pid, SIGHUP);
        for (int i = 0; i < 25; i++) {
            info.si_pid = 0;
            if (waitid(P_PID, shell_pid, &info, WEXITED | WNOWAIT | WNOHANG) || info.si_pid) break;
            g_usleep(20000);
        }
    }
    leave();
    return TRUE;
}

static gboolean on_popup_key(GtkWidget *w, GdkEventKey *key, gpointer data) {
    if ((key->state & gtk_accelerator_get_default_mod_mask()) != (GDK_CONTROL_MASK | GDK_SHIFT_MASK)) return FALSE;
    if (gdk_keyval_to_lower(key->keyval) == GDK_KEY_c)
        vte_terminal_copy_clipboard_format(VTE_TERMINAL(vte), VTE_FORMAT_TEXT);
    else if (gdk_keyval_to_lower(key->keyval) == GDK_KEY_v)
        vte_terminal_paste_clipboard(VTE_TERMINAL(vte));
    else
        return FALSE;
    return TRUE;
}

static void on_title(VteTerminal *t, gpointer data) {
    char *title = vte_terminal_dup_termprop_string(t, VTE_TERMPROP_XTERM_TITLE, NULL);
    if (title && *title) gtk_window_set_title(GTK_WINDOW(window), title);
    g_free(title);
}

/* Take the terminal out of the window; Terminator puts it back inside its own
 * boxes before GTK draws the next frame. The caller drops the reference. */
EXPORT void tf_release_terminal(void) {
    g_signal_handlers_disconnect_by_func(vte, on_exit_of_shell, NULL);
    g_signal_handlers_disconnect_by_func(vte, on_title, NULL);
    g_signal_handlers_disconnect_by_func(window, on_close, NULL);
    g_object_ref(vte);
    gtk_container_remove(GTK_CONTAINER(box), vte);
    gtk_widget_destroy(box);
    released = TRUE;
}

/* The takeover failed: the window that is there goes on as a plain terminal. */
EXPORT void tf_plain(void) {
    if (plain_class) ((GTypeInstance *)window)->g_class = plain_class;
    if (released) {
        GtkWidget *old = gtk_bin_get_child(GTK_BIN(window)), *parent = gtk_widget_get_parent(vte);
        if (parent) gtk_container_remove(GTK_CONTAINER(parent), vte);
        if (old) gtk_container_remove(GTK_CONTAINER(window), old);
        gtk_container_add(GTK_CONTAINER(window), vte);
        g_signal_connect(vte, "child-exited", G_CALLBACK(on_exit_of_shell), NULL);
        g_signal_connect(window, "delete-event", G_CALLBACK(on_close), NULL);
    }
    gtk_widget_show_all(window);
    gtk_widget_grab_focus(vte);
    gtk_main();
    _exit(0);
}

/* ---- the window ---- */

static char *look_text(const char *key) { return g_key_file_get_string(look, "look", key, NULL); }
static gboolean look_flag(const char *key) { return g_key_file_get_boolean(look, "look", key, NULL); }

static gboolean look_color(const char *key, GdkRGBA *out) {
    char *text = look_text(key);
    gboolean ok = text && gdk_rgba_parse(out, text);
    g_free(text);
    return ok;
}

static gint64 stamp(const char *path) {
    GStatBuf st;
    return g_stat(path, &st) ? 0 : (gint64)st.st_mtim.tv_sec * 1000000 + st.st_mtim.tv_nsec / 1000;
}

/* The look belongs to one config and one version of Terminator. */
static gboolean load_look(const char *path) {
    char *config = g_build_filename(g_get_user_config_dir(), "terminator", "config", NULL);
    look = g_key_file_new();
    gboolean ok = g_key_file_load_from_file(look, path, G_KEY_FILE_NONE, NULL) && look_flag("simple") &&
                  g_key_file_get_int64(look, "look", "config", NULL) == stamp(config) &&
                  g_key_file_get_int64(look, "look", "program", NULL) == stamp(TERMINATOR);
    g_free(config);
    return ok;
}

static void on_spawned(VteTerminal *t, GPid pid, GError *error, gpointer data) {
    spawned = TRUE;
    shell_pid = pid;
    if (error) vte_terminal_feed(t, error->message, -1);
}

static gboolean on_draw(GtkWidget *w, cairo_t *cr, gpointer data) {
    painted = TRUE;
    return FALSE;
}

static void on_output(VteTerminal *t, gpointer data) { changed = g_get_monotonic_time(); }

static gboolean on_tick(gpointer data) { return G_SOURCE_CONTINUE; }

static gboolean on_too_long(gpointer data) {
    painted = TRUE; /* a window on a hidden workspace never draws */
    return G_SOURCE_REMOVE;
}

static void start_shell(void) {
    char *shell = look_text("shell"), *term = look_text("term"), *colorterm = look_text("colorterm");
    char *cwd = g_get_current_dir();
    char *argv[] = {shell, shell, NULL};
    char *env[] = {g_strdup_printf("TERM=%s", term), g_strdup_printf("COLORTERM=%s", colorterm),
                   g_strdup_printf("PWD=%s", cwd), g_strdup_printf("TERMINATOR_UUID=urn:uuid:%s", uuid),
                   g_strdup_printf("TERMINATOR_DBUS_NAME=%s", bus_name), "TERMINATOR_DBUS_PATH=" BUS_PATH,
                   g_strdup_printf("WINDOWID=%lu", GDK_WINDOW_XID(gtk_widget_get_window(window))), NULL};
    vte_terminal_spawn_async(VTE_TERMINAL(vte), VTE_PTY_DEFAULT, cwd, popup ? popup + 3 : argv, env,
                             popup ? G_SPAWN_SEARCH_PATH : G_SPAWN_FILE_AND_ARGV_ZERO, NULL, NULL, NULL, -1, NULL,
                             on_spawned, NULL);
}

static void show_window(void) {
    GtkSettings *settings = gtk_settings_get_default();
    char *theme = look_text("theme"), *font = look_text("font"), *bar = look_text("scrollbar");
    g_object_set(settings, "gtk-application-prefer-dark-theme", look_flag("dark"), NULL);
    if (theme && *theme) g_object_set(settings, "gtk-theme-name", theme, NULL);

    window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GdkScreen *screen = gtk_widget_get_screen(window);
    GdkVisual *rgba = gdk_screen_get_rgba_visual(screen);
    if (rgba && gdk_screen_is_composited(screen)) gtk_widget_set_visual(window, rgba);
    gtk_window_set_title(GTK_WINDOW(window), popup ? popup[1] : "terminator");

    vte = vte_terminal_new();
    if (popup) {
        int width = 0, height = 0;
        if (sscanf(popup[2], "%dx%d", &width, &height) == 2)
            gtk_window_set_default_size(GTK_WINDOW(window), width, height);
        gtk_window_set_role(GTK_WINDOW(window), popup[0]);
        vte_terminal_set_audible_bell(VTE_TERMINAL(vte), FALSE);
        g_signal_connect(window, "key-press-event", G_CALLBACK(on_popup_key), NULL);
    }
    VteTerminal *t = VTE_TERMINAL(vte);
    PangoFontDescription *desc = pango_font_description_from_string(font ? font : "Mono 10");
    vte_terminal_set_font(t, desc);
    pango_font_description_free(desc);
    vte_terminal_set_cell_height_scale(t, g_key_file_get_double(look, "look", "cell_height", NULL));
    vte_terminal_set_cell_width_scale(t, g_key_file_get_double(look, "look", "cell_width", NULL));
    GdkRGBA fg, bg, palette[16];
    gsize colors = 0;
    char **list = g_key_file_get_string_list(look, "look", "palette", &colors, NULL);
    for (gsize i = 0; i < colors && i < 16; i++)
        if (!gdk_rgba_parse(&palette[i], list[i])) colors = 0;
    if (look_color("fg", &fg) && look_color("bg", &bg))
        vte_terminal_set_colors(t, &fg, &bg, palette, colors == 16 || colors == 8 ? colors : 0);
    vte_terminal_set_cursor_shape(t, g_key_file_get_integer(look, "look", "cursor_shape", NULL));
    vte_terminal_set_cursor_blink_mode(t, look_flag("cursor_blink") ? VTE_CURSOR_BLINK_ON : VTE_CURSOR_BLINK_OFF);

    box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_box_pack_start(GTK_BOX(box), vte, TRUE, TRUE, 0);
    if (bar && *bar) {
        GtkWidget *w =
            gtk_scrollbar_new(GTK_ORIENTATION_VERTICAL, gtk_scrollable_get_vadjustment(GTK_SCROLLABLE(vte)));
        gtk_box_pack_start(GTK_BOX(box), w, FALSE, TRUE, 0);
        if (g_str_equal(bar, "left")) gtk_box_reorder_child(GTK_BOX(box), w, 0);
    }
    gtk_container_add(GTK_CONTAINER(window), box);

    g_signal_connect(vte, "child-exited", G_CALLBACK(on_exit_of_shell), NULL);
    if (!popup) g_signal_connect(vte, "window-title-changed", G_CALLBACK(on_title), NULL);
    g_signal_connect(window, "delete-event", G_CALLBACK(on_close), NULL);
    gulong draw = g_signal_connect_after(vte, "draw", G_CALLBACK(on_draw), NULL);
    gtk_widget_grab_focus(vte);
    gtk_widget_show_all(window);
    start_shell();
    g_timeout_add(400, on_too_long, NULL);
    while (!painted || !spawned) gtk_main_iteration_do(TRUE);
    g_signal_handler_disconnect(vte, draw);
    if (popup) return;

    /* Loading Terminator holds up the window for moments at a time. The prompt
     * comes first: go on once the shell wrote something and then was quiet. */
    gulong output = g_signal_connect(vte, "contents-changed", G_CALLBACK(on_output), NULL);
    guint tick = g_timeout_add(10, on_tick, NULL);
    gint64 latest = g_get_monotonic_time() + 500000;
    while (g_get_monotonic_time() < latest && !(changed && g_get_monotonic_time() - changed > 40000))
        gtk_main_iteration_do(TRUE);
    g_source_remove(tick);
    g_signal_handler_disconnect(vte, output);
    gdk_display_flush(gdk_display_get_default());
}

/* ---- the start ---- */

static gboolean ask_running_terminator(void) {
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (!bus) return FALSE;
    GVariant *reply = g_dbus_connection_call_sync(bus, bus_name, BUS_PATH, bus_name, "new_window", NULL, NULL,
                                                  G_DBUS_CALL_FLAGS_NO_AUTO_START, 10000, NULL, NULL);
    return reply != NULL;
}

static int real_popup(void) {
    GPtrArray *args = g_ptr_array_new();
    char *options[] = {TERMINATOR, "-u", g_strconcat("--role=", popup[0], NULL), "-T", popup[1],
                       g_strconcat("--geometry=", popup[2], NULL), "-x"};
    for (gsize i = 0; i < G_N_ELEMENTS(options); i++) g_ptr_array_add(args, options[i]);
    for (char **word = popup + 3; *word; word++) g_ptr_array_add(args, *word);
    g_ptr_array_add(args, NULL);
    execv(TERMINATOR, (char **)args->pdata);
    return 127;
}

int main(int argc, char **argv) {
    gboolean off = g_getenv("TERMINATOR_FAST_OFF") != NULL;
    if (argc > 5 && g_str_equal(argv[1], "--popup")) popup = argv + 2;
    if (popup && off) return real_popup();
    if (!popup && (argc > 1 || off)) {
        argv[0] = TERMINATOR;
        execv(TERMINATOR, argv);
        return 127;
    }
    char *screenless = g_strdup(g_getenv("DISPLAY") ? g_getenv("DISPLAY") : "");
    screenless[strcspn(screenless, ".")] = 0;
    bus_name = g_strconcat(BUS_BASE, g_compute_checksum_for_string(G_CHECKSUM_MD5, screenless, -1), NULL);
    if (!popup && ask_running_terminator()) return 0;

    char cwd[2];
    if (getcwd(cwd, sizeof cwd) && g_str_equal(cwd, "/")) (void)!chdir(g_get_home_dir());
    prctl(PR_SET_NAME, "terminator"); /* `pgrep terminator` finds it as before */
    g_set_prgname("terminator");
    char *path = g_build_filename(g_get_user_cache_dir(), "terminator-fast", "look", NULL);
    gboolean fast = load_look(path);
    if (popup && !fast) return real_popup();
    if (fast) {
        gdk_set_allowed_backends("x11");
        if (!gtk_init_check(NULL, NULL)) return 1;
        gdk_set_program_class("Terminator");
        uuid = g_uuid_string_random();
        show_window();
    }
    if (popup) tf_plain();

    /* libpython3.so stands for the Python of today: no rebuild after an update. */
    void *python = dlopen("libpython3.so", RTLD_NOW | RTLD_GLOBAL);
    int (*run)(int, char **) = python ? (int (*)(int, char **))dlsym(python, "Py_BytesMain") : NULL;
    char *args[] = {"/usr/bin/python3", TAKEOVER, TERMINATOR, path, fast ? "take" : "make", NULL};
    int code = run ? run(5, args) : 1;
    if (code == 0 || released) return code;

    /* Python itself did not work, or did not get as far as the takeover. */
    g_printerr("terminator-fast: Terminator did not start (%d)\n", code);
    if (fast) tf_plain();
    char *plain[] = {TERMINATOR, NULL};
    execv(TERMINATOR, plain);
    return 127;
}
