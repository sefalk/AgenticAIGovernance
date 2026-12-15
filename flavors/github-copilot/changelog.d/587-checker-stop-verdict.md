### Fixed

- **Deliver the compliance-checker verdict to the parent in Copilot sessions (#587).**
  A dedicated workspace `subagentStop` hook runs the checker gate in the
  Copilot host, which did not run task-subagent frontmatter hooks in live
  probes. The gate ignores other agents and answers with `decision`/`reason` to
  block an unread quotation at most once, otherwise the original result with
  the verdict appended through `modifiedResponse`. Conflicting, missing or
  unmatched native evidence is reported as not measurable, never as a pass.
  Local input and output are unchanged; the frontmatter hook handles only
  Local payloads to avoid judging the same Copilot stop twice.
