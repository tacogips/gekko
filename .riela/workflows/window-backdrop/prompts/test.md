Use file reading and editing tools only in this step. Do not invoke the shell or request command approval. The separate Riela verify step runs the executable checks after test. Treat execution instructions below as requirements for those checks. Read the latest verification log and review on retries. Preserve all required checks and report any unexecuted results as pending.

Write executable tests and repair coverage gaps in the allowed files. Use the last failed case to add a regression when appropriate. Leave pass or fail decisions to the verify command.

Read .riela/workflows/window-backdrop/README.md in full before acting. All scope, evidence and isolation requirements there apply. Work within the window/ package under the README scope.

Add independent numerical, counterexample, allocation failure, ownership and replay tests. Do not edit design.md, proofs/Backdrop.lean or appearance.qnt. Write tests.md with reproducible evidence. Do not modify production.

On retries, start with the exact compiler, assertion or review findings.
Preserve prior independent coverage. Add regression cases for uncovered
behavior in the relevant existing suite. Avoid creating a fresh numbered
suite just because this is another pass. When the failure is confined to
a test declaration, import, oracle or harness, repair that cause and
recheck the affected case. Do not change unrelated working probes or
claim the new verification ran before the command step.
