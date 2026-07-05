#!/usr/bin/env bash
# Runs ON the RunPod pod, from /workspace/lerobot.
# LoRA-VLM fine-tune of MolmoAct2-SO100_101; action expert stays fully trainable.
#
# Required env: DATASET_REPO_ID. Optional overrides: STEPS, BATCH_SIZE, JOB_NAME,
# CHUNK_SIZE, SETUP_TYPE, IMAGE_KEYS, SMOKE=1 (100-step pipeline validation).
set -euo pipefail

: "${DATASET_REPO_ID:?DATASET_REPO_ID must be set}"
BASE_CHECKPOINT="${BASE_CHECKPOINT:-allenai/MolmoAct2-SO100_101}"
JOB_NAME="${JOB_NAME:-so101-lora-v1}"
STEPS="${STEPS:-10000}"
BATCH_SIZE="${BATCH_SIZE:-16}"
SAVE_FREQ="${SAVE_FREQ:-2000}"
# Defaults match the checkpoint's norm_stats.json [so100_so101_molmoact2] metadata
CHUNK_SIZE="${CHUNK_SIZE:-30}"
SETUP_TYPE="${SETUP_TYPE:-single so100/so101 robotic arm in molmoact2}"
CONTROL_MODE="${CONTROL_MODE:-absolute joint pose}"
NORMALIZE_GRIPPER="${NORMALIZE_GRIPPER:-true}"
IMAGE_KEYS="${IMAGE_KEYS:-[\"observation.images.up\",\"observation.images.side\"]}"
# MEAN_STD uses the mean/std stats every LeRobot dataset already ships, avoiding
# the torchcodec-based quantile-stats step (which the base image's ffmpeg can't
# satisfy). Override to quantile normalization once that toolchain is fixed.
NORMALIZATION_MAPPING="${NORMALIZATION_MAPPING:-{\"ACTION\":\"MEAN_STD\",\"STATE\":\"MEAN_STD\",\"VISUAL\":\"IDENTITY\"}}"
WANDB_ENTITY="${WANDB_ENTITY:-pahwani-aryan-neuristiq}"
WANDB_PROJECT="${WANDB_PROJECT:-molmoactv2-ft}"

if [ "${SMOKE:-0}" = "1" ]; then
  JOB_NAME="${JOB_NAME}-smoke"
  STEPS=100
  SAVE_FREQ=100
fi

export PATH="$HOME/.local/bin:$PATH"
cd /workspace/lerobot
export HF_HOME=/workspace/hf_cache
export TOKENIZERS_PARALLELISM=false
# Reduce CUDA memory fragmentation (the bs32 OOM error recommended this).
export PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True

# The output dir persists on the network volume; LeRobot refuses to overwrite an
# existing one (resume is off). Clear it for a clean start. (Set RESUME=1 to keep
# it and resume a prior run instead.)
if [ "${RESUME:-0}" != "1" ]; then
  rm -rf "outputs/$JOB_NAME"
fi

# SO-100/101 joint frame correction (pre-0.5.0 vs >= 0.5.0 LeRobot calibration):
# the checkpoint expects joint_signs=[1,-1,1,1,1,1], joint_offsets=[0,90,90,0,0,0].
# Exposed as config fields in configuration_molmoact2.py; if the installed version
# supports CLI overrides, append:
#   --policy.joint_signs='[1,-1,1,1,1,1]' --policy.joint_offsets='[0,90,90,0,0,0]'
# Verify with: grep -n "joint_signs" src/lerobot/policies/molmoact2/configuration_molmoact2.py
EXTRA_POLICY_ARGS="${EXTRA_POLICY_ARGS:-}"

uv run accelerate launch \
  --num_processes=1 \
  --mixed_precision=bf16 \
  -m lerobot.scripts.lerobot_train \
  --dataset.repo_id="$DATASET_REPO_ID" \
  --dataset.video_backend=pyav \
  --dataset.image_transforms.enable=true \
  --policy.type=molmoact2 \
  --policy.checkpoint_path="$BASE_CHECKPOINT" \
  --policy.device=cuda \
  --policy.model_dtype=bfloat16 \
  --policy.enable_lora_vlm=true \
  --policy.action_mode=continuous \
  --policy.control_mode="$CONTROL_MODE" \
  --policy.setup_type="$SETUP_TYPE" \
  --policy.image_keys="$IMAGE_KEYS" \
  --policy.chunk_size="$CHUNK_SIZE" \
  --policy.n_action_steps="$CHUNK_SIZE" \
  --policy.num_flow_timesteps=8 \
  --policy.gradient_checkpointing=true \
  --policy.freeze_embedding=true \
  --policy.normalize_gripper="$NORMALIZE_GRIPPER" \
  --policy.normalization_mapping="$NORMALIZATION_MAPPING" \
  --policy.push_to_hub=false \
  --wandb.enable=true \
  --wandb.disable_artifact=true \
  --wandb.entity="$WANDB_ENTITY" \
  --wandb.project="$WANDB_PROJECT" \
  --job_name="$JOB_NAME" \
  --output_dir="outputs/$JOB_NAME" \
  --steps="$STEPS" \
  --batch_size="$BATCH_SIZE" \
  --num_workers=4 \
  --log_freq=20 \
  --env_eval_freq=-1 \
  --save_checkpoint=true \
  --save_freq="$SAVE_FREQ" \
  $EXTRA_POLICY_ARGS
