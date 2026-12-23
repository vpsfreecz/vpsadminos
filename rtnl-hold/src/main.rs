// SPDX-License-Identifier: GPL-2.0-only
mod inventory;
mod skel {
    include!(concat!(env!("OUT_DIR"), "/hold.skel.rs"));
}

use inventory::Inventory;
use libbpf_rs::{
    skel::{OpenSkel, Skel, SkelBuilder},
    MapCore, MapFlags,
};
use serde_json::{json, Value};
use skel::{types, HoldSkelBuilder};
use std::{
    env, io,
    io::Write,
    mem::MaybeUninit,
    process::ExitCode,
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
const SECOND: u64 = 1_000_000_000;
const FIRST_ROOT: usize = 2;

fn identity(inv: &Inventory, slot: usize) -> Result<Value> {
    Ok(match slot {
        0 => json!({"kind": "host"}),
        1 => json!({"kind": "unmapped"}),
        _ => {
            let root = inv
                .roots
                .get(slot - FIRST_ROOT)
                .ok_or("invalid container slot")?;
            json!({"kind":"container","pool":root.pool,"id":root.ct,"cgroup_id":root.id})
        }
    })
}

fn report(
    inv: &Inventory,
    data: &types::capture,
    start: u64,
    end: u64,
    rounding: u64,
) -> Result<Value> {
    let mut completed = vec![];
    for (slot, row) in data.rows.iter().enumerate() {
        if row.count == 0 {
            continue;
        }
        let mut item = identity(inv, slot)?;
        item["count"] = row.count.into();
        item["zero_count"] = row.zero_count.into();
        item["total_ns"] = row.total_ns.into();
        item["min_total_ns"] = row.min_total_ns.into();
        item["max_ns"] = row.max_ns.into();
        completed.push(item);
    }
    let held = &data.active;
    let active = if held.started_ns == 0 {
        Value::Null
    } else {
        let mut item = identity(inv, held.slot as usize)?;
        item["pid"] = (held.pid_tgid >> 32).into();
        item["tid"] = (held.pid_tgid as u32).into();
        item["age_ns"] = end
            .checked_sub(held.started_ns)
            .ok_or("invalid hold start")?
            .into();
        item
    };
    let misses = &data.unmatched;
    let unmatched = misses.missing_start
        + misses.owner_mismatch
        + misses.invalid_timestamp
        + misses.invalid_slot;
    Ok(json!({
        "start_ns": start, "end_ns": end, "rounding_ns": rounding, "roots": inv.roots.len(),
        "unmatched": unmatched, "overwritten": data.overwritten,
        "unmatched_reasons": {
            "missing_start": misses.missing_start, "owner_mismatch": misses.owner_mismatch,
            "invalid_timestamp": misses.invalid_timestamp, "invalid_slot": misses.invalid_slot
        },
        "active": active, "completed": completed
    }))
}

fn disarm(deadline: &AtomicU64, writers: &AtomicU64) -> Result<()> {
    // Each probe increments writers before reading the deadline. After the
    // store any new entrant sees zero and cannot touch the report.
    deadline.store(0, Ordering::SeqCst);
    let limit = Instant::now() + Duration::from_secs(1);
    while writers.load(Ordering::SeqCst) != 0 {
        if Instant::now() >= limit {
            return Err("RTNL probe still writing, discarding capture".into());
        }
        thread::sleep(Duration::from_millis(1));
    }
    Ok(())
}

fn measure(seconds: u32) -> Result<()> {
    let inv = Inventory::host()?;
    let rounding = inventory::rounding()?;
    let mut object = MaybeUninit::uninit();
    let mut open = HoldSkelBuilder::default().open(&mut object)?;
    let config = &mut open
        .maps
        .rodata_data
        .as_deref_mut()
        .ok_or("missing configuration")?
        .inventory;
    config.mutex = inventory::mutex()?;
    config.osctl = inv.osctl;
    config.rounding_ns = rounding;
    for (index, depth) in inv.depths.iter().enumerate() {
        config.depths[index] = *depth;
    }
    let mut skel = open.load()?;
    for (index, root) in inv.roots.iter().enumerate() {
        let slot = (FIRST_ROOT + index) as u32;
        skel.maps.roots.update(
            &root.id.to_ne_bytes(),
            &slot.to_ne_bytes(),
            MapFlags::NO_EXIST,
        )?;
    }
    let data = skel.maps.bss_data.take().ok_or("missing capture data")?;
    // SAFETY: the generated BTF layout gives us disjoint, aligned 64-bit words.
    // These are the only fields shared with userspace while the probes run.
    // The map stays alive until the skeleton is dropped.
    let deadline = unsafe { AtomicU64::from_ptr(&raw mut data.deadline) };
    let writers = unsafe { AtomicU64::from_ptr(&raw mut data.writers) };
    skel.attach()?;
    let links = &skel.links;
    if links.locked.is_none()
        || links.killable.is_none()
        || links.tried.is_none()
        || links.releasing.is_none()
    {
        return Err("cannot attach all RTNL probes".into());
    }
    let mut until = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: until is valid output storage for CLOCK_MONOTONIC.
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut until) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    let start = until.tv_sec as u64 * SECOND + until.tv_nsec as u64;
    let end = start + u64::from(seconds) * SECOND;
    until.tv_sec += i64::from(seconds);
    // Arm before publishing readiness, even if the stderr pipe is full.
    // SAFETY: this standalone process owns its alarm.
    unsafe {
        libc::alarm(seconds + 60);
    }
    deadline.store(end, Ordering::SeqCst);
    eprintln!("Collecting RTNL holds for {seconds} s");
    // SAFETY: absolute sleep reads until and needs no remaining-time buffer.
    let rc = unsafe {
        libc::clock_nanosleep(
            libc::CLOCK_MONOTONIC,
            libc::TIMER_ABSTIME,
            &until,
            std::ptr::null_mut(),
        )
    };
    disarm(deadline, writers)?;
    if rc != 0 {
        return Err(io::Error::from_raw_os_error(rc).into());
    }
    if inventory::rounding()? != rounding {
        return Err("BPF clock rounding changed during capture".into());
    }
    // Link release can block in the kernel under load. Commit the complete
    // line to the supervisor before closing any link, even when stdout is a pipe.
    let value = report(&inv, &data.result, start, end, rounding)?;
    let mut out = io::stdout().lock();
    writeln!(out, "{value}")?;
    out.flush()?;
    drop(skel);
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let arg = match args.as_slice() {
        [one] => one.to_str().unwrap_or_default(),
        _ => "",
    };
    let Some(seconds) = arg
        .parse::<u32>()
        .ok()
        .filter(|n| !arg.starts_with('+') && (1..=300).contains(n))
    else {
        let usage = "Usage: rtnl-hold SECONDS\nCapture global RTNL holds for 1 to 300 seconds on a cgroup v2 host.\nRun as root. The JSON summary includes any hold still active at the end.";
        if arg == "--help" {
            println!("{usage}");
            return ExitCode::SUCCESS;
        }
        eprintln!("{usage}");
        return ExitCode::from(2);
    };
    match measure(seconds) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("rtnl-hold: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disarms_before_waiting_for_a_preempted_writer() {
        let deadline = AtomicU64::new(1);
        let writers = AtomicU64::new(1);
        thread::scope(|scope| {
            scope.spawn(|| {
                while deadline.load(Ordering::SeqCst) != 0 {
                    thread::sleep(Duration::from_millis(1));
                }
                writers.fetch_sub(1, Ordering::SeqCst);
            });
            disarm(&deadline, &writers).unwrap();
            assert_eq!(writers.load(Ordering::SeqCst), 0);
        });
    }

    #[test]
    fn report_preserves_the_unmatched_total_and_explains_each_miss() {
        let mut data = types::capture::default();
        data.unmatched.missing_start = 54;
        data.unmatched.owner_mismatch = 1;
        data.unmatched.invalid_timestamp = 2;
        data.unmatched.invalid_slot = 3;
        data.overwritten = 4;
        let result = report(&Inventory::default(), &data, 100, 110, 5).unwrap();
        assert_eq!(result["unmatched"], 60);
        assert_eq!(result["overwritten"], 4);
        assert_eq!(
            result["unmatched_reasons"],
            json!({"missing_start":54,"owner_mismatch":1,"invalid_timestamp":2,"invalid_slot":3})
        );
    }

    #[test]
    fn report_separates_open_and_completed_holds() {
        let inv = Inventory::default();
        let mut data = types::capture::default();
        data.rows[1].count = 1;
        data.rows[1].zero_count = 1;
        data.active.started_ns = 101;
        data.active.pid_tgid = 5 << 32 | 7;
        let result = report(&inv, &data, 100, 110, 5).unwrap();
        assert_eq!(
            result["completed"],
            json!([{"kind":"unmapped","count":1,"zero_count":1,"min_total_ns":0,"total_ns":0,"max_ns":0}])
        );
        assert_eq!(
            result["active"],
            json!({"kind":"host","pid":5,"tid":7,"age_ns":9})
        );
        data.active.slot = 3;
        assert!(report(&inv, &data, 100, 110, 5).is_err());
    }
}
