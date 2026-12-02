// SPDX-License-Identifier: MIT
/*
 * Copyright (c) 2020-2026 Takayuki Nagata
 *
 * Model-Implementation Differential Test for `has` (Hack Assembler)
 * Compares C99 implementation outputs against Lean 4 golden vectors in `build_formal/`.
 */

#include "../../has/assembler.h"
#include "../../has/code.h"
#include "../../has/output_formatter.h"
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LINE_BUF_SZ 4096
#define MAX_WORDS 65536

static void strip_newline(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r')) {
        s[--n] = '\0';
    }
}

static unsigned int parse_hex(const char *s) {
    return (unsigned int)strtoul(s, NULL, 16);
}

static int run_code_vectors(const char *vec_path) {
    FILE *fp = fopen(vec_path, "r");
    if (!fp) {
        fprintf(stderr, "ERROR: failed to open %s\n", vec_path);
        return 1;
    }

    char line[LINE_BUF_SZ];
    int checked = 0;
    int dest_cnt = 0;
    int comp_cnt = 0;
    int jump_cnt = 0;
    int compose_cnt = 0;
    int exp_dest = -1;
    int exp_comp = -1;
    int exp_jump = -1;
    int exp_compose = -1;
    int line_no = 0;

    while (fgets(line, sizeof(line), fp)) {
        line_no++;
        strip_newline(line);
        if (line[0] == '\0') {
            continue;
        }

        char *p1 = strchr(line, '\t');
        if (!p1) {
            fprintf(stderr, "ERROR: malformed line %d in %s\n", line_no, vec_path);
            fclose(fp);
            return 1;
        }
        *p1 = '\0';
        const char *kind = line;
        char *rest = p1 + 1;

        if (strcmp(kind, "DEST") == 0 || strcmp(kind, "COMP") == 0 || strcmp(kind, "JUMP") == 0) {
            char *p2 = strchr(rest, '\t');
            if (!p2) {
                fprintf(stderr, "ERROR: malformed %s line %d\n", kind, line_no);
                fclose(fp);
                return 1;
            }
            *p2 = '\0';
            const char *mn = rest;
            uint8_t exp = (uint8_t)parse_hex(p2 + 1);
            uint8_t got = CODE_ERROR;

            if (strcmp(kind, "DEST") == 0) {
                got = code_dest(mn);
                dest_cnt++;
            } else if (strcmp(kind, "COMP") == 0) {
                got = code_comp(mn);
                comp_cnt++;
            } else {
                got = code_jump(mn);
                jump_cnt++;
            }

            if (got != exp) {
                fprintf(stderr, "MISMATCH [%s '%s'] line %d: got 0x%02x, expected 0x%02x\n", kind,
                        mn, line_no, got, exp);
                fclose(fp);
                return 1;
            }
            checked++;
        } else if (strcmp(kind, "COMPOSE") == 0) {
            char *p2 = strchr(rest, '\t');
            char *p3 = p2 ? strchr(p2 + 1, '\t') : NULL;
            char *p4 = p3 ? strchr(p3 + 1, '\t') : NULL;
            if (!p2 || !p3 || !p4) {
                fprintf(stderr, "ERROR: malformed COMPOSE line %d\n", line_no);
                fclose(fp);
                return 1;
            }
            *p2 = '\0';
            *p3 = '\0';
            *p4 = '\0';

            uint8_t d = (uint8_t)parse_hex(rest);
            uint8_t c = (uint8_t)parse_hex(p2 + 1);
            uint8_t j = (uint8_t)parse_hex(p3 + 1);
            uint16_t exp = (uint16_t)parse_hex(p4 + 1);
            uint16_t got = CODE_COMPOSE(d, c, j);

            if (got != exp) {
                fprintf(stderr,
                        "MISMATCH [COMPOSE d=%02x c=%02x j=%02x]: got 0x%04x, expected 0x%04x\n", d,
                        c, j, got, exp);
                fclose(fp);
                return 1;
            }
            compose_cnt++;
            checked++;
        } else if (strcmp(kind, "COUNT") == 0) {
            char *p2 = strchr(rest, '\t');
            if (!p2) {
                fprintf(stderr, "ERROR: malformed COUNT line %d\n", line_no);
                fclose(fp);
                return 1;
            }
            *p2 = '\0';
            int n = (int)strtol(p2 + 1, NULL, 10);
            if (strcmp(rest, "DEST") == 0) {
                exp_dest = n;
            } else if (strcmp(rest, "COMP") == 0) {
                exp_comp = n;
            } else if (strcmp(rest, "JUMP") == 0) {
                exp_jump = n;
            } else if (strcmp(rest, "COMPOSE") == 0) {
                exp_compose = n;
            } else {
                fprintf(stderr, "ERROR: unknown COUNT target '%s' on line %d\n", rest, line_no);
                fclose(fp);
                return 1;
            }
        } else {
            fprintf(stderr, "ERROR: unknown record kind '%s' on line %d in %s\n", kind, line_no,
                    vec_path);
            fclose(fp);
            return 1;
        }
    }

    fclose(fp);
    if (exp_dest <= 0 || dest_cnt != exp_dest || exp_comp <= 0 || comp_cnt != exp_comp ||
        exp_jump <= 0 || jump_cnt != exp_jump || exp_compose <= 0 || compose_cnt != exp_compose) {
        fprintf(stderr,
                "ERROR: vector count mismatch in %s (DEST %d/%d, COMP %d/%d, JUMP %d/%d, COMPOSE "
                "%d/%d)\n",
                vec_path, dest_cnt, exp_dest, comp_cnt, exp_comp, jump_cnt, exp_jump, compose_cnt,
                exp_compose);
        return 1;
    }
    printf("[has_diff_test] %s: PASSED (%d vectors)\n", vec_path, checked);
    return 0;
}

