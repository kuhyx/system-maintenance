/* window_first: PCManFM shows its window before it builds what is in it.
 *
 * PCManFM builds its menus, side pane and folder view first, and only then opens
 * the window: about 100 ms of work, more on a busy PC (measured 2026-12-30).
 *
 * This library is loaded into PCManFM with LD_PRELOAD. The window opens empty as
 * soon as PCManFM knows that it is the only one running, and GTK gets this same
 * window when it wants to make one. What happens to the window in between (its
 * place, its size, the keyboard) waits in the queue of GTK's own connection.
 *
 * setup/fast_apps.sh builds and installs it, together with icon_memory.c.
 */
#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XInput2.h>
#include <dlfcn.h>
#include <gdk/gdkx.h>
#include <gtk/gtk.h>

#define NEXT(name) ((typeof(&name))dlsym(RTLD_NEXT, #name))

enum { WIDTH = 640, HEIGHT = 480, GIVE_UP_SECONDS = 10 };

/* OPEN: on the screen. WANTED: GTK is about to make its main window. */
static enum { NONE, OPEN, WANTED, TAKEN } state = NONE;
static Window early;
static Visual *early_visual;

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

static gboolean remember_color(gpointer widget)
{
	GdkRGBA c;
	g_autofree char *file = color_file(), *old = NULL;
	if (gtk_style_context_lookup_color(gtk_widget_get_style_context(widget), "theme_base_color", &c)) {
		g_autofree char *now = gdk_rgba_to_string(&c);
		g_file_get_contents(file, &old, NULL, NULL);
		if (g_strcmp0(old, now))
			g_file_set_contents(file, now, -1, NULL);
	}
	g_object_unref(widget);
	return G_SOURCE_REMOVE;
}

/* ---- the early window ---- */

/* Only a start that surely opens a folder: a file opens another program, and an
 * option can mean "no window". */
static gboolean opens_a_folder(void)
{
	g_autofree char *raw = NULL;
	gsize size;
	if (!g_file_get_contents("/proc/self/cmdline", &raw, &size, NULL))
		return FALSE;
	for (char *arg = raw + strlen(raw) + 1; arg < raw + size; arg += strlen(arg) + 1) {
		g_autofree char *path = g_filename_from_uri(arg, NULL, NULL);
		if (!g_file_test(path ? path : arg, G_FILE_TEST_IS_DIR))
			return FALSE;
	}
	return TRUE;
}

static void close_early(void)
{
	XDestroyWindow(gdk_x11_get_default_xdisplay(), early);
	state = NONE;
}

static gboolean give_up(G_GNUC_UNUSED gpointer nothing)
{
	if (state == OPEN)
		close_early();
	return G_SOURCE_REMOVE;
}

static void open_early(void)
{
	GdkDisplay *display = gdk_display_get_default();
	if (state != NONE || !GDK_IS_X11_DISPLAY(display) || !opens_a_folder())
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
	XStoreName(x, early, "PCManFM");
	Atom protocols[] = { gdk_x11_get_xatom_by_name("WM_DELETE_WINDOW"), gdk_x11_get_xatom_by_name("WM_TAKE_FOCUS"),
			     gdk_x11_get_xatom_by_name("_NET_WM_PING") };
	XSetWMProtocols(x, early, protocols, G_N_ELEMENTS(protocols));
	/* GTK 3 hears of the keyboard through XInput 2. */
	unsigned char bits[XIMaskLen(XI_LASTEVENT)] = { 0 };
	XISetMask(bits, XI_FocusIn);
	XISetMask(bits, XI_FocusOut);
	XIEventMask mask = { .deviceid = XIAllMasterDevices, .mask_len = sizeof bits, .mask = bits };
	XISelectEvents(x, early, &mask, 1);
	XMapWindow(x, early);
	XFlush(x);
	state = OPEN;
	g_timeout_add_seconds(GIVE_UP_SECONDS, give_up, NULL);
}

/* PCManFM calls this once it is sure that no other PCManFM takes the folder. */
int fm_gtk_init(void *config)
{
	open_early();
	return NEXT(fm_gtk_init)(config);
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

GdkWindow *gdk_window_new(GdkWindow *parent, GdkWindowAttr *attributes, gint mask)
{
	if (state == OPEN && attributes->window_type == GDK_WINDOW_TOPLEVEL && attributes->wclass == GDK_INPUT_OUTPUT)
		state = WANTED;
	GdkWindow *window = NEXT(gdk_window_new)(parent, attributes, mask);
	if (state == WANTED)
		close_early();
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
	return early;
}

void gtk_widget_show_all(GtkWidget *widget)
{
	static gboolean done;
	NEXT(gtk_widget_show_all)(widget);
	if (!done && state == TAKEN && GTK_IS_WINDOW(widget)) {
		done = TRUE;
		g_timeout_add_seconds(2, remember_color, g_object_ref(widget));
	}
}
