// SPDX-License-Identifier: GPL-2.0-only
use std::{env, path::PathBuf};

fn main() {
    println!("cargo:rerun-if-changed=src/hold.bpf.c");
    println!("cargo:rerun-if-changed=src/hold.h");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    libbpf_cargo::SkeletonBuilder::new()
        .source("src/hold.bpf.c")
        .clang_args(["-Wall", "-Werror"])
        .build_and_generate(out.join("hold.skel.rs"))
        .expect("generate RTNL probe bindings");
}
