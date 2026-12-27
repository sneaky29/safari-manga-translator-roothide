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

static void smt_sample_strip_bg(
    const uint8_t *row,
    int sx0,
    int sx1,
    int is_dark_bg,
    int fallback_r,
    int fallback_g,
    int fallback_b,
    uint8_t *out_r,
    uint8_t *out_g,
    uint8_t *out_b
) {
    int count = sx1 - sx0;
    if (count <= 0) {
        *out_r = (uint8_t)fallback_r;
        *out_g = (uint8_t)fallback_g;
        *out_b = (uint8_t)fallback_b;
        return;
    }

    int lums[32];
    uint8_t rs[32], gs[32], bs[32];
    int n = 0;
    int step = count > 32 ? (count / 32) : 1;
    for (int x = sx0; x < sx1 && n < 32; x += step) {
        const uint8_t *p = row + x * 4;
        rs[n] = p[0];
        gs[n] = p[1];
        bs[n] = p[2];
        lums[n] = (77 * (int)p[0] + 150 * (int)p[1] + 29 * (int)p[2]) >> 8;
        n++;
    }
    if (n == 0) {
        *out_r = (uint8_t)fallback_r;
        *out_g = (uint8_t)fallback_g;
        *out_b = (uint8_t)fallback_b;
        return;
    }

    for (int i = 1; i < n; i++) {
        int kl = lums[i];
        uint8_t kr = rs[i], kg = gs[i], kb = bs[i];
        int j = i - 1;
        while (j >= 0 && lums[j] > kl) {
            lums[j + 1] = lums[j];
            rs[j + 1] = rs[j];
            gs[j + 1] = gs[j];
            bs[j + 1] = bs[j];
            j--;
        }
        lums[j + 1] = kl;
        rs[j + 1] = kr;
        gs[j + 1] = kg;
        bs[j + 1] = kb;
    }

    int idx = is_dark_bg ? (n * 28) / 100 : (n * 72) / 100;
    idx = smt_clamp(idx, 0, n - 1);
    *out_r = rs[idx];
    *out_g = gs[idx];
    *out_b = bs[idx];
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
    SMTIntRect ur = {rx, ry, rw, rh};
    return smt_clean_text_block_rgba(rgba, img_w, img_h, bytes_per_row, ur, &ur, 1);
}

