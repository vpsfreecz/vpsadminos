[
  {
    id = "ipc-account-message-allocation";
    path = ./patches/ipc-account-message-allocation.patch;
    fixIds = [ "message-memory-accounting" ];
  }
  {
    id = "mqueue-release-final-notification";
    path = ./patches/mqueue-release-final-notification.patch;
    fixIds = [ "mqueue-notification-final-release" ];
  }
  {
    id = "madvise-preserve-huge-pmd-young-bit";
    path = ./patches/madvise-preserve-huge-pmd-young-bit.patch;
    fixIds = [ "madvise-huge-pmd-young-bit" ];
  }
]
