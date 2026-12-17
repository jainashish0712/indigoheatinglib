// 3D LUT: parse a .cube file and apply it. Plain C, so test_lut.c can check it without an iPhone.
#pragma once
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int n;       // grid points per axis
    float *rgb;  // n*n*n RGB triples, red changes fastest (the .cube order)
} Lut3D;

static inline void lut_free(Lut3D *lut) {
    free(lut->rgb);
    lut->rgb = NULL;
    lut->n = 0;
}

// Reads exactly three finite numbers and nothing else from a line.
static inline bool lut_read3(const char *line, float out[3]) {
    for (int i = 0; i < 3; i++) {
        char *end;
        out[i] = strtof(line, &end);
        if (end == line || !isfinite(out[i])) return false;
        line = end;
    }
    return line[strspn(line, " \t\r")] == '\0';
}

// False for anything this code would not apply correctly: wrong row count, 1D LUTs, a domain other than 0-1.
static inline bool lut_parse(const char *data, size_t len, Lut3D *out) {
    Lut3D lut = {0, NULL};
    char *text = (char *)malloc(len + 1);
    if (!text) return false;
    memcpy(text, data, len);
    text[len] = '\0';

    size_t rows = 0, total = 0;
    bool ok = true;
    for (char *line = text; ok && line; ) {
        char *next = strchr(line, '\n');
        if (next) *next++ = '\0';
        line += strspn(line, " \t\r");
        float v[3];
        if (*line == '\0' || *line == '#' || strncmp(line, "TITLE", 5) == 0) {
            // nothing to read
        } else if (strncmp(line, "LUT_3D_SIZE", 11) == 0) {
            lut.n = atoi(line + 11);
            ok = !lut.rgb && lut.n >= 2 && lut.n <= 129;
            if (ok) {
                total = (size_t)lut.n * lut.n * lut.n;
                lut.rgb = (float *)malloc(total * 3 * sizeof(float));
                ok = lut.rgb != NULL;
            }
        } else if (strncmp(line, "DOMAIN_MIN", 10) == 0) {
            ok = lut_read3(line + 10, v) && v[0] == 0 && v[1] == 0 && v[2] == 0;
        } else if (strncmp(line, "DOMAIN_MAX", 10) == 0) {
            ok = lut_read3(line + 10, v) && v[0] == 1 && v[1] == 1 && v[2] == 1;
        } else {
            ok = rows < total && lut_read3(line, v);
            for (int c = 0; ok && c < 3; c++) lut.rgb[rows * 3 + c] = fminf(fmaxf(v[c], 0), 1);
            rows++;
        }
        line = next;
    }
    free(text);
    if (!ok || !lut.rgb || rows != total) {
        lut_free(&lut);
        return false;
    }
    *out = lut;
    return true;
}

// Trilinear, the same interpolation the GPU uses for the live preview. Input and output are 0-1.
static inline void lut_sample(const Lut3D *lut, const float in[3], float out[3]) {
    int n = lut->n, i0[3];
    float f[3];
    for (int c = 0; c < 3; c++) {
        float p = in[c] * (float)(n - 1);
        i0[c] = (int)p;
        if (i0[c] > n - 2) i0[c] = n - 2;
        f[c] = p - (float)i0[c];
    }
    const float *base = lut->rgb + 3 * (i0[0] + n * (i0[1] + (size_t)n * i0[2]));
    size_t g = 3 * (size_t)n, b = g * n;
    for (int c = 0; c < 3; c++) {
        const float *p = base + c;
        float c00 = p[0] + (p[3] - p[0]) * f[0];
        float c10 = p[g] + (p[g + 3] - p[g]) * f[0];
        float c01 = p[b] + (p[b + 3] - p[b]) * f[0];
        float c11 = p[b + g] + (p[b + g + 3] - p[b + g]) * f[0];
        float c0 = c00 + (c10 - c00) * f[1];
        float c1 = c01 + (c11 - c01) * f[1];
        out[c] = c0 + (c1 - c0) * f[2];
    }
}

// RGBX, 8 bits per channel. The fourth byte is left alone.
static inline void lut_apply_rgba8(const Lut3D *lut, uint8_t *px, size_t count) {
    for (size_t i = 0; i < count; i++, px += 4) {
        float in[3] = {px[0] / 255.0f, px[1] / 255.0f, px[2] / 255.0f}, out[3];
        lut_sample(lut, in, out);
        for (int c = 0; c < 3; c++) px[c] = (uint8_t)(out[c] * 255.0f + 0.5f);
    }
}
