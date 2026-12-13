//! A small bounded worker pool that runs the *newest* job first (LIFO).
//! While the user scrolls, the latest requests are the ones on screen; the
//! oldest are dropped (their `on_drop` runs) once the queue is full.

use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex};

type Job = Box<dyn FnOnce() + Send>;

struct Entry {
    run: Job,
    on_drop: Job,
}

struct Shared {
    queue: Mutex<VecDeque<Entry>>,
    ready: Condvar,
    capacity: usize,
}

#[derive(Clone)]
pub struct Pool {
    shared: Arc<Shared>,
}

impl Pool {
    pub fn new(name: &str, workers: usize, capacity: usize) -> Self {
        let shared = Arc::new(Shared { queue: Mutex::new(VecDeque::new()), ready: Condvar::new(), capacity });
        for i in 0..workers.max(1) {
            let shared = Arc::clone(&shared);
            std::thread::Builder::new()
                .name(format!("{name}-{i}"))
                .spawn(move || loop {
                    let entry = {
                        let mut q = shared.queue.lock().expect("pool lock");
                        loop {
                            if let Some(e) = q.pop_back() {
                                break e;
                            }
                            q = shared.ready.wait(q).expect("pool lock");
                        }
                    };
                    (entry.run)();
                })
                .expect("spawn pool worker");
        }
        Self { shared }
    }

    /// Queue `run`. If the queue overflows, the oldest job is discarded and its `on_drop` is called.
    pub fn submit(&self, run: impl FnOnce() + Send + 'static, on_drop: impl FnOnce() + Send + 'static) {
        let dropped = {
            let mut q = self.shared.queue.lock().expect("pool lock");
            q.push_back(Entry { run: Box::new(run), on_drop: Box::new(on_drop) });
            if q.len() > self.shared.capacity {
                q.pop_front()
            } else {
                None
            }
        };
        self.shared.ready.notify_one();
        if let Some(old) = dropped {
            (old.on_drop)();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;
    use std::time::Duration;

    #[test]
    fn runs_jobs_and_drops_oldest_when_full() {
        let pool = Pool::new("t", 1, 2);
        let (gate_tx, gate_rx) = mpsc::channel::<()>();
        let (done_tx, done_rx) = mpsc::channel::<usize>();
        let dropped = Arc::new(AtomicUsize::new(0));

        // Block the only worker so later jobs queue up.
        pool.submit(move || { gate_rx.recv().ok(); }, || {});
        std::thread::sleep(Duration::from_millis(50));
        for i in 1..=4 {
            let tx = done_tx.clone();
            let d = Arc::clone(&dropped);
            pool.submit(move || tx.send(i).unwrap(), move || { d.fetch_add(1, Ordering::SeqCst); });
        }
        gate_tx.send(()).unwrap();
        let mut ran: Vec<usize> = (0..2).map(|_| done_rx.recv_timeout(Duration::from_secs(2)).unwrap()).collect();
        assert_eq!(dropped.load(Ordering::SeqCst), 2, "jobs 1 and 2 were dropped");
        assert_eq!(ran, vec![4, 3], "newest first");
        ran.clear();
    }
}
