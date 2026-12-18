//! Parallel child scopes for independent workflow steps.

use std::panic::{self, AssertUnwindSafe};
use std::sync::mpsc;
use std::thread;

use super::Scope;
use crate::turn::CancelToken;

/// A pending parallel run created by [`Scope::fan_out`].
///
/// Each item runs in its own child scope on a scoped thread, so items and
/// the callback can borrow local data. [`FanOut::run`] returns the
/// callback's values directly: an `Err` is one value like any other.
#[must_use = "a fan-out does nothing until `run` is called"]
pub struct FanOut<'a, I, T> {
    scope: &'a Scope,
    name: String,
    items: I,
    limit: usize,
    until: Option<Predicate<'a, T>>,
}

type Predicate<'a, T> = Box<dyn FnMut(&[T]) -> bool + 'a>;

impl Scope {
    /// Prepares to run one child scope per item of `items`, in parallel.
    ///
    /// Each child is named `<name>/<index>`, inherits a snapshot of this
    /// scope's bindings, keeps its own writes local and shares the working
    /// directory. Without [`FanOut::concurrency`], every item may run at once.
    ///
    /// ```no_run
    /// # use agent_harness::workflow::{Error, Scope};
    /// # fn demo(cx: &Scope, reviewers: &[String]) {
    /// let review = |cx: Scope, who: &String| -> Result<String, Error> { Ok(who.clone()) };
    /// let all = cx.fan_out("reviews", reviewers).run(review);
    ///
    /// let enough = |done: &[Result<String, Error>]| done.iter().filter(|r| r.is_ok()).count() >= 2;
    /// let sample = cx.fan_out("reviews", reviewers).concurrency(3).until(enough).run(review);
    /// # }
    /// ```
    pub fn fan_out<I: IntoIterator, T>(
        &self,
        name: impl Into<String>,
        items: I,
    ) -> FanOut<'_, I, T> {
        FanOut {
            scope: self,
            name: name.into(),
            items,
            limit: usize::MAX,
            until: None,
        }
    }
}

impl<'a, I, T> FanOut<'a, I, T>
where
    I: IntoIterator,
    I::Item: Send,
    T: Send,
{
    /// Runs at most `limit` callbacks at once. A finished callback frees its
    /// slot for the next item immediately.
    ///
    /// # Panics
    ///
    /// Panics if `limit` is zero, before any item is dispatched.
    pub fn concurrency(mut self, limit: usize) -> Self {
        assert!(limit > 0, "fan_out concurrency must be positive");
        self.limit = limit;
        self
    }

    /// Stops as soon as `stop` returns true.
    ///
    /// The coordinator calls `stop` once per accepted value with all values
    /// accepted so far, before dispatching another item. On a match it stops
    /// dispatching, cancels the group and joins every worker. Already dispatched
    /// callbacks may still start. Their later results are discarded.
    pub fn until(mut self, stop: impl FnMut(&[T]) -> bool + 'a) -> Self {
        self.until = Some(Box::new(stop));
        self
    }

    /// Calls `work(child_scope, item)` once per dispatched item and joins
    /// every worker before returning. The values are in no particular order.
    ///
    /// When all items finish without a match, every value is returned. When
    /// [`FanOut::until`] matches, the values are exactly the slice it saw.
    /// When an enclosing fan-out cancels this one, they are the values
    /// accepted before cancellation.
    ///
    /// # Panics
    ///
    /// A panic in `work` or the predicate cancels the group and propagates
    /// once every worker has been joined.
    pub fn run<F>(self, work: F) -> Vec<T>
    where
        F: Fn(Scope, I::Item) -> T + Sync,
    {
        let FanOut {
            scope,
            name,
            items,
            limit,
            mut until,
        } = self;
        let group = scope.cancel.child();
        let (work, group_ref) = (&work, &group);
        let mut accepted = Vec::new();
        let mut failure = None;

        thread::scope(|s| {
            let (tx, rx) = mpsc::channel();
            let mut items = items.into_iter().enumerate();
            // Declared last so a panic here cancels the group before the
            // iterator drops and the scope joins the workers.
            let _cancel = CancelOnUnwind(&group);
            let mut exhausted = false;
            let mut active = 0usize;
            loop {
                let message = if !group.is_cancelled() && !exhausted && active < limit {
                    rx.try_recv().ok()
                } else if active > 0 {
                    Some(rx.recv().expect("the coordinator keeps a sender"))
                } else {
                    break;
                };
                let Some(outcome) = message else {
                    let Some((index, item)) = items.next() else {
                        exhausted = true;
                        continue;
                    };
                    let mut cx = scope.child(format!("{name}/{index}"));
                    cx.cancel = group.clone();
                    let tx = tx.clone();
                    // Serialize dispatch with cancellation under the group's lock.
                    let spawned = group.unless_cancelled(|| {
                        s.spawn(move || {
                            let outcome = panic::catch_unwind(AssertUnwindSafe(|| work(cx, item)));
                            if outcome.is_err() {
                                group_ref.cancel();
                            }
                            let _ = tx.send(outcome);
                        })
                    });
                    active += usize::from(spawned.is_some());
                    continue;
                };
                active -= 1;
                match outcome {
                    // The worker already cancelled the group.
                    Err(payload) => {
                        failure.get_or_insert(payload);
                    }
                    // Values after a stop or an enclosing cancellation are discarded.
                    Ok(value) if !group.is_cancelled() => {
                        accepted.push(value);
                        if until.as_mut().is_some_and(|stop| stop(&accepted)) {
                            group.cancel();
                        }
                    }
                    _ => {}
                }
            }
        });

        if let Some(payload) = failure {
            panic::resume_unwind(payload);
        }
        if scope.debug {
            eprintln!(
                "[workflow:{}] fan_out {name}: {} value(s){}",
                scope.name,
                accepted.len(),
                if group.is_cancelled() {
                    ", stopped"
                } else {
                    ""
                }
            );
        }
        accepted
    }
}

