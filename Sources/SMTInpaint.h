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

typedef struct {
    uint8_t bg_r;
    uint8_t bg_g;
    uint8_t bg_b;
    uint8_t is_dark_bg;
    uint8_t has_closed_bubble;
    /* Maximum-area inscribed rectangle guaranteed to fit 100% inside the speech bubble's curved walls */
    int box_x;
    int box_y;
    int box_w;
    int box_h;
    /* Outer bounding walls of the detected bubble interior */
    int bubble_left;
    int bubble_right;
    int bubble_top;
    int bubble_bottom;
} SMTBubbleMetrics;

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

SMTRegionStyle smt_clean_text_block_rgba(
    uint8_t *rgba,
    int img_w,
    int img_h,
    int bytes_per_row,
    SMTIntRect union_rect,
    const SMTIntRect *line_rects,
    int line_count
);

/**
 * 1) Cleans all glyph strokes & inter-line punctuation inside the speech bubble.
 * 2) Runs a 2D Connected-Component Flood-Fill ("Magic Wand") from the cleaned interior to find the exact 2D bubble contour:
 *    - Wipes any remaining enclosed stray dots/punctuation inside the bubble interior 100% spotless (leaving outer borders untouched).
 *    - Trims narrow pointed speech tails and computes the optimal inscribed rectangle [box_x, box_y, box_w, box_h]
 *      that fits 100% inside curved oval/round/rectangular bubble borders!
 */
SMTBubbleMetrics smt_detect_and_clean_bubble_rgba(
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
