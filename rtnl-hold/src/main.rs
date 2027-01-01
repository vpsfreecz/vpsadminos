// SPDX-License-Identifier: GPL-2.0-only
mod inventory;
mod live;
mod skel {
    include!(concat!(env!("OUT_DIR"), "/hold.skel.rs"));
}

use inventory::Inventory;
use libbpf_rs::{
    libbpf_sys::{bpf_prog_get_info_by_fd, bpf_prog_info},
    skel::{OpenSkel, Skel, SkelBuilder},
    MapCore, MapFlags,
};
use serde_json::{json, Value};
use skel::{types, HoldSkelBuilder};
use std::{
    env, io,
    io::Write,
    mem::{offset_of, size_of, MaybeUninit},
    os::fd::{AsFd, AsRawFd, BorrowedFd},
    process::ExitCode,
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
const SECOND: u64 = 1_000_000_000;
const FIRST_ROOT: usize = 2;
const SLICES: usize = 6;

// The trampoline can skip the program before it checks the mutex.
// These counters therefore include unrelated mutexes on the host.
fn recursion_misses(fd: BorrowedFd<'_>) -> Option<u64> {
    let mut info = bpf_prog_info::default();
    let mut len = size_of::<bpf_prog_info>() as u32;
    // SAFETY: fd stays open and len describes the writable, zeroed info.
    let rc = unsafe { bpf_prog_get_info_by_fd(fd.as_raw_fd(), &mut info, &mut len) };
    let required = offset_of!(bpf_prog_info, recursion_misses) + size_of::<u64>();
    (rc == 0 && len as usize >= required).then_some(info.recursion_misses)
}

fn delta(before: Option<u64>, after: Option<u64>) -> Option<u64> {
    after?.checked_sub(before?)
}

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
    windows: usize,
) -> Result<Value> {
    // Rounding can put timestamps just before the userspace start.
    let offset = |time: u64| time as i64 - start as i64;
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
        item["max_offsets_ns"] =
            json!([offset(row.max_end_ns - row.max_ns), offset(row.max_end_ns)]);
        // A renewal never shifts earlier boundaries in BPF. Merge adjacent
        // buckets here to keep six equal slices over the actual duration.
        item["slices"] = row.slices[..SLICES * windows]
            .chunks_exact(windows)
            .map(|band| {
                let count: u64 = band.iter().map(|s| s.count).sum();
                let minimum: u64 = band.iter().map(|s| s.min_total_ns).sum();
                let mut timed = band.iter().filter(|s| s.min_total_ns != 0);
                let first = timed.clone().next().map(|s| offset(s.first_start_ns));
                let last = timed.next_back().map(|s| offset(s.last_end_ns));
                json!([count, minimum, first, last])
            })
            .collect();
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
    let mut errors = json!({});
    let mut reasons = json!({});
    let mut unmatched = 0;
    for (name, event) in [
        ("missing_start", &data.missing_start),
        ("owner_mismatch", &data.owner_mismatch),
        ("invalid_timestamp", &data.invalid_timestamp),
        ("invalid_slot", &data.invalid_slot),
        ("overwritten", &data.overwritten),
    ] {
        if name != "overwritten" {
            unmatched += event.count;
            reasons[name] = event.count.into();
        }
        if event.count > 0 {
            errors[name] = json!([offset(event.first_ns), offset(event.last_ns)]);
        }
    }
    Ok(json!({
        "start_ns": start, "end_ns": end, "rounding_ns": rounding, "roots": inv.roots.len(),
        "unmatched": unmatched, "overwritten": data.overwritten.count,
        "unmatched_reasons": reasons, "error_offsets_ns": errors,
        "active": active, "completed": completed
    }))
}

fn disarm(deadline: &AtomicU64, sequence: &AtomicU64) -> Result<()> {
    // Probes publish an odd sequence before reading the deadline. After the
    // store any new entrant sees zero and cannot touch the report.
    deadline.store(0, Ordering::SeqCst);
    let limit = Instant::now() + Duration::from_secs(1);
    while sequence.load(Ordering::SeqCst) & 1 != 0 {
        if Instant::now() >= limit {
            return Err("RTNL probe still writing, discarding capture".into());
        }
        thread::sleep(Duration::from_millis(1));
    }
    Ok(())
}