struct CancelOnUnwind<'a>(&'a CancelToken);

impl Drop for CancelOnUnwind<'_> {
    fn drop(&mut self) {
        if thread::panicking() {
            self.0.cancel();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Condvar, Mutex};
    use std::time::{Duration, Instant};

    use crate::session::Store;

    const WAIT: Duration = Duration::from_secs(10);

    fn scope() -> (tempfile::TempDir, Scope) {
        let dir = tempfile::tempdir().expect("tempdir");
        let cx = Scope::new(Store::new(dir.path()), dir.path(), false);
        (dir, cx)
    }

    /// A counter that workers can wait on, with a bounded wait.
    #[derive(Default)]
    struct Gate(Mutex<usize>, Condvar);

    impl Gate {
        fn bump(&self) {
            *self.0.lock().expect("gate") += 1;
            self.1.notify_all();
        }

        fn wait_for(&self, n: usize) {
            assert!(self.reached(n), "timed out waiting for {n}");
        }

        /// Waits for `n`, returning false on timeout.
        fn reached(&self, n: usize) -> bool {
            let guard = self.0.lock().expect("gate");
            let (guard, _) = self
                .1
                .wait_timeout_while(guard, WAIT, |count| *count < n)
                .expect("gate");
            *guard >= n
        }
    }

    fn wait_cancelled(cx: &Scope) {
        let deadline = Instant::now() + WAIT;
        while !cx.is_cancelled() {
            assert!(Instant::now() < deadline, "never cancelled");
            thread::sleep(Duration::from_millis(1));
        }
    }

    #[test]
    fn overlaps_and_isolates_bindings() {
        let (_dir, mut cx) = scope();
        cx.set("shared", &"parent").expect("set");
        let names = vec!["a".to_owned(), "b".to_owned(), "c".to_owned()];
        let started = Gate::default();

        let mut values = cx.fan_out("items", &names).run(|mut cx, name| {
            started.bump();
            started.wait_for(names.len());
            cx.set("item", name).expect("set");
            let prompt = cx.render_prompt("x");
            assert!(prompt.contains("## shared\n\nparent"), "{prompt}");
            assert!(prompt.contains(&format!("## item\n\n{name}")), "{prompt}");
            format!("{}={name}", cx.name)
        });

        values.sort();
        assert_eq!(
            values,
            ["root/items/0=a", "root/items/1=b", "root/items/2=c"]
        );
        assert_eq!(cx.bindings.len(), 1, "children never write to the parent");
    }

    #[test]
    fn a_free_slot_starts_the_next_item_without_waiting_for_the_batch() {
        let (_dir, cx) = scope();
        let (first, started) = (Gate::default(), Gate::default());
        let (active, peak) = (AtomicUsize::new(0), AtomicUsize::new(0));
        let mut values = cx.fan_out("bounded", 0..4).concurrency(2).run(|_, i| {
            let now = active.fetch_add(1, Ordering::SeqCst) + 1;
            peak.fetch_max(now, Ordering::SeqCst);
            started.bump();
            match i {
                0 => {
                    first.bump();
                    // Item 2 can start only in the slot item 1 freed.
                    started.wait_for(3);
                }
                // Items 0 and 1 overlap even if item 0 starts late.
                1 => first.wait_for(1),
                _ => {}
            }
            active.fetch_sub(1, Ordering::SeqCst);
            i
        });
        values.sort_unstable();
        assert_eq!(values, [0, 1, 2, 3]);
        assert_eq!(peak.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn dispatches_nothing_after_a_match() {
        let (_dir, cx) = scope();
        let calls = AtomicUsize::new(0);
        let values = cx
            .fan_out("stop", 0..10)
            .concurrency(1)
            .until(|done: &[usize]| done.len() == 2)
            .run(|_, i| {
                calls.fetch_add(1, Ordering::SeqCst);
                i
            });
        assert_eq!(values, [0, 1]);
        assert_eq!(calls.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn returns_exactly_the_values_the_predicate_saw() {
        let (_dir, cx) = scope();
        let (entered, seen) = (Gate::default(), Gate::default());
        let late_finished = AtomicBool::new(false);
        let mut saw = Vec::new();
        let values = cx
            .fan_out("quorum", 0..4)
            .until(|done: &[Result<usize, String>]| {
                saw = done.to_vec();
                seen.bump();
                done.iter().filter(|r| r.is_ok()).count() >= 2
            })
            .run(|cx, i| {
                entered.bump();
                if i == 3 {
                    // A success that arrives only after the cutoff is lost.
                    wait_cancelled(&cx);
                    late_finished.store(true, Ordering::SeqCst);
                    return Ok(i);
                }
                // Nothing returns until the late item is running.
                entered.wait_for(4);
                seen.wait_for(i);
                if i == 0 {
                    Err("failed".to_owned())
                } else {
                    Ok(i)
                }
            });
        assert_eq!(values, saw);
        assert_eq!(values, [Err("failed".to_owned()), Ok(1), Ok(2)]);
        assert!(late_finished.load(Ordering::SeqCst), "joined before return");
    }

    #[test]
    fn an_unmet_quorum_returns_every_value() {
        let (_dir, cx) = scope();
        let mut checks = 0;
        let mut values = cx
            .fan_out("unmet", [Err(0), Ok(1), Err(2)])
            .until(|done: &[Result<i32, i32>]| {
                checks += 1;
                done.iter().filter(|r| r.is_ok()).count() >= 2
            })
            .run(|_, r| r);
        values.sort();
        assert_eq!(values, [Ok(1), Err(0), Err(2)]);
        assert_eq!(checks, 3);
    }

    #[test]
    fn empty_input_never_calls_the_predicate() {
        let (_dir, cx) = scope();
        let values = cx
            .fan_out("none", Vec::<u8>::new())
            .until(|_: &[u8]| panic!("no values"))
            .run(|_, x| x);
        assert!(values.is_empty());
    }

    #[test]
    fn zero_concurrency_panics_before_dispatch() {
        let (_dir, cx) = scope();
        let called = AtomicBool::new(false);
        let outcome = panic::catch_unwind(AssertUnwindSafe(|| {
            cx.fan_out("zero", [1]).concurrency(0).run(|_, x| {
                called.store(true, Ordering::SeqCst);
                x
            })
        }));
        assert!(outcome.is_err());
        assert!(!called.load(Ordering::SeqCst));
    }

    /// Yields `0..3`. The third `next` and the drop wait until a worker
    /// has observed cancellation, recording a timeout in `late`.
    struct Items<'a> {
        next: usize,
        iterating: &'a Gate,
        cancelled: &'a Gate,
        late: &'a AtomicBool,
    }

    impl Iterator for Items<'_> {
        type Item = usize;

        fn next(&mut self) -> Option<usize> {
            let n = self.next;
            self.next += 1;
            if n == 2 {
                self.iterating.bump();
                if !self.cancelled.reached(1) {
                    self.late.store(true, Ordering::SeqCst);
                }
            }
            (n < 3).then_some(n)
        }
    }

    impl Drop for Items<'_> {
        fn drop(&mut self) {
            if !self.cancelled.reached(1) {
                self.late.store(true, Ordering::SeqCst);
            }
        }
    }

    #[test]
    fn a_panic_cancels_and_joins_the_group_before_propagating() {
        let (_dir, cx) = scope();
        for predicate_panics in [false, true] {
            let (iterating, cancelled) = (Gate::default(), Gate::default());
            let (late, dispatched) = (AtomicBool::new(false), AtomicBool::new(false));
            let items = Items {
                next: 0,
                iterating: &iterating,
                cancelled: &cancelled,
                late: &late,
            };
            // A worker panics while the coordinator waits in `next`; the
            // predicate panics while the coordinator waits for results.
            let limit = if predicate_panics { 2 } else { 3 };
            let outcome = panic::catch_unwind(AssertUnwindSafe(|| {
                cx.fan_out("panic", items)
                    .concurrency(limit)
                    .until(|_: &[usize]| panic!("predicate bug"))
                    .run(|cx, i| {
                        match i {
                            0 if !predicate_panics => {
                                iterating.wait_for(1);
                                panic!("worker bug");
                            }
                            1 => {
                                wait_cancelled(&cx);
                                cancelled.bump();
                            }
                            2 => dispatched.store(true, Ordering::SeqCst),
                            _ => {}
                        }
                        i
                    })
            }));
            let payload = outcome.expect_err("panic propagates");
            let expected = if predicate_panics {
                "predicate bug"
            } else {
                "worker bug"
            };
            assert_eq!(payload.downcast_ref::<&str>(), Some(&expected));
            assert!(!late.load(Ordering::SeqCst), "cancelled before waiting");
            assert!(
                !dispatched.load(Ordering::SeqCst),
                "no dispatch after a panic"
            );
            assert!(!cx.is_cancelled());
        }
    }

    #[test]
    fn stopping_a_group_cancels_nested_groups_but_not_the_parent() {
        let (_dir, cx) = scope();
        let nested_started = Gate::default();
        let nested_values = Mutex::new(None);
        let values = cx
            .fan_out("outer", ["nested", "winner"])
            .until(|done: &[&str]| done.contains(&"winner"))
            .run(|cx, which| {
                if which == "winner" {
                    // Item 0 is accepted and item 1 is running.
                    nested_started.wait_for(2);
                    return which;
                }
                let inner = cx.fan_out("inner", 0..2).until(|_: &[usize]| {
                    nested_started.bump();
                    false
                });
                let inner = inner.run(|cx, i| {
                    if i == 0 {
                        return i;
                    }
                    nested_started.bump();
                    wait_cancelled(&cx);
                    i
                });
                *nested_values.lock().expect("values") = Some(inner);
                which
            });
        assert_eq!(values, ["winner"]);
        // The inner group keeps what it accepted before the cancellation.
        assert_eq!(*nested_values.lock().expect("values"), Some(vec![0]));
        assert!(!cx.is_cancelled());
        let mut after = cx
            .fan_out("after", 0..2)
            .run(|cx, i| (i, cx.is_cancelled()));
        after.sort_unstable();
        assert_eq!(after, [(0, false), (1, false)]);
    }

    #[test]
    fn an_item_yielded_after_cancellation_is_not_dispatched() {
        let (_dir, cx) = scope();
        let ready = std::sync::Barrier::new(2);
        let dispatched = AtomicBool::new(false);
        let values = cx
            .fan_out("outer", 0..2)
            .until(|_: &[usize]| true)
            .run(|lane, i| {
                if i == 1 {
                    ready.wait();
                    return i;
                }
                let (tx, rx) = mpsc::channel();
                // `next` yields item 1 only once the group's first worker
                // has observed cancellation.
                let items = (0..2).inspect(|&n| {
                    if n == 1 {
                        ready.wait();
                        rx.recv_timeout(WAIT).expect("cancelled");
                    }
                });
                lane.fan_out("nested", items).run(|inner, n| {
                    if n == 0 {
                        wait_cancelled(&inner);
                        tx.send(()).expect("send");
                    } else {
                        dispatched.store(true, Ordering::SeqCst);
                    }
                });
                i
            });
        assert_eq!(values, [1]);
        assert!(!dispatched.load(Ordering::SeqCst));
    }

    #[test]
    fn exhaustive_completion_leaves_returned_scopes_usable() {
        let (_dir, cx) = scope();
        let scopes = cx.fan_out("keep", 0..2).run(|cx, _| cx);
        assert!(scopes.iter().all(|cx| !cx.is_cancelled()));
    }
}
