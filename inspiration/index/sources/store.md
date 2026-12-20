# Persist and recover a private session directory

- Start with state root selection, then trace `createSession`, the running checkpoint and settlement to idle. The example reads the checkpoint back from disk. `src/store.zig:L471-L491` `tests/store_test.zig:L280-L313` `tests/store_test.zig:L357-L384`
- Inspect the version 2 record, active turn, last outcome and event wrapper. Limits are 1 MiB per session record, 32 MiB per event line and 4 KiB per reason. `src/store.zig:L43-L77` `src/store.zig:L79-L131`
- For directory and file confinement, check ownership, private modes, single links, no-follow opens and inode comparisons. Creation uses 0700 directories and 0600 files. `src/store.zig:L1-L8` `src/store.zig:L233-L246` `src/store.zig:L364-L393` `tests/store_test.zig:575`
- Diagnose `SessionBusy` at the exclusive `owner.lock` acquisition. Under lock, open cleans stale temporary files and checks record size, version and identity. `src/store.zig:L702-L732` `src/store.zig:L746-L761` `src/store.zig:L1217-L1258` `tests/store_test.zig:463`
- Check identity and acceptance writes separately. The low-level test appends a binding event first. The archived session sink persists identity before appending the event. `src/store.zig:L921-L962` `tests/store_test.zig:L318-L325` `src/session.zig:L1203-L1254`
- Repair a torn JSONL tail by scanning backward to the last newline, truncating and syncing before positional append. This checks framing only. `src/store.zig:L978-L1001` `src/store.zig:L1268-L1309` `tests/store_test.zig:737`
- Inspect `settleTurn` for usage merging, monotonic acceptance and the record arena swap. Event sync failure sets a warning. A failed atomic checkpoint leaves memory uncertain. `src/store.zig:L1041-L1078` `src/store.zig:L1080-L1097`
- A free lock with a running record triggers durable `crashed_owner` recovery. Resume refuses replay, while inspect and close remain available. `src/store.zig:L794-L807` `src/store.zig:L1145-L1169` `tests/store_test.zig:L847-L881`
