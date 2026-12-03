#include <stdint.h>
#include <stdlib.h>
#include <fontconfig/fontconfig.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include <hb-ft.h>

typedef struct {
    FT_Library library;
    FT_Face faces[4];
    hb_font_t *fonts[4];
    hb_buffer_t *buffer;
    unsigned size;
} FontSet;

typedef struct { uint32_t id; int32_t offset_x, offset_y, advance_x; } ShapedGlyph;
typedef struct {
    const unsigned char *data;
    unsigned width, height;
    int pitch, left, top;
    unsigned mode, grays;
} Bitmap;

void rex_font_free(FontSet *set) {
    for (int i = 0; i < 4; ++i) {
        if (set->fonts[i]) hb_font_destroy(set->fonts[i]);
        if (set->faces[i]) FT_Done_Face(set->faces[i]);
    }
    if (set->buffer) hb_buffer_destroy(set->buffer);
    if (set->library) FT_Done_FreeType(set->library);
    free(set);
}

FontSet *rex_font_new(void) {
    FontSet *set = calloc(1, sizeof(*set));
    if (!set) return NULL;
    if (FT_Init_FreeType(&set->library)) goto fail;
    set->buffer = hb_buffer_create();
    if (!hb_buffer_allocation_successful(set->buffer)) goto fail;
    for (int i = 0; i < 4; ++i) {
        FcPattern *query = FcPatternCreate();
        if (!query) goto fail;
        FcPatternAddString(query, FC_FAMILY, (const FcChar8 *)"monospace");
        FcPatternAddInteger(query, FC_WEIGHT, i & 1 ? FC_WEIGHT_BOLD : FC_WEIGHT_REGULAR);
        FcPatternAddInteger(query, FC_SLANT, i & 2 ? FC_SLANT_ITALIC : FC_SLANT_ROMAN);
        FcConfigSubstitute(NULL, query, FcMatchPattern);
        FcDefaultSubstitute(query);
        FcResult result;
        FcPattern *match = FcFontMatch(NULL, query, &result);
        FcPatternDestroy(query);
        if (!match) goto fail;
        FcChar8 *file;
        int index = 0;
        FcPatternGetInteger(match, FC_INDEX, 0, &index);
        int loaded = FcPatternGetString(match, FC_FILE, 0, &file) == FcResultMatch &&
            !FT_New_Face(set->library, (const char *)file, index, &set->faces[i]);
        FcPatternDestroy(match);
        if (!loaded) goto fail;
        set->fonts[i] = hb_ft_font_create_referenced(set->faces[i]);
    }
    return set;
fail:
    rex_font_free(set);
    return NULL;
}

int rex_font_size(FontSet *set, unsigned size) {
    if (size == set->size) return 1;
    for (int i = 0; i < 4; ++i) {
        if (FT_Set_Pixel_Sizes(set->faces[i], 0, size)) { set->size = 0; return 0; }
        hb_ft_font_changed(set->fonts[i]);
    }
    set->size = size;
    return 1;
}

int rex_font_shape(FontSet *set, unsigned style, const uint32_t *text, int len,
                   ShapedGlyph *out, unsigned capacity) {
    hb_buffer_clear_contents(set->buffer);
    hb_buffer_add_utf32(set->buffer, text, len, 0, len);
    hb_buffer_set_direction(set->buffer, HB_DIRECTION_LTR);
    hb_buffer_guess_segment_properties(set->buffer);
    hb_shape(set->fonts[style], set->buffer, NULL, 0);
    unsigned count;
    const hb_glyph_info_t *info = hb_buffer_get_glyph_infos(set->buffer, &count);
    const hb_glyph_position_t *pos = hb_buffer_get_glyph_positions(set->buffer, NULL);
    if (!hb_buffer_allocation_successful(set->buffer) || count > capacity) return -1;
    for (unsigned i = 0; i < count; ++i)
        out[i] = (ShapedGlyph){info[i].codepoint, pos[i].x_offset, pos[i].y_offset, pos[i].x_advance};
    return count;
}

int rex_font_raster(FontSet *set, unsigned style, uint32_t glyph, Bitmap *out) {
    FT_Face face = set->faces[style];
    if (FT_Load_Glyph(face, glyph, FT_LOAD_DEFAULT) || FT_Render_Glyph(face->glyph, FT_RENDER_MODE_NORMAL)) return 0;
    const FT_GlyphSlot slot = face->glyph;
    const FT_Bitmap *bm = &slot->bitmap;
    *out = (Bitmap){bm->buffer, bm->width, bm->rows, bm->pitch, slot->bitmap_left,
                    slot->bitmap_top, bm->pixel_mode, bm->num_grays};
    return 1;
}
