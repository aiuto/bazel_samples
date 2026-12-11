#include <stdio.h>
#include <zlib.h>

int main(void) {
#ifdef OUR_ZLIB_BUILD
  const char *build = "our BUILD file";
#else
  const char *build = "the BCR BUILD file";
#endif
  printf("//:app             zlib %s, built with %s\n", zlibVersion(), build);
  return 0;
}
