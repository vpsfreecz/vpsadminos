[
  {
    id = "ucounts-take-rlimit-reference-before-limit";
    path = ./patches/ucounts-take-rlimit-reference-before-limit.patch;
    fixIds = [ "ucounts-rlimit-reference-unwind" ];
  }
  {
    id = "ucounts-read-parent-before-final-put";
    path = ./patches/ucounts-read-parent-before-final-put.patch;
    fixIds = [ "ucounts-rlimit-parent-lifetime" ];
  }
]
