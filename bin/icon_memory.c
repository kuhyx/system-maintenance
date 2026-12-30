/* icon_memory: a GTK 3 program reads its icons in microseconds.
 *
 * Since gdk-pixbuf 2.44 each picture is decoded by glycin, in a sandboxed
 * process of its own. That is good for a picture from the internet, but
 * PCManFM waits for about 25 icons, one after another, before its window is
 * complete: 110 of its 170 ms (measured 2026-12-30).
 *
 * This library is loaded into the program with LD_PRELOAD. The first time an
 * icon is needed, gdk-pixbuf decodes it as always, and the finished pixels go
 * to a file in ICON_MEMORY_DIR. The next start reads that file. The name of the
 * file is the SHA-256 of the icon and its size, so a changed icon is a new file.
 *
 * It decodes nothing itself, and it leaves pictures read by file name alone:
 * those are kuhy's own photos and their thumbnails.
 * setup/fast_apps.sh builds and installs it.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <gdk-pixbuf/gdk-pixbuf.h>
#include <gio/gio.h>
#include <string.h>

#define MAX_SIDE 512
#define MAX_DATA (1024 * 1024)
#define REAL(name) static typeof(&name) real; if (g_once_init_enter(&real)) \
	g_once_init_leave(&real, (typeof(&name))dlsym(RTLD_NEXT, #name))

typedef struct {
	char magic[8];
	gint32 width, height, stride, alpha; /* of the finished pixels */
	gint32 own_width, own_height;        /* of the picture in the icon file */
	char format[16];
} Head;

static const char MAGIC[8] = { "iconmem" };
static char *folder;

/* The programs that PCManFM opens must not get this library. */
__attribute__((constructor)) static void start(void)
{
	const char *dir = g_getenv("ICON_MEMORY_DIR"), *all = g_getenv("LD_PRELOAD");
	Dl_info me;
	if (dir && *dir)
		folder = g_strdup(dir);
	if (all && dladdr(&MAGIC, &me)) {
		g_autoptr(GPtrArray) keep = g_ptr_array_new();
		g_auto(GStrv) parts = g_strsplit_set(all, ": ", -1);
		for (char **p = parts; *p; p++)
			if (**p && strcmp(*p, me.dli_fname))
				g_ptr_array_add(keep, *p);
		g_ptr_array_add(keep, NULL);
		g_autofree char *rest = g_strjoinv(":", (char **)keep->pdata);
		if (*rest)
			g_setenv("LD_PRELOAD", rest, TRUE);
		else
			g_unsetenv("LD_PRELOAD");
	}
	g_unsetenv("ICON_MEMORY_DIR");
}

/* ---- the files ---- */

static char *file_of(GBytes *data, int width, int height, gboolean keep_ratio)
{
	gsize size = g_bytes_get_size(data);
	if (!folder || !size || size > MAX_DATA || width > MAX_SIDE || height > MAX_SIDE)
		return NULL;
	g_autofree char *sum = g_compute_checksum_for_bytes(G_CHECKSUM_SHA256, data);
	return g_strdup_printf("%s/%s-%dx%d%s", folder, sum, width, height, keep_ratio ? "" : "-free");
}

static GdkPixbuf *load(const char *file, Head *head)
{
	char *raw;
	gsize size;
	if (!file || !g_file_get_contents(file, &raw, &size, NULL))
		return NULL;
	g_autoptr(GBytes) all = g_bytes_new_take(raw, size);
	if (size <= sizeof *head)
		return NULL;
	memcpy(head, raw, sizeof *head);
	int channels = head->alpha ? 4 : 3;
	if (memcmp(head->magic, MAGIC, sizeof MAGIC) || head->width < 1 || head->height < 1 ||
	    head->width > MAX_SIDE || head->height > MAX_SIDE || head->stride < head->width * channels ||
	    head->stride > MAX_SIDE * 8 || size != sizeof *head + (gsize)head->stride * head->height)
		return NULL;
	head->format[sizeof head->format - 1] = 0;
	g_autoptr(GBytes) pixels = g_bytes_new_from_bytes(all, sizeof *head, size - sizeof *head);
	g_autoptr(GdkPixbuf) shared = gdk_pixbuf_new_from_bytes(pixels, GDK_COLORSPACE_RGB, head->alpha != 0,
								8, head->width, head->height, head->stride);
	/* A copy, as GTK may write into the pixels of an icon. */
	return gdk_pixbuf_copy(shared);
}

