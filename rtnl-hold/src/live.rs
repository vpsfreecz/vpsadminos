// SPDX-License-Identifier: GPL-2.0-only
use super::{identity, types, Inventory, SECOND};
use serde_json::{json, Value};
use std::sync::atomic::{fence, AtomicU64, Ordering};
use std::{env, io, os::fd::RawFd};

pub fn now() -> io::Result<u64> {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: ts is writable for the duration of the call.
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(ts.tv_sec as u64 * SECOND + ts.tv_nsec as u64)
}

pub fn sleep_until(time: u64) -> io::Result<()> {
    let ts = libc::timespec {
        tv_sec: (time / SECOND) as _,
        tv_nsec: (time % SECOND) as _,
    };
    loop {
        // SAFETY: absolute sleeps only read ts and need no remainder.
        let rc = unsafe {
            libc::clock_nanosleep(
                libc::CLOCK_MONOTONIC,
                libc::TIMER_ABSTIME,
                &ts,
                std::ptr::null_mut(),
            )
        };
        match rc {
            0 => return Ok(()),
            libc::EINTR => continue,
            _ => return Err(io::Error::from_raw_os_error(rc)),
        }
    }
}

pub const MIN_NS: u64 = 50_000_000;

struct Pair<'a> {
    id: &'a AtomicU64,
    slot: &'a AtomicU64,
    start: &'a AtomicU64,
    end: &'a AtomicU64,
}

pub struct Reader<'a> {
    sequence: &'a AtomicU64,
    task: &'a AtomicU64,
    started: &'a AtomicU64,
    slot: &'a AtomicU64,
    count: &'a AtomicU64,
    errors: [&'a AtomicU64; 5],
    recent: Vec<Pair<'a>>,
}

impl<'a> Reader<'a> {
    // All live words must be aligned, mapped and accessed atomically while armed.
    pub unsafe fn new(sequence: &'a AtomicU64, data: *mut types::capture) -> Self {
        let recent: *mut [types::completion; 16] = &raw mut (*data).recent;
        Self {
            sequence,
            task: AtomicU64::from_ptr(&raw mut (*data).active.pid_tgid),
            started: AtomicU64::from_ptr(&raw mut (*data).active.started_ns),
            slot: AtomicU64::from_ptr(&raw mut (*data).active.slot),
            count: AtomicU64::from_ptr(&raw mut (*data).paired_count),
            errors: [
                AtomicU64::from_ptr(&raw mut (*data).missing_start.count),
                AtomicU64::from_ptr(&raw mut (*data).owner_mismatch.count),
                AtomicU64::from_ptr(&raw mut (*data).invalid_timestamp.count),
                AtomicU64::from_ptr(&raw mut (*data).invalid_slot.count),
                AtomicU64::from_ptr(&raw mut (*data).overwritten.count),
            ],
            recent: (0..16)
                .map(|i| {
                    let item = recent.cast::<types::completion>().add(i);
                    Pair {
                        id: AtomicU64::from_ptr(&raw mut (*item).acquisition_id),
                        slot: AtomicU64::from_ptr(&raw mut (*item).slot),
                        start: AtomicU64::from_ptr(&raw mut (*item).started_ns),
                        end: AtomicU64::from_ptr(&raw mut (*item).ended_ns),
                    }
                })
                .collect(),
        }
    }

