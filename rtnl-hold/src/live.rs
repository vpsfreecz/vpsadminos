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

pub struct Reader<'a> {
    sequence: &'a AtomicU64,
    task: &'a AtomicU64,
    started: &'a AtomicU64,
    slot: &'a AtomicU64,
}

impl<'a> Reader<'a> {
    // All four words must be aligned, mapped and accessed atomically while armed.
    pub unsafe fn new(sequence: &'a AtomicU64, owner: *mut types::owner) -> Self {
        Self {
            sequence,
            task: AtomicU64::from_ptr(&raw mut (*owner).pid_tgid),
            started: AtomicU64::from_ptr(&raw mut (*owner).started_ns),
            slot: AtomicU64::from_ptr(&raw mut (*owner).slot),
        }
    }

    fn snapshot(&self, inv: &Inventory) -> io::Result<(u64, &'static str, Value)> {
        for _ in 0..4 {
            let id = self.sequence.load(Ordering::Acquire);
            if id & 1 != 0 {
                continue;
            }
            let started = self.started.load(Ordering::Relaxed);
            let task = self.task.load(Ordering::Relaxed);
            let slot = self.slot.load(Ordering::Relaxed);
            let at = now()?;
            // Keep the timestamp and aligned loads inside the sequence checks.
            // On x86-64 BPF uses aligned stores between locked atomic adds.
            fence(Ordering::SeqCst);
            if self.sequence.load(Ordering::Relaxed) != id {
                continue;
            }
            if started == 0 {
                return Ok((at, "unobserved", Value::Null));
            }
            if let (Ok(mut owner), Some(age)) =
                (identity(inv, slot as usize), at.checked_sub(started))
            {
                owner["pid"] = (task >> 32).into();
                owner["tid"] = (task as u32).into();
                owner["acquisition_id"] = id.into();
                owner["started_ns"] = started.into();
                owner["age_ns"] = age.into();
                return Ok((at, "open", owner));
            }
        }
        Ok((now()?, "unavailable", Value::Null))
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

    pub fn sample(
        &mut self,
        reader: &Reader,
        inv: &Inventory,
        start: u64,
        end: u64,
        rounding: u64,
    ) {
        let mut next = start + self.interval;
        while next < end {
            if sleep_until(next).is_err() {
                break;
            }
            let Ok((at, observation, active)) = reader.snapshot(inv) else {
                break;
            };
            if at >= end || at < next {
                break;
            }
            // Advance directly to the current tick after a delayed wakeup.
            let tick = (at - start) / self.interval;
            let scheduled = start + tick * self.interval;
            next = scheduled + self.interval;
            let message = json!({
                "version": 1, "tick": tick, "start_ns": start, "scheduled_ns": scheduled,
                "sampled_ns": at, "rounding_ns": rounding, "observation": observation, "active": active
            });
            self.send(message.to_string().as_bytes());
        }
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
        let mut active = types::owner::default();
        let reader = unsafe { Reader::new(&sequence, &raw mut active) };
        let inv = Inventory::default();
        assert_eq!(reader.snapshot(&inv).unwrap().1, "unobserved");
        sequence.store(1, Ordering::SeqCst);
        assert_eq!(reader.snapshot(&inv).unwrap().1, "unavailable");
    }

    #[test]
    fn missed_unlock_can_repeat_a_stale_owner_until_the_next_acquisition() {
        let sequence = AtomicU64::new(2);
        let mut active = types::owner::default();
        active.started_ns = 1;
        active.pid_tgid = 42;
        let reader = unsafe { Reader::new(&sequence, &raw mut active) };
        let inv = Inventory::default();
        let original = reader.snapshot(&inv).unwrap().2;
        // No release callback. Even a coherent sample cannot detect this.
        let stale = reader.snapshot(&inv).unwrap().2;
        assert_eq!(stale["acquisition_id"], original["acquisition_id"]);
        assert_eq!(stale["tid"], 42);
        // Same rounded time, same task, but a new acquisition and cgroup.
        sequence.fetch_add(1, Ordering::SeqCst);
        reader.slot.store(1, Ordering::Relaxed);
        sequence.fetch_add(1, Ordering::SeqCst);
        let next = reader.snapshot(&inv).unwrap().2;
        assert_ne!(next["acquisition_id"], original["acquisition_id"]);
        assert_eq!(next["kind"], "unmapped");
    }

    #[test]
    fn handoffs_never_mix_task_slot_or_generation() {
        let sequence = AtomicU64::new(2);
        let mut active = types::owner::default();
        let reader = unsafe { Reader::new(&sequence, &raw mut active) };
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
                let (_, state, row) = reader.snapshot(&inv).unwrap();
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
