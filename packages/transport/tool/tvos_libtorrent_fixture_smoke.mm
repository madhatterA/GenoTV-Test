// tvOS simulator smoke: add the fixture magnet through lt_shim, wait for the full download,
// then print the sha256 of the first 10 MiB of <save>/fixture/Movie.mkv.
#include "../src/lt_shim/lt_shim.h"
#include <CommonCrypto/CommonDigest.h>
#include <cstdio>
#include <cstring>
#include <unistd.h>

int main(int argc, char** argv) {
  if (argc < 3) return 64;
  auto s = transport_lt_session_create();
  if (!s) return 2;
  auto t = transport_lt_add_magnet(s, argv[1], (int)strlen(argv[1]), argv[2], (int)strlen(argv[2]), 0);
  if (!t) return 3;
  int32_t peers = 0, state = 0, rate = 0; int64_t done = 0, total = 0;
  for (int i = 0; i < 600; i++) {
    usleep(100000);
    transport_lt_torrent_status(t, &peers, &state, &done, &total, &rate);
    if (total > 0 && done >= total) break;
  }
  std::printf("pieces=%d files=%d downloaded=%lld total=%lld\n", transport_lt_torrent_piece_count(t),
              transport_lt_torrent_file_count(t), (long long)done, (long long)total);
  transport_lt_torrent_close(t);
  transport_lt_session_destroy(s);
  char path[1024];
  std::snprintf(path, sizeof path, "%s/fixture/Movie.mkv", argv[2]);
  FILE* f = std::fopen(path, "rb");
  if (!f) return 4;
  CC_SHA256_CTX c; CC_SHA256_Init(&c);
  static unsigned char buf[10 * 1024 * 1024];
  size_t n = std::fread(buf, 1, sizeof buf, f);
  CC_SHA256_Update(&c, buf, (CC_LONG)n);
  unsigned char d[32]; CC_SHA256_Final(d, &c);
  std::printf("sha256_10m=");
  for (int i = 0; i < 32; i++) std::printf("%02x", d[i]);
  std::printf("\n");
  return 0;
}
