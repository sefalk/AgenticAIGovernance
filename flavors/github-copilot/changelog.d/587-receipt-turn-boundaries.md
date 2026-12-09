### Fixed

- **Copilot turn receipts retain root-turn findings (#587).** Subagent
  messages no longer reset the root turn boundary. Existing indexes rebuild
  their boundaries transactionally from the verified indexed source; if that
  source is incomplete or a bounded refresh cannot scan it, receipts remain
  unavailable until a safe upgrade is possible. Usage facts are retained.
- Root receipts include nested-subagent verdicts only when the observed
  `parentAgentId` chain reaches the root session; conflicting agent identities
  fail closed rather than being attributed.
