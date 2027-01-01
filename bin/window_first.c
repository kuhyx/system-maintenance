/* window_first: PCManFM, Thunar and Evince show their window before they build
 * what is in it.
 *
 * They build their menus, side pane and content first, and only then open the
 * window: 100 to 200 ms of work, more on a busy PC (measured 2026-12-30).
 *
 * This library is loaded into the program with LD_PRELOAD. The window opens empty
 * as soon as the program knows that no other copy of it takes over, and GTK gets
 * this same window when it wants to make one. What happens to the window in
 * between (its place, its size, the keyboard) waits in the queue of GTK's own
 * connection.
 *
 * setup/fast_apps.sh builds and installs it, together with icon_memory.c.
 */
#define _GNU_SOURCE
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XInput2.h>
#include <dlfcn.h>
#include <errno.h>
#include <gdk/gdkx.h>
#include <gtk/gtk.h>

#define NEXT(name) ((typeof(&name))dlsym(RTLD_NEXT, #name))

enum { WIDTH = 640, HEIGHT = 480, GIVE_UP_SECONDS = 10 };

/* OPEN: on the screen. WANTED: GTK is about to make its main window. */
static enum { NONE, OPEN, WANTED, TAKEN } state = NONE;
static Window early;
static Visual *early_visual;

/* What a start opens; NULL is a start with no name of a file. */
typedef gboolean (*Opens)(const char *path);

static gboolean a_folder(const char *path)
{
	return !path || g_file_test(path, G_FILE_TEST_IS_DIR);
}

static gboolean a_document(const char *path)
{
	return !path || g_file_test(path, G_FILE_TEST_IS_REGULAR);
}

int fm_gtk_init(void *config);

/* ---- the color of an empty window, from the last start ---- */

static char *color_file(void)
{
	return g_build_filename(g_get_user_cache_dir(), "icon-memory", "window-color", NULL);
}

static unsigned long remembered_color(void)
{
	g_autofree char *file = color_file(), *text = NULL;
	GdkRGBA c;
	if (!g_file_get_contents(file, &text, NULL, NULL) || !gdk_rgba_parse(&c, text))
		return 0xffffff;
	return (unsigned long)(c.red * 255 + .5) << 16 | (unsigned long)(c.green * 255 + .5) << 8 |
	       (unsigned long)(c.blue * 255 + .5);
}

static gboolean remember_color(gpointer window)
{
	GdkRGBA c;
	gpointer widget = NULL;
	if (!gdk_window_is_destroyed(window))
		gdk_window_get_user_data(window, &widget);
	if (widget && gtk_style_context_lookup_color(gtk_widget_get_style_context(widget), "theme_base_color", &c)) {
		g_autofree char *file = color_file(), *old = NULL, *now = gdk_rgba_to_string(&c);
		g_file_get_contents(file, &old, NULL, NULL);
		if (g_strcmp0(old, now))
			g_file_set_contents(file, now, -1, NULL);
	}
	g_object_unref(window);
	return G_SOURCE_REMOVE;
}

/* ---- the early window ---- */

/* Only a start that surely opens one window: a file can open another program, and
 * an option can mean "no window". */
static gboolean opens_a_window(Opens opens)
{
	g_autofree char *raw = NULL;
	gsize size;
	/* "Show in folder" of a browser starts Thunar with no name of a folder. */
	gboolean asked = g_getenv("FAST_APPS_WINDOW") != NULL;
	g_unsetenv("FAST_APPS_WINDOW");
	if (asked)
		return TRUE;
	if (!g_file_get_contents("/proc/self/cmdline", &raw, &size, NULL))
		return FALSE;
	int names = 0;
	for (char *arg = raw + strlen(raw) + 1; arg < raw + size; arg += strlen(arg) + 1) {
		g_autofree char *path = g_filename_from_uri(arg, NULL, NULL);
		names++;
		if (!opens(path ? path : arg))
			return FALSE;
	}
	return names > 0 || opens(NULL);
}

/* The early window is on the screen before GTK shows it, and Evince reads events in
 * between. GDK draws nothing when it misses that its window is open, so it hears
 * that once: when the window is open and GTK has shown it. */
static gboolean is_open, is_shown;

