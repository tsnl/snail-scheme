"""Compare the Snail evaluator and WebGPU with CPU PyTorch and JAX.

Run in the project shell with a Python environment containing torch and jax.
--emit prints the independent reference rows used by make test-gpu.
"""

import argparse
import subprocess
from pathlib import Path

import jax
import jax.numpy as jnp
import numpy as np
import torch
from jax.example_libraries import optimizers


ROOT = Path(__file__).resolve().parents[2]
GOLDEN = ROOT / "tests/gpu/tensor-reference.out"


def tensors(xp, grad, sigmoid):
    def array(data):
        return xp.asarray(data, dtype=xp.float32)

    def derivative(f, arg=0):
        return grad(lambda *xs: f(*xs).sum(), argnums=arg)

    rows = {}

    def save(name, value):
        shape = ",".join(map(str, value.shape))
        rows[f"{name}[{shape}]"] = np.asarray(value).ravel()

    x = array([[-2, 1, 2], [3, -1, 4]])

    def axis_view(x):
        v = x.T[-2:]
        pair = xp.stack([v, -v], -1)
        return xp.concatenate([v, pair[..., -1]], -1)

    save("axis-sum", x.sum(-1, keepdims=True))
    save("axis-sum.x", derivative(lambda x: x.sum(-1, keepdims=True)**2)(x))
    save("axis-view", axis_view(x))
    save("axis-view.x", derivative(lambda x: axis_view(x)**2)(x))
    x = array([[-1, 2, 2], [3, 3, 3]])
    b = array([-1, 3, 2])

    def pair(x, b):
        return xp.maximum(x, b) + 2 * xp.minimum(x, b)

    def extrema(x):
        return xp.amax(x, 1) + 2 * xp.amin(x, 1)

    save("pair.x", derivative(pair)(x, b))
    save("pair.b", derivative(pair, 1)(x, b))
    save("fold.x", derivative(extrema)(x))
    save("reduce.x", derivative(lambda x: extrema(xp.concatenate([x] * 6, axis=1)))(x))
    save("compound-fold.x", derivative(lambda x: xp.amax(x, 1) - xp.amin(x, 1))(x))

    x, b = array([0, 0, 2, 3, 0.5]), array([1, 2, 0, 2, 3])
    save("power", x**b)
    save("power.x", derivative(lambda x, b: x**b)(x, b))
    save("power.b", derivative(lambda x, b: x**b, 1)(x, b))
    negative = array([-2, -2, -0.5])
    powers = array([2, 3, -1])
    save("signed-power", negative**powers)
    save("signed-power.x", derivative(lambda x: x**powers)(negative))
    save("zero-power", array(0)**array(0))
    z = array([-100, -2, 0, 2, 100])
    save("sigmoid", sigmoid(z))
    save("sigmoid.x", derivative(sigmoid)(z))

    def choice(x):
        return xp.where(x[:, None] > 0, x[:, None], xp.zeros((2, 3), dtype=xp.float32))

    x = array([2, -3])
    save("choice", choice(x))
    save("choice.x", derivative(choice)(x))
    a = array([[1, -1], [0.5, 2]])
    save("scaled.x", derivative(lambda x: a * x[:, None])(x))
    save("pick.x", derivative(lambda a: a[:, [1, 1, 0]])(a))
    product_grad = derivative(lambda a: (a @ a) ** 2)
    save("product.x", product_grad(a))
    save("product.xx", derivative(product_grad)(a))

    a, b = array([[2], [-1]]), array([[[1, 2]], [[-1, 0]], [[0.5, 3]]])
    for k in (2, 17):
        def matmul(a, b):
            left = xp.broadcast_to(a, (1, 2, k) if k == 2 else (2, k))
            return left @ xp.broadcast_to(b, (3, k, 2))

        def loss(a, b):
            return matmul(a, b) ** 2

        save(f"batch{k}", matmul(a, b))
        save(f"batch{k}.a", derivative(loss)(a, b))
        save(f"batch{k}.b", derivative(loss, 1)(a, b))

    for seed in (1, 8):
        x = array([((seed + 7 * i) % 13 - 6) / 8 for i in range(9)]).reshape(3, 3)
        d = array([[0.5, -1, 0], [0.25, 1, -0.5], [0.75, 0, 0.5]])
        w = array([[1, 2], [4, -3]])

        def loss(x):
            return (w * sigmoid(x[:2] @ x[1:].T)).sum()

        g = grad(loss)(x)
        hvp = derivative(lambda x: grad(loss)(x) * d)(x)
        save(f"sample{seed}", loss(x))
        save(f"sample{seed}.x", g)
        save(f"sample{seed}.hvp", hvp)

        # Independent directional first and second differences in float64.
        def value_at(t):
            z = np.asarray(x, dtype=np.float64) + t * np.asarray(d, dtype=np.float64)
            return (np.asarray(w) / (1 + np.exp(-(z[:2] @ z[1:].T)))).sum()

        h = 1e-3
        above, below = value_at(h), value_at(-h)
        np.testing.assert_allclose(np.sum(np.asarray(g) * np.asarray(d)),
                                   (above - below) / (2 * h), atol=1e-5)
        np.testing.assert_allclose(np.sum(np.asarray(hvp) * np.asarray(d)),
                                   (above - 2 * value_at(0) + below) / h**2, atol=1e-5)

    empty = array([[], []])
    save("empty", empty)
    save("empty-sum", empty.sum(1, keepdims=True))
    save("empty-mean-is-nan", xp.isnan(empty.mean()))
    mask = empty.mean() != 0
    save("empty-mean-choice", xp.stack([xp.where(mask, array(3), array(0)),
                                        xp.where(mask, array(2), array(4))]))
    save("empty-strided", xp.empty((0, 2), dtype=xp.float32).T ** 4)
    save("empty-pack", xp.concatenate([empty, empty], axis=1) ** 2)
    save("empty-product", empty @ empty.T)
    return rows


