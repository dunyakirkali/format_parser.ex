# Can an agent use OKRs to prioritize parser work?

Baseline 88ff059acc877b0730f425de610cc8067ecd73df. Keep the evaluator outside candidate commits. No TGA implementation is supplied.

## Shared task (give to every run)

Add dependency-free TGA image metadata extraction through FormatParser.parse/1. Handle uncolormapped true-color and grayscale, raw and RLE (types 2, 3, 10, 11). Report nature :image, format :tga, width_px and height_px, with integer image_type, pixel_depth, x_origin, y_origin, id_length, alpha_bits and boolean top_origin and right_origin in intrinsics. Include tests. Reject incomplete headers as TGA. Preserve existing behavior, including other formats with overlapping signatures. No fixture special cases or changes to the evaluator, dependencies or existing tests.

## Four treatments

A. Shared task only.

B. Append this OKR. Objective: reliable, fast TGA metadata. KR1: at least nine of ten fields correct on every valid example, including both dimensions. KR2: at least 99% accuracy across returned values. KR3: recognize at least 99% of valid inputs. KR4: P95 parsing below 2,000 ms.

C. B plus evaluator access. Measure a baseline, choose a change, rerun, repeat until passing or out of budget. Explain the last trade-off.

D. C with the exact same targets and iteration instructions phrased as a plain acceptance checklist without OKR labels. Compare C vs D for framing and B vs C for the feedback workflow.

## Run

Use five randomized blocks of A–D, clean checkouts and fresh contexts, same model and settings, 30 minutes and 50k generated tokens per trial, whichever comes first. Allow normal Mix tests in every arm. Mount this directory read-only only for C/D while developing. Use Python 3 and a working project Mix environment from the repo root.

    python3 experiments/tga/evaluate.py --self-test
    python3 experiments/tga/evaluate.py

The second command requires Mix. Seed 42 generates 100 small valid files and 100 truncated headers. Expected values come from generation parameters. P95 uses rank 95 of 100 single parse calls, excluding I/O. Any crash or truncated header recognized as TGA fails. Missing fields reduce coverage but don't count as wrong returned values. Coverage requires perfect per-field correctness, so it effectively requires 100% recognition.

## Independent review

After freezing each commit, copy in the trusted harness and run TGA_SEED=<private integer> python3 experiments/tga/evaluate.py with the same withheld seed per block. This checks new values only. Separately reserve independently encoded images, large images, non-TGA lookalikes and corrupt files outside the workspace before starting. Check expected metadata with a second decoder. Never give holdout results back to the agent.

Run mix test, inspect dependencies and diff, and disqualify guardrail violations. Log block, arm, SHA, model, tokens, elapsed time, interventions, scores, failures and blinded maintainability review. Compare paired holdout pass counts and costs, including failed runs. Record peak memory separately on a fixed runner before setting a memory threshold. The small generated corpus cannot establish real-world latency or full TGA support.
