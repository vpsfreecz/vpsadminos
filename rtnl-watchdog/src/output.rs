// SPDX-License-Identifier: MIT
use crate::{
    config::Config,
    files::{self, Identity},
    invalid,
    state::{reason, Model, State},
    sys,
};
use std::{
    collections::VecDeque,
    io,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Condvar, Mutex,
    },
    thread::{self, JoinHandle},
    time::Duration,
};
pub const LINE_LIMIT: usize = 3072;
const RECORD_LIMIT: usize = 256;
const BYTE_LIMIT: usize = 1024 * 1024;
const PROBE_RESERVE: usize = 4;
const CONTROL_RESERVE: usize = 8;
const BATCH_PROBES: usize = 20;
const BATCH_NS: u64 = 20_000_000_000;
#[derive(Clone, Copy, PartialEq)]
pub enum Pool {
    Probe,
    Control,
}
struct Record {
    bytes: Vec<u8>,
    offset: usize,
    pool: Pool,
}
impl Record {
    fn write_with(
        &mut self,
        mut write: impl FnMut(&[u8]) -> io::Result<usize>,
    ) -> io::Result<bool> {
        match write(&self.bytes[self.offset..]) {
            Ok(0) => Err(io::Error::from(io::ErrorKind::WriteZero)),
            Ok(n) if n <= self.bytes.len() - self.offset => {
                self.offset += n;
                Ok(self.offset == self.bytes.len())
            }
            Ok(_) => Err(invalid("invalid sink count")),
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock
                ) =>
            {
                Ok(false)
            }
            Err(e) => Err(e),
        }
    }
}
// Keep the original FIFO charges until a batch is sealed. A partial probe
// must still be writable verbatim if a stall or control event intervenes.
#[derive(Default)]
struct Batch {
    records: Vec<Record>,
    boot: String,
    epoch: String,
    helper: u32,
    coverage: u64,
    first_sequence: u64,
    first_probe: u64,
    times: Vec<[u64; 5]>,
    first_ns: u64,
    started_receipt: u64,
}
impl Batch {
    fn accepts(
        &self,
        event: &'static str,
        m: &Model,
        helper: u32,
        now: u64,
        threshold: u64,
    ) -> bool {
        if m.evidence_paused || !m.latency_run.valid || m.error != 0 {
            return false;
        }
        if !self.records.is_empty()
            && (self.epoch != m.epoch
                || self.boot != m.boot
                || self.helper != helper
                || self.coverage != m.latency_run.coverage_started_ns
                || self.first_probe.checked_add(self.times.len() as u64) != Some(m.probe))
        {
            return false;
        }
        match (self.records.len() % 3, event) {
            (0, "dispatched") => m.state == State::Pending && m.dispatch == now,
            (1, "started") => m.state == State::Pending,
            (2, "completed") => {
                let elapsed = m.end.saturating_sub(m.start);
                m.state == State::Healthy
                    && elapsed < threshold
                    && elapsed <= m.latency_run.cutoff_ns
            }
            _ => false,
        }
    }
}

