# Workflow API design review

- The linked design treated scope mainly as inherited prompt data. Gimbal's named scope also runs a body and observes its return. In sprint planning that boundary can cover the model call, draft validation, and staging together.
- The current sprint planning skill redirects worker stdout into Markdown. Progress written there would become part of a deliverable. The harness already uses stderr for turn diagnostics and exposes native progress to Rust callers.
- Council resumes an expert session across two phases. This is a reason to preserve access to existing session handles and reports, independent of whether a compiled workflow can resume after process exit.
