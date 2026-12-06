#define main runtime_probe_main
#include "probe.c"
#undef main

/* Exercise the actual parser against synthetic proc/stat rows. */
int main(int argc, char **argv)
{
  if (argc != 2) return 2;
  cpu_rows(argv[1], true);
  putchar('\n');
  return 0;
}
