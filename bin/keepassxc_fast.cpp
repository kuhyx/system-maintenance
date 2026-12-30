/* keepassxc_fast: KeePassXC opens faster, with nothing kept in RAM.
 *
 * This library is loaded into KeePassXC with LD_PRELOAD. It changes the order
 * of the work at the start, not the work (measured 2026-12-30):
 *
 * - KeePassXC sets its style sheet and then builds a few hundred widgets. Qt
 *   styles each of them again whenever it gets a parent. Here the sheet waits
 *   until the first window is about to show, so everything is styled once.
 * - Reading the font settings and looking for a YubiKey each stop KeePassXC for
 *   10 ms. Here both run on other cores from the first moment.
 * - The main window opens empty as soon as there is a connection to the screen,
 *   and Qt gets this same window when it wants to make one. Keys typed in
 *   between wait in Qt's own queue for the password field.
 *
 * It never sees a password, a key or a database.
 * setup/fast_apps.sh builds and installs it.
 */
#include <QApplication>
#include <QString>
#include <QWidget>
#include <QWindow>
#include <QtGui/qguiapplication_platform.h>
#include <QPalette>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <optional>
#include <pthread.h>
#include <string>
#include <unistd.h>
#include <xcb/xcb.h>

extern "C" {
struct libusb_context;
int FcInit();
int libusb_init(libusb_context **);
void app_style_sheet(QApplication *, const QString &) __asm__("_ZN12QApplication13setStyleSheetERK7QString");
void widget_show(QWidget *) __asm__("_ZN7QWidget4showEv");
void window_state(QWidget *, Qt::WindowStates) __asm__("_ZN7QWidget14setWindowStateE6QFlagsIN2Qt11WindowStateEE");
void window_create(QWindow *) __asm__("_ZN7QWindow6createEv");
int app_exec() __asm__("_ZN12QApplication4execEv");
}

template <typename F> static F *next(F *, const char *name)
{
	return reinterpret_cast<F *>(dlsym(RTLD_NEXT, name));
}
#define NEXT(function, name) next(function, name)

/* ---- work on other cores ---- */

struct Early {
	pthread_t thread;
	bool running = false;
	void begin(void *(*work)(void *)) { running = !pthread_create(&thread, nullptr, work, nullptr); }
	bool wait()
	{
		bool was = running;
		if (was)
			pthread_join(thread, nullptr);
		running = false;
		return was;
	}
};
static Early fonts, usb;
static libusb_context *usb_context;
static int usb_result;

static void *read_fonts(void *)
{
	NEXT(FcInit, "FcInit")();
	return nullptr;
}

static void *find_usb(void *)
{
	usb_result = NEXT(libusb_init, "libusb_init")(&usb_context);
	return nullptr;
}

int FcInit()
{
	fonts.wait();
	return NEXT(FcInit, "FcInit")();
}

int libusb_init(libusb_context **context)
{
	if (!context || !usb.wait())
		return NEXT(libusb_init, "libusb_init")(context);
	*context = usb_context;
	return usb_result;
}

/* ---- the main window, early ---- */

static xcb_connection_t *screen_line;
static xcb_window_t early;
/* OPEN: on the screen. WANTED: Qt is about to make its main window. NEXT_ID: it
 * asks for the id now. TAKEN: it has ours. */
static enum { NONE, OPEN, WANTED, NEXT_ID, TAKEN } state = NONE;
static uint8_t early_depth;
static xcb_visualid_t early_visual;

static void set_text(xcb_atom_t name, xcb_atom_t type, const char *text, uint32_t size)
{
	xcb_change_property(screen_line, XCB_PROP_MODE_REPLACE, early, name, type, 8, size, text);
}

static void open_early()
{
	auto *x11 = qApp->nativeInterface<QNativeInterface::QX11Application>();
	/* An argument can mean "no window": only a plain start or a file. */
	const QStringList args = QCoreApplication::arguments();
	for (int i = 1; i < args.size(); i++)
		if (args[i].startsWith('-'))
			return;
	if (!x11 || !x11->connection() || state != NONE)
		return;
	screen_line = x11->connection();
	xcb_screen_t *screen = xcb_setup_roots_iterator(xcb_get_setup(screen_line)).data;
	early = NEXT(xcb_generate_id, "xcb_generate_id")(screen_line);
	early_depth = screen->root_depth;
	early_visual = screen->root_visual;
	const uint32_t values[] = {
		qApp->palette().color(QPalette::Window).rgb() & 0xffffff,
		XCB_EVENT_MASK_EXPOSURE | XCB_EVENT_MASK_STRUCTURE_NOTIFY | XCB_EVENT_MASK_KEY_PRESS |
			XCB_EVENT_MASK_KEY_RELEASE | XCB_EVENT_MASK_PROPERTY_CHANGE | XCB_EVENT_MASK_FOCUS_CHANGE,
	};
	/* The size that bin/keepassxc_toggle.py gives the window. */
	const uint16_t width = 1100, height = 750;
	NEXT(xcb_create_window, "xcb_create_window")
	(screen_line, early_depth, early, screen->root, (screen->width_in_pixels - width) / 2,
	 (screen->height_in_pixels - height) / 2, width, height, 0, XCB_WINDOW_CLASS_INPUT_OUTPUT, early_visual,
	 XCB_CW_BACK_PIXEL | XCB_CW_EVENT_MASK, values);
	set_text(XCB_ATOM_WM_CLASS, XCB_ATOM_STRING, "keepassxc\0KeePassXC", 20);
	set_text(XCB_ATOM_WM_NAME, XCB_ATOM_STRING, "KeePassXC", 9);
	const uint32_t hints[9] = { 1 /* InputHint */, 1 };
	xcb_change_property(screen_line, XCB_PROP_MODE_REPLACE, early, XCB_ATOM_WM_HINTS, XCB_ATOM_WM_HINTS, 32, 9,
			    hints);
	NEXT(xcb_map_window, "xcb_map_window")(screen_line, early);
	xcb_flush(screen_line);
	state = OPEN;
}

