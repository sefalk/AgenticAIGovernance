### Fixed

- **`af-command` approval prompts reach the user under the Copilot harness (#612).**
  `run_script` used to ask for approval through a server-to-client
  `elicitation/create` request. The Copilot transport has no back channel for
  that request, so the prompt never arrived and asking-mode runs failed.
  Approval now uses resolver elicitation (`Resolve`/`Elicit`): the call returns
  an input request, and the client resumes it with the answer. On the resumed
  call the server re-checks script content, policy, mode and trust, and
  re-scans with the hook before anything runs. A declined prompt returns
  `REFUSED`. Only approvals given in mode `ask` are remembered.
- The deploy registration check now recognizes Copilot's workspace-root
  `.mcp.json`, so projects that already register `af-command` there do not
  receive a false missing-registration note.
