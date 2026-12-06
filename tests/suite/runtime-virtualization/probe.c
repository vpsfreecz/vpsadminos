#define _GNU_SOURCE
#include <dirent.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sched.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/sysinfo.h>
#include <sys/prctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* Probe and bounded process observer; neither retries a failed affinity call. */
static volatile sig_atomic_t cancellation_signal;

static void cancel_supervision(int signal)
{
  cancellation_signal = signal;
}

static void json_string(const char *s)
{
  putchar('"');
  for (; *s; ++s) {
    unsigned char c = (unsigned char)*s;
    if (c == '"' || c == '\\') printf("\\%c", c);
    else if (c >= 32 && c < 127) putchar(c);
    else printf("\\u%04x", c);
  }
  putchar('"');
}

static void read_text(const char *path, char *out, size_t size)
{
  FILE *f = fopen(path, "r");
  out[0] = 0;
  if (!f) return;
  size_t n = fread(out, 1, size - 1, f);
  out[n] = 0;
  fclose(f);
  while (n && (out[n - 1] == '\n' || out[n - 1] == '\r')) out[--n] = 0;
}

static long long read_number(const char *path)
{
  char value[128];
  read_text(path, value, sizeof(value));
  return value[0] ? strtoll(value, NULL, 10) : -1;
}

static double monotonic_time(void)
{
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec / 1000000000;
}

static void affinity(size_t size)
{
  unsigned long mask[16] = {0};
  errno = 0;
  long ret = syscall(SYS_sched_getaffinity, 0, size, mask);
  int error = errno;
  printf("{\"bytes\":%zu,\"result\":%ld,\"errno\":%d,\"cpus\":[", size, ret, error);
  bool comma = false;
  if (ret >= 0) {
    for (size_t i = 0; i < size * 8; ++i) {
      if (!(mask[i / (8 * sizeof(unsigned long))] & (1UL << (i % (8 * sizeof(unsigned long)))))) continue;
      printf("%s%zu", comma ? "," : "", i);
      comma = true;
    }
  }
  printf("]}");
}

static void cpu_rows(const char *path, bool stat)
{
  FILE *f = fopen(path, "r");
  char line[1024];
  bool comma = false;
  printf("[");
  if (f) {
    while (fgets(line, sizeof(line), f)) {
      unsigned id;
      if (stat && (strncmp(line, "cpu", 3) || !isdigit((unsigned char)line[3]))) continue;
      if (sscanf(line, stat ? "cpu%u " : "processor : %u", &id) != 1) continue;
      printf("%s%u", comma ? "," : "", id);
      comma = true;
    }
    fclose(f);
  }
  printf("]");
}

static int probe(const char *set)
{
  struct sysinfo info;
  if (sysinfo(&info)) return 1;
  printf("{\"runtime\":\"linux-interfaces\",\"version\":\"1\",\"cpu_count\":%ld,"
         "\"configured_cpus\":%ld,\"allocated_bytes\":0,\"checksum\":0,\"completed\":true,"
         "\"totalram\":%llu,\"freeram\":%llu,\"totalswap\":%llu,\"affinity\":[",
         sysconf(_SC_NPROCESSORS_ONLN), sysconf(_SC_NPROCESSORS_CONF),
         (unsigned long long)info.totalram * info.mem_unit,
         (unsigned long long)info.freeram * info.mem_unit,
         (unsigned long long)info.totalswap * info.mem_unit);
  affinity(8); printf(","); affinity(32); printf(","); affinity(128);
  printf("]");
  const char *names[] = {"online", "possible", "present", "offline", "kernel_max"};
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); ++i) {
    char path[PATH_MAX], value[4096];
    snprintf(path, sizeof(path), "/sys/devices/system/cpu/%s", names[i]);
    read_text(path, value, sizeof(value));
    printf(",\"%s\":", names[i]); json_string(value);
  }
  printf(",\"cpuinfo_ids\":"); cpu_rows("/proc/cpuinfo", false);
  printf(",\"stat_ids\":"); cpu_rows("/proc/stat", true);
  printf(",\"cpu_directories\":[");
  DIR *d = opendir("/sys/devices/system/cpu");
  struct dirent *entry;
  bool comma = false;
  if (d) {
    while ((entry = readdir(d))) {
      unsigned id; char extra;
      if (sscanf(entry->d_name, "cpu%u%c", &id, &extra) != 1) continue;
      printf("%s%u", comma ? "," : "", id); comma = true;
    }
    closedir(d);
  }
  printf("]");
  FILE *f = fopen("/proc/meminfo", "r");
  unsigned long long kb = 0;
  if (f) { if (fscanf(f, "MemTotal: %llu kB", &kb) != 1) kb = 0; fclose(f); }
  printf(",\"memtotal_bytes\":%llu", kb * 1024);
  f = fopen("/proc/self/status", "r");
  char line[1024];
  if (f) {
    while (fgets(line, sizeof(line), f)) {
      if (strncmp(line, "Cpus_allowed_list:", 18)) continue;
      char *value = line + 18;
      value[strcspn(value, "\n")] = 0;
      while (*value == ' ' || *value == '\t') ++value;
      printf(",\"physical_allowed_list\":"); json_string(value);
    }
    fclose(f);
  }
  if (set) {
    unsigned long mask[16] = {0};
    mask[0] = strcmp(set, "visible") == 0 ? 3 : (strcmp(set, "mixed") == 0 ? 7 : 4);
    errno = 0;
    long ret = syscall(SYS_sched_setaffinity, 0, sizeof(mask), mask);
    int error = errno;
    printf(",\"set_result\":%ld,\"set_errno\":%d,\"after_set\":", ret, error);
    affinity(128);
  }
  printf("}\n");
  return 0;
}

