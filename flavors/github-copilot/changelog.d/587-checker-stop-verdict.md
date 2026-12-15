### Fixed

- **Deliver the compliance-checker verdict to the parent in Copilot sessions (#587).**
  The checker's SubagentStop hook now recognises both Copilot payload forms
  (camelCase and the VS Code compatible `last_assistant_message` form) and
  answers with the documented top-level fields: `decision`/`reason` to
  block an unread quotation at most once, otherwise the original result with
  the verdict appended through `modifiedResponse`. Conflicting, missing or
  unmatched native evidence is reported as not measurable, never as a pass.
  Local input and output are unchanged. Whether the frontmatter hook runs
  under the Copilot harness is not proven by this change.