static GdkFilterReturn hold_back(GdkXEvent *event, G_GNUC_UNUSED GdkEvent *translated, G_GNUC_UNUSED gpointer nothing)
{
	XAnyEvent *any = event;
	if (any->window != early || (any->type != MapNotify && any->type != UnmapNotify))
		return GDK_FILTER_CONTINUE;
	is_open = any->type == MapNotify;
	if (!is_shown || !is_open)
		return GDK_FILTER_REMOVE;
	gdk_window_remove_filter(NULL, hold_back, NULL);
	return GDK_FILTER_CONTINUE;
}

static void close_early(void)
{
	gdk_window_remove_filter(NULL, hold_back, NULL);
	XDestroyWindow(gdk_x11_get_default_xdisplay(), early);
	state = NONE;
}

static gboolean give_up(G_GNUC_UNUSED gpointer nothing)
{
	if (state == OPEN)
		close_early();
	return G_SOURCE_REMOVE;
}

static void open_early(Opens opens)
{
	GdkDisplay *display = gdk_display_get_default();
	if (state != NONE || !GDK_IS_X11_DISPLAY(display) || !opens_a_window(opens))
		return;
	Display *x = gdk_x11_display_get_xdisplay(display);
	GdkVisual *visual = gdk_screen_get_system_visual(gdk_screen_get_default());
	early_visual = gdk_x11_visual_get_xvisual(visual);
	Window root = DefaultRootWindow(x);
	XSetWindowAttributes with = {
		.background_pixel = remembered_color(),
		.border_pixel = 0,
		/* GTK prefers a visual for OpenGL, which can differ from the usual one. */
		.colormap = XCreateColormap(x, root, early_visual, AllocNone),
		.event_mask = StructureNotifyMask | PropertyChangeMask | ExposureMask | VisibilityChangeMask,
	};
	early = NEXT(XCreateWindow)(x, root, 0, 0, WIDTH, HEIGHT, 0, gdk_visual_get_depth(visual), InputOutput,
				    early_visual, CWBackPixel | CWBorderPixel | CWColormap | CWEventMask, &with);
	/* A window manager looks at these once, when the window opens. */
	XClassHint class = { .res_name = (char *)g_get_prgname(), .res_class = (char *)gdk_get_program_class() };
	XWMHints hints = { .flags = InputHint | StateHint, .input = True, .initial_state = NormalState };
	XSetClassHint(x, early, &class);
	XSetWMHints(x, early, &hints);
	XStoreName(x, early, g_get_application_name());
	Atom protocols[] = { gdk_x11_get_xatom_by_name("WM_DELETE_WINDOW"), gdk_x11_get_xatom_by_name("WM_TAKE_FOCUS"),
			     gdk_x11_get_xatom_by_name("_NET_WM_PING") };
	XSetWMProtocols(x, early, protocols, G_N_ELEMENTS(protocols));
	if (opens == a_document) {
		/* Evince draws its own title bar: no border and no second title around it. */
		long motif[5] = { 2, 0, 0, 0, 0 }; /* 2: the third number counts, and it says "none" */
		Atom name = gdk_x11_get_xatom_by_name("_MOTIF_WM_HINTS");
		XChangeProperty(x, early, name, name, 32, PropModeReplace, (unsigned char *)motif, 5);
	}
	/* GTK 3 hears of the keyboard through XInput 2. */
	unsigned char bits[XIMaskLen(XI_LASTEVENT)] = { 0 };
	XISetMask(bits, XI_FocusIn);
	XISetMask(bits, XI_FocusOut);
	XIEventMask mask = { .deviceid = XIAllMasterDevices, .mask_len = sizeof bits, .mask = bits };
	XISelectEvents(x, early, &mask, 1);
	gdk_window_add_filter(NULL, hold_back, NULL);
	XMapWindow(x, early);
	XFlush(x);
	state = OPEN;
	g_timeout_add_seconds(GIVE_UP_SECONDS, give_up, NULL);
}

/* PCManFM calls this once it is sure that no other PCManFM takes the folder. */
int fm_gtk_init(void *config)
{
	open_early(a_folder);
	return NEXT(fm_gtk_init)(config);
}

/* Thunar and Evince: GLib calls "startup" only in the copy that stays. */
static void (*real_startup)(GApplication *app);

static void startup(GApplication *app)
{
	gtk_init(NULL, NULL);
	open_early(g_str_equal(program_invocation_short_name, "evince") ? a_document : a_folder);
	real_startup(app);
}

