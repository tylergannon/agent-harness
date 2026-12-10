# Rust CI portability

friction: The Codex fixture declared `/bin/sh` while using descriptor 16 redirections. Dash aborted before emitting events on Ubuntu. Use Bash explicitly for this fixture and validate through the OS matrix.

decision: The Claude integration test reached `Pending` from `resume` and then hit `Busy` from `close`. A concurrent process spawn can temporarily inherit a copy of the rejected resume's lock descriptor. Explicitly unlock this acquired lock before returning `Pending`. The native process never receives that acquisition.

friction: The downstream Codex cancellation test can also see `Busy` before `Pending` while a concurrent fork still holds a copy of the actual native lease. Follow the existing Claude test and wait briefly for `Pending`, asserting that every attempt refuses to resume. Preserve the production lease for unresolved native work.
