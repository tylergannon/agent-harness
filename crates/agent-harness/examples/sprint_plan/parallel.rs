use std::collections::BTreeMap;
use std::thread;

use anyhow::{Result, bail};

/// Runs `work` concurrently across `items` on scoped threads, binding each
/// result to its lane ID regardless of completion order.
///
/// Always joins EVERY started worker thread before returning, even when an
/// earlier lane fails, and surfaces a lane-specific error if any lane failed.
pub(crate) fn parallel_map<I, T, F>(items: &[(String, I)], work: F) -> Result<BTreeMap<String, T>>
where
    I: Sync,
    T: Send,
    F: Fn(&str, &I) -> Result<T> + Sync,
{
    let work_ref = &work;
    let outcomes: Vec<(String, Result<T>)> = thread::scope(|scope| {
        let mut handles = Vec::with_capacity(items.len());
        for (lane_id, item) in items {
            let id = lane_id.as_str();
            let handle = scope.spawn(move || work_ref(id, item));
            handles.push((lane_id.clone(), handle));
        }

        // Join EVERY started worker before inspecting errors.
        let mut joined = Vec::with_capacity(handles.len());
        for (lane_id, handle) in handles {
            let outcome = match handle.join() {
                Ok(res) => res,
                Err(_) => Err(anyhow::anyhow!("lane {lane_id:?} panicked")),
            };
            joined.push((lane_id, outcome));
        }
        joined
    });

    let mut results = BTreeMap::new();
    let mut errors = Vec::new();
    for (lane_id, outcome) in outcomes {
        match outcome {
            Ok(value) => {
                results.insert(lane_id, value);
            }
            Err(err) => {
                errors.push(format!("lane {lane_id:?}: {err:#}"));
            }
        }
    }
    if !errors.is_empty() {
        bail!("parallel critique failed: {}", errors.join("; "));
    }
    Ok(results)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Barrier};
    use std::time::Duration;

    #[test]
    fn preserves_lane_attribution_under_out_of_order_completion() {
        let barrier = Arc::new(Barrier::new(2));
        let b1 = Arc::clone(&barrier);
        let items = vec![("claude".to_owned(), 2u64), ("codex".to_owned(), 1u64)];
        let results = parallel_map(&items, |lane, &val| {
            b1.wait();
            if lane == "claude" {
                thread::sleep(Duration::from_millis(30));
            }
            Ok(format!("{lane}:{val}"))
        })
        .expect("parallel ok");
        assert_eq!(results["claude"], "claude:2");
        assert_eq!(results["codex"], "codex:1");
    }

    #[test]
    fn joins_all_started_workers_even_when_one_lane_fails_first() {
        let slower_finished = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&slower_finished);
        let items = vec![("claude".to_owned(), true), ("codex".to_owned(), false)];
        let err = parallel_map(&items, |lane, &should_fail| {
            if should_fail {
                bail!("boom in critic");
            }
            thread::sleep(Duration::from_millis(40));
            flag.store(true, Ordering::SeqCst);
            Ok(lane.to_owned())
        })
        .expect_err("expected lane failure");
        assert!(
            slower_finished.load(Ordering::SeqCst),
            "parallel_map must join slower workers before returning error"
        );
        let msg = err.to_string();
        assert!(msg.contains("claude"), "{msg}");
        assert!(msg.contains("boom in critic"), "{msg}");
    }
}
