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

typedef struct {
    int x;
    int y;
    int w;
    int h;
} SMTIntRect;

/**
 * Cleans a single rectangular text region [rx, ry, rw, rh].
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

/**
 * Cleans an entire multi-line speech bubble block in ONE unified harmonic pass.
 * - Uses per-line core boxes + inter-line bridges so curved outer bubble borders at the corners of union_rect are 100% preserved,
 *   while inter-line punctuation (!, ?, ..., ~) and adjacent line strokes never bleed or remain un-erased!
 */
SMTRegionStyle smt_clean_text_block_rgba(
    uint8_t *rgba,
    int img_w,
    int img_h,
    int bytes_per_row,
    SMTIntRect union_rect,
    const SMTIntRect *line_rects,
    int line_count
);

#ifdef __cplusplus
}
#endif

#endif /* SMT_INPAINT_H */
