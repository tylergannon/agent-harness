# Sprint 0012 merge notes

Claude Fable 5.2 and GPT-6.2 Sol drafted independently and each critiqued the other through agent. Both chose the existing selector and adapters. Claude identified the direct Codex sandbox mappings and Pi read-only registry. Codex retained the reviewed tools.allow / tools.deny config shape and pointed out that filtering Pi’s entire registry could enable a previously unavailable tool.

The original design conversation settled config defaults, model-optional roles, provider-configured tools, optional profile filters, and one raw native argument string. The execution conversation settled the Git question. These owner decisions take precedence over the old plan and the agents’ guesses. Preserve native access restrictions. Drop proposed approximations, mandatory Git review, blanket tool suppression, and a separate legacy migration.

A provider may supply fewer tools under its native read-only setting. A route with no equivalent setting reports that before dispatch. The owner clarified that live provider checks are optional development experiments. Permanent tests cover the harness’s own translation into native arguments or requests using offline fixtures.
