### Fixed

- **Verify compliance-checker read evidence in Copilot sessions (#587).**
  Match the checker invocation and its successful tool calls in the exact
  session event store. Missing or ambiguous attribution is reported as
  unmeasurable, not as a pass or a block. Local debug-log handling is unchanged.