SMTRegionStyle smt_clean_text_block_rgba(
    uint8_t *rgba,
    int img_w,
    int img_h,
    int bytes_per_row,
    SMTIntRect union_rect,
    const SMTIntRect *line_rects,
    int line_count
) {
    SMTRegionStyle style = {255, 255, 255, 0};
    int rx = union_rect.x;
    int ry = union_rect.y;
    int rw = union_rect.w;
    int rh = union_rect.h;
    if (!rgba || img_w <= 0 || img_h <= 0 || rw <= 2 || rh <= 2) {
        return style;
    }

    /* Reference single-line height so multi-line blocks don't over-inflate margins */
    int ref_line_h = rh;
    if (line_rects && line_count > 0) {
        int sum_h = 0;
        for (int i = 0; i < line_count; i++) {
            sum_h += (line_rects[i].h > 0 ? line_rects[i].h : rh);
        }
        ref_line_h = sum_h / line_count;
    }
    ref_line_h = smt_clamp(ref_line_h, 12, 160);

    int core_margin = smt_clamp(ref_line_h / 6, 6, 18);
    int halo_expand = smt_clamp(ref_line_h / 4, 9, 24);
    int ring_margin = smt_clamp(ref_line_h / 5, 7, 18);
    int pad = halo_expand + ring_margin;

    int x0 = smt_clamp(rx - pad, 0, img_w - 1);
    int y0 = smt_clamp(ry - pad, 0, img_h - 1);
    int x1 = smt_clamp(rx + rw + pad, 1, img_w);
    int y1 = smt_clamp(ry + rh + pad, 1, img_h);

    int pw = x1 - x0;
    int ph = y1 - y0;
    if (pw <= 4 || ph <= 4) {
        return style;
    }

    size_t area = (size_t)pw * (size_t)ph;
    if (area > 5500000) {
        /* Fallback for gigantic full-page boxes: clean individual lines */
        if (line_rects && line_count > 1) {
            for (int i = 0; i < line_count; i++) {
                SMTRegionStyle st = smt_clean_text_block_rgba(rgba, img_w, img_h, bytes_per_row, line_rects[i], &line_rects[i], 1);
                if (i == 0) style = st;
            }
        }
        return style;
    }

    /* 1. Build 16-bin luminance histogram (ring pixels weighted 3x) to detect dominant background polarity */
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
            uint32_t w = is_ring ? 3 : 1;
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
        uint32_t nw = bin_weight[i];
        if (i > 0) nw += bin_weight[i - 1] >> 1;
        if (i < 15) nw += bin_weight[i + 1] >> 1;
        if (nw >= best_w) {
            best_w = nw;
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
    int is_dark = (bg_lum < 135) ? 1 : 0;

    style.bg_r = (uint8_t)bg_r;
    style.bg_g = (uint8_t)bg_g;
    style.bg_b = (uint8_t)bg_b;
    style.is_dark_bg = (uint8_t)is_dark;

    uint8_t *core_zone = (uint8_t *)calloc(area, 1);
    uint8_t *mask = (uint8_t *)calloc(area, 1);
    uint8_t *visited = (uint8_t *)calloc(area, 1);
    int32_t *queue = (int32_t *)malloc(area * sizeof(int32_t));
    uint8_t *row_lr_rgb = (uint8_t *)malloc((size_t)ph * 6);
    if (!core_zone || !mask || !visited || !queue || !row_lr_rgb) {
        free(core_zone);
        free(mask);
        free(visited);
        free(queue);
        free(row_lr_rgb);
        return style;
    }

    /* 2. Build shaped per-line Core Zone (core_zone == 1) + Halo Zone (core_zone == 2 -> outer halo allowed).
     *    In oval speech bubbles, this keeps the 4 empty corners of union_rect OUT of core_zone so curved bubble outlines stay intact,
     *    while bridging inter-line gaps so punctuation (!, ?, ..., ~) between lines is 100% erased! */
    const SMTIntRect *active_lines = (line_rects && line_count > 0) ? line_rects : &union_rect;
    int active_count = (line_rects && line_count > 0) ? line_count : 1;

    int *row_min_cx = (int *)malloc((size_t)ph * sizeof(int));
    int *row_max_cx = (int *)malloc((size_t)ph * sizeof(int));
    if (!row_min_cx || !row_max_cx) {
        free(row_min_cx);
        free(row_max_cx);
        free(core_zone);
        free(mask);
        free(visited);
        free(queue);
        free(row_lr_rgb);
        return style;
    }
    for (int py = 0; py < ph; py++) {
        row_min_cx[py] = pw;
        row_max_cx[py] = 0;
    }

    for (int li = 0; li < active_count; li++) {
        SMTIntRect lr = active_lines[li];
        /* Slightly wider horizontal core margin catches trailing ! ? ~ that Vision sometimes clips */
        int x_extra = core_margin + smt_clamp(ref_line_h / 4, 4, 14);
        int lcx0 = smt_clamp(lr.x - x_extra, x0 + 1, x1 - 1) - x0;
        int lcx1 = smt_clamp(lr.x + lr.w + x_extra, x0 + 1, x1 - 1) - x0;
        int lcy0 = smt_clamp(lr.y - core_margin, y0 + 1, y1 - 1) - y0;
        int lcy1 = smt_clamp(lr.y + lr.h + core_margin, y0 + 1, y1 - 1) - y0;

        for (int py = lcy0; py < lcy1; py++) {
            if (lcx0 < row_min_cx[py]) row_min_cx[py] = lcx0;
            if (lcx1 > row_max_cx[py]) row_max_cx[py] = lcx1;
            for (int px = lcx0; px < lcx1; px++) {
                core_zone[py * pw + px] = 2; /* 2 = strict core glyph zone */
            }
        }

        int lhx0 = smt_clamp(lr.x - halo_expand - 4, x0 + 1, x1 - 1) - x0;
        int lhx1 = smt_clamp(lr.x + lr.w + halo_expand + 4, x0 + 1, x1 - 1) - x0;
        int lhy0 = smt_clamp(lr.y - halo_expand, y0 + 1, y1 - 1) - y0;
        int lhy1 = smt_clamp(lr.y + lr.h + halo_expand, y0 + 1, y1 - 1) - y0;
        for (int py = lhy0; py < lhy1; py++) {
            for (int px = lhx0; px < lhx1; px++) {
                if (core_zone[py * pw + px] == 0) {
                    core_zone[py * pw + px] = 1; /* 1 = connected glyph halo zone */
                }
            }
        }
    }

    /* Bridge narrow vertical gaps between consecutive lines so inter-line dots/punctuation are never missed */
    for (int py = 1; py < ph - 1; py++) {
        if (row_min_cx[py] >= row_max_cx[py]) {
            /* Check if there is a core row within core_margin above AND below */
            int up_py = -1, dn_py = -1;
            for (int d = 1; d <= core_margin + 4 && (py - d) >= 0; d++) {
                if (row_min_cx[py - d] < row_max_cx[py - d]) { up_py = py - d; break; }
            }
            for (int d = 1; d <= core_margin + 4 && (py + d) < ph; d++) {
                if (row_min_cx[py + d] < row_max_cx[py + d]) { dn_py = py + d; break; }
            }
            if (up_py >= 0 && dn_py >= 0) {
                int bx0 = row_min_cx[up_py] < row_min_cx[dn_py] ? row_min_cx[up_py] : row_min_cx[dn_py];
                int bx1 = row_max_cx[up_py] > row_max_cx[dn_py] ? row_max_cx[up_py] : row_max_cx[dn_py];
                row_min_cx[py] = bx0;
                row_max_cx[py] = bx1;
                for (int px = bx0; px < bx1; px++) {
                    core_zone[py * pw + px] = 2;
                }
            }
        }
    }

    /* 3. Sample per-row left & right local background outside each row's active core span! */
    for (int py = 0; py < ph; py++) {
        const uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        uint8_t lr = (uint8_t)bg_r, lg = (uint8_t)bg_g, lb = (uint8_t)bg_b;
        uint8_t rr = (uint8_t)bg_r, rg = (uint8_t)bg_g, rb = (uint8_t)bg_b;

        int r_cx0 = (row_min_cx[py] < row_max_cx[py]) ? (x0 + row_min_cx[py]) : smt_clamp(rx - core_margin, x0 + 2, x1);
        int r_cx1 = (row_min_cx[py] < row_max_cx[py]) ? (x0 + row_max_cx[py]) : smt_clamp(rx + rw + core_margin, x0, x1 - 2);
        int left_strip_x1 = smt_clamp(r_cx0, x0 + 2, x1);
        int right_strip_x0 = smt_clamp(r_cx1, x0, x1 - 2);

        int has_left = (left_strip_x1 - x0 >= 3);
        int has_right = (x1 - right_strip_x0 >= 3);

        if (has_left) {
            smt_sample_strip_bg(row, x0, left_strip_x1, is_dark, bg_r, bg_g, bg_b, &lr, &lg, &lb);
        }
        if (has_right) {
            smt_sample_strip_bg(row, right_strip_x0, x1, is_dark, bg_r, bg_g, bg_b, &rr, &rg, &rb);
        }
        if (has_left && !has_right) {
            rr = lr; rg = lg; rb = lb;
        } else if (!has_left && has_right) {
            lr = rr; lg = rg; lb = rb;
        } else if (has_left && has_right) {
            int l_diff = smt_max3(smt_abs((int)lr - bg_r), smt_abs((int)lg - bg_g), smt_abs((int)lb - bg_b));
            int r_diff = smt_max3(smt_abs((int)rr - bg_r), smt_abs((int)rg - bg_g), smt_abs((int)rb - bg_b));
            if (l_diff > 45 && r_diff <= 38) {
                lr = rr; lg = rg; lb = rb;
            } else if (r_diff > 45 && l_diff <= 38) {
                rr = lr; rg = lg; lb = rb;
            }
        }

        row_lr_rgb[py * 6 + 0] = lr;
        row_lr_rgb[py * 6 + 1] = lg;
        row_lr_rgb[py * 6 + 2] = lb;
        row_lr_rgb[py * 6 + 3] = rr;
        row_lr_rgb[py * 6 + 4] = rg;
        row_lr_rgb[py * 6 + 5] = rb;
    }

    free(row_min_cx);
    free(row_max_cx);

    /* 4. Detect foreground glyph pixels */
    int denom_w = (pw > 1) ? (pw - 1) : 1;
    for (int py = 0; py < ph; py++) {
        const uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        int lr = row_lr_rgb[py * 6 + 0], lg = row_lr_rgb[py * 6 + 1], lb = row_lr_rgb[py * 6 + 2];
        int rr = row_lr_rgb[py * 6 + 3], rg = row_lr_rgb[py * 6 + 4], rb = row_lr_rgb[py * 6 + 5];

        int row_is_divider = (smt_max3(smt_abs(lr - bg_r), smt_abs(lg - bg_g), smt_abs(lb - bg_b)) > 48 &&
                              smt_max3(smt_abs(rr - bg_r), smt_abs(rg - bg_g), smt_abs(rb - bg_b)) > 48);

        for (int px = 0; px < pw; px++) {
            uint8_t cz = core_zone[py * pw + px];
            const uint8_t *p = row + (x0 + px) * 4;
            int exp_r = lr + ((rr - lr) * px) / denom_w;
            int exp_g = lg + ((rg - lg) * px) / denom_w;
            int exp_b = lb + ((rb - lb) * px) / denom_w;

            int diff_row = smt_max3(smt_abs((int)p[0] - exp_r),
                                    smt_abs((int)p[1] - exp_g),
                                    smt_abs((int)p[2] - exp_b));
            int diff_glob = smt_max3(smt_abs((int)p[0] - bg_r),
                                     smt_abs((int)p[1] - bg_g),
                                     smt_abs((int)p[2] - bg_b));
            int in_core = (cz == 2);
            int thresh = in_core ? 14 : 20;
            int effective_diff = row_is_divider ? diff_row : (in_core ? diff_row : (diff_row < diff_glob ? diff_row : diff_glob));
            if (effective_diff > thresh) {
                mask[py * pw + px] = in_core ? 2 : 1;
            }
        }
    }

    /* 5. Protect outer speech-bubble borders touching the patch edge ONLY outside strict core_zone (mask == 1) */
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
                        if (mask[nidx] == 1 && !visited[nidx]) {
                            visited[nidx] = 1;
                            queue[qt++] = nidx;
                        }
                    }
                }
            }

            int span_w = max_x - min_x + 1;
            int span_h = max_y - min_y + 1;
            if (span_w * 100 > pw * 40 || span_h * 100 > ph * 40) {
                for (int i = 0; i < qt; i++) {
                    if (mask[queue[i]] == 1) {
                        mask[queue[i]] = 0;
                    }
                }
            }
        }
    }

    /* 6. Grow connected brush tips from strict core (mask == 2) into allowed halo zone (core_zone >= 1) */
    memset(visited, 0, area);
    int qh = 0, qt = 0;
    for (size_t i = 0; i < area; i++) {
        if (mask[i] == 2) {
            visited[i] = 1;
            queue[qt++] = (int32_t)i;
        }
    }
    while (qh < qt) {
        int cur = queue[qh++];
        int cy = cur / pw;
        int cx = cur - cy * pw;
        for (int dy = -2; dy <= 2; dy++) {
            for (int dx = -2; dx <= 2; dx++) {
                if (dx == 0 && dy == 0) continue;
                int nx = cx + dx, ny = cy + dy;
                if (nx >= 1 && nx < pw - 1 && ny >= 1 && ny < ph - 1) {
                    int nidx = ny * pw + nx;
                    if (core_zone[nidx] >= 1 && mask[nidx] && !visited[nidx]) {
                        visited[nidx] = 1;
                        mask[nidx] = 2;
                        queue[qt++] = nidx;
                    }
                }
            }
        }
    }

    for (size_t i = 0; i < area; i++) {
        mask[i] = (mask[i] == 2) ? 1 : 0;
    }

    /* 7. Separable morphological dilation to wipe anti-aliased halos AND fill interior holes of outlined glyphs */
    int rad = smt_clamp(ref_line_h / 7, 6, 18);

    uint8_t *horiz = visited;
    memset(horiz, 0, area);
    for (int py = 0; py < ph; py++) {
        int last = -10000;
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
        int last = -10000;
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

    /* Clip dilation strictly to core+halo zone so curved outer bubble walls are never bitten */
    for (size_t i = 0; i < area; i++) {
        if (core_zone[i] == 0) {
            dilated[i] = 0;
        }
    }
    for (int px = 0; px < pw; px++) {
        dilated[px] = 0;
        dilated[(ph - 1) * pw + px] = 0;
    }
    for (int py = 0; py < ph; py++) {
        dilated[py * pw] = 0;
        dilated[py * pw + (pw - 1)] = 0;
    }

    /* 8. Seed masked pixels with per-row background interpolation + 36-pass harmonic PDE diffusion */
    for (int py = 1; py < ph - 1; py++) {
        uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        int lr = row_lr_rgb[py * 6 + 0], lg = row_lr_rgb[py * 6 + 1], lb = row_lr_rgb[py * 6 + 2];
        int rr = row_lr_rgb[py * 6 + 3], rg = row_lr_rgb[py * 6 + 4], rb = row_lr_rgb[py * 6 + 5];
        for (int px = 1; px < pw - 1; px++) {
            if (dilated[py * pw + px]) {
                uint8_t *p = row + (x0 + px) * 4;
                p[0] = (uint8_t)(lr + ((rr - lr) * px) / denom_w);
                p[1] = (uint8_t)(lg + ((rg - lg) * px) / denom_w);
                p[2] = (uint8_t)(lb + ((rb - lb) * px) / denom_w);
            }
        }
    }

    for (int iter = 0; iter < 36; iter++) {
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

    free(core_zone);
    free(mask);
    free(visited);
    free(queue);
    free(row_lr_rgb);
    return style;
}