static void save(const char *file, GdkPixbuf *picture, int own_width, int own_height, const char *format)
{
	if (!file || !picture || gdk_pixbuf_get_width(picture) > MAX_SIDE || gdk_pixbuf_get_height(picture) > MAX_SIDE ||
	    gdk_pixbuf_get_bits_per_sample(picture) != 8)
		return;
	Head head = { .width = gdk_pixbuf_get_width(picture), .height = gdk_pixbuf_get_height(picture),
		      .alpha = gdk_pixbuf_get_has_alpha(picture), .own_width = own_width, .own_height = own_height };
	int row = head.width * (head.alpha ? 4 : 3), from = gdk_pixbuf_get_rowstride(picture);
	head.stride = (row + 3) & ~3;
	memcpy(head.magic, MAGIC, sizeof MAGIC);
	g_strlcpy(head.format, format ? format : "", sizeof head.format);
	gsize size = sizeof head + (gsize)head.stride * head.height;
	g_autofree char *raw = g_malloc0(size);
	memcpy(raw, &head, sizeof head);
	const guchar *pixels = gdk_pixbuf_read_pixels(picture);
	for (int y = 0; y < head.height; y++)
		memcpy(raw + sizeof head + (gsize)y * head.stride, pixels + (gsize)y * from, row);
	g_mkdir_with_parents(folder, 0700);
	g_file_set_contents_full(file, raw, size, G_FILE_SET_CONTENTS_CONSISTENT, 0600, NULL);
}

/* ---- a picture from a stream ---- */

static GBytes *read_all(GInputStream *stream, GCancellable *cancel, GError **error)
{
	g_autoptr(GByteArray) data = g_byte_array_new();
	guchar part[16384];
	gssize got;
	while ((got = g_input_stream_read(stream, part, sizeof part, cancel, error)) > 0)
		g_byte_array_append(data, part, got);
	return got < 0 ? NULL : g_byte_array_free_to_bytes(g_steal_pointer(&data));
}

GdkPixbuf *gdk_pixbuf_new_from_stream_at_scale(GInputStream *stream, int width, int height, gboolean keep_ratio,
					       GCancellable *cancel, GError **error)
{
	REAL(gdk_pixbuf_new_from_stream_at_scale);
	Head head;
	g_autoptr(GBytes) data = read_all(stream, cancel, error);
	if (!data)
		return NULL;
	g_autofree char *file = file_of(data, width, height, keep_ratio);
	GdkPixbuf *picture = load(file, &head);
	if (picture)
		return picture;
	g_autoptr(GInputStream) again = g_memory_input_stream_new_from_bytes(data);
	picture = real(again, width, height, keep_ratio, cancel, error);
	save(file, picture, 0, 0, NULL);
	return picture;
}

GdkPixbuf *gdk_pixbuf_new_from_stream(GInputStream *stream, GCancellable *cancel, GError **error)
{
	REAL(gdk_pixbuf_new_from_stream);
	Head head;
	g_autoptr(GBytes) data = read_all(stream, cancel, error);
	if (!data)
		return NULL;
	g_autofree char *file = file_of(data, 0, 0, TRUE);
	GdkPixbuf *picture = load(file, &head);
	if (picture)
		return picture;
	g_autoptr(GInputStream) again = g_memory_input_stream_new_from_bytes(data);
	picture = real(again, cancel, error);
	save(file, picture, 0, 0, NULL);
	return picture;
}

GdkPixbuf *gdk_pixbuf_new_from_resource(const char *path, GError **error)
{
	REAL(gdk_pixbuf_new_from_resource);
	Head head;
	g_autoptr(GBytes) data = g_resources_lookup_data(path, G_RESOURCE_LOOKUP_FLAGS_NONE, NULL);
	g_autofree char *file = data ? file_of(data, 0, 0, TRUE) : NULL;
	GdkPixbuf *picture = load(file, &head);
	if (picture)
		return picture;
	picture = real(path, error);
	save(file, picture, 0, 0, NULL);
	return picture;
}

/* ---- a GdkPixbufLoader: it gets its data in parts and is asked at the end ---- */

typedef struct {
	GByteArray *data;  /* what the program wrote, until the end */
	gboolean passed;   /* the real loader has the data */
	gboolean asking;   /* the signal below comes from here */
	int width, height; /* the size the program asked for */
	int own_width, own_height;
	GdkPixbuf *picture; /* from a file */
	char format[16];
	GdkPixbufAnimation *animation;
} Loader;

static void loader_free(gpointer data)
{
	Loader *l = data;
	g_byte_array_unref(l->data);
	g_clear_object(&l->picture);
	g_clear_object(&l->animation);
	g_free(l);
}

static Loader *of(GdkPixbufLoader *loader)
{
	return g_object_get_data(G_OBJECT(loader), "icon-memory");
}

static void on_size(GdkPixbufLoader *loader, int width, int height, gpointer unused)
{
	(void)unused;
	Loader *l = of(loader);
	l->own_width = l->width = width;
	l->own_height = l->height = height;
}

GdkPixbufLoader *gdk_pixbuf_loader_new(void)
{
	REAL(gdk_pixbuf_loader_new);
	GdkPixbufLoader *loader = real();
	Loader *l = g_new0(Loader, 1);
	l->data = g_byte_array_new();
	g_object_set_data_full(G_OBJECT(loader), "icon-memory", l, loader_free);
	g_signal_connect(loader, "size-prepared", G_CALLBACK(on_size), NULL);
	return loader;
}

