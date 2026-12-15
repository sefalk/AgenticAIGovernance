### Fixed

- **PowerShell refspec formatting no longer looks like a force push (#603).**
  The Windows command guard distinguishes a parsed binary format operator
  from Git's force flag. Actual force flags, protected-branch pushes and
  commands executed inside subexpressions remain denied. Parse errors retain
  the original conservative scan; the POSIX guard is unchanged.