    fn snapshot(
        &self,
        inv: &Inventory,
        cursor: u64,
    ) -> io::Result<(u64, &'static str, Value, Value)> {
        let mut pairs = Vec::new();
        for _ in 0..4 {
            let id = self.sequence.load(Ordering::Acquire);
            if id & 1 != 0 {
                continue;
            }
            let started = self.started.load(Ordering::Relaxed);
            let task = self.task.load(Ordering::Relaxed);
            let slot = self.slot.load(Ordering::Relaxed);
            let errors = self.errors.map(|n| n.load(Ordering::Relaxed));
            let count = self.count.load(Ordering::Relaxed);
            let size = self.recent.len() as u64;
            pairs.clear();
            for i in cursor.max(count.saturating_sub(size))..count {
                let item = &self.recent[(i % size) as usize];
                pairs.push((
                    item.id.load(Ordering::Relaxed),
                    item.slot.load(Ordering::Relaxed),
                    item.start.load(Ordering::Relaxed),
                    item.end.load(Ordering::Relaxed),
                ));
            }
            let at = now()?;
            // Keep the timestamp and aligned loads inside the sequence checks.
            // On x86-64 BPF uses aligned stores between locked atomic adds.
            fence(Ordering::SeqCst);
            if self.sequence.load(Ordering::Relaxed) != id {
                continue;
            }
            let mut rows = Vec::new();
            for &(acquisition, slot, begin, end) in &pairs {
                let Ok(mut row) = identity(inv, slot as usize) else {
                    rows.clear();
                    continue;
                };
                row["acquisition_id"] = acquisition.into();
                row["started_ns"] = begin.into();
                row["ended_ns"] = end.into();
                rows.push(row);
            }
            let evidence = json!({
                "count": count, "holds": rows, "min_ns": MIN_NS,
                "errors": {"missing_start": errors[0], "owner_mismatch": errors[1],
                    "invalid_timestamp": errors[2], "invalid_slot": errors[3], "overwritten": errors[4]}
            });
            if started == 0 {
                return Ok((at, "unobserved", Value::Null, evidence));
            }
            if let (Ok(mut owner), Some(age)) =
                (identity(inv, slot as usize), at.checked_sub(started))
            {
                owner["pid"] = (task >> 32).into();
                owner["tid"] = (task as u32).into();
                owner["acquisition_id"] = id.into();
                owner["started_ns"] = started.into();
                owner["age_ns"] = age.into();
                return Ok((at, "open", owner, evidence));
            }
        }
        Ok((now()?, "unavailable", Value::Null, Value::Null))
    }
}

pub struct Progress {
    fd: RawFd,
    interval: u64,
    sent: u64,
    dropped: u64,
}

impl Progress {
    pub fn from_env() -> Option<Self> {
        let fd: RawFd = env::var("RTNL_HOLD_FD").ok()?.parse().ok()?;
        let ms: u64 = env::var("RTNL_HOLD_INTERVAL_MS").ok()?.parse().ok()?;
        if fd < 3 || !matches!(ms, 250 | 500) {
            return None;
        }
        Some(Self {
            fd,
            interval: ms * 1_000_000,
            sent: 0,
            dropped: 0,
        })
    }

    fn send(&mut self, data: &[u8]) {
        // SAFETY: send borrows the bytes only for this call. The descriptor
        // belongs to the spawning supervisor. A broken peer loses one tick.
        let sent = data.len() <= 2048
            && unsafe {
                libc::send(
                    self.fd,
                    data.as_ptr().cast(),
                    data.len(),
                    libc::MSG_DONTWAIT | libc::MSG_NOSIGNAL,
                )
            } == data.len() as isize;
        if sent {
            self.sent += 1;
        } else {
            self.dropped += 1;
        }
    }

    // A reply names the deadline it extends. Delayed or duplicate requests
    // cannot authorize another period. The parent's socket is private.
    fn extend(&self, end: u64) -> bool {
        let mut data = [0u8; 9];
        // SAFETY: the receive buffer is writable for the supplied length.
        let n = unsafe {
            libc::recv(
                self.fd,
                data.as_mut_ptr().cast(),
                data.len(),
                libc::MSG_DONTWAIT,
            )
        };
        n == 8 && data[..8] == end.to_be_bytes()
    }

    fn send_tick(&mut self, mut message: Value) {
        // Preserve the newest suffix. The cumulative count exposes overflow,
        // truncation and datagram loss to the next reader.
        loop {
            let bytes = message.to_string();
            if bytes.len() <= 2048 {
                self.send(bytes.as_bytes());
                break;
            }
            match message["paired"]["holds"].as_array_mut() {
                Some(rows) if !rows.is_empty() => {
                    rows.remove(0);
                }
                _ => {
                    self.dropped += 1;
                    break;
                }
            }
        }
    }

