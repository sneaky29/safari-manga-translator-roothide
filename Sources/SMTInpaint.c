#include "SMTInpaint.h"
#include <stdlib.h>
#include <string.h>

static inline int smt_clamp(int v, int lo, int hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline int smt_abs(int v) {
    return v < 0 ? -v : v;
}

static inline int smt_max3(int a, int b, int c) {
    int m = a > b ? a : b;
    return m > c ? m : c;
}

SMTRegionStyle smt_clean_text_region_rgba(
    uint8_t *rgba,
    int img_w,
    int img_h,
    int bytes_per_row,
    int rx,
    int ry,
    int rw,
    int rh
) {
    SMTRegionStyle style = {255, 255, 255, 0};
    if (!rgba || img_w <= 0 || img_h <= 0 || rw <= 2 || rh <= 2) {
        return style;
    }

    int pad = rh / 10;
    if (pad < 4) pad = 4;
    if (pad > 12) pad = 12;

    int x0 = smt_clamp(rx - pad, 0, img_w - 1);
    int y0 = smt_clamp(ry - pad, 0, img_h - 1);
    int x1 = smt_clamp(rx + rw + pad, 1, img_w);
    int y1 = smt_clamp(ry + rh + pad, 1, img_h);

    int pw = x1 - x0;
    int ph = y1 - y0;
    if (pw <= 2 || ph <= 2) {
        return style;
    }

    /* 1. Build 16-bin luminance histogram (ring pixels weighted 2x) to detect true background */
    uint32_t bin_weight[16] = {0};
    uint64_t bin_r[16] = {0}, bin_g[16] = {0}, bin_b[16] = {0};
    uint32_t bin_count[16] = {0};

    int inner_x0 = smt_clamp(rx, x0, x1);
    int inner_y0 = smt_clamp(ry, y0, y1);
    int inner_x1 = smt_clamp(rx + rw, x0, x1);
    int inner_y1 = smt_clamp(ry + rh, y0, y1);

    for (int y = y0; y < y1; y++) {
        const uint8_t *row = rgba + (size_t)y * (size_t)bytes_per_row;
        int in_y = (y >= inner_y0 && y < inner_y1);
        for (int x = x0; x < x1; x++) {
            const uint8_t *px = row + x * 4;
            int r = px[0], g = px[1], b = px[2];
            int lum = (77 * r + 150 * g + 29 * b) >> 8;
            int bin = smt_clamp(lum >> 4, 0, 15);
            int is_ring = !(in_y && x >= inner_x0 && x < inner_x1);
            uint32_t w = is_ring ? 2 : 1;
            bin_weight[bin] += w;
            bin_r[bin] += (uint64_t)r * w;
            bin_g[bin] += (uint64_t)g * w;
            bin_b[bin] += (uint64_t)b * w;
            bin_count[bin] += w;
        }
    }

    int best_bin = 15;
    uint32_t best_w = 0;
    for (int i = 0; i < 16; i++) {
        uint32_t neighborhood_w = bin_weight[i];
        if (i > 0) neighborhood_w += bin_weight[i - 1] >> 1;
        if (i < 15) neighborhood_w += bin_weight[i + 1] >> 1;
        if (neighborhood_w >= best_w) {
            best_w = neighborhood_w;
            best_bin = i;
        }
    }

    uint64_t sum_r = 0, sum_g = 0, sum_b = 0, sum_cnt = 0;
    for (int i = smt_clamp(best_bin - 1, 0, 15); i <= smt_clamp(best_bin + 1, 0, 15); i++) {
        sum_r += bin_r[i];
        sum_g += bin_g[i];
        sum_b += bin_b[i];
        sum_cnt += bin_count[i];
    }

    int bg_r = sum_cnt ? (int)(sum_r / sum_cnt) : 255;
    int bg_g = sum_cnt ? (int)(sum_g / sum_cnt) : 255;
    int bg_b = sum_cnt ? (int)(sum_b / sum_cnt) : 255;
    int bg_lum = (77 * bg_r + 150 * bg_g + 29 * bg_b) >> 8;

    style.bg_r = (uint8_t)bg_r;
    style.bg_g = (uint8_t)bg_g;
    style.bg_b = (uint8_t)bg_b;
    style.is_dark_bg = (bg_lum < 135) ? 1 : 0;

    size_t area = (size_t)pw * (size_t)ph;
    if (area > 4000000) {
        return style;
    }

    uint8_t *mask = (uint8_t *)calloc(area, 1);
    uint8_t *visited = (uint8_t *)calloc(area, 1);
    int32_t *queue = (int32_t *)malloc(area * sizeof(int32_t));
    if (!mask || !visited || !queue) {
        free(mask);
        free(visited);
        free(queue);
        return style;
    }

    /* 2. Extract foreground stroke candidates strictly inside tight box (+2px) */
    int tx0 = smt_clamp(rx - 2, x0, x1) - x0;
    int ty0 = smt_clamp(ry - 2, y0, y1) - y0;
    int tx1 = smt_clamp(rx + rw + 2, x0, x1) - x0;
    int ty1 = smt_clamp(ry + rh + 2, y0, y1) - y0;

    for (int py = 0; py < ph; py++) {
        const uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        for (int px = 0; px < pw; px++) {
            const uint8_t *p = row + (x0 + px) * 4;
            int diff = smt_max3(smt_abs((int)p[0] - bg_r),
                                smt_abs((int)p[1] - bg_g),
                                smt_abs((int)p[2] - bg_b));
            if (diff > 25) {
                mask[py * pw + px] = 1;
            }
        }
    }

    /* 3. Protect long speech-bubble borders or panel frames that touch outer patch perimeter */
    for (int py = 0; py < ph; py++) {
        for (int px = 0; px < pw; px++) {
            if (px != 0 && px != pw - 1 && py != 0 && py != ph - 1) continue;
            int idx = py * pw + px;
            if (!mask[idx] || visited[idx]) continue;

            int qh = 0, qt = 0;
            queue[qt++] = idx;
            visited[idx] = 1;
            int min_x = px, max_x = px, min_y = py, max_y = py;

            while (qh < qt) {
                int cur = queue[qh++];
                int cy = cur / pw;
                int cx = cur - cy * pw;
                if (cx < min_x) min_x = cx;
                if (cx > max_x) max_x = cx;
                if (cy < min_y) min_y = cy;
                if (cy > max_y) max_y = cy;

                const int dx[4] = {-1, 1, 0, 0};
                const int dy[4] = {0, 0, -1, 1};
                for (int d = 0; d < 4; d++) {
                    int nx = cx + dx[d], ny = cy + dy[d];
                    if (nx >= 0 && nx < pw && ny >= 0 && ny < ph) {
                        int nidx = ny * pw + nx;
                        if (mask[nidx] && !visited[nidx]) {
                            visited[nidx] = 1;
                            queue[qt++] = nidx;
                        }
                    }
                }
            }

            int span_w = max_x - min_x + 1;
            int span_h = max_y - min_y + 1;
            /* If component spans >55% of width or >55% of height from outer border, it's a panel/bubble line */
            if (span_w * 100 > pw * 55 || span_h * 100 > ph * 55) {
                for (int i = 0; i < qt; i++) {
                    mask[queue[i]] = 0;
                }
            }
        }
    }

    /* Zero out any mask pixels outside the tight text region [tx0..tx1, ty0..ty1] */
    for (int py = 0; py < ph; py++) {
        for (int px = 0; px < pw; px++) {
            if (px < tx0 || px >= tx1 || py < ty0 || py >= ty1) {
                mask[py * pw + px] = 0;
            }
        }
    }

    /* 4. Separable O(W*H) morphological dilation to capture anti-aliased glyph halos */
    int rad = rh / 18;
    if (rad < 3) rad = 3;
    if (rad > 7) rad = 7;

    uint8_t *horiz = visited;
    memset(horiz, 0, area);
    for (int py = 0; py < ph; py++) {
        int last = -1000;
        for (int px = 0; px < pw; px++) {
            if (mask[py * pw + px]) last = px;
            if (px - last <= rad) horiz[py * pw + px] = 1;
        }
        last = 1000000;
        for (int px = pw - 1; px >= 0; px--) {
            if (mask[py * pw + px]) last = px;
            if (last - px <= rad) horiz[py * pw + px] = 1;
        }
    }

    uint8_t *dilated = mask;
    memset(dilated, 0, area);
    for (int px = 0; px < pw; px++) {
        int last = -1000;
        for (int py = 0; py < ph; py++) {
            if (horiz[py * pw + px]) last = py;
            if (py - last <= rad) dilated[py * pw + px] = 1;
        }
        last = 1000000;
        for (int py = ph - 1; py >= 0; py--) {
            if (horiz[py * pw + px]) last = py;
            if (last - py <= rad) dilated[py * pw + px] = 1;
        }
    }

    /* Keep 1px patch boundary unmasked as Dirichlet boundary for harmonic diffusion */
    for (int px = 0; px < pw; px++) {
        dilated[px] = 0;
        dilated[(ph - 1) * pw + px] = 0;
    }
    for (int py = 0; py < ph; py++) {
        dilated[py * pw] = 0;
        dilated[py * pw + (pw - 1)] = 0;
    }

    /* 5. Initialize masked pixels to detected background, then run 24-pass Gauss-Seidel harmonic inpaint */
    for (int py = 1; py < ph - 1; py++) {
        uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        for (int px = 1; px < pw - 1; px++) {
            if (dilated[py * pw + px]) {
                uint8_t *p = row + (x0 + px) * 4;
                p[0] = (uint8_t)bg_r;
                p[1] = (uint8_t)bg_g;
                p[2] = (uint8_t)bg_b;
            }
        }
    }

    for (int iter = 0; iter < 24; iter++) {
        for (int py = 1; py < ph - 1; py++) {
            uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
            uint8_t *row_up = rgba + (size_t)(y0 + py - 1) * (size_t)bytes_per_row;
            uint8_t *row_dn = rgba + (size_t)(y0 + py + 1) * (size_t)bytes_per_row;
            for (int px = 1; px < pw - 1; px++) {
                if (!dilated[py * pw + px]) continue;
                int off = (x0 + px) * 4;
                uint8_t *p = row + off;
                const uint8_t *pu = row_up + off;
                const uint8_t *pd = row_dn + off;
                const uint8_t *pl = p - 4;
                const uint8_t *pr = p + 4;
                p[0] = (uint8_t)(((int)pu[0] + (int)pd[0] + (int)pl[0] + (int)pr[0] + 2) >> 2);
                p[1] = (uint8_t)(((int)pu[1] + (int)pd[1] + (int)pl[1] + (int)pr[1] + 2) >> 2);
                p[2] = (uint8_t)(((int)pu[2] + (int)pd[2] + (int)pl[2] + (int)pr[2] + 2) >> 2);
            }
        }
    }

    free(mask);
    free(visited);
    free(queue);
    return style;
}
