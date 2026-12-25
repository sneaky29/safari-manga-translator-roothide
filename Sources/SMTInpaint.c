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

/* Picks background-representative RGB from a horizontal strip [sx0..sx1) on row y,
 * rejecting minority dark border pixels when is_dark_bg == 0 (or minority bright pixels when is_dark_bg == 1). */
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

    /* Up to 32 sampled pixels across the margin strip */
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

    /* Insertion sort by luminance */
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

    /* Pick ~70th percentile for light bubbles (ignores dark bubble outline in margin),
     * or ~30th percentile for dark signs (ignores bright border in margin). */
    int idx = is_dark_bg ? (n * 30) / 100 : (n * 70) / 100;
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
    SMTRegionStyle style = {255, 255, 255, 0};
    if (!rgba || img_w <= 0 || img_h <= 0 || rw <= 2 || rh <= 2) {
        return style;
    }

    /* Scale margins proportionally with character height for Retina/high-res webtoon strips */
    int core_margin = smt_clamp(rh / 14, 5, 16);
    int halo_expand = smt_clamp(rh / 8, 8, 22);
    int ring_margin = smt_clamp(rh / 10, 6, 18);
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

    /* 1. Build 16-bin luminance histogram (ring pixels weighted 2x) to detect dominant background polarity */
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

    size_t area = (size_t)pw * (size_t)ph;
    if (area > 6000000) {
        return style;
    }

    uint8_t *mask = (uint8_t *)calloc(area, 1);
    uint8_t *visited = (uint8_t *)calloc(area, 1);
    int32_t *queue = (int32_t *)malloc(area * sizeof(int32_t));
    uint8_t *row_lr_rgb = (uint8_t *)malloc((size_t)ph * 6);
    if (!mask || !visited || !queue || !row_lr_rgb) {
        free(mask);
        free(visited);
        free(queue);
        free(row_lr_rgb);
        return style;
    }

    /* 2. Estimate per-row left & right local background RGB so split-panel bubbles & gradients
     *    (e.g. white top half + pink bottom half separated by a panel line) reconstruct cleanly! */
    int left_strip_x1 = smt_clamp(rx - core_margin, x0 + 2, x1);
    int right_strip_x0 = smt_clamp(rx + rw + core_margin, x0, x1 - 2);

    for (int py = 0; py < ph; py++) {
        const uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        uint8_t lr = (uint8_t)bg_r, lg = (uint8_t)bg_g, lb = (uint8_t)bg_b;
        uint8_t rr = (uint8_t)bg_r, rg = (uint8_t)bg_g, rb = (uint8_t)bg_b;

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
            /* If ONLY one side hit an adjacent dark bubble border (and not a full-width divider on both sides), use the clean side */
            if (l_diff > 45 && r_diff <= 38) {
                lr = rr; lg = rg; lb = rb;
            } else if (r_diff > 45 && l_diff <= 38) {
                rr = lr; rg = lg; rb = lb;
            }
        }

        row_lr_rgb[py * 6 + 0] = lr;
        row_lr_rgb[py * 6 + 1] = lg;
        row_lr_rgb[py * 6 + 2] = lb;
        row_lr_rgb[py * 6 + 3] = rr;
        row_lr_rgb[py * 6 + 4] = rg;
        row_lr_rgb[py * 6 + 5] = rb;
    }

    /* Core character zone [cx0..cx1, cy0..cy1] — NEVER cancelled by border flood-fill! */
    int cx0 = smt_clamp(rx - core_margin, x0 + 1, x1 - 1) - x0;
    int cy0 = smt_clamp(ry - core_margin, y0 + 1, y1 - 1) - y0;
    int cx1 = smt_clamp(rx + rw + core_margin, x0 + 1, x1 - 1) - x0;
    int cy1 = smt_clamp(ry + rh + core_margin, y0 + 1, y1 - 1) - y0;

    /* Extended glyph halo zone [hx0..hx1, hy0..hy1] for brush stroke tips & outer glows */
    int hx0 = smt_clamp(rx - halo_expand, x0 + 1, x1 - 1) - x0;
    int hy0 = smt_clamp(ry - halo_expand, y0 + 1, y1 - 1) - y0;
    int hx1 = smt_clamp(rx + rw + halo_expand, x0 + 1, x1 - 1) - x0;
    int hy1 = smt_clamp(ry + rh + halo_expand, y0 + 1, y1 - 1) - y0;

    /* 3. Detect foreground candidate pixels against BOTH row-interpolated background and global background */
    int denom_w = (pw > 1) ? (pw - 1) : 1;
    for (int py = 0; py < ph; py++) {
        const uint8_t *row = rgba + (size_t)(y0 + py) * (size_t)bytes_per_row;
        int lr = row_lr_rgb[py * 6 + 0], lg = row_lr_rgb[py * 6 + 1], lb = row_lr_rgb[py * 6 + 2];
        int rr = row_lr_rgb[py * 6 + 3], rg = row_lr_rgb[py * 6 + 4], rb = row_lr_rgb[py * 6 + 5];

        for (int px = 0; px < pw; px++) {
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
            /* Inside core box use tight 15 threshold so even pastel/faint strokes & glows are caught */
            int in_core = (px >= cx0 && px < cx1 && py >= cy0 && py < cy1);
            int thresh = in_core ? 15 : 20;
            /* Note: if row itself is a horizontal panel line (diff_glob > 55 on both left & right margins),
             * diff_row against that panel line is ~0 for the line, while character strokes above/below have diff_row > 15! */
            int row_is_divider = (smt_max3(smt_abs(lr - bg_r), smt_abs(lg - bg_g), smt_abs(lb - bg_b)) > 48 &&
                                  smt_max3(smt_abs(rr - bg_r), smt_abs(rg - bg_g), smt_abs(rb - bg_b)) > 48);
            int effective_diff = row_is_divider ? diff_row : (diff_row < diff_glob ? diff_row : diff_glob);
            if (in_core && !row_is_divider) {
                /* Inside core box, also catch strokes that contrast with row background even if close to global avg */
                effective_diff = diff_row;
            }
            if (effective_diff > thresh) {
                mask[py * pw + px] = in_core ? 2 : 1;
            }
        }
    }

    /* 4. Protect long speech-bubble outlines or panel borders ONLY in the outer halo ring (outside Core Box!).
     *    CRITICAL: Pixels with mask == 2 (inside Core Character Box) are NEVER cleared, so characters
     *    sitting right on top of a panel divider line (like '보여줘') are 100% erased! */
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
                        /* Only traverse outer halo pixels (mask == 1) so flood-fill never enters Core Character Box! */
                        if (mask[nidx] == 1 && !visited[nidx]) {
                            visited[nidx] = 1;
                            queue[qt++] = nidx;
                        }
                    }
                }
            }

            int span_w = max_x - min_x + 1;
            int span_h = max_y - min_y + 1;
            if (span_w * 100 > pw * 45 || span_h * 100 > ph * 45) {
                for (int i = 0; i < qt; i++) {
                    if (mask[queue[i]] == 1) {
                        mask[queue[i]] = 0;
                    }
                }
            }
        }
    }

    /* 5. Keep halo pixels (mask == 1) inside [hx0..hx1, hy0..hy1] ONLY if they connect to a Core Glyph (mask == 2).
     *    This catches brush tips sticking outside Vision's tight box while ignoring unrelated nearby drawings! */
    memset(visited, 0, area);
    int qh = 0, qt = 0;
    for (int py = cy0; py < cy1; py++) {
        for (int px = cx0; px < cx1; px++) {
            int idx = py * pw + px;
            if (mask[idx] == 2) {
                visited[idx] = 1;
                queue[qt++] = idx;
            }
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
                if (nx >= hx0 && nx < hx1 && ny >= hy0 && ny < hy1) {
                    int nidx = ny * pw + nx;
                    if (mask[nidx] && !visited[nidx]) {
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

    /* 6. Generous separable O(W*H) morphological dilation to erase anti-aliased halos & wide SFX glows */
    int rad = smt_clamp(rh / 9, 5, 18);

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

    /* Re-protect confirmed outer bubble border pixels in the outer ring so dilation doesn't bite bubble outlines */
    for (int py = 0; py < ph; py++) {
        for (int px = 0; px < pw; px++) {
            if (px < hx0 || px >= hx1 || py < hy0 || py >= hy1) {
                dilated[py * pw + px] = 0;
            }
        }
    }

    /* Keep 1px patch boundary unmasked as Dirichlet boundary */
    for (int px = 0; px < pw; px++) {
        dilated[px] = 0;
        dilated[(ph - 1) * pw + px] = 0;
    }
    for (int py = 0; py < ph; py++) {
        dilated[py * pw] = 0;
        dilated[py * pw + (pw - 1)] = 0;
    }

    /* 7. Seed masked pixels with per-row linear background interpolation, then run 36-pass harmonic diffusion */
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

    free(mask);
    free(visited);
    free(queue);
    free(row_lr_rgb);
    return style;
}
