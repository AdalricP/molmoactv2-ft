# molmoactv2-ft

Fine-tuning [allenai/MolmoAct2-SO100_101](https://huggingface.co/allenai/MolmoAct2-SO100_101)
(5B VLA: Molmo2-ER + flow-matching action expert, pretrained for SO-100/SO-101 arms)
on a custom LeRobot dataset, via [LeRobot's molmoact2 policy](https://huggingface.co/docs/lerobot/main/en/molmoact2).

Approach: **LoRA on the VLM, action expert fully trainable** (Ai2's recommendation for
small datasets), trained on a RunPod A100 80GB, tracked in wandb (`molmoactv2-ft` project).

## Fine-tuning workflow (RunPod)

```bash
export RUNPOD_API_KEY=...   # runpod.io -> Settings -> API Keys
export HF_TOKEN=...
export WANDB_API_KEY=...

# One command: balance check -> provision A100 -> setup -> smoke run -> auto-terminate pod
bash runpod/run_all.sh
# Full training instead of the 100-step smoke run:
FULL=1 bash runpod/run_all.sh

# Point at your own dataset by editing DATASET_REPO_ID (and IMAGE_KEYS) in
# configs/so101_lora.env — default is the public lerobot/svla_so101_pickplace.

# Helpers:
bash runpod/pod.sh balance          # credit balance + current spend/hr
bash runpod/pod.sh list             # running pods
bash runpod/pod.sh terminate <id>   # kill a pod (stops all billing)
```

Key gotchas (from the MolmoAct2 LeRobot docs):
- **Joint calibration**: the SO100_101 checkpoint uses the pre-0.5.0 LeRobot joint
  convention — fine-tuning/deployment needs `joint_signs=[1,-1,1,1,1,1]`,
  `joint_offsets=[0,90,90,0,0,0]` or the arm moves the wrong way.
- Dataset needs **quantile normalization stats** (setup script adds them) or
  MEAN_STD fallback.
- Checkpoint camera keys are `cam0`/`cam1` (primary/secondary) — map your dataset's
  keys via `IMAGE_KEYS` in `configs/so101_lora.env`.

## MNIST sanity check (phase 1)

```bash
uv sync
uv run python src/train_mnist.py
```

Trains a small CNN on MNIST for 3 epochs (~a minute on Apple Silicon) and logs
loss/accuracy/sample predictions to the `molmoactv2-ft` wandb project — verifies
the local PyTorch + wandb tooling.
