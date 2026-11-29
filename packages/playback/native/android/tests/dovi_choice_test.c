#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "../dovi_choice.h"

int main(void)
{
    VPDoviChoice c = vp_dovi_choice(5, 1, 1);
    assert(strcmp(c.mime, "video/dolby-vision") == 0 && c.profile == 0x20 && c.level == 1);
    assert(!c.incompatible_base);
    c = vp_dovi_choice(8, 6, 1);
    assert(strcmp(c.mime, "video/dolby-vision") == 0 && c.profile == 0x100 && c.level == 0x20);
    c = vp_dovi_choice(5, 1, 0);
    assert(strcmp(c.mime, "video/hevc") == 0 && c.profile == 0 && c.level == 0 && c.incompatible_base);
    c = vp_dovi_choice(8, 6, 0);
    assert(strcmp(c.mime, "video/hevc") == 0 && !c.incompatible_base);
    c = vp_dovi_choice(0, 0, 1);
    assert(strcmp(c.mime, "video/hevc") == 0 && !c.incompatible_base);
    c = vp_dovi_choice(5, 0, 1);
    assert(strcmp(c.mime, "video/hevc") == 0 && c.incompatible_base);
    c = vp_dovi_choice(5, 13, 1);
    assert(strcmp(c.mime, "video/hevc") == 0 && c.incompatible_base);
    c = vp_dovi_choice(9, 1, 1);
    assert(strcmp(c.mime, "video/hevc") == 0 && !c.incompatible_base);
    c = vp_dovi_choice(8, 12, 1);
    assert(c.profile == 0x100 && c.level == 0x800);
    assert(vp_dovi_supports(0x20, 0x20, 0x20, 0x20));
    assert(vp_dovi_supports(0x20, 0x20, 0x20, 0x40));
    assert(!vp_dovi_supports(0x20, 0x20, 0x20, 0x10));
    assert(!vp_dovi_supports(0x20, 0x20, 0x100, 0x40));
    puts("PASS 13 native capability-choice cases; skipped=0");
    return 0;
}
