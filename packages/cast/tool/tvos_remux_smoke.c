// tvOS simulator smoke: remux every video/audio stream of argv[1] (MKV) to argv[2] (MP4) via cast_remux.framework.
#include "../native/remux/remux.h"
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
  if (argc < 3) return 64;
  RemuxJob *probe = remux_create();
  int n = remux_probe(probe, argv[1]);
  RemuxJob *job = remux_create();
  int c = remux_configure(job, argv[1], argv[2], "mp4", 0);
  int kept = 0;
  for (int i = 0; i < n; i++) {
    const char *t = remux_stream_type(probe, i);
    printf("stream %d type=%s codec=%s\n", i, t ? t : "?", remux_stream_codec(probe, i));
    if (t && (!strcmp(t, "video") || !strcmp(t, "audio")) && remux_keep(job, i) == 0) kept++;
  }
  int r = c < 0 ? c : remux_run(job);
  printf("configure=%d probe=%d kept=%d run=%d packets=%lld error=%s\n", c, n, kept, r,
         (long long)remux_packets(job), remux_error(job) ? remux_error(job) : "");
  remux_destroy(probe);
  remux_destroy(job);
  return r == 0 ? 0 : 1;
}