static bool read_all_bytes(const char *path, unsigned char **out_buf, size_t *out_len) {
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        return false;
    }
    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        return false;
    }
    long sz = ftell(fp);
    if (sz < 0) {
        fclose(fp);
        return false;
    }
    rewind(fp);
    unsigned char *buf = malloc((size_t)sz + 1);
    if (!buf) {
        fclose(fp);
        return false;
    }
    size_t nread = fread(buf, 1, (size_t)sz, fp);
    fclose(fp);
    if (nread != (size_t)sz) {
        free(buf);
        return false;
    }
    buf[sz] = '\0';
    *out_buf = buf;
    *out_len = (size_t)sz;
    return true;
}

static int verify_assembler_case(const char *case_name, bool expect_ok, const char *asm_path,
                                 char exp_hack[][17], unsigned char exp_raw[][2], char exp_coe[][5],
                                 size_t word_count) {
    const char *hack_out = "build_formal/tmp_case.hack";
    const char *raw_out = "build_formal/tmp_case.bin";
    const char *coe_out = "build_formal/tmp_case.coe";

    FILE *out_fp = fopen(hack_out, "wb");
    if (!out_fp) {
        fprintf(stderr, "ERROR: failed to open %s\n", hack_out);
        return 1;
    }
    bool ok = assembler(asm_path, out_fp, get_output_formatter(HACK));
    fclose(out_fp);

    if (ok != expect_ok) {
        fprintf(stderr, "MISMATCH [case %s]: assembler() returned %d, expected %d\n", case_name,
                ok ? 1 : 0, expect_ok ? 1 : 0);
        return 1;
    }

    if (!expect_ok) {
        remove(hack_out);
        return 0;
    }

    // 1. Verify HACK text format
    unsigned char *buf = NULL;
    size_t len = 0;
    if (!read_all_bytes(hack_out, &buf, &len)) {
        fprintf(stderr, "ERROR: failed to read %s\n", hack_out);
        return 1;
    }
    size_t exp_hack_len = word_count * 17;
    if (len != exp_hack_len) {
        fprintf(stderr, "MISMATCH [case %s HACK len]: got %zu, expected %zu\n", case_name, len,
                exp_hack_len);
        free(buf);
        return 1;
    }
    for (size_t i = 0; i < word_count; i++) {
        if (memcmp(buf + i * 17, exp_hack[i], 16) != 0 || buf[i * 17 + 16] != '\n') {
            fprintf(stderr, "MISMATCH [case %s HACK word %zu]\n", case_name, i);
            free(buf);
            return 1;
        }
    }
    free(buf);

    // 2. Verify RAW big-endian binary format
    out_fp = fopen(raw_out, "wb");
    if (!out_fp || !assembler(asm_path, out_fp, get_output_formatter(RAW))) {
        if (out_fp) {
            fclose(out_fp);
        }
        fprintf(stderr, "ERROR: RAW assembler failed on case %s\n", case_name);
        return 1;
    }
    fclose(out_fp);

    if (!read_all_bytes(raw_out, &buf, &len)) {
        fprintf(stderr, "ERROR: failed to read %s\n", raw_out);
        return 1;
    }
    if (len != word_count * 2) {
        fprintf(stderr, "MISMATCH [case %s RAW len]: got %zu, expected %zu\n", case_name, len,
                word_count * 2);
        free(buf);
        return 1;
    }
    for (size_t i = 0; i < word_count; i++) {
        if (buf[i * 2] != exp_raw[i][0] || buf[i * 2 + 1] != exp_raw[i][1]) {
            fprintf(stderr, "MISMATCH [case %s RAW word %zu]: got %02x%02x, expected %02x%02x\n",
                    case_name, i, buf[i * 2], buf[i * 2 + 1], exp_raw[i][0], exp_raw[i][1]);
            free(buf);
            return 1;
        }
    }
    free(buf);

    // 3. Verify COE format
    out_fp = fopen(coe_out, "wb");
    if (!out_fp || !assembler(asm_path, out_fp, get_output_formatter(COE))) {
        if (out_fp) {
            fclose(out_fp);
        }
        fprintf(stderr, "ERROR: COE assembler failed on case %s\n", case_name);
        return 1;
    }
    fclose(out_fp);

    if (!read_all_bytes(coe_out, &buf, &len)) {
        fprintf(stderr, "ERROR: failed to read %s\n", coe_out);
        return 1;
    }
    const char *hdr = "memory_initialization_radix=16;\nmemory_initialization_vector=\n";
    size_t hdr_len = strlen(hdr);
    size_t exp_coe_len = hdr_len + word_count * 6 + 2;
    if (len != exp_coe_len || memcmp(buf, hdr, hdr_len) != 0) {
        fprintf(stderr, "MISMATCH [case %s COE header/len]: got %zu, expected %zu\n", case_name,
                len, exp_coe_len);
        free(buf);
        return 1;
    }
    for (size_t i = 0; i < word_count; i++) {
        size_t off = hdr_len + i * 6;
        if (memcmp(buf + off, exp_coe[i], 4) != 0 || buf[off + 4] != ',' || buf[off + 5] != '\n') {
            fprintf(stderr, "MISMATCH [case %s COE word %zu]\n", case_name, i);
            free(buf);
            return 1;
        }
    }
    if (buf[len - 2] != ';' || buf[len - 1] != '\n') {
        fprintf(stderr, "MISMATCH [case %s COE footer]\n", case_name);
        free(buf);
        return 1;
    }
    free(buf);

    remove(hack_out);
    remove(raw_out);
    remove(coe_out);
    return 0;
}