/* On the screen for Qt too. */
static bool mapped;

/* KeePassXC can need the window long before it shows it: it draws a part of it
 * into a picture while it is still building the rest. */
void window_create(QWindow *window)
{
	if (state == OPEN && !window->handle())
		for (QWidget *widget : QApplication::topLevelWidgets())
			if (widget->windowHandle() == window && widget->inherits("QMainWindow"))
				state = WANTED;
	NEXT(window_create, "_ZN7QWindow6createEv")(window);
	if (state == WANTED || state == NEXT_ID)
		state = OPEN;
}

/* For each window Qt makes a color map, and then asks for the id. */
xcb_void_cookie_t xcb_create_colormap(xcb_connection_t *line, uint8_t alloc, xcb_colormap_t id, xcb_window_t window,
				      xcb_visualid_t visual)
{
	if (state == WANTED && line == screen_line)
		state = NEXT_ID;
	return NEXT(xcb_create_colormap, "xcb_create_colormap")(line, alloc, id, window, visual);
}

uint32_t xcb_generate_id(xcb_connection_t *line)
{
	if (state == NEXT_ID && line == screen_line) {
		state = TAKEN;
		return early;
	}
	return NEXT(xcb_generate_id, "xcb_generate_id")(line);
}

xcb_void_cookie_t xcb_create_window(xcb_connection_t *line, uint8_t depth, xcb_window_t id, xcb_window_t parent,
				    int16_t x, int16_t y, uint16_t width, uint16_t height, uint16_t border,
				    uint16_t kind, xcb_visualid_t visual, uint32_t mask, const void *values)
{
	if (state == TAKEN && id == early) {
		if ((depth == early_depth || !depth) && (visual == early_visual || !visual))
			return xcb_change_window_attributes(line, id, mask, values);
		xcb_destroy_window(line, id);
		state = NONE;
	}
	return NEXT(xcb_create_window, "xcb_create_window")(line, depth, id, parent, x, y, width, height, border, kind,
							    visual, mask, values);
}

/* i3 has placed the window by now. Qt would give it the size of last time. */
xcb_void_cookie_t xcb_configure_window(xcb_connection_t *line, xcb_window_t id, uint16_t mask, const void *values)
{
	const uint16_t place = XCB_CONFIG_WINDOW_X | XCB_CONFIG_WINDOW_Y | XCB_CONFIG_WINDOW_WIDTH |
			       XCB_CONFIG_WINDOW_HEIGHT;
	if (state == TAKEN && id == early && !mapped && !(mask & ~place))
		return xcb_no_operation(line);
	return NEXT(xcb_configure_window, "xcb_configure_window")(line, id, mask, values);
}

xcb_void_cookie_t xcb_map_window(xcb_connection_t *line, xcb_window_t id)
{
	if (state == TAKEN && id == early && !mapped) {
		mapped = true;
		/* It is on the screen already: ask for its content. */
		return xcb_clear_area(line, 1, id, 0, 0, 0, 0);
	}
	return NEXT(xcb_map_window, "xcb_map_window")(line, id);
}

/* KeePassXC opened no window, as its settings can say: neither do we. */
int app_exec()
{
	if (state != NONE && !mapped) {
		if (state == TAKEN)
			xcb_unmap_window(screen_line, early);
		else
			xcb_destroy_window(screen_line, early);
		xcb_flush(screen_line);
		state = NONE;
	}
	return NEXT(app_exec, "_ZN12QApplication4execEv")();
}

/* ---- one styling ---- */

static std::optional<QString> sheet;
static bool shown;

void app_style_sheet(QApplication *app, const QString &text)
{
	if (shown) {
		NEXT(app_style_sheet, "_ZN12QApplication13setStyleSheetERK7QString")(app, text);
		return;
	}
	sheet = text;
	open_early();
}

/* The first window comes now: style everything. */
static void before_window(QWidget *widget)
{
	if (!widget->isWindow())
		return;
	shown = true;
	if (sheet && qApp)
		NEXT(app_style_sheet, "_ZN12QApplication13setStyleSheetERK7QString")(qApp, *sheet);
	sheet.reset();
}

void widget_show(QWidget *widget)
{
	before_window(widget);
	NEXT(widget_show, "_ZN7QWidget4showEv")(widget);
}

/* KeePassXC calls this right before show(). */
void window_state(QWidget *widget, Qt::WindowStates wanted)
{
	if (!(wanted & Qt::WindowMinimized))
		before_window(widget);
	NEXT(window_state, "_ZN7QWidget14setWindowStateE6QFlagsIN2Qt11WindowStateEE")(widget, wanted);
}

/* The programs that KeePassXC starts must not get this library. */
__attribute__((constructor)) static void start()
{
	const char *all = getenv("LD_PRELOAD");
	Dl_info me;
	if (all && dladdr(reinterpret_cast<void *>(start), &me)) {
		std::string rest = all;
		size_t at = rest.find(me.dli_fname);
		if (at != std::string::npos)
			rest.erase(at, strlen(me.dli_fname) + 1);
		if (rest.empty())
			unsetenv("LD_PRELOAD");
		else
			setenv("LD_PRELOAD", rest.c_str(), 1);
	}
	fonts.begin(read_fonts);
	usb.begin(find_usb);
}
