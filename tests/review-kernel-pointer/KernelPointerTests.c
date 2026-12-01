#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>

#include "../../Cyanide/kexploit/krw.h"

static int failures = 0;

static void expect_candidate(uint64_t addr, bool expected, const char *name) {
    bool actual = is_kheap_candidate(addr);
    if (actual == expected) return;
    fprintf(stderr, "FAIL: %s: 0x%016" PRIx64 " returned %s, expected %s\n",
            name, addr, actual ? "true" : "false", expected ? "true" : "false");
    failures++;
}

int main(void) {
    // Existing A-series pre-filter remains unchanged at both boundaries.
    expect_candidate(0xFFFFFFC000000000ULL, true,  "A-series lower boundary");
    expect_candidate(0xFFFFFFEF12345670ULL, true,  "A-series upper band");
    expect_candidate(0xFFFFFFBF00000000ULL, false, "below A-series zone band");
    expect_candidate(0xFFFFFFF007004000ULL, false, "A-series kernel text");

    // Exact pointers rejected in kolbicz/Cyanide#25's pe_v3 live log.
    expect_candidate(0xFFFFFE14CB498400ULL, true, "issue 25 previous PCB");
    expect_candidate(0xFFFFFE14CB498420ULL, true, "issue 25 le_prev");
    expect_candidate(0xFFFFFE14CB49BC00ULL, true, "issue 25 le_next");
    expect_candidate(0xFFFFFE14CEAEB560ULL, true, "issue 25 ICMPv6 filter");

    // Both zone-map slides observed across issue #25's seven panic reports.
    expect_candidate(0xFFFFFE1000540000ULL, true, "zone map 1 base");
    expect_candidate(0xFFFFFE1600540000ULL, true, "zone map 1 end");
    expect_candidate(0xFFFFFE1D03B68000ULL, true, "zone map 2 base");
    expect_candidate(0xFFFFFE2303B68000ULL, true, "zone map 2 end");
    expect_candidate(0xFFFFFE1009578000ULL, true, "zone map 3 base");
    expect_candidate(0xFFFFFE1609578000ULL, true, "zone map 3 end");
    expect_candidate(0xFFFFFE1D1C408000ULL, true, "zone map 4 base");
    expect_candidate(0xFFFFFE231C408000ULL, true, "zone map 4 end");
    expect_candidate(0xFFFFFE1000744000ULL, true, "zone map 5 base");
    expect_candidate(0xFFFFFE1600744000ULL, true, "zone map 5 end");
    expect_candidate(0xFFFFFE10FBDE4000ULL, true, "zone map 6 base");
    expect_candidate(0xFFFFFE16FBDE4000ULL, true, "zone map 6 end");
    expect_candidate(0xFFFFFE1000214000ULL, true, "zone map 7 base");
    expect_candidate(0xFFFFFE1600214000ULL, true, "zone map 7 end");
    expect_candidate(0xFFFFFE20CB498400ULL, true, "PCB in second observed slide");

    // This is deliberately only a candidate pre-filter. Mappedness and object
    // type require kaddr_is_mapped() and the caller's structural validation;
    // a static VA band cannot reject these reliably on a sliding M-series map.
    expect_candidate(0xFFFFFE1000480000ULL, true, "in-band metadata needs ksafe");
    expect_candidate(0xFFFFFE4EF21F0000ULL, true, "slid metadata needs ksafe");
    expect_candidate(0xFFFFFE003F18CA70ULL, true, "M4 text is not a mapping proof");

    expect_candidate(0x0000000000000000ULL, false, "null");
    expect_candidate(0x000000016F98EFC0ULL, false, "userspace pointer");
    expect_candidate(0xFFFFFE14CB498401ULL, false, "unaligned M-series pointer");
    expect_candidate(0xFA99FE14CB498400ULL, false, "PAC-tagged lookalike");
    expect_candidate(0xFFFFFD14CB498400ULL, false, "noncanonical kernel lookalike");

    if (failures) {
        fprintf(stderr, "%d kernel-pointer test(s) failed\n", failures);
        return 1;
    }
    puts("kernel-pointer candidate tests passed");
    return 0;
}