static void group_usage(pid_t group, long *tasks, long long *rss)
{
  DIR *d = opendir("/proc");
  struct dirent *entry;
  *tasks = 0; *rss = 0;
  if (!d) return;
  while ((entry = readdir(d))) {
    if (entry->d_name[0] < '0' || entry->d_name[0] > '9') continue;
    char path[PATH_MAX], text[4096];
    snprintf(path, sizeof(path), "/proc/%s/stat", entry->d_name);
    read_text(path, text, sizeof(text));
    char *end = strrchr(text, ')');
    char state; int parent, pgrp;
    if (!end || sscanf(end + 1, " %c %d %d", &state, &parent, &pgrp) != 3 || pgrp != group) continue;
    snprintf(path, sizeof(path), "/proc/%s/status", entry->d_name);
    FILE *f = fopen(path, "r");
    if (!f) continue;
    long threads = 0; long long kb = 0;
    while (fgets(text, sizeof(text), f)) {
      (void)sscanf(text, "Threads: %ld", &threads);
      (void)sscanf(text, "VmRSS: %lld kB", &kb);
    }
    fclose(f);
    *tasks += threads; *rss += kb * 1024;
  }
  closedir(d);
}

static long long failure_count(int version)
{
  if (version == 1) return read_number("/sys/fs/cgroup/memory/memory.failcnt");
  FILE *f = fopen("/sys/fs/cgroup/memory.events", "r");
  if (!f) return -1;
  char name[80]; long long value, sum = 0;
  while (fscanf(f, "%79s %lld", name, &value) == 2) {
    if (!strcmp(name, "max") || !strcmp(name, "oom") || !strcmp(name, "oom_kill")) sum += value;
  }
  fclose(f); return sum;
}

static void drain(int fd, FILE *file, char *buffer, size_t *used, bool *truncated)
{
  char scratch[4096]; ssize_t n;
  while ((n = read(fd, scratch, sizeof(scratch))) > 0) {
    (void)fwrite(scratch, 1, (size_t)n, file);
    size_t keep = (size_t)n;
    if (keep > 65535 - *used) { keep = 65535 - *used; *truncated = true; }
    memcpy(buffer + *used, scratch, keep); *used += keep; buffer[*used] = 0;
  }
}

