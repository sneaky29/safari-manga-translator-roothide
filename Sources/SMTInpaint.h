#ifndef SMT_INPAINT_H
#define SMT_INPAINT_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t bg_r;
    uint8_t bg_g;
    uint8_t bg_b;
    uint8_t is_dark_bg;
} SMTRegionStyle;

/**
 * Cleans (inpaints) manga/manhwa text glyphs inside [rx, ry, rw, rh] on an RGBA8888 buffer.
 * - Preserves speech bubble borders and panel lines that cross the padded region.
 * - Reconstructs flat, shaded, or gradient backgrounds via harmonic PDE diffusion.
 * - Outputs detected background RGB and dark/light polarity for adaptive comic typesetting.
 */
SMTRegionStyle smt_clean_text_region_rgba(
    uint8_t *rgba,
    int img_w,
    int img_h,
    int bytes_per_row,
    int rx,
    int ry,
    int rw,
    int rh
);

#ifdef __cplusplus
}
#endif

#endif /* SMT_INPAINT_H */