static gboolean real_write(GdkPixbufLoader *loader, const guchar *data, gsize size, GError **error)
{
	REAL(gdk_pixbuf_loader_write);
	return real(loader, data, size, error);
}

/* Give the real loader all there is; from now on it does the work. */
static gboolean pass(GdkPixbufLoader *loader, Loader *l, GError **error)
{
	if (l->passed)
		return TRUE;
	l->passed = TRUE;
	return !l->data->len || real_write(loader, l->data->data, l->data->len, error);
}

gboolean gdk_pixbuf_loader_write(GdkPixbufLoader *loader, const guchar *data, gsize size, GError **error)
{
	Loader *l = of(loader);
	if (!l || l->passed)
		return real_write(loader, data, size, error);
	g_byte_array_append(l->data, data, size);
	return l->data->len <= MAX_DATA || pass(loader, l, error);
}

gboolean gdk_pixbuf_loader_write_bytes(GdkPixbufLoader *loader, GBytes *bytes, GError **error)
{
	gsize size;
	const guchar *data = g_bytes_get_data(bytes, &size);
	return gdk_pixbuf_loader_write(loader, data, size, error);
}

void gdk_pixbuf_loader_set_size(GdkPixbufLoader *loader, int width, int height)
{
	REAL(gdk_pixbuf_loader_set_size);
	Loader *l = of(loader);
	if (l) {
		l->width = width;
		l->height = height;
	}
	if (!l || !l->asking)
		real(loader, width, height);
}

gboolean gdk_pixbuf_loader_close(GdkPixbufLoader *loader, GError **error)
{
	REAL(gdk_pixbuf_loader_close);
	Loader *l = of(loader);
	Head head;
	if (!l || l->passed || !l->data->len)
		return real(loader, error);

	/* The program chooses the size when it hears the picture's own size. */
	g_autoptr(GBytes) data = g_bytes_new(l->data->data, l->data->len);
	g_autofree char *about = file_of(data, 0, 0, TRUE);
	g_autofree char *notes = about ? g_strconcat(about, "-size", NULL) : NULL;
	g_autoptr(GdkPixbuf) dot = load(notes, &head);
	if (dot) {
		g_strlcpy(l->format, head.format, sizeof l->format);
		l->asking = TRUE;
		g_signal_emit_by_name(loader, "size-prepared", head.own_width, head.own_height);
		l->asking = FALSE;
		g_autofree char *file = file_of(data, l->width, l->height, TRUE);
		if ((l->picture = load(file, &head))) {
			real(loader, NULL); /* It has no data and says so. */
			return TRUE;
		}
	}
	gboolean fine = pass(loader, l, error);
	fine = real(loader, fine ? error : NULL) && fine;
	GdkPixbuf *picture = fine ? gdk_pixbuf_loader_get_pixbuf(loader) : NULL;
	GdkPixbufFormat *format = picture ? gdk_pixbuf_loader_get_format(loader) : NULL;
	if (format && l->own_width) {
		g_autofree char *name = gdk_pixbuf_format_get_name(format);
		g_autofree char *file = file_of(data, l->width, l->height, TRUE);
		g_autoptr(GdkPixbuf) one = gdk_pixbuf_new(GDK_COLORSPACE_RGB, TRUE, 8, 1, 1);
		gdk_pixbuf_fill(one, 0);
		save(file, picture, l->own_width, l->own_height, name);
		save(notes, one, l->own_width, l->own_height, name);
	}
	return fine;
}

GdkPixbuf *gdk_pixbuf_loader_get_pixbuf(GdkPixbufLoader *loader)
{
	REAL(gdk_pixbuf_loader_get_pixbuf);
	Loader *l = of(loader);
	return l && l->picture ? l->picture : real(loader);
}

GdkPixbufFormat *gdk_pixbuf_loader_get_format(GdkPixbufLoader *loader)
{
	REAL(gdk_pixbuf_loader_get_format);
	Loader *l = of(loader);
	if (!l || !*l->format || l->passed)
		return real(loader);
	GdkPixbufFormat *found = NULL;
	GSList *all = gdk_pixbuf_get_formats();
	for (GSList *f = all; f && !found; f = f->next) {
		g_autofree char *name = gdk_pixbuf_format_get_name(f->data);
		if (!strcmp(name, l->format))
			found = f->data;
	}
	g_slist_free(all);
	return found;
}

/* Rare after an icon: the whole picture is decoded again, in its own size. */
GdkPixbufAnimation *gdk_pixbuf_loader_get_animation(GdkPixbufLoader *loader)
{
	G_GNUC_BEGIN_IGNORE_DEPRECATIONS
	REAL(gdk_pixbuf_loader_get_animation);
	Loader *l = of(loader);
	if (!l || !l->picture)
		return real(loader);
	if (!l->animation) {
		g_autoptr(GInputStream) again = g_memory_input_stream_new_from_data(l->data->data, l->data->len, NULL);
		l->animation = gdk_pixbuf_animation_new_from_stream(again, NULL, NULL);
	}
	return l->animation;
	G_GNUC_END_IGNORE_DEPRECATIONS
}
