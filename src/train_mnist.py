"""MNIST sanity check: verifies the PyTorch + wandb setup end-to-end.

Trains a small CNN on MNIST and logs metrics/sample predictions to wandb.
"""

import torch
import torch.nn as nn
import torch.nn.functional as F
import wandb
from torch.utils.data import DataLoader
from torchvision import datasets, transforms

CONFIG = {
    "epochs": 3,
    "batch_size": 128,
    "lr": 1e-3,
    "seed": 0,
}


class SmallCNN(nn.Module):
    def __init__(self):
        super().__init__()
        self.conv1 = nn.Conv2d(1, 32, 3, padding=1)
        self.conv2 = nn.Conv2d(32, 64, 3, padding=1)
        self.fc1 = nn.Linear(64 * 7 * 7, 128)
        self.fc2 = nn.Linear(128, 10)

    def forward(self, x):
        x = F.max_pool2d(F.relu(self.conv1(x)), 2)
        x = F.max_pool2d(F.relu(self.conv2(x)), 2)
        x = torch.flatten(x, 1)
        x = F.relu(self.fc1(x))
        return self.fc2(x)


def get_device():
    if torch.backends.mps.is_available():
        return torch.device("mps")
    if torch.cuda.is_available():
        return torch.device("cuda")
    return torch.device("cpu")


@torch.no_grad()
def evaluate(model, loader, device):
    model.eval()
    loss_sum, correct, n = 0.0, 0, 0
    for x, y in loader:
        x, y = x.to(device), y.to(device)
        logits = model(x)
        loss_sum += F.cross_entropy(logits, y, reduction="sum").item()
        correct += (logits.argmax(1) == y).sum().item()
        n += y.size(0)
    return loss_sum / n, correct / n


def log_sample_predictions(model, dataset, device, n=16):
    model.eval()
    images = []
    with torch.no_grad():
        for i in range(n):
            x, y = dataset[i]
            pred = model(x.unsqueeze(0).to(device)).argmax(1).item()
            images.append(wandb.Image(x, caption=f"pred: {pred}, true: {y}"))
    wandb.log({"sample_predictions": images})


def main():
    torch.manual_seed(CONFIG["seed"])
    device = get_device()
    print(f"Using device: {device}")

    run = wandb.init(project="molmoactv2-ft", tags=["mnist-sanity-check"], config=CONFIG)

    transform = transforms.Compose(
        [transforms.ToTensor(), transforms.Normalize((0.1307,), (0.3081,))]
    )
    train_ds = datasets.MNIST("data", train=True, download=True, transform=transform)
    test_ds = datasets.MNIST("data", train=False, download=True, transform=transform)
    train_loader = DataLoader(train_ds, batch_size=CONFIG["batch_size"], shuffle=True)
    test_loader = DataLoader(test_ds, batch_size=512)

    model = SmallCNN().to(device)
    optimizer = torch.optim.Adam(model.parameters(), lr=CONFIG["lr"])

    step = 0
    for epoch in range(CONFIG["epochs"]):
        model.train()
        for x, y in train_loader:
            x, y = x.to(device), y.to(device)
            loss = F.cross_entropy(model(x), y)
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()
            step += 1
            if step % 50 == 0:
                wandb.log({"train/loss": loss.item(), "epoch": epoch}, step=step)

        val_loss, val_acc = evaluate(model, test_loader, device)
        wandb.log({"val/loss": val_loss, "val/accuracy": val_acc, "epoch": epoch}, step=step)
        print(f"epoch {epoch}: val_loss={val_loss:.4f} val_acc={val_acc:.4f}")

    log_sample_predictions(model, test_ds, device)
    run.summary["final_val_accuracy"] = val_acc
    print(f"Done. Final test accuracy: {val_acc:.4f}")
    print(f"wandb run: {run.url}")
    wandb.finish()


if __name__ == "__main__":
    main()
