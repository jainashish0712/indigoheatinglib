// Runs on any PC: cc test_lut.c -o test_lut && ./test_lut LUT.cube
#include "lut_core.h"
#include <stdio.h>

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static bool parse(const char *text, Lut3D *lut) { return lut_parse(text, strlen(text), lut); }

int main(int argc, char **argv) {
    Lut3D lut;

    // Identity LUT must not change any pixel. CRLF, comment, blank line and TITLE are all legal.
    const char *identity =
        "TITLE \"id\"\r\n# comment\r\n\r\nLUT_3D_SIZE 2\r\nDOMAIN_MIN 0.0 0.0 0.0\r\nDOMAIN_MAX 1.0 1.0 1.0\r\n"
        "0 0 0\r\n1 0 0\r\n0 1 0\r\n1 1 0\r\n0 0 1\r\n1 0 1\r\n0 1 1\r\n1 1 1";
    CHECK(parse(identity, &lut), "identity did not parse");
    for (int v = 0; v < 256; v++) {
        uint8_t px[4] = {(uint8_t)v, (uint8_t)(255 - v), (uint8_t)(v * 7), 99};
        uint8_t want[4] = {px[0], px[1], px[2], 99};
        lut_apply_rgba8(&lut, px, 1);
        CHECK(memcmp(px, want, 4) == 0, "identity changed %d,%d,%d to %d,%d,%d", want[0], want[1], want[2], px[0], px[1], px[2]);
    }
    lut_free(&lut);

    // Red must be the fastest axis: this LUT sends pure red to blue and leaves the rest black.
    CHECK(parse("LUT_3D_SIZE 2\n0 0 0\n0 0 1\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n", &lut), "axis LUT did not parse");
    uint8_t red[4] = {255, 0, 0, 255}, blue[4] = {0, 0, 255, 255};
    lut_apply_rgba8(&lut, red, 1);
    lut_apply_rgba8(&lut, blue, 1);
    CHECK(red[0] == 0 && red[1] == 0 && red[2] == 255, "red axis is wrong: %d,%d,%d", red[0], red[1], red[2]);
    CHECK(blue[0] == 0 && blue[1] == 0 && blue[2] == 0, "blue axis is wrong: %d,%d,%d", blue[0], blue[1], blue[2]);
    lut_free(&lut);

    // Broken or unsupported files must be refused, never half-applied.
    const char *bad[] = {
        "", "0 0 0\n", "LUT_3D_SIZE 1\n0 0 0\n", "LUT_3D_SIZE 500\n", "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n",
        "LUT_3D_SIZE 2\n0 0 0\n",                                                              // too few rows
        "LUT_3D_SIZE 2\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n",      // too many rows
        "LUT_3D_SIZE 2\n0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n",               // short row
        "LUT_3D_SIZE 2\nnan 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n",
        "LUT_3D_SIZE 2\nDOMAIN_MAX 2 2 2\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n0 0 0\n",
    };
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
        bool ok = parse(bad[i], &lut);
        CHECK(!ok, "bad LUT %zu was accepted", i);
        if (ok) lut_free(&lut);
    }

    // The shipped LUT: every grid point must come out exactly as the file says.
    if (argc > 1) {
        FILE *f = fopen(argv[1], "rb");
        CHECK(f != NULL, "cannot open %s", argv[1]);
        if (f) {
            static char text[8 * 1024 * 1024];
            size_t len = fread(text, 1, sizeof(text), f);
            fclose(f);
            bool ok = lut_parse(text, len, &lut);
            CHECK(ok, "%s did not parse", argv[1]);
            if (ok) {
                int n = lut.n, points = 0;
                for (int b = 0; b < n; b++) for (int g = 0; g < n; g++) for (int r = 0; r < n; r++) {
                    float in[3] = {r / (float)(n - 1), g / (float)(n - 1), b / (float)(n - 1)}, out[3];
                    lut_sample(&lut, in, out);
                    const float *want = lut.rgb + 3 * (r + n * (g + n * b));
                    for (int c = 0; c < 3; c++) CHECK(fabsf(out[c] - want[c]) < 1e-4f, "grid %d,%d,%d channel %d", r, g, b, c);
                    points++;
                }
                uint8_t ramp[5][4] = {{0,0,0,0}, {64,64,64,0}, {128,128,128,0}, {192,192,192,0}, {255,255,255,0}};
                lut_apply_rgba8(&lut, ramp[0], 5);
                printf("%s: size %d, %d grid points match. Grey 0/64/128/192/255 ->", argv[1], n, points);
                for (int i = 0; i < 5; i++) printf(" (%d,%d,%d)", ramp[i][0], ramp[i][1], ramp[i][2]);
                printf("\n");
                lut_free(&lut);
            }
        }
    }

    printf(failures ? "%d FAILED\n" : "ALL PASSED\n", failures);
    return failures ? 1 : 0;
}