static int supervise(int version, double seconds, long task_limit, long long memory_limit, const char *prefix, char **argv)
{
  struct sigaction action = {0};
  action.sa_handler = cancel_supervision;
  sigemptyset(&action.sa_mask);
  if (sigaction(SIGTERM, &action, NULL) || sigaction(SIGINT, &action, NULL) || sigaction(SIGHUP, &action, NULL)) return 2;
  char path[PATH_MAX];
  snprintf(path, sizeof(path), "%s.stdout.log", prefix);
  FILE *stdout_file = fopen(path, "w");
  snprintf(path, sizeof(path), "%s.stderr.log", prefix);
  FILE *stderr_file = fopen(path, "w");
  if (!stdout_file || !stderr_file || prctl(PR_SET_CHILD_SUBREAPER, 1)) return 2;
  int out[2], err[2];
  if (pipe(out) || pipe(err)) return 2;
  long long before = failure_count(version);
  double started = monotonic_time();
  pid_t child = fork();
  if (child < 0) return 2;
  if (!child) {
    signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL); signal(SIGHUP, SIG_DFL);
    setpgid(0, 0);
    dup2(out[1], STDOUT_FILENO); dup2(err[1], STDERR_FILENO);
    close(out[0]); close(out[1]); close(err[0]); close(err[1]);
    execvp(argv[0], argv);
    perror("execvp"); _exit(127);
  }
  setpgid(child, child);
  close(out[1]); close(err[1]);
  fcntl(out[0], F_SETFL, O_NONBLOCK); fcntl(err[0], F_SETFL, O_NONBLOCK);
  char stdout_text[65536] = {0}, stderr_text[65536] = {0};
  size_t out_used = 0, err_used = 0;
  bool timed_out = false, runaway = false, memory_exceeded = false, truncated = false, terminated = false;
  double killed_at = 0;
  long peak = 0; long long memory_peak = 0;
  int status;
  for (;;) {
    long tasks; long long rss;
    group_usage(child, &tasks, &rss);
    if (tasks > peak) peak = tasks;
    long long memory = read_number(version == 2 ? "/sys/fs/cgroup/memory.current" : "/sys/fs/cgroup/memory/memory.usage_in_bytes");
    if (memory < 0) memory = rss;
    if (memory > memory_peak) memory_peak = memory;
    drain(out[0], stdout_file, stdout_text, &out_used, &truncated);
    drain(err[0], stderr_file, stderr_text, &err_used, &truncated);
    if (waitpid(child, &status, WNOHANG) == child) break;
    double now = monotonic_time();
    if (!terminated && (cancellation_signal || now - started >= seconds || tasks > task_limit || (memory_limit > 0 && rss > memory_limit))) {
      timed_out = now - started >= seconds; runaway = tasks > task_limit;
      memory_exceeded = memory_limit > 0 && rss > memory_limit;
      kill(-child, SIGTERM); killed_at = now; terminated = true;
    }
    if (terminated && now - killed_at >= 5) kill(-child, SIGKILL);
    usleep(10000);
  }
  /* Do not leave helper children alive after their primary process exits. */
  kill(-child, SIGKILL);
  drain(out[0], stdout_file, stdout_text, &out_used, &truncated);
  drain(err[0], stderr_file, stderr_text, &err_used, &truncated);
  close(out[0]); close(err[0]);
  fclose(stdout_file); fclose(stderr_file);
  /* Adopted children may have created a new process group. Reap all of them. */
  for (;;) {
    pid_t waited = waitpid(-1, NULL, WNOHANG);
    if (waited > 0 || (waited < 0 && errno == EINTR)) continue;
    if (waited < 0) break;
    DIR *processes = opendir("/proc");
    struct dirent *entry;
    if (!processes) return 2;
    while ((entry = readdir(processes))) {
      if (entry->d_name[0] < '0' || entry->d_name[0] > '9') continue;
      char stat_path[PATH_MAX], text[4096], state;
      int parent;
      snprintf(stat_path, sizeof(stat_path), "/proc/%s/stat", entry->d_name);
      read_text(stat_path, text, sizeof(text));
      char *end = strrchr(text, ')');
      if (end && sscanf(end + 1, " %c %d", &state, &parent) == 2 && parent == getpid())
        kill((pid_t)atoi(entry->d_name), SIGKILL);
    }
    closedir(processes);
    usleep(10000);
  }
  printf("{\"status\":%d,\"cancelled\":%s,\"timed_out\":%s,\"runaway\":%s,\"memory_exceeded\":%s,\"truncated\":%s,"
         "\"elapsed_seconds\":%.6f,\"task_peak\":%ld,\"memory_peak_bytes\":%lld,"
         "\"failure_count_before\":%lld,\"failure_count_after\":%lld,\"stdout\":",
         cancellation_signal ? 128 + cancellation_signal : (WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status)),
         cancellation_signal ? "true" : "false",
         timed_out ? "true" : "false", runaway ? "true" : "false", memory_exceeded ? "true" : "false", truncated ? "true" : "false",
         monotonic_time() - started, peak, memory_peak, before, failure_count(version));
  json_string(stdout_text); printf(",\"stderr\":"); json_string(stderr_text); printf("}\n");
  return 0;
}

int main(int argc, char **argv)
{
  if (argc >= 10 && !strcmp(argv[1], "--supervise") && !strcmp(argv[8], "--")) {
    if (chdir(argv[7])) return 2;
    return supervise(atoi(argv[2]), atof(argv[3]), atol(argv[4]), atoll(argv[5]), argv[6], argv + 9);
  }
  if (argc == 3 && !strcmp(argv[1], "--set-affinity")) return probe(argv[2]);
  if (argc != 1) return 2;
  return probe(NULL);
}
