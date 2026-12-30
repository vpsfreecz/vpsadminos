#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

/* Open while the server is reachable, then admit exactly one uncached write
 * through a local FIFO after the test has installed its network blackhole.
 * Report the syscall's errno, never an external timeout's exit status. */
static int failed(const char *operation)
{
  int error = errno;
  printf("result operation=%s errno=%d\n", operation, error);
  return 1;
}

int main(int argc, char **argv)
{
  const size_t size = 65536;
  void *buffer = NULL;
  char go;

  setvbuf(stdout, NULL, _IONBF, 0);
  if (argc == 2 && strcmp(argv[1], "--pwrite-syscall") == 0) {
    printf("%ld\n", (long)SYS_pwrite64);
    return 0;
  }
  if (argc != 4) {
    fprintf(stderr, "usage: retry-write TARGET PAYLOAD LOCAL_FIFO\n");
    return 2;
  }
  int error = posix_memalign(&buffer, 4096, size);
  if (error != 0) {
    errno = error;
    return failed("allocate");
  }
  int input = open(argv[2], O_RDONLY);
  if (input < 0)
    return failed("payload-open");
  struct stat st;
  if (fstat(input, &st) < 0)
    return failed("payload-stat");
  if (st.st_size != (off_t)size) {
    errno = EINVAL;
    return failed("payload-size");
  }
  size_t offset = 0;
  while (offset < size) {
    ssize_t n = read(input, (char *)buffer + offset, size - offset);
    if (n <= 0) {
      if (n == 0)
        errno = EIO;
      return failed("payload-read");
    }
    offset += (size_t)n;
  }
  close(input);
  int target = open(argv[1], O_CREAT | O_TRUNC | O_RDWR | O_DIRECT | O_SYNC, 0666);
  if (target < 0)
    return failed("target-open");
  printf("ready pid=%ld\n", (long)getpid());
  int control = open(argv[3], O_RDONLY);
  if (control < 0)
    return failed("control-open");
  if (read(control, &go, 1) != 1 || go != 'g') {
    errno = EINVAL;
    return failed("control-read");
  }
  close(control);
  puts("writing");
  ssize_t written = syscall(SYS_pwrite64, target, buffer, size, (off_t)0);
  if (written < 0)
    return failed("pwrite");
  if (written != (ssize_t)size) {
    errno = EIO;
    return failed("short-write");
  }
  if (fsync(target) < 0)
    return failed("fsync");
  if (close(target) < 0)
    return failed("close");
  free(buffer);
  printf("result operation=fsync errno=0 bytes=%zu\n", size);
  return 0;
}