    pub fn sample(
        &mut self,
        reader: &Reader,
        inv: &Inventory,
        start: u64,
        duration: u64,
        rounding: u64,
        deadline: &AtomicU64,
    ) -> io::Result<u64> {
        let periods = env::var("RTNL_HOLD_PERIODS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&n| (1..=3).contains(&n) && n * duration <= 300 * SECOND)
            .unwrap_or(1);
        let limit = start + periods * duration;
        let mut end = start + duration;
        let mut next = start + self.interval;
        let mut cursor = 0;
        loop {
            // Check once more between the last tick and the cutoff.
            let check = if next == end && end < limit {
                end - self.interval / 2
            } else {
                next
            };
            if check >= end || sleep_until(check).is_err() {
                break;
            }
            if end < limit && self.extend(end) && now()? < end {
                deadline.store(end + duration, Ordering::SeqCst);
                // A descheduled writer cannot silently join two disjoint windows.
                if now()? >= end {
                    return Err(io::Error::other("late capture extension"));
                }
                end += duration;
                // SAFETY: keep the original relative cleanup grace.
                unsafe {
                    libc::alarm((end.saturating_sub(now()?) / SECOND) as u32 + 61);
                }
            }
            if next != check {
                if next >= end {
                    break;
                }
                continue;
            }
            let Ok((at, observation, active, paired)) = reader.snapshot(inv, cursor) else {
                break;
            };
            if at >= end || at < next {
                break;
            }
            // Advance directly to the current tick after a delayed wakeup.
            let tick = (at - start) / self.interval;
            let scheduled = start + tick * self.interval;
            next = scheduled + self.interval;
            cursor = paired["count"].as_u64().unwrap_or(cursor);
            let message = json!({
                "version": 1, "tick": tick, "start_ns": start, "scheduled_ns": scheduled,
                "paired": paired, "deadline_ns": end,
                "sampled_ns": at, "rounding_ns": rounding, "observation": observation, "active": active
            });
            self.send_tick(message);
        }
        Ok(end)
    }

    pub fn summary(self, duration: u64) -> Value {
        let ticks = (duration - 1) / self.interval;
        json!({"interval_ms": self.interval / 1_000_000, "sent": self.sent,
               "skipped": ticks - self.sent - self.dropped, "dropped": self.dropped})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        os::{fd::AsRawFd, unix::net::UnixDatagram},
        thread,
    };

    #[test]
    fn distinguishes_no_observation_from_preempted_writer() {
        let sequence = AtomicU64::new(0);
        let mut data = types::capture::default();
        let reader = unsafe { Reader::new(&sequence, &raw mut data) };
        let inv = Inventory::default();
        assert_eq!(reader.snapshot(&inv, 0).unwrap().1, "unobserved");
        sequence.store(1, Ordering::SeqCst);
        assert_eq!(reader.snapshot(&inv, 0).unwrap().1, "unavailable");
    }

    #[test]
    fn missed_unlock_can_repeat_a_stale_owner_until_the_next_acquisition() {
        let sequence = AtomicU64::new(2);
        let mut data = types::capture::default();
        data.active.started_ns = 1;
        data.active.pid_tgid = 42;
        let reader = unsafe { Reader::new(&sequence, &raw mut data) };
        let inv = Inventory::default();
        let original = reader.snapshot(&inv, 0).unwrap().2;
        // No release callback. Even a coherent sample cannot detect this.
        let stale = reader.snapshot(&inv, 0).unwrap().2;
        assert_eq!(stale["acquisition_id"], original["acquisition_id"]);
        assert_eq!(stale["tid"], 42);
        // Same rounded time, same task, but a new acquisition and cgroup.
        sequence.fetch_add(1, Ordering::SeqCst);
        reader.slot.store(1, Ordering::Relaxed);
        sequence.fetch_add(1, Ordering::SeqCst);
        let next = reader.snapshot(&inv, 0).unwrap().2;
        assert_ne!(next["acquisition_id"], original["acquisition_id"]);
        assert_eq!(next["kind"], "unmapped");
    }

    #[test]
    fn handoffs_never_mix_task_slot_or_generation() {
        let sequence = AtomicU64::new(2);
        let mut data = types::capture::default();
        let reader = unsafe { Reader::new(&sequence, &raw mut data) };
        let inv = Inventory::default();
        thread::scope(|scope| {
            let writer = scope.spawn(|| {
                for n in 2u64..=20_000 {
                    sequence.fetch_add(1, Ordering::SeqCst);
                    // Repeated timestamp and task on successive acquisitions.
                    reader.started.store(1, Ordering::Relaxed);
                    reader.task.store(n / 2, Ordering::Relaxed);
                    if n % 17 == 0 {
                        thread::yield_now();
                    }
                    reader.slot.store(n % 2, Ordering::Relaxed);
                    sequence.fetch_add(1, Ordering::SeqCst);
                }
            });
            loop {
                let done = writer.is_finished();
                let (_, state, row, _) = reader.snapshot(&inv, 0).unwrap();
                if state == "open" {
                    let n = row["acquisition_id"].as_u64().unwrap() / 2;
                    assert_eq!(row["tid"], n / 2);
                    assert_eq!(row["kind"], if n % 2 == 0 { "host" } else { "unmapped" });
                }
                if done {
                    assert_eq!(row["acquisition_id"], 40_000);
                    break;
                }
            }
        });
    }

    #[test]
    fn only_new_pairs_survive_wrap_and_the_counter_exposes_loss() {
        let sequence = AtomicU64::new(72);
        let mut data = types::capture::default();
        for n in 0..18 {
            let item = &mut data.recent[n % 16];
            item.acquisition_id = n as u64 * 4 + 2;
            item.slot = 1;
            item.started_ns = n as u64 * SECOND;
            item.ended_ns = item.started_ns + SECOND;
        }
        data.paired_count = 18;
        data.overwritten.count = 3;
        let reader = unsafe { Reader::new(&sequence, &raw mut data) };
        let inv = Inventory::default();
        let all = reader.snapshot(&inv, 0).unwrap().3;
        assert_eq!(all["count"], 18);
        assert_eq!(all["holds"][0]["acquisition_id"], 10);
        assert_eq!(all["errors"]["overwritten"], 3);
        let last = reader.snapshot(&inv, 17).unwrap().3;
        assert_eq!(last["holds"].as_array().unwrap().len(), 1);
        assert_eq!(last["holds"][0]["ended_ns"], 18 * SECOND);
        assert_eq!(reader.snapshot(&inv, 18).unwrap().3["holds"], json!([]));
    }

    #[test]
    fn refuses_wrong_deadline_and_bounds_payload() {
        let (sender, receiver) = UnixDatagram::pair().unwrap();
        let mut stream = Progress {
            fd: sender.as_raw_fd(),
            interval: SECOND / 4,
            sent: 0,
            dropped: 0,
        };
        assert!(!stream.extend(123));
        receiver.send(&123u64.to_be_bytes()).unwrap();
        assert!(stream.extend(123));
        receiver.send(&123u64.to_be_bytes()).unwrap();
        assert!(!stream.extend(124));
        let holds: Vec<_> = (0..16)
            .map(|id| json!({"id":id,"pad":"x".repeat(220)}))
            .collect();
        stream.send_tick(json!({"paired":{"count":16,"holds": holds}}));
        let mut buf = [0; 2049];
        let n = receiver.recv(&mut buf).unwrap();
        assert!(n <= 2048);
        let value: Value = serde_json::from_slice(&buf[..n]).unwrap();
        assert_eq!(value["paired"]["count"], 16);
        assert_eq!(
            value["paired"]["holds"].as_array().unwrap().last().unwrap()["id"],
            15
        );
    }

    #[test]
    fn full_or_closed_socket_drops_without_blocking() {
        let (sender, receiver) = UnixDatagram::pair().unwrap();
        let mut stream = Progress {
            fd: sender.as_raw_fd(),
            interval: 250_000_000,
            sent: 0,
            dropped: 0,
        };
        stream.send(&[0; 2049]);
        assert_eq!(stream.dropped, 1);
        for _ in 0..1000 {
            stream.send(&[0; 2048]);
        }
        assert!(stream.sent > 0 && stream.dropped > 1);
        drop(receiver);
        let drops = stream.dropped;
        stream.send(b"test");
        assert_eq!(stream.dropped, drops + 1);
        assert_eq!(stream.summary(300 * SECOND)["skipped"], 1199 - 1002);
    }
}
