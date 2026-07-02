# molmoactv2-ft

Fine-tuning MolmoAct v2 on a custom dataset.

Current state: environment sanity check — a small MNIST classifier trained with
[Weights & Biases](https://wandb.ai) tracking to verify PyTorch (MPS) + wandb work end-to-end.
MolmoAct-specific code will land here later (actual fine-tuning will target a CUDA machine).

## Setup

```bash
uv sync
uv run wandb login   # one-time, needs a wandb API key
```

## Run the sanity check

```bash
uv run python src/train_mnist.py
```

Trains a small CNN on MNIST for 3 epochs (~a minute on Apple Silicon) and logs
loss/accuracy/sample predictions to the `molmoactv2-ft` wandb project.