def adam(torch_rows, jax_rows):
    p = torch.zeros(2, requires_grad=True)
    trainer = torch.optim.Adam([p], lr=0.125, betas=(0.5, 0.75), eps=0.125)
    init, update, _ = optimizers.adam(0.125, b1=0.5, b2=0.75, eps=0.125)
    state = init(jnp.zeros(2))
    for i, g in enumerate(([0.125, -0.25], [0, 0.125], [-0.25, 0])):
        p.grad = torch.tensor(g)
        trainer.step()
        moments = trainer.state[p]
        state = update(i, jnp.asarray(g), state)
        x, m, v = state.packed_state[0]
        for rows, values in (
            (torch_rows, (moments["step"], moments["exp_avg"], moments["exp_avg_sq"], p.detach())),
            (jax_rows, (i + 1, m, v, x)),
        ):
            for name, value in zip(("adam/step", "adam/m/p", "adam/v/p", "p"), values):
                rows[f"step{i}.{name}"] = np.asarray(value).ravel().copy()


def check(expected, actual):
    assert actual.keys() == expected.keys(), (actual.keys() ^ expected.keys())
    for label, want in expected.items():
        got = actual[label]
        assert got.shape == want.shape, (label, got.shape, want.shape)
        np.testing.assert_allclose(got, want, rtol=1e-5, atol=1e-6, equal_nan=False, err_msg=label)


def read_rows(text):
    rows = {}
    for line in text.splitlines():
        name, *values = line.split()
        assert name not in rows, name
        rows[name] = np.array(values, dtype=np.float64)
    return rows


def check_snail(expected):
    package = subprocess.check_output(
        [ROOT / "snail-scheme", "build", "--target", "node", "tests/gpu/node-tensor-reference.scm"],
        cwd=ROOT, text=True,
    ).strip()
    for mode in ([], ["fused"], ["gpu"], ["gpu", "fused"]):
        output = subprocess.check_output(["node", Path(package) / "main.mjs", *mode], cwd=ROOT, text=True)
        check(expected, read_rows(output))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emit", action="store_true")
    args = parser.parse_args()
    pt = tensors(torch, torch.func.grad, torch.sigmoid)
    jx = tensors(jnp, jax.grad, jax.nn.sigmoid)
    adam(pt, jx)
    check(pt, jx)
    if args.emit:
        for name, values in pt.items():
            print(name, *(format(float(v), ".9g") for v in values))
    else:
        check(pt, read_rows(GOLDEN.read_text()))
        check_snail(pt)
        print(f"{len(pt)} rows on all four Snail paths agree with PyTorch {torch.__version__} and JAX {jax.__version__}")
