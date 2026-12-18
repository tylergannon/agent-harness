# Model selection sprint planning

- The existing sprint skill's effective Claude and Codex selections both came from the user's YAML. A migration needs to preserve those choices in real planning runs.
- Gimbal's shared family catalog and its caller-specific defaults live in different packages. They are distinct migration surfaces.
- The Pi adapter accepts a configurable endpoint today. Its catalog parser requires chat and tools capability fields that a plain OpenAI-style model list can omit. An alternate-router demonstration must exercise the request path as well as config parsing.
- The interview replaced implicit build defaults with user-triggered config creation. Try the user file for skill roles before adding project settings.
- The published personal planner differs from the installed copy. The user wants a single CLI for same-provider and cross-provider turns in both published bundles.