static void watch(GApplication *app)
{
	GApplicationClass *class = G_APPLICATION_GET_CLASS(app);
	if (class->startup == startup)
		return;
	real_startup = class->startup;
	class->startup = startup;
}

gboolean g_application_register(GApplication *app, GCancellable *stop, GError **error)
{
	watch(app);
	return NEXT(g_application_register)(app, stop, error);
}

int g_application_run(GApplication *app, int count, char **words)
{
	watch(app);
	return NEXT(g_application_run)(app, count, words);
}

/* ---- GTK takes it over ---- */

/* A tiling window manager has already chosen the size: build for that one. */
void gtk_window_set_default_size(GtkWindow *window, gint width, gint height)
{
	Window root;
	int left, top;
	unsigned now_width, now_height, border, depth;
	if (state == OPEN && XGetGeometry(gdk_x11_get_default_xdisplay(), early, &root, &left, &top, &now_width,
					  &now_height, &border, &depth) &&
	    (now_width != WIDTH || now_height != HEIGHT)) {
		int scale = gtk_widget_get_scale_factor(GTK_WIDGET(window));
		width = (int)now_width / scale;
		height = (int)now_height / scale;
	}
	NEXT(gtk_window_set_default_size)(window, width, height);
}

/* i3 has already written in the state of the window that it has the keyboard and
 * the whole screen, and it does so once: GDK adds to that, and erases nothing. */
static gboolean is_state(Window window, Atom name)
{
	return state == TAKEN && window == early && !is_shown && name == gdk_x11_get_xatom_by_name("_NET_WM_STATE");
}

int XDeleteProperty(Display *x, Window window, Atom name)
{
	return is_state(window, name) ? 1 : NEXT(XDeleteProperty)(x, window, name);
}

int XChangeProperty(Display *x, Window window, Atom name, Atom type, int format, int mode, const unsigned char *data,
		    int count)
{
	return NEXT(XChangeProperty)(x, window, name, type, format, is_state(window, name) ? PropModeAppend : mode, data,
				     count);
}

int XMapWindow(Display *x, Window window)
{
	if (state == TAKEN && window == early && !is_shown) {
		is_shown = TRUE;
		/* Nothing is added, but GDK reads the state again. */
		Atom name = gdk_x11_get_xatom_by_name("_NET_WM_STATE");
		NEXT(XChangeProperty)(x, window, name, XA_ATOM, 32, PropModeAppend, NULL, 0);
		if (is_open) {
			XEvent open = { .xmap = { .type = MapNotify, .event = window, .window = window } };
			XSendEvent(x, window, False, StructureNotifyMask, &open);
			XClearArea(x, window, 0, 0, 0, 0, True);
		}
	}
	return NEXT(XMapWindow)(x, window);
}

GdkWindow *gdk_window_new(GdkWindow *parent, GdkWindowAttr *attributes, gint mask)
{
	static gboolean taken_over;
	if (state == OPEN && attributes->window_type == GDK_WINDOW_TOPLEVEL && attributes->wclass == GDK_INPUT_OUTPUT)
		state = WANTED;
	GdkWindow *window = NEXT(gdk_window_new)(parent, attributes, mask);
	if (state == WANTED)
		close_early();
	if (state == TAKEN && !taken_over) {
		taken_over = TRUE;
		g_timeout_add_seconds(2, remember_color, g_object_ref(window));
	}
	return window;
}

Window XCreateWindow(Display *x, Window parent, int left, int top, unsigned width, unsigned height, unsigned border,
		     int depth, unsigned class, Visual *visual, unsigned long mask, XSetWindowAttributes *with)
{
	if (state != WANTED || parent != DefaultRootWindow(x) || class != InputOutput || visual != early_visual)
		return NEXT(XCreateWindow)(x, parent, left, top, width, height, border, depth, class, visual, mask, with);
	state = TAKEN;
	/* The events that the early window asked for stay on until GTK asks for its own. */
	XChangeWindowAttributes(x, early, mask & ~(unsigned long)(CWEventMask | CWBackPixel | CWBackPixmap), with);
	/* GTK draws nothing until it hears that its window has the size it asked for.
	 * A tiling window manager answers with the size that it chose. */
	XResizeWindow(x, early, width, height);
	return early;
}
