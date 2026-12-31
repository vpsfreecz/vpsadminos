[
  {
    id = "signalfd-exclude-immutable-signals";
    path = ./patches/signalfd-exclude-immutable-signals.patch;
    fixIds = [ "signalfd-immutable-signal-exclusion" ];
  }
  {
    id = "aio-defer-poll-release-with-eventfd";
    path = ./patches/aio-defer-poll-release-with-eventfd.patch;
    fixIds = [ "aio-poll-deferred-release" ];
  }
  {
    id = "aio-wait-for-exit-completion";
    path = ./patches/aio-wait-for-exit-completion.patch;
    fixIds = [ "aio-exit-completion-wait" ];
  }
  {
    id = "posix-cpu-timers-cleanup-nanosleep";
    path = ./patches/posix-cpu-timers-cleanup-nanosleep.patch;
    fixIds = [ "cpu-nanosleep-timer-cleanup" ];
  }
]
