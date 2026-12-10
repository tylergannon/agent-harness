# Workflow API design review

- The linked design treated scope mainly as inherited prompt data. Gimbal's named scope also runs a body and observes its return. In sprint planning that boundary can cover the model call, draft validation, and staging together.
- User direction: a compiled subcommand replaces the sprint planning skill. Its old stdout redirection let the coordinator collect each independent draft and pass it to critique. Preserve that handoff through ordinary return values. The subcommand owns publication and presentation. The old stream convention imposes no requirement on either.
- User direction: the immediate caller is a coding agent acting in an existing chat. Design the command contract around supplying the intent from that chat, identifying decisions that need a reply, and returning a usable outcome. A terminal progress tree does not establish that a tool-calling agent can observe or act on any of these.
- Council resumes an expert session across two phases. This is a reason to preserve access to existing session handles and reports, independent of whether a compiled workflow can resume after process exit.
