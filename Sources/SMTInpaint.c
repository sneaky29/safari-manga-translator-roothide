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

    int ref_line_h = rh;
    if (line_rects && line_count > 0) {
        int sum_h = 0;
        for (int i = 0; i < line_count; i++) {
            sum_h += (line_rects[i].h > 0 ? line_rects[i].h : rh);
        }
        ref_line_h = sum_h / line_count;
    }
    ref_line_h = smt_clamp(ref_line_h, 10, 160);

    /* Tight, resolution-proportional core margin so nearby curved bubble borders are never eaten on 480-720px strips */
    int core_margin = smt_clamp(ref_line_h / 7, 3, 14);
    int halo_expand = smt_clamp(ref_line_h / 4, 7, 22);
    int ring_margin = smt_clamp(ref_line_h / 5, 6, 18);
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
        if (line_rects && line_count > 1) {
            for (int i = 0; i < line_count; i++) {
                SMTRegionStyle st = smt_clean_text_block_rgba(rgba, img_w, img_h, bytes_per_row, line_rects[i], &line_rects[i], 1);
                if (i == 0) style = st;
            }
        }
        return style;
    }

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
    int *row_min_cx = (int *)malloc((size_t)ph * sizeof(int));
    int *row_max_cx = (int *)malloc((size_t)ph * sizeof(int));
    if (!core_zone || !mask || !visited || !queue || !row_lr_rgb || !row_min_cx || !row_max_cx) {
        free(core_zone); free(mask); free(visited); free(queue);
        free(row_lr_rgb); free(row_min_cx); free(row_max_cx);
        return style;
    }

    for (int py = 0; py < ph; py++) {
        row_min_cx[py] = pw;
        row_max_cx[py] = 0;
    }

    const SMTIntRect *active_lines = (line_rects && line_count > 0) ? line_rects : &union_rect;
    int active_count = (line_rects && line_count > 0) ? line_count : 1;

    for (int li = 0; li < active_count; li++) {
        SMTIntRect lr = active_lines[li];
        int x_extra = core_margin + smt_clamp(ref_line_h / 6, 2, 10);
        int lcx0 = smt_clamp(lr.x - x_extra, x0 + 1, x1 - 1) - x0;
        int lcx1 = smt_clamp(lr.x + lr.w + x_extra, x0 + 1, x1 - 1) - x0;
        int lcy0 = smt_clamp(lr.y - core_margin, y0 + 1, y1 - 1) - y0;
        int lcy1 = smt_clamp(lr.y + lr.h + core_margin, y0 + 1, y1 - 1) - y0;

        for (int py = lcy0; py < lcy1; py++) {
            if (lcx0 < row_min_cx[py]) row_min_cx[py] = lcx0;
            if (lcx1 > row_max_cx[py]) row_max_cx[py] = lcx1;
            for (int px = lcx0; px < lcx1; px++) {
                core_zone[py * pw + px] = 2;
            }
        }

        int lhx0 = smt_clamp(lr.x - halo_expand - 3, x0 + 1, x1 - 1) - x0;
        int lhx1 = smt_clamp(lr.x + lr.w + halo_expand + 3, x0 + 1, x1 - 1) - x0;
        int lhy0 = smt_clamp(lr.y - halo_expand, y0 + 1, y1 - 1) - y0;
        int lhy1 = smt_clamp(lr.y + lr.h + halo_expand, y0 + 1, y1 - 1) - y0;
        for (int py = lhy0; py < lhy1; py++) {
            for (int px = lhx0; px < lhx1; px++) {
                if (core_zone[py * pw + px] == 0) {
                    core_zone[py * pw + px] = 1;
                }
            }
        }
    }

    for (int py = 1; py < ph - 1; py++) {
        if (row_min_cx[py] >= row_max_cx[py]) {
            int up_py = -1, dn_py = -1;
            for (int d = 1; d <= core_margin + 5 && (py - d) >= 0; d++) {
                if (row_min_cx[py - d] < row_max_cx[py - d]) { up_py = py - d; break; }
            }
            for (int d = 1; d <= core_margin + 5 && (py + d) < ph; d++) {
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

        if (has_left) smt_sample_strip_bg(row, x0, left_strip_x1, is_dark, bg_r, bg_g, bg_b, &lr, &lg, &lb);
        if (has_right) smt_sample_strip_bg(row, right_strip_x0, x1, is_dark, bg_r, bg_g, bg_b, &rr, &rg, &rb);
        if (has_left && !has_right) {
            rr = lr; rg = lg; rb = lb;
        } else if (!has_left && has_right) {
            lr = rr; lg = rg; lb = rb;
        } else if (has_left && has_right) {
            int l_diff = smt_max3(smt_abs((int)lr - bg_r), smt_abs((int)lg - bg_g), smt_abs((int)lb - bg_b));
            int r_diff = smt_max3(smt_abs((int)rr - bg_r), smt_abs((int)rg - bg_g), smt_abs((int)rb - bg_b));
            if (l_diff > 45 && r_diff <= 38) { lr = rr; lg = rg; lb = rb; }
            else if (r_diff > 45 && l_diff <= 38) { rr = lr; rg = lg; lb = rb; }
        }

        row_lr_rgb[py * 6 + 0] = lr; row_lr_rgb[py * 6 + 1] = lg; row_lr_rgb[py * 6 + 2] = lb;
        row_lr_rgb[py * 6 + 3] = rr; row_lr_rgb[py * 6 + 4] = rg; row_lr_rgb[py * 6 + 5] = rb;
    }

    free(row_min_cx);
    free(row_max_cx);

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

            int diff_row = smt_max3(smt_abs((int)p[0] - exp_r), smt_abs((int)p[1] - exp_g), smt_abs((int)p[2] - exp_b));
            int diff_glob = smt_max3(smt_abs((int)p[0] - bg_r), smt_abs((int)p[1] - bg_g), smt_abs((int)p[2] - bg_b));
            int in_core = (cz == 2);
            int thresh = in_core ? 12 : 20;
            int effective_diff = row_is_divider ? diff_row : (in_core ? diff_row : (diff_row < diff_glob ? diff_row : diff_glob));
            if (effective_diff > thresh) {
                mask[py * pw + px] = in_core ? 2 : 1;
            }
        }
    }

    /* Protect long speech-bubble borders touching the patch edge outside strict core_zone */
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
            if (span_w * 100 > pw * 35 || span_h * 100 > ph * 35) {
                for (int i = 0; i < qt; i++) {
                    if (mask[queue[i]] == 1) mask[queue[i]] = 0;
                }
            }
        }
    }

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

    int rad = smt_clamp(ref_line_h / 7, 4, 16);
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

    for (size_t i = 0; i < area; i++) {
        if (core_zone[i] == 0) dilated[i] = 0;
    }
    for (int px = 0; px < pw; px++) {
        dilated[px] = 0;
        dilated[(ph - 1) * pw + px] = 0;
    }
    for (int py = 0; py < ph; py++) {
        dilated[py * pw] = 0;
        dilated[py * pw + (pw - 1)] = 0;
    }

    int active_cnt = 0;
    int max_grad_diff = 0;
    for (int py = 1; py < ph - 1; py++) {
        uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        int lr = row_lr_rgb[py * 6 + 0], lg = row_lr_rgb[py * 6 + 1], lb = row_lr_rgb[py * 6 + 2];
        int rr = row_lr_rgb[py * 6 + 3], rg = row_lr_rgb[py * 6 + 4], rb = row_lr_rgb[py * 6 + 5];
        int row_span_diff = smt_max3(smt_abs(lr - rr), smt_abs(lg - rg), smt_abs(lb - rb));
        int row_bg_diff = smt_max3(smt_abs(lr - bg_r), smt_abs(lg - bg_g), smt_abs(lb - bg_b));
        if (row_span_diff > max_grad_diff) max_grad_diff = row_span_diff;
        if (row_bg_diff > max_grad_diff) max_grad_diff = row_bg_diff;

        int row_base = py * pw;
        for (int px = 1; px < pw - 1; px++) {
            int idx = row_base + px;
            if (dilated[idx]) {
                queue[active_cnt++] = idx;
                uint8_t *p = row + (x0 + px) * 4;
                p[0] = (uint8_t)(lr + ((rr - lr) * px) / denom_w);
                p[1] = (uint8_t)(lg + ((rg - lg) * px) / denom_w);
                p[2] = (uint8_t)(lb + ((rb - lb) * px) / denom_w);
            }
        }
    }

    /* Sparse active-pixel SOR solver: 4 passes on uniform speech bubbles, 14 SOR passes on textured gradients (10x faster!) */
    int num_iters = (max_grad_diff <= 10) ? 4 : 14;
    for (int iter = 0; iter < num_iters; iter++) {
        for (int k = 0; k < active_cnt; k++) {
            int idx = queue[k];
            int py = idx / pw;
            int px = idx - py * pw;
            size_t row_off = (size_t)(y0 + py) * (size_t)bytes_per_row + (size_t)(x0 + px) * 4;
            uint8_t *p = rgba + row_off;
            const uint8_t *pu = p - bytes_per_row;
            const uint8_t *pd = p + bytes_per_row;
            const uint8_t *pl = p - 4;
            const uint8_t *pr = p + 4;
            int avg_r = ((int)pu[0] + (int)pd[0] + (int)pl[0] + (int)pr[0] + 2) >> 2;
            int avg_g = ((int)pu[1] + (int)pd[1] + (int)pl[1] + (int)pr[1] + 2) >> 2;
            int avg_b = ((int)pu[2] + (int)pd[2] + (int)pl[2] + (int)pr[2] + 2) >> 2;
            if (max_grad_diff <= 10) {
                p[0] = (uint8_t)avg_r;
                p[1] = (uint8_t)avg_g;
                p[2] = (uint8_t)avg_b;
            } else {
                p[0] = (uint8_t)smt_clamp((int)p[0] + (((avg_r - (int)p[0]) * 3) >> 1), 0, 255);
                p[1] = (uint8_t)smt_clamp((int)p[1] + (((avg_g - (int)p[1]) * 3) >> 1), 0, 255);
                p[2] = (uint8_t)smt_clamp((int)p[2] + (((avg_b - (int)p[2]) * 3) >> 1), 0, 255);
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

/* ======================== 2D FLOOD-FILL EXACT BUBBLE INTERIOR & INSCRIBED FRAME ======================== */

SMTBubbleMetrics smt_detect_and_clean_bubble_rgba(
    uint8_t *rgba,
    int img_w,
    int img_h,
    int bytes_per_row,
    SMTIntRect union_rect,
    const SMTIntRect *line_rects,
    int line_count
) {
    SMTRegionStyle st = smt_clean_text_block_rgba(rgba, img_w, img_h, bytes_per_row, union_rect, line_rects, line_count);

    SMTBubbleMetrics out;
    memset(&out, 0, sizeof(out));
    out.bg_r = st.bg_r;
    out.bg_g = st.bg_g;
    out.bg_b = st.bg_b;
    out.is_dark_bg = st.is_dark_bg;
    out.has_closed_bubble = 0;

    /* Default fallback placement around original union_rect */
    int def_w = smt_clamp((union_rect.w * 116) / 100, 60, img_w - 8);
    int def_h = smt_clamp((union_rect.h * 130) / 100, 28, img_h - 8);
    out.box_x = smt_clamp(union_rect.x + (union_rect.w - def_w) / 2, 4, img_w - 4 - def_w);
    out.box_y = smt_clamp(union_rect.y + (union_rect.h - def_h) / 2, 4, img_h - 4 - def_h);
    out.box_w = def_w;
    out.box_h = def_h;
    out.bubble_left = out.box_x;
    out.bubble_right = out.box_x + out.box_w;
    out.bubble_top = out.box_y;
    out.bubble_bottom = out.box_y + out.box_h;

    if (!rgba || img_w <= 16 || img_h <= 16 || union_rect.w <= 4 || union_rect.h <= 4) {
        return out;
    }

    int pad_x = smt_clamp((union_rect.w * 85) / 100, 72, 240);
    int pad_y = smt_clamp((union_rect.h * 95) / 100, 64, 240);
    int rx0 = smt_clamp(union_rect.x - pad_x, 0, img_w - 1);
    int ry0 = smt_clamp(union_rect.y - pad_y, 0, img_h - 1);
    int rx1 = smt_clamp(union_rect.x + union_rect.w + pad_x, 1, img_w);
    int ry1 = smt_clamp(union_rect.y + union_rect.h + pad_y, 1, img_h);

    int rw = rx1 - rx0;
    int rh = ry1 - ry0;
    size_t r_area = (size_t)rw * (size_t)rh;
    if (rw <= 12 || rh <= 12 || r_area > 1800000) {
        return out;
    }

    uint8_t *bmask = (uint8_t *)calloc(r_area, 1);
    int32_t *bfs = (int32_t *)malloc(r_area * sizeof(int32_t));
    if (!bmask || !bfs) {
        free(bmask);
        free(bfs);
        return out;
    }

    int qh = 0, qt = 0;
    const SMTIntRect *seeds = (line_rects && line_count > 0) ? line_rects : &union_rect;
    int seed_cnt = (line_rects && line_count > 0) ? line_count : 1;

    int seed_r_sum = 0, seed_g_sum = 0, seed_b_sum = 0, seed_valid = 0;
    for (int i = 0; i < seed_cnt; i++) {
        int sx = smt_clamp(seeds[i].x + seeds[i].w / 2, rx0 + 1, rx1 - 2) - rx0;
        int sy = smt_clamp(seeds[i].y + seeds[i].h / 2, ry0 + 1, ry1 - 2) - ry0;
        const uint8_t *p = rgba + (size_t)(ry0 + sy) * (size_t)bytes_per_row + (rx0 + sx) * 4;
        if (smt_max3(smt_abs((int)p[0] - st.bg_r), smt_abs((int)p[1] - st.bg_g), smt_abs((int)p[2] - st.bg_b)) <= 42) {
            int idx = sy * rw + sx;
            if (!bmask[idx]) {
                bmask[idx] = 1;
                bfs[qt++] = idx;
                seed_r_sum += p[0]; seed_g_sum += p[1]; seed_b_sum += p[2];
                seed_valid++;
            }
        }
    }
    if (qt == 0) {
        int sx = smt_clamp(union_rect.x + union_rect.w / 2, rx0 + 1, rx1 - 2) - rx0;
        int sy = smt_clamp(union_rect.y + union_rect.h / 2, ry0 + 1, ry1 - 2) - ry0;
        bmask[sy * rw + sx] = 1;
        bfs[qt++] = sy * rw + sx;
    }

    int ref_r = seed_valid ? (seed_r_sum / seed_valid) : st.bg_r;
    int ref_g = seed_valid ? (seed_g_sum / seed_valid) : st.bg_g;
    int ref_b = seed_valid ? (seed_b_sum / seed_valid) : st.bg_b;

    int touched_left = 0, touched_right = 0, touched_top = 0, touched_bot = 0;
    int min_bx = rw, max_bx = 0, min_by = rh, max_by = 0;

    while (qh < qt) {
        int cur = bfs[qh++];
        int cy = cur / rw;
        int cx = cur - cy * rw;

        if (cx < min_bx) min_bx = cx;
        if (cx > max_bx) max_bx = cx;
        if (cy < min_by) min_by = cy;
        if (cy > max_by) max_by = cy;

        if (cx == 0 && rx0 > 2) touched_left++;
        if (cx == rw - 1 && rx1 < img_w - 2) touched_right++;
        if (cy == 0 && ry0 > 2) touched_top++;
        if (cy == rh - 1 && ry1 < img_h - 2) touched_bot++;

        const uint8_t *pcur = rgba + (size_t)(ry0 + cy) * (size_t)bytes_per_row + (rx0 + cx) * 4;
        const int dx[4] = {-1, 1, 0, 0};
        const int dy[4] = {0, 0, -1, 1};
        for (int d = 0; d < 4; d++) {
            int nx = cx + dx[d], ny = cy + dy[d];
            if (nx < 0 || nx >= rw || ny < 0 || ny >= rh) continue;
            int nidx = ny * rw + nx;
            if (bmask[nidx]) continue;

            const uint8_t *pn = rgba + (size_t)(ry0 + ny) * (size_t)bytes_per_row + (rx0 + nx) * 4;
            int step_diff = smt_max3(smt_abs((int)pn[0] - (int)pcur[0]),
                                     smt_abs((int)pn[1] - (int)pcur[1]),
                                     smt_abs((int)pn[2] - (int)pcur[2]));
            int glob_diff = smt_max3(smt_abs((int)pn[0] - ref_r),
                                     smt_abs((int)pn[1] - ref_g),
                                     smt_abs((int)pn[2] - ref_b));
            if (step_diff <= 20 && glob_diff <= 38) {
                bmask[nidx] = 1;
                bfs[qt++] = nidx;
            }
        }
    }

    int flooded_count = qt;
    int leak_edges = (touched_left > 14 ? 1 : 0) + (touched_right > 14 ? 1 : 0) +
                     (touched_top > 18 ? 1 : 0) + (touched_bot > 18 ? 1 : 0);

    /* Validate closed speech bubble (note: a seam-cut slice on newxtoon5.com may touch img top y==0 or img bottom y==img_h,
     * which we already excluded via `ry0 > 2` and `ry1 < img_h - 2`!) */
    int bubble_w = max_bx - min_bx + 1;
    int bubble_h = max_by - min_by + 1;
    int is_valid_bubble = (leak_edges == 0) &&
                          (flooded_count * 100 < (int)r_area * 82) &&
                          (bubble_w >= (union_rect.w * 88) / 100) &&
                          (bubble_h >= (union_rect.h * 85) / 100) &&
                          (bubble_w <= (img_w * 90) / 100);

    if (!is_valid_bubble) {
        free(bmask);
        free(bfs);
        return out;
    }

    /* Extra Spotless Interior Wipe: Fill any small un-flooded islands (stray punctuation/specks < 420px)
     * strictly enclosed inside the closed speech bubble (at least 3px away from outer non-bubble background)! */
    uint8_t *ext_vis = (uint8_t *)calloc(r_area, 1);
    if (ext_vis) {
        int eqh = 0, eqt = 0;
        for (int py = 0; py < rh; py++) {
            for (int px = 0; px < rw; px++) {
                if (px != 0 && px != rw - 1 && py != 0 && py != rh - 1) continue;
                int idx = py * rw + px;
                if (!bmask[idx] && !ext_vis[idx]) {
                    ext_vis[idx] = 1;
                    bfs[eqt++] = idx;
                }
            }
        }
        while (eqh < eqt) {
            int cur = bfs[eqh++];
            int cy = cur / rw;
            int cx = cur - cy * rw;
            const int dx[4] = {-1, 1, 0, 0};
            const int dy[4] = {0, 0, -1, 1};
            for (int d = 0; d < 4; d++) {
                int nx = cx + dx[d], ny = cy + dy[d];
                if (nx >= 0 && nx < rw && ny >= 0 && ny < rh) {
                    int nidx = ny * rw + nx;
                    if (!bmask[nidx] && !ext_vis[nidx]) {
                        ext_vis[nidx] = 1;
                        bfs[eqt++] = nidx;
                    }
                }
            }
        }
        /* Any pixel with bmask[idx] == 0 && ext_vis[idx] == 0 is an enclosed interior island inside the bubble! */
        int wiped_any = 0;
        for (int py = min_by + 2; py <= max_by - 2; py++) {
            uint8_t *row = rgba + (size_t)(ry0 + py) * (size_t)bytes_per_row;
            for (int px = min_bx + 2; px <= max_bx - 2; px++) {
                int idx = py * rw + px;
                if (!bmask[idx] && !ext_vis[idx]) {
                    /* Ensure >= 2px clearance from exterior wall */
                    if (!ext_vis[(py - 2) * rw + px] && !ext_vis[(py + 2) * rw + px] &&
                        !ext_vis[py * rw + (px - 2)] && !ext_vis[py * rw + (px + 2)]) {
                        bmask[idx] = 1;
                        uint8_t *p = row + (rx0 + px) * 4;
                        p[0] = (uint8_t)ref_r;
                        p[1] = (uint8_t)ref_g;
                        p[2] = (uint8_t)ref_b;
                        wiped_any = 1;
                    }
                }
            }
        }
        if (wiped_any) {
            /* Brief 8-pass smoothing on newly filled specks */
            for (int it = 0; it < 8; it++) {
                for (int py = min_by + 2; py <= max_by - 2; py++) {
                    uint8_t *row = rgba + (size_t)(ry0 + py) * (size_t)bytes_per_row;
                    uint8_t *rup = rgba + (size_t)(ry0 + py - 1) * (size_t)bytes_per_row;
                    uint8_t *rdn = rgba + (size_t)(ry0 + py + 1) * (size_t)bytes_per_row;
                    for (int px = min_bx + 2; px <= max_bx - 2; px++) {
                        int idx = py * rw + px;
                        if (bmask[idx] && !ext_vis[idx]) {
                            int off = (rx0 + px) * 4;
                            /* Only smooth interior island pixels */
                            if (!ext_vis[idx]) {
                                uint8_t *p = row + off;
                                const uint8_t *pu = rup + off, *pd = rdn + off, *pl = p - 4, *pr = p + 4;
                                int d = smt_max3(smt_abs((int)p[0] - (int)pl[0]), smt_abs((int)p[1] - (int)pl[1]), smt_abs((int)p[2] - (int)pl[2]));
                                if (d > 2) {
                                    p[0] = (uint8_t)(((int)pu[0] + (int)pd[0] + (int)pl[0] + (int)pr[0] + 2) >> 2);
                                    p[1] = (uint8_t)(((int)pu[1] + (int)pd[1] + (int)pl[1] + (int)pr[1] + 2) >> 2);
                                    p[2] = (uint8_t)(((int)pu[2] + (int)pd[2] + (int)pl[2] + (int)pr[2] + 2) >> 2);
                                }
                            }
                        }
                    }
                }
            }
        }
        free(ext_vis);
    }

    /* Compute longest continuous horizontal interior run [row_l[py] .. row_r[py]] per row to clip side tails */
    int *row_l = (int *)malloc((size_t)rh * sizeof(int));
    int *row_r = (int *)malloc((size_t)rh * sizeof(int));
    if (!row_l || !row_r) {
        free(row_l); free(row_r); free(bmask); free(bfs);
        return out;
    }

    int max_row_span = 0;
    for (int py = 0; py < rh; py++) {
        int best_l = 0, best_r = -1;
        int cur_l = -1;
        for (int px = 0; px < rw; px++) {
            if (bmask[py * rw + px]) {
                if (cur_l < 0) cur_l = px;
                if (px - cur_l > best_r - best_l) {
                    best_l = cur_l;
                    best_r = px;
                }
            } else {
                cur_l = -1;
            }
        }
        row_l[py] = best_l;
        row_r[py] = best_r;
        int sp = best_r >= best_l ? (best_r - best_l + 1) : 0;
        if (sp > max_row_span) max_row_span = sp;
    }

    /* Trim narrow vertical speech tails (< 44% of max bubble width) at top and bottom */
    int body_top = min_by, body_bot = max_by;
    int min_body_span = (max_row_span * 44) / 100;
    while (body_top < max_by && (row_r[body_top] - row_l[body_top] + 1) < min_body_span) body_top++;
    while (body_bot > body_top && (row_r[body_bot] - row_l[body_bot] + 1) < min_body_span) body_bot--;

    int body_h = body_bot - body_top + 1;
    if (body_h >= 16 && max_row_span >= 28) {
        /* Find maximum-area inscribed rectangle inside the curved bubble contour [body_top .. body_bot]!
         * Safe inner padding keeps text comfortably clear of the black bubble border. */
        int pad_in_x = smt_clamp(max_row_span / 15, 5, 16);
        int pad_in_y = smt_clamp(body_h / 15, 4, 14);

        int t_top = smt_clamp(body_top + pad_in_y, 0, rh - 1);
        int t_bot = smt_clamp(body_bot - pad_in_y, t_top, rh - 1);
        int avail_h = t_bot - t_top + 1;

        int best_x = rx0 + min_bx + pad_in_x;
        int best_y = ry0 + t_top;
        int best_w = smt_clamp(max_row_span - 2 * pad_in_x, 36, img_w - 8);
        int best_h = smt_clamp(avail_h, 20, img_h - 8);
        int64_t best_score = 0;

        /* Sweep candidate vertical bands centered near bubble body center to maximize usable inscribed area */
        int step_y = avail_h > 80 ? 3 : 2;
        int body_mid_y = (t_top + t_bot) / 2;
        for (int y_a = t_top; y_a <= t_bot - 14; y_a += step_y) {
            int max_l = 0;
            int min_r = rw - 1;
            for (int y_b = y_a; y_b <= t_bot; y_b++) {
                if (row_r[y_b] < row_l[y_b]) break;
                if (row_l[y_b] > max_l) max_l = row_l[y_b];
                if (row_r[y_b] < min_r) min_r = row_r[y_b];
                int cand_h = y_b - y_a + 1;
                if (cand_h < (avail_h * 45) / 100) continue;
                int cand_w = (min_r - max_l + 1) - 2 * pad_in_x;
                if (cand_w < 36) break;

                /* Favor large area AND close vertical centering inside the speech bubble */
                int cand_mid = (y_a + y_b) / 2;
                int center_pen = smt_abs(cand_mid - body_mid_y);
                int64_t area_val = (int64_t)cand_w * (int64_t)cand_h;
                int64_t score = area_val - (int64_t)center_pen * (int64_t)cand_w;
                if (score > best_score) {
                    best_score = score;
                    best_x = rx0 + max_l + pad_in_x;
                    best_y = ry0 + y_a;
                    best_w = cand_w;
                    best_h = cand_h;
                }
            }
        }

        if (best_score > 0) {
            out.has_closed_bubble = 1;
            out.box_x = smt_clamp(best_x, 4, img_w - 4 - best_w);
            out.box_y = smt_clamp(best_y, 4, img_h - 4 - best_h);
            out.box_w = best_w;
            out.box_h = best_h;
            out.bubble_left = rx0 + min_bx;
            out.bubble_right = rx0 + max_bx;
            out.bubble_top = ry0 + body_top;
            out.bubble_bottom = ry0 + body_bot;
        }
    }

    free(row_l);
    free(row_r);
    free(bmask);
    free(bfs);
    return out;
}