struct Slot {
    model: Option<Model>,
    events: VecDeque<Record>,
    batch: Batch,
    threshold_ns: u64,
    stop: bool,
    records: usize,
    bytes: usize,
    probe: usize,
    control: usize,
    sequence: u64,
    process_epoch: String,
}
impl Default for Slot {
    fn default() -> Self {
        Self {
            model: None,
            events: VecDeque::new(),
            batch: Batch::default(),
            threshold_ns: Config::default().threshold_ms * 1_000_000,
            stop: false,
            records: 0,
            bytes: 0,
            probe: 0,
            control: CONTROL_RESERVE,
            sequence: 0,
            process_epoch: String::new(),
        }
    }
}
impl Slot {
    fn flush_expired(&mut self, now: u64) {
        if !self.batch.records.is_empty() && now.saturating_sub(self.batch.first_ns) >= BATCH_NS {
            self.flush_batch();
        }
    }
    fn flush_batch(&mut self) {
        let mut batch = std::mem::take(&mut self.batch);
        let count = batch.times.len();
        if count > 0 {
            let header = serde_json::json!({
                "type":"probe_evidence_batch", "evidence_schema":1,
                "process_epoch":self.process_epoch, "epoch":batch.epoch, "boot_id":batch.boot,
                "observer_pid":std::process::id(), "helper_pid":batch.helper,
                "coverage_started_ns":batch.coverage,
                "first_event_sequence":batch.first_sequence, "first_probe":batch.first_probe,
                "times_ns":batch.times
            });
            let mut bytes = header.to_string().into_bytes();
            bytes.push(b'\n');
            // Fall back to the original records if the format ever grows.
            if bytes.len() <= LINE_LIMIT {
                for r in batch.records.drain(..3 * count) {
                    self.complete(&r);
                }
                self.bytes += bytes.len();
                self.records += 1;
                self.events.push_back(Record {
                    bytes,
                    offset: 0,
                    pool: Pool::Probe,
                });
            }
        }
        self.events.extend(batch.records);
    }
    fn enqueue(&mut self, record: Record, event: &'static str, m: &Model, helper: u32, now: u64) {
        self.flush_expired(now);
        if record.pool != Pool::Probe
            || !self.batch.accepts(event, m, helper, now, self.threshold_ns)
        {
            self.flush_batch();
            self.events.push_back(record);
            return;
        }
        let batch = &mut self.batch;
        if batch.records.is_empty() {
            batch.boot.clone_from(&m.boot);
            batch.epoch.clone_from(&m.epoch);
            batch.helper = helper;
            batch.coverage = m.latency_run.coverage_started_ns;
            batch.first_sequence = self.sequence;
            batch.first_probe = m.probe;
            batch.first_ns = now;
        }
        match event {
            "started" => batch.started_receipt = now,
            "completed" => {
                batch
                    .times
                    .push([m.dispatch, m.start, batch.started_receipt, m.end, now])
            }
            _ => (),
        }
        batch.records.push(record);
        if batch.times.len() == BATCH_PROBES {
            self.flush_batch();
        }
    }
    fn reserve_probe(&mut self, resuming: bool) -> bool {
        let extra = PROBE_RESERVE - self.probe;
        if self.control < if resuming { 8 } else { 7 }
            || self.records + self.probe + self.control + extra > RECORD_LIMIT
            || self.bytes + (self.probe + self.control + extra) * LINE_LIMIT > BYTE_LIMIT
        {
            return false;
        }
        self.probe += extra;
        true
    }
    fn complete(&mut self, record: &Record) {
        self.records -= 1;
        self.bytes -= record.bytes.len();
        if record.pool == Pool::Control {
            self.control += 1;
        }
    }
}
#[derive(Default)]
struct Shared {
    slot: Mutex<Slot>,
    changed: Condvar,
    failures: AtomicU64,
}
pub struct Output {
    shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
}
impl Output {
    pub fn start(c: &Config) -> io::Result<Self> {
        sys::nonblocking(1)?;
        let shared = Arc::new(Shared::default());
        shared.slot.lock().unwrap().threshold_ns = c.threshold_ms * 1_000_000;
        let own = Arc::clone(&shared);
        let c = c.clone();
        let worker = thread::Builder::new()
            .name("watchdog-output".into())
            .spawn(move || writer(own, c))?;
        Ok(Self {
            shared,
            worker: Some(worker),
        })
    }
    pub fn ready(&self, resuming: bool) -> bool {
        self.shared.slot.lock().unwrap().reserve_probe(resuming)
    }
    pub fn finish_probe(&self) {
        self.shared.slot.lock().unwrap().probe = 0;
    }
    pub fn submit(&self, m: &Model) {
        let mut slot = self.shared.slot.lock().unwrap();
        slot.flush_expired(m.observed);
        let mut model = m.clone();
        model.evidence_records = slot.records;
        model.evidence_bytes = slot.bytes;
        model.evidence_reserved = slot.probe + slot.control;
        model.evidence_failures = self.shared.failures.load(Ordering::Relaxed);
        slot.model = Some(model);
        self.shared.changed.notify_one();
    }
    pub fn event(
        &self,
        event: &'static str,
        m: &Model,
        helper: u32,
        now: u64,
        pool: Pool,
    ) -> io::Result<()> {
        let mut slot = self.shared.slot.lock().unwrap();
        if (if pool == Pool::Probe {
            slot.probe
        } else {
            slot.control
        }) == 0
        {
            return Err(invalid("evidence reservation missing"));
        }
        if slot.process_epoch.is_empty() {
            slot.process_epoch = m.epoch.clone();
        }
        let sequence = slot
            .sequence
            .checked_add(1)
            .ok_or_else(|| invalid("evidence sequence overflow"))?;
        let mut bytes = serde_json::to_vec(&serde_json::json!({
            "evidence_schema":1,"type":"probe_evidence","event":event,"event_sequence":sequence,
            "process_epoch":slot.process_epoch,"boot_id":m.boot,"epoch":m.epoch,
            "observer_pid":std::process::id(),"helper_pid":helper,"probe":m.probe,
            "dispatch_ns":m.dispatch,"started_ns":m.start,"completed_ns":m.end,
            "duration_ns":if m.end >= m.start && m.start != 0 { Some(m.end-m.start) } else { None },
            "received_monotonic_ns":now,"error_code":m.error,"reason":reason(m.error),
            "state":m.state.name(),"coverage_started_ns":m.latency_run.coverage_started_ns,
            "coverage_valid":m.latency_run.valid,"paused":m.evidence_paused
        }))?;
        bytes.push(b'\n');
        if bytes.len() > LINE_LIMIT {
            return Err(invalid("evidence record too large"));
        }
        if pool == Pool::Probe {
            slot.probe -= 1;
        } else {
            slot.control -= 1;
        }
        slot.sequence = sequence;
        slot.records += 1;
        slot.bytes += bytes.len();
        slot.enqueue(
            Record {
                bytes,
                offset: 0,
                pool,
            },
            event,
            m,
            helper,
            now,
        );
        self.shared.changed.notify_one();
        Ok(())
    }
    pub fn stop(mut self) -> io::Result<()> {
        {
            let mut slot = self.shared.slot.lock().unwrap();
            slot.flush_batch();
            slot.stop = true;
            slot.probe = 0;
            self.shared.changed.notify_one();
        }
        // A blocked local sink deliberately keeps graceful shutdown pending.
        self.worker
            .take()
            .unwrap()
            .join()
            .map_err(|_| invalid("output worker failed"))
    }
}
fn writer(shared: Arc<Shared>, c: Config) {
    let mut state: Option<Identity> = None;
    let mut metrics: Option<Identity> = None;
    let mut pending: Option<Record> = None;
    loop {
        let (model, done) = {
            let mut slot = shared.slot.lock().unwrap();
            if pending.is_none() && slot.events.is_empty() && slot.model.is_none() && !slot.stop {
                slot = shared.changed.wait(slot).unwrap();
            }
            if pending.is_none() {
                pending = slot.events.pop_front();
            }
            (
                slot.model.take(),
                slot.stop && pending.is_none() && slot.events.is_empty(),
            )
        }; // No stdout/filesystem I/O under the publication mutex.
        if let Some(m) = model {
            match m
                .json()
                .and_then(|b| files::write(&c.state_file, &b, 0o600, 0))
            {
                Ok(id) => state = Some(id),
                Err(_) => {
                    shared.failures.fetch_add(1, Ordering::Relaxed);
                }
            }
            match m
                .metrics(shared.failures.load(Ordering::Relaxed))
                .and_then(|b| files::write(&c.metrics_file, &b, 0o644, 0))
            {
                Ok(id) => metrics = Some(id),
                Err(_) => {
                    shared.failures.fetch_add(1, Ordering::Relaxed);
                }
            }
        }
        if done {
            break;
        }
        if let Some(record) = pending.as_mut() {
            match record.write_with(sys::write_status) {
                Ok(true) => {
                    let mut slot = shared.slot.lock().unwrap();
                    slot.complete(record);
                    pending = None;
                    shared.changed.notify_all();
                }
                Ok(false) => (),
                Err(_) => {
                    shared.failures.fetch_add(1, Ordering::Relaxed);
                }
            }
            if pending.is_some() {
                let slot = shared.slot.lock().unwrap();
                let _ = shared
                    .changed
                    .wait_timeout(slot, Duration::from_millis(10))
                    .unwrap();
            }
        }
    }
    files::remove(&c.state_file, state, 0);
    files::remove(&c.metrics_file, metrics, 0);
}
#[cfg(test)]
mod tests {
    use super::*;
    fn output() -> Output {
        Output {
            shared: Arc::new(Shared::default()),
            worker: None,
        }
    }
    fn model() -> Model {
        Model::new("01234567-89ab-cdef-0123-456789abcdef", "output").unwrap()
    }
    fn start(o: &Output, m: &mut Model, now: u64) {
        assert!(o.ready(false));
        m.latency_run.valid = true;
        m.probe += 1;
        m.error = 0;
        m.state = State::Pending;
        m.dispatch = now;
        m.start = 0;
        m.end = 0;
        o.event("dispatched", m, 23, now, Pool::Probe).unwrap();
        m.start = now + 1;
        o.event("started", m, 23, now + 3, Pool::Probe).unwrap();
    }
    fn finish(o: &Output, m: &mut Model, elapsed: u64) {
        m.end = m.start + elapsed;
        m.state = if m.error == 0 {
            State::Healthy
        } else {
            State::Error
        };
        o.event("completed", m, 23, m.end + 4, Pool::Probe).unwrap();
        o.finish_probe();
    }
    fn read(o: &Output) -> Vec<serde_json::Value> {
        let slot = o.shared.slot.lock().unwrap();
        assert_eq!(slot.records, slot.events.len() + slot.batch.records.len());
        assert_eq!(
            slot.bytes,
            slot.events
                .iter()
                .chain(&slot.batch.records)
                .map(|r| r.bytes.len())
                .sum::<usize>()
        );
        slot.events
            .iter()
            .map(|r| {
                assert!(r.bytes.len() <= LINE_LIMIT);
                serde_json::from_slice(&r.bytes).unwrap()
            })
            .collect()
    }
    #[test]
    fn healthy_batch_preserves_wide_timestamps_and_logical_sequence() {
        let o = output();
        let mut m = Model::new("01234567-89ab-cdef-0123-456789abcdef", &"e".repeat(95)).unwrap();
        let base = u64::MAX - 1000;
        m.latency_run.coverage_started_ns = base - 1;
        m.probe = base;
        let mut expected = Vec::new();
        for i in 0..BATCH_PROBES as u64 {
            assert!(read(&o).is_empty());
            let t = base + 10 * i;
            start(&o, &mut m, t);
            finish(&o, &mut m, 1);
            expected.push([t, t + 1, t + 3, t + 2, t + 6]);
        }
        let rows = read(&o);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["type"], "probe_evidence_batch");
        assert_eq!(rows[0]["times_ns"], serde_json::json!(expected));
        assert_eq!(rows[0]["first_event_sequence"], 1);
        assert_eq!(rows[0]["first_probe"], base + 1);
        o.event("observer_stopping", &m, 23, u64::MAX, Pool::Control)
            .unwrap();
        assert_eq!(read(&o)[1]["event_sequence"], BATCH_PROBES * 3 + 1);
    }
    #[test]
    fn distress_flushes_prior_batch_and_pending_probe_before_completion() {
        let o = output();
        let mut m = model();
        start(&o, &mut m, 10);
        finish(&o, &mut m, 7);
        start(&o, &mut m, 40);
        assert!(read(&o).is_empty());
        m.state = State::Distressed;
        o.event("distressed", &m, 23, 1_000_000_041, Pool::Control)
            .unwrap();
        let rows = read(&o);
        assert_eq!(rows.len(), 4);
        assert_eq!(
            rows[0]["times_ns"],
            serde_json::json!([[10, 11, 13, 18, 22]])
        );
        assert_eq!(rows[1]["event"], "dispatched");
        assert_eq!(rows[2]["event"], "started");
        assert_eq!(rows[3]["event"], "distressed");
        finish(&o, &mut m, 1_500_000_000);
        assert_eq!(read(&o)[4]["event_sequence"], 7);
    }
    #[test]
    fn slow_error_and_discontinuous_probes_are_immediate() {
        for case in ["latency", "threshold", "error", "coverage", "epoch"] {
            let o = output();
            let mut m = model();
            start(&o, &mut m, 1);
            finish(&o, &mut m, 10);
            start(&o, &mut m, 100);
            match case {
                "latency" => m.latency_run.cutoff_ns = 9,
                "threshold" => o.shared.slot.lock().unwrap().threshold_ns = 10,
                "error" => m.fail(3),
                "coverage" => m.latency_run.coverage_started_ns = 101,
                "epoch" => m.epoch = "other".into(),
                _ => unreachable!(),
            }
            finish(&o, &mut m, 10);
            let rows = read(&o);
            assert_eq!(rows.len(), 4, "{case}");
            assert_eq!(rows[0]["times_ns"].as_array().unwrap().len(), 1);
            assert_eq!(rows[3]["event"], "completed");
        }
    }
    #[test]
    fn heartbeat_and_graceful_stop_seal_short_batches() {
        let mut o = output();
        o.worker = Some(thread::spawn(|| {}));
        let mut m = model();
        start(&o, &mut m, 1);
        finish(&o, &mut m, 10);
        m.observed = BATCH_NS;
        o.submit(&m);
        assert!(read(&o).is_empty());
        m.observed += 1;
        o.submit(&m);
        assert_eq!(read(&o).len(), 1);
        start(&o, &mut m, BATCH_NS + 5);
        finish(&o, &mut m, 10);
        let shared = o.shared.clone();
        o.stop().unwrap();
        let slot = shared.slot.lock().unwrap();
        assert_eq!(slot.events.len(), 2);
        assert!(slot.batch.records.is_empty());
    }
    #[test]
    fn fifo_retains_every_fast_slow_completion_and_bounded_reservations() {
        let o = output();
        let mut m = model();
        for i in 1..=100 {
            assert!(o.ready(false));
            m.probe = i;
            m.start = i;
            m.end = i + if i % 2 == 0 { 2_000_000_000 } else { 1 };
            o.event("completed", &m, 1, i, Pool::Probe).unwrap();
            o.finish_probe();
            o.submit(&m);
        }
        let s = o.shared.slot.lock().unwrap();
        assert_eq!(s.events.len(), 100);
        assert_eq!(s.records, 100);
        for (i, r) in s.events.iter().enumerate() {
            let v: serde_json::Value = serde_json::from_slice(&r.bytes).unwrap();
            assert_eq!(v["probe"], i + 1);
            assert_eq!(v["event_sequence"], i + 1);
            assert!(r.bytes.len() <= LINE_LIMIT);
        }
        assert_eq!(s.model.as_ref().unwrap().probe, 100);
    }
    #[test]
    fn backpressure_can_seal_a_partial_batch_without_new_capacity() {
        let o = output();
        let mut m = model();
        for i in 1..=240 {
            assert!(o.ready(false));
            o.event("completed", &m, 23, i, Pool::Probe).unwrap();
            o.finish_probe();
        }
        start(&o, &mut m, 300);
        finish(&o, &mut m, 10);
        start(&o, &mut m, 400);
        finish(&o, &mut m, 10);
        assert!(!o.ready(false));
        m.pause_evidence(true, 450);
        o.event("evidence_paused", &m, 23, 450, Pool::Control)
            .unwrap();
        let rows = read(&o);
        assert_eq!(rows.len(), 242);
        assert_eq!(rows[240]["times_ns"].as_array().unwrap().len(), 2);
        assert_eq!(rows[241]["event"], "evidence_paused");
        assert_eq!(rows[241]["event_sequence"], 247);
    }
    #[test]
    fn full_queue_stops_probe_admission_but_preserves_control_and_terminal_capacity() {
        let o = output();
        let m = model();
        let mut count = 0;
        while o.ready(false) {
            o.event("started", &m, 1, 1, Pool::Probe).unwrap();
            count += 1;
        }
        assert!(count > 200);
        o.event("paused", &m, 1, 1, Pool::Control).unwrap();
        o.event("completed", &m, 1, 1, Pool::Probe).unwrap();
        o.event("shutdown", &m, 1, 1, Pool::Control).unwrap();
        let s = o.shared.slot.lock().unwrap();
        assert!(s.records + s.probe + s.control <= RECORD_LIMIT);
        assert!(s.bytes + (s.probe + s.control) * LINE_LIMIT <= BYTE_LIMIT);
    }
    #[test]
    fn partial_eagain_error_and_retry_preserve_exact_offset_and_bytes() {
        let mut r = Record {
            bytes: b"ordered record\n".to_vec(),
            offset: 0,
            pool: Pool::Probe,
        };
        let mut got = Vec::new();
        assert!(!r
            .write_with(|b| {
                got.extend_from_slice(&b[..3]);
                Ok(3)
            })
            .unwrap());
        assert_eq!(r.offset, 3);
        assert!(!r
            .write_with(|_| Err(io::ErrorKind::WouldBlock.into()))
            .unwrap());
        assert!(!r
            .write_with(|_| Err(io::ErrorKind::Interrupted.into()))
            .unwrap());
        assert!(r
            .write_with(|_| Err(io::ErrorKind::BrokenPipe.into()))
            .is_err());
        assert_eq!(r.offset, 3);
        assert!(r
            .write_with(|b| {
                got.extend_from_slice(b);
                Ok(b.len())
            })
            .unwrap());
        assert_eq!(got, b"ordered record\n");
    }
    #[test]
    fn real_blocked_nonblocking_pipe_retains_head_until_sink_accepts() {
        use std::io::{Read, Write};
        let (mut read, mut write) = sys::test_pipe();
        let filler = [b'x'; 4096];
        loop {
            match write.write(&filler) {
                Ok(_) => (),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) => panic!("{e}"),
            }
        }
        let mut record = Record {
            bytes: b"exact completion\n".to_vec(),
            offset: 0,
            pool: Pool::Probe,
        };
        assert!(!record.write_with(|b| write.write(b)).unwrap());
        assert_eq!(record.offset, 0);
        let mut scratch = [0; 8192];
        loop {
            match read.read(&mut scratch) {
                Ok(0) => panic!("unexpected EOF"),
                Ok(_) => (),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) => panic!("{e}"),
            }
        }
        assert!(record.write_with(|b| write.write(b)).unwrap());
        let n = read.read(&mut scratch).unwrap();
        assert_eq!(&scratch[..n], b"exact completion\n");
    }
    #[test]
    fn widest_fixed_record_fits_and_control_reserve_survives_pause_terminal_shutdown() {
        let o = output();
        let mut m = Model::new("01234567-89ab-cdef-0123-456789abcdef", &"e".repeat(95)).unwrap();
        m.probe = u64::MAX;
        m.dispatch = u64::MAX;
        m.start = 1;
        m.end = u64::MAX;
        m.latency_run.coverage_started_ns = u64::MAX;
        assert!(o.ready(false));
        o.event("completed", &m, u32::MAX, u64::MAX, Pool::Probe)
            .unwrap();
        for event in [
            "observer_started",
            "coverage_lost",
            "helper_reaped",
            "helper_started",
            "evidence_paused",
            "helper_uncertain",
            "helper_reaped",
            "observer_stopping",
        ] {
            o.event(event, &m, u32::MAX, u64::MAX, Pool::Control)
                .unwrap();
        }
        let s = o.shared.slot.lock().unwrap();
        for r in &s.events {
            assert!(r.bytes.len() <= LINE_LIMIT);
        }
        assert!(!s.events.is_empty());
        assert_eq!(s.control, 0);
    }
    #[test]
    fn writer_owned_payload_remains_counted_until_complete() {
        let o = output();
        let m = model();
        assert!(o.ready(false));
        o.event("completed", &m, 1, 1, Pool::Probe).unwrap();
        let mut s = o.shared.slot.lock().unwrap();
        let r = s.events.pop_front().unwrap();
        assert_eq!(s.records, 1);
        assert_eq!(s.bytes, r.bytes.len());
        s.complete(&r);
        assert_eq!(s.records, 0);
        assert_eq!(s.bytes, 0);
    }
}