fn measure(seconds: u32) -> Result<()> {
    let mut progress = live::Progress::from_env();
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
    config.duration_ns = u64::from(seconds) * SECOND;
    if progress.is_some() {
        config.live_min_ns = live::MIN_NS;
    }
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
    // The map stays alive until the skeleton is dropped.
    let deadline = unsafe { AtomicU64::from_ptr(&raw mut data.deadline) };
    let sequence = unsafe { AtomicU64::from_ptr(&raw mut data.sequence) };
    // SAFETY: the live fields have the same alignment and map lifetime.
    let reader = unsafe { live::Reader::new(sequence, &raw mut data.result) };
    skel.attach()?;
    let links = &skel.links;
    if links.locked.is_none()
        || links.killable.is_none()
        || links.tried.is_none()
        || links.releasing.is_none()
    {
        return Err("cannot attach all RTNL probes".into());
    }
    let probes = [
        ("locked", skel.progs.locked.as_fd()),
        ("killable", skel.progs.killable.as_fd()),
        ("tried", skel.progs.tried.as_fd()),
        ("releasing", skel.progs.releasing.as_fd()),
    ];
    let before = probes.map(|(_, fd)| recursion_misses(fd));
    let start = live::now()?;
    data.capture_start = start;
    let duration = u64::from(seconds) * SECOND;
    let mut end = start + duration;
    // Arm before publishing readiness, even if the stderr pipe is full.
    // SAFETY: this standalone process owns its alarm.
    unsafe {
        libc::alarm(seconds + 60);
    }
    deadline.store(end, Ordering::SeqCst);
    eprintln!("Collecting RTNL holds for {seconds} s");
    if let Some(stream) = &mut progress {
        end = stream.sample(&reader, &inv, start, duration, rounding, deadline)?;
    }
    let sleep = live::sleep_until(end);
    disarm(deadline, sequence)?;
    let mut misses = json!({});
    for ((name, fd), initial) in probes.into_iter().zip(before) {
        misses[name] = delta(initial, recursion_misses(fd)).into();
    }
    sleep?;
    if inventory::rounding()? != rounding {
        return Err("BPF clock rounding changed during capture".into());
    }
    // Link release can block in the kernel under load. Commit the complete
    // line to the supervisor before closing any link, even when stdout is a pipe.
    let windows = ((end - start) / duration) as usize;
    let mut value = report(&inv, &data.result, start, end, rounding, windows)?;
    value["recursion_misses"] = misses;
    if let Some(stream) = progress {
        value["live"] = stream.summary(end - start);
    }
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
        let sequence = AtomicU64::new(1);
        thread::scope(|scope| {
            scope.spawn(|| {
                while deadline.load(Ordering::SeqCst) != 0 {
                    thread::sleep(Duration::from_millis(1));
                }
                sequence.fetch_add(1, Ordering::SeqCst);
            });
            disarm(&deadline, &sequence).unwrap();
            assert_eq!(sequence.load(Ordering::SeqCst), 2);
        });
    }

    #[test]
    fn report_preserves_the_unmatched_total_and_explains_each_miss() {
        let mut data = types::capture::default();
        data.missing_start.count = 54;
        data.owner_mismatch.count = 1;
        data.invalid_timestamp.count = 2;
        data.invalid_slot.count = 3;
        data.overwritten.count = 4;
        data.missing_start.first_ns = 98;
        data.missing_start.last_ns = 107;
        data.overwritten.first_ns = 102;
        data.overwritten.last_ns = 103;
        let result = report(&Inventory::default(), &data, 100, 110, 5, 1).unwrap();
        assert_eq!(result["unmatched"], 60);
        assert_eq!(result["overwritten"], 4);
        assert_eq!(result["error_offsets_ns"]["missing_start"], json!([-2, 7]));
        assert_eq!(result["error_offsets_ns"]["overwritten"], json!([2, 3]));
        assert_eq!(
            result["unmatched_reasons"],
            json!({"missing_start":54,"owner_mismatch":1,"invalid_timestamp":2,"invalid_slot":3})
        );
    }

    #[test]
    fn renewed_capture_folds_all_periods_into_six_equal_slices() {
        let mut data = types::capture::default();
        let row = &mut data.rows[0];
        row.count = 3;
        for i in [0, 2, 17] {
            let slice = &mut row.slices[i];
            slice.count = 1;
            slice.min_total_ns = 4;
            slice.first_start_ns = 100 + 10 * i as u64;
            slice.last_end_ns = slice.first_start_ns + 9;
        }
        let result = report(&Inventory::default(), &data, 100, 280, 5, 3).unwrap();
        let slices = &result["completed"][0]["slices"];
        assert_eq!(slices.as_array().unwrap().len(), 6);
        assert_eq!(slices[0], json!([2, 8, 0, 29]));
        assert_eq!(slices[5], json!([1, 4, 170, 179]));
    }

    #[test]
    fn preserves_unknown_skip_counts() {
        assert_eq!(delta(None, Some(0)), None);
        assert_eq!(delta(Some(0), None), None);
        assert_eq!(delta(Some(3), Some(2)), None);
        assert_eq!(delta(Some(3), Some(3)), Some(0));
        assert_eq!(delta(Some(3), Some(5)), Some(2));
    }

    #[test]
    fn report_separates_open_and_completed_holds() {
        let inv = Inventory::default();
        let mut data = types::capture::default();
        data.rows[1].count = 1;
        data.rows[1].zero_count = 1;
        data.rows[1].max_end_ns = 99;
        data.rows[1].slices[0].count = 1;
        data.active.started_ns = 101;
        data.active.pid_tgid = 5 << 32 | 7;
        let result = report(&inv, &data, 100, 110, 5, 1).unwrap();
        assert_eq!(
            result["completed"],
            json!([{"kind":"unmapped","count":1,"zero_count":1,"min_total_ns":0,"total_ns":0,"max_ns":0,
                "max_offsets_ns":[-1,-1], "slices":[[1,0,null,null],[0,0,null,null],[0,0,null,null],
                    [0,0,null,null],[0,0,null,null],[0,0,null,null]]}])
        );
        assert_eq!(
            result["active"],
            json!({"kind":"host","pid":5,"tid":7,"age_ns":9})
        );
        data.active.slot = 3;
        assert!(report(&inv, &data, 100, 110, 5, 1).is_err());
    }
}
