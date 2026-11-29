// tvOS simulator smoke: download argv[1] (HTTP URL) into argv[2] through the real shim, print sha256.
#include "../ios/Classes/aria2_shim.h"
#include <CommonCrypto/CommonDigest.h>
#include <cstdio>
#include <cstring>
#include <unistd.h>

int main(int argc, char** argv) {
  if (argc < 4) return 64;
  auto s = transport_aria2_create(1);
  if (!s) return 2;
  const char* dir = argv[2];
  const char* out = argv[3];
  transport_aria2_gid gid = 0;
  int r = transport_aria2_add_uri(s, argv[1], (int)strlen(argv[1]), dir, (int)strlen(dir),
                                  out, (int)strlen(out), "", 0, "", 0, &gid);
  if (r != 0) { std::printf("add_uri=%d\n", r); return 3; }
  transport_aria2_download_status st{};
  for (int i = 0; i < 300; i++) {
    usleep(100000);
    uint8_t bits[4096];
    if (transport_aria2_status(s, gid, &st, bits, sizeof bits) != 0) continue;
    if (st.total_length > 0 && st.completed_length == st.total_length) break;
  }
  std::printf("total=%lld completed=%lld\n", (long long)st.total_length, (long long)st.completed_length);
  transport_aria2_destroy(s);
  char path[1024];
  std::snprintf(path, sizeof path, "%s/%s", dir, out);
  FILE* f = std::fopen(path, "rb");
  if (!f) return 4;
  CC_SHA256_CTX c; CC_SHA256_Init(&c);
  unsigned char buf[65536]; size_t n;
  while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) CC_SHA256_Update(&c, buf, (CC_LONG)n);
  unsigned char d[32]; CC_SHA256_Final(d, &c);
  std::printf("sha256=");
  for (int i = 0; i < 32; i++) std::printf("%02x", d[i]);
  std::printf("\n");
  return 0;
}
