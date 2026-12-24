#include "label.h"
#include <pango/pangocairo.h>

static PangoLayout *layout_for(cairo_t *cairo, const char *text, int points, int room, double scale) {
    PangoLayout *layout = pango_cairo_create_layout(cairo);
    PangoFontDescription *font = pango_font_description_from_string("sans");
    pango_font_description_set_absolute_size(font, points * scale * PANGO_SCALE);
    pango_layout_set_font_description(layout, font);
    pango_font_description_free(font);
    pango_layout_set_text(layout, text, -1);
    pango_layout_set_width(layout, room * PANGO_SCALE);
    pango_layout_set_alignment(layout, PANGO_ALIGN_CENTER);
    pango_layout_set_wrap(layout, PANGO_WRAP_WORD_CHAR);
    pango_layout_set_line_spacing(layout, 1.25f);
    return layout;
}

void label_draw(GLuint texture, const char *text, const char *hint, int room, double scale, int size[2]) {
    cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 1, 1);
    cairo_t *cairo = cairo_create(surface);
    PangoLayout *layouts[2] = { layout_for(cairo, text, 15, room, scale), hint ? layout_for(cairo, hint, 13, room, scale) : NULL };
    int tops[2], bottom = 0;
    for (int i = 0; i < 2 && layouts[i]; i++) {
        int height;
        pango_layout_get_pixel_size(layouts[i], NULL, &height);
        tops[i] = bottom + (i ? (int)(10 * scale) : 0);
        bottom = tops[i] + height;
    }
    cairo_destroy(cairo);
    cairo_surface_destroy(surface);

    surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, room, bottom);
    cairo = cairo_create(surface);
    for (int i = 0; i < 2 && layouts[i]; i++) {
        cairo_set_source_rgba(cairo, 1, 1, 1, i ? 0.6 : 0.92);
        cairo_move_to(cairo, 0, tops[i]);
        pango_cairo_show_layout(cairo, layouts[i]);
        g_object_unref(layouts[i]);
    }
    cairo_surface_flush(surface);
    glBindTexture(GL_TEXTURE_2D, texture);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, room, bottom, 0, GL_RGBA, GL_UNSIGNED_BYTE, cairo_image_surface_get_data(surface));
    size[0] = room;
    size[1] = bottom;
    cairo_destroy(cairo);
    cairo_surface_destroy(surface);
}
