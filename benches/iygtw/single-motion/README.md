# Rerunning the actuator experiments

The [experiment book](../../../doc/book/games/iygtw-experiments/index.md) records the questions and gates. Every cell uses the same Snail Scheme sampler and tensor optimizer. Python prepares Atlas references, coordinates processes and renders traces. The research clips, checkpoints and renders live in the local AMASS area.

Build both programs from the revision being tested. The commands below run in the project development environment with a WebGPU device and Node. The Python dependencies are pinned in [the Atlas requirements](../motion-browser/requirements.txt).

```sh
./snail-scheme build --target node benches/iygtw/closed-loop-walk.scm
./snail-scheme build --target node benches/iygtw/train-motor-gpu.scm
bank=/mnt/Data/Datasets/iygtw/research-only/amass/actuator-studies
experiment=benches/iygtw/single-motion
python3 -B "$experiment/references.py" /mnt/Data/Datasets/iygtw/normalized-v1 "$bank/references"
python3 -Bu "$experiment/study.py" "$bank/references" "$bank/runs/first"
python3 -B "$experiment/report.py" "$bank/runs/first"
```

Run the training command under the workstation temperature watchdog. It alternates CPU physics and GPU optimization serially. A single process owns a run directory. Model parameters, Adam state, and logs become visible together when a round finishes. After an interruption, invoke the same command and it resumes at the next missing round. A fresh output directory starts a new experiment from initialization. The receipt rejects incompatible binary, dataset or protocol hashes on resume. Use `--cases standing --seeds 307` for a narrow reproduction.

The pinned manifest contains 100 unique training excerpts and six performer-disjoint evaluation excerpts. The first two are standing and straight walking. Additional walking excerpts were selected from forward/slow/medium/fast capture labels, across performers, with at least 4.5 s of usable planar motion and 0.6 m of forward travel by tick 90. The preparation script rejects a projection that differs from its recorded hash. Each chapter selects a prefix of this same manifest or its named singleton.

## Reviewing a rerun

Every two weeks and after a physics or training fix, build the revision under review, prepare the same pinned references, and run the study into a fresh directory. Compare the new result with the previous complete run. The report surfaces differences in survival, completions and pass counts, changes above 1 cm or 1 degree in worst errors, and differences in sampled decisions. These thresholds flag a result for review. Render-gated findings need a person or agent to inspect the replays again.

```sh
python3 -B "$experiment/report.py" "$bank/runs/new" --previous "$bank/runs/first"
```

Under each mode and seed, `round-00` holds the zero-output baseline. Rounds 1, 4, 8 and 16 score the first one or two training clips. Round 32 scores every training clip and each held-out clip. Inspect `fit-earliest.webp` and `fit-largest.webp` and their held-out counterparts. Both rows share a fixed world camera. Teal shows the reference, rust the simulated body, the top row the zero-action baseline and the lower row the final checkpoint. Each JSON row names its clip and start frame. Only these aggregate findings and references to the private evidence belong in the public book.

The standing feasibility control uses the same physics binary and trace renderer. It compares the recorded pose with a copy whose knees respect the simulator limits and with a stationary upright reference.

```sh
python3 -B "$experiment/joint-limits.py" "$bank/references/e07ee5f8138121911d0791b3.wpt" "$bank/feasibility"
```

For a separate physical feasibility check, `planner-control.py REFERENCE OUT` applies the existing short-horizon planner at the same three start frames and saves an overlay against the zero-residual servo. This check never supplies PPO rollouts or labels.

The standing budget follow-up uses the same runner and fixed reference. Round 32 can be compared directly with the original seed-307 checkpoint. The extended run evaluates 64, 128 and 256 as well.

```sh
python3 -Bu "$experiment/study.py" "$bank/references" "$bank/runs/standing-256" \
  --cases standing --modes angle --seeds 307 --rounds 256
```

The matched 100-clip run uses the same actuator, seed and optimizer budget. At rounds 32, 64 and 128 it scores all 300 training starts. The final checkpoint also scores the 18 held-out starts. Every evaluation uses the deterministic policy.

```sh
python3 -Bu "$experiment/study.py" "$bank/references" "$bank/runs/hundred-256" \
  --cases hundred --modes angle --seeds 307 --rounds 256 --fit-rounds 32 64 128
```

For the 1,000-capture study, prepare the larger pinned manifest into its own directory. It retains the original 100 training and six held-out excerpts. The 900 additions each come from a separate AMASS source take. To regenerate the selection from the normalized catalog, run `select-thousand.py STORE OUTPUT.tsv` and compare the output with `references-1000.tsv`. Selection used normalized catalog SHA-256 `0c26ce6f208b04eb1aab9a62f42ea44bb1bf4f85ff0e71e79043b932506bdcfa`. The pinned rows also allow preparation from a larger catalog containing the same sources.

```sh
python3 -B "$experiment/references.py" /mnt/Data/Datasets/iygtw/normalized-v1 "$bank/thousand-references" --thousand
python3 -Bu "$experiment/study.py" "$bank/thousand-references" "$bank/runs/thousand-256" \
  --cases thousand --modes angle --seeds 307 --rounds 256
python3 -B "$experiment/compare-panels.py" "$bank/runs/hundred-256" "$bank/runs/thousand-256"
```

To inspect first-tick falls, run `reset-audit.py SEED_DIRECTORY PROJECTED_REFERENCES` with the same physics build. For each failing neutral-action start it reports the stored pelvis height, the target height after Rapier grounds the feet, and the simulated height and pitch at the first tick. The larger study uses `$bank/runs/thousand-256/thousand/angle/307` as its seed directory.

## Stand to first step

Use the pinned ACCAD Female1Walking B1 start at frame zero from either thousand-clip projection directory. Both model variants use unassisted 30 Hz position-motor rollouts in Rapier. The default trains all 108 weights. Pass `--model readout` to freeze the hidden projection and fit 27 output weights. Run each seed in its own output directory. The control uses the same reference with zero residual.

```sh
./snail-scheme build --target node benches/iygtw/closed-loop-walk.scm
ref="$bank/upright-thousand-references/0a2652c125d9f8ce5a0b6ca6.wpt"
for model in network readout; do
  for seed in 307 308; do
    python3 -B "$experiment/first-step.py" "$ref" "$bank/first-step-v2/$model-$seed" --model "$model" --seed "$seed"
  done
done
```

Each run saves its receipt, four resumable checkpoints, raw per-link poses, and left/right ground impulses in N·s per 30 Hz tick. `first-step.webp` compares the zero-residual and trained policies using the same world camera. `reset-3.webp` compares the trained network at two starting poses. `result.json` scores the training reset and four alternative reset frames. Use a fresh directory to repeat training. All captures, checkpoints and replays stay in the private research dataset.