static int run_assembler_vectors(const char *vec_path) {
    FILE *fp = fopen(vec_path, "r");
    if (!fp) {
        fprintf(stderr, "ERROR: failed to open %s\n", vec_path);
        return 1;
    }

    static char exp_hack[MAX_WORDS][17];
    static unsigned char exp_raw[MAX_WORDS][2];
    static char exp_coe[MAX_WORDS][5];

    const char *tmp_asm = "build_formal/tmp_case.asm";
    char line[LINE_BUF_SZ];
    char case_name[256] = "";
    bool expect_ok = false;
    bool in_case = false;
    FILE *asm_fp = NULL;
    size_t word_count = 0;
    int cases_checked = 0;
    int exp_cases = -1;

    while (fgets(line, sizeof(line), fp)) {
        strip_newline(line);
        if (line[0] == '\0') {
            continue;
        }
        if (!in_case && strncmp(line, "CASE|", 5) == 0) {
            char *p = strchr(line + 5, '|');
            if (!p) {
                fprintf(stderr, "ERROR: malformed CASE line\n");
                fclose(fp);
                return 1;
            }
            *p = '\0';
            snprintf(case_name, sizeof(case_name), "%.255s", line + 5);
            expect_ok = (strcmp(p + 1, "OK") == 0);
            asm_fp = fopen(tmp_asm, "w");
            if (!asm_fp) {
                fprintf(stderr, "ERROR: failed to create %s\n", tmp_asm);
                fclose(fp);
                return 1;
            }
            word_count = 0;
            in_case = true;
        } else if (in_case && strncmp(line, "ASM|", 4) == 0) {
            fprintf(asm_fp, "%s\n", line + 4);
        } else if (in_case && strncmp(line, "WORD|", 5) == 0) {
            char *p1 = strchr(line + 5, '|');
            char *p2 = p1 ? strchr(p1 + 1, '|') : NULL;
            if (!p1 || !p2 || word_count >= MAX_WORDS) {
                fprintf(stderr, "ERROR: malformed WORD line in case %s\n", case_name);
                fclose(asm_fp);
                fclose(fp);
                return 1;
            }
            *p1 = '\0';
            *p2 = '\0';
            memcpy(exp_hack[word_count], line + 5, 16);
            exp_hack[word_count][16] = '\0';
            unsigned int raw_val = parse_hex(p1 + 1);
            exp_raw[word_count][0] = (unsigned char)((raw_val >> 8) & 0xFF);
            exp_raw[word_count][1] = (unsigned char)(raw_val & 0xFF);
            memcpy(exp_coe[word_count], p2 + 1, 4);
            exp_coe[word_count][4] = '\0';
            word_count++;
        } else if (in_case && strcmp(line, "END") == 0) {
            fclose(asm_fp);
            asm_fp = NULL;
            in_case = false;
            if (verify_assembler_case(case_name, expect_ok, tmp_asm, exp_hack, exp_raw, exp_coe,
                                      word_count) != 0) {
                remove(tmp_asm);
                fclose(fp);
                return 1;
            }
            remove(tmp_asm);
            cases_checked++;
        } else if (!in_case && strncmp(line, "COUNT|CASE|", 11) == 0) {
            exp_cases = (int)strtol(line + 11, NULL, 10);
        } else {
            fprintf(stderr, "ERROR: unexpected line in %s: %s\n", vec_path, line);
            if (asm_fp) {
                fclose(asm_fp);
                remove(tmp_asm);
            }
            fclose(fp);
            return 1;
        }
    }

    if (asm_fp) {
        fclose(asm_fp);
        remove(tmp_asm);
    }
    fclose(fp);
    if (in_case || exp_cases <= 0 || cases_checked != exp_cases) {
        fprintf(stderr, "ERROR: assembler case count mismatch in %s (%d/%d, in_case=%d)\n",
                vec_path, cases_checked, exp_cases, in_case ? 1 : 0);
        return 1;
    }
    printf("[has_diff_test] %s: PASSED (%d programs x 3 formats)\n", vec_path, cases_checked);
    return 0;
}

int main(int argc, char **argv) {
    const char *dir = (argc > 1) ? argv[1] : "build_formal";
    char code_path[512];
    char asm_path[512];
    snprintf(code_path, sizeof(code_path), "%s/has_code.vec", dir);
    snprintf(asm_path, sizeof(asm_path), "%s/has_assembler.vec", dir);

    if (run_code_vectors(code_path) != 0) {
        return EXIT_FAILURE;
    }
    if (run_assembler_vectors(asm_path) != 0) {
        return EXIT_FAILURE;
    }
    printf("[has_diff_test] ALL FORMAL DIFFERENTIAL TESTS PASSED.\n");
    return EXIT_SUCCESS;
}
