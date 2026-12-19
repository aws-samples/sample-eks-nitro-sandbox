/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 * SPDX-License-Identifier: MIT-0
 */
/* A small deterministic program for the small-build script: it checksums a generated
   buffer through a few functions, so the compiler has something to optimize. */
#include <stdint.h>
#include <stdio.h>

#define N 4096

static uint32_t rotl(uint32_t x, int r) { return (x << r) | (x >> (32 - r)); }

static uint32_t mix(uint32_t h, uint32_t v) {
    h ^= v;
    h = rotl(h, 13);
    h *= 0x85ebca6bU;
    return h ^ (h >> 16);
}

static void fill(uint32_t *buf, int n) {
    uint32_t s = 12345;
    for (int i = 0; i < n; i++) {
        s = s * 1664525U + 1013904223U;
        buf[i] = s;
    }
}

static uint32_t checksum(const uint32_t *buf, int n) {
    uint32_t h = 0;
    for (int round = 0; round < 2000; round++)
        for (int i = 0; i < n; i++)
            h = mix(h, buf[i] + (uint32_t)round);
    return h;
}

int main(void) {
    uint32_t buf[N];
    fill(buf, N);
    printf("checksum %08x\n", checksum(buf, N));
    return 0;
}
