"""Run a pretrained torchvision ResNet-50 with Queue 5 FP16 MATRIX descriptors.

Example with the official PyTorch Hub sample and torchvision ImageNet V2 weights.
Use a local PyTorch CPU installation with torchvision, NumPy and Pillow.

    curl -fLO https://download.pytorch.org/models/resnet50-11ad3fa6.pth
    curl -fLO https://raw.githubusercontent.com/pytorch/hub/master/images/dog.jpg
    python scripts/model/resnet50_fp16_reference.py resnet50-11ad3fa6.pth dog.jpg --out build/resnet50-fp16

The descriptor interpreter computes all convolutions, the final linear layer
and 16 residual adds, followed by six VAE operations for Softmax.
PyTorch on the host folds BN, extracts patches, casts
FP32 results to FP16 and runs ReLU and pooling. Inputs are a local copy of
the official checkpoint and a user-supplied image. No files are downloaded
by the script. Optional --export-sc emits independent images that can be
timed by sim/recovery/replay_fp16.py. The host steps are not timed.
"""
import argparse
import csv
from hashlib import sha256
import json
from pathlib import Path
import sys

import numpy as np
from PIL import Image
import torch
import torchvision
from torchvision.models import ResNet50_Weights, resnet50

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'compiler'))
from check_program import run_serial
from fp16_matrix import compile_matrix
from reference_numpy import execute
from target import decode, require
from vae import compile_vae


def export_program(folder, meta, image, expected):
    """Save all direct outputs of a dense MATRIX or VAE program for SC."""
    from vae import spans

    folder.mkdir(parents=True, exist_ok=True)
    (folder/'meta.json').write_text(json.dumps(meta, indent=2)+'\n')
    (folder/'program.ddr.bin').write_bytes(image)
    (folder/'expected.ddr.bin').write_bytes(expected)
    tasks = []
    for pc, inst in enumerate(meta['listing']):
        if inst['op'] not in ('MATRIX', 'ADD'):
            continue
        idx = len(tasks)
        cfg = decode(image[inst['src']:inst['src']+64])
        task = dict(task=idx, layer=meta['config_layers'][idx], pc=pc,
                    engine=inst['op'], mode=inst['mode'])
        task.update((k, cfg[k]) for k in ('opcode', 'flags', 'm', 'n', 'k', 'a', 'b', 'c', 'param'))
        # K in the instruction includes bias and uses bytes. Logical MACs
        # exclude that product and all padded lanes.
        size = (meta['layer_output_bytes'][idx] if inst['op'] == 'MATRIX'
                else spans(cfg)['c'])
        raw = expected[cfg['c']:cfg['c']+size]
        name = f'output{idx}.bin'
        (folder/name).write_bytes(raw)
        task.update(stride=cfg['words10_12'][2], output_bytes=size,
                    macs=cfg['m']*cfg['n']*meta.get('logical_k', 0), file=name,
                    sha256=sha256(raw).hexdigest())
        tasks.append(task)
    require(len(tasks) == meta['config_count'], 'Incomplete export')
    with (folder/'tasks.csv').open('w', newline='') as out:
        writer = csv.DictWriter(out, fieldnames=tasks[0], lineterminator='\n')
        writer.writeheader()
        writer.writerows(tasks)


class DescriptorRun:
    def __init__(self, out, export_sc):
        self.out = out
        self.export_sc = export_sc
        self.layers = []

    def run(self, name, kind, program):
        meta, image, code = program
        config = image[meta['config_base']:meta['base']]
        output, _ = execute(image, config, retain_traces=False)
        dst = meta['output']
        raw = output[dst['address']:dst['address'] + dst['logical_bytes']]
        if self.export_sc is not None:
            export_program(self.export_sc/name, meta, image, output)
        result = np.frombuffer(raw, '<f4' if kind == 'MATRIX' else '<f2')
        result = result.reshape(dst['shape']).astype('<f2')
        require(np.isfinite(result).all(), f'{name} produced a non-finite FP16 value')
        # Each standalone program binds to its own DDR image. Save enough
        # information to identify or regenerate it without copying weights.
        m, n, k = ((meta['m'], meta['n'], meta['logical_k']) if kind == 'MATRIX'
                   else (result.size, 0, 0))
        row = dict(name=name, kind=kind, m=m, n=n, k=k, k_bytes=meta.get('k_bytes', 0),
                   macs=m*n*k, image_bytes=len(image), image_sha256=sha256(image).hexdigest(),
                   output_dtype=dst['dtype'], output_sha256=sha256(raw).hexdigest(),
                   descriptor_hex=config.hex(), program_hex=code.hex())
        self.layers.append(row)
        print(f"{len(self.layers):02d} {name} {kind} M={m} N={n} K={k}", flush=True)
        return torch.from_numpy(result)

    def add(self, name, x, residual):
        inputs = {'x': ('fp16', x.numpy().astype('<f2', copy=False).tobytes()),
                  'skip': ('fp16', residual.numpy().astype('<f2', copy=False).tobytes())}
        tasks = [dict(op='fadd', inputs=['x', 'skip'], output='sum')]
        y = self.run(name, 'VAE_FADD', compile_vae(inputs, tasks)).reshape(x.shape)
        require(torch.equal(y, x + residual), name+' VAE FADD differs from host FP16')
        return y

    def conv(self, name, x, conv, bn):
        fused = torch.nn.utils.fuse_conv_bn_eval(conv, bn)
        require(fused.groups == 1 and fused.dilation == (1, 1), 'Unexpected convolution')
        kernel, stride, pad = fused.kernel_size, fused.stride, fused.padding
        h, w = [(d + 2*p - k)//s + 1 for d, p, k, s in zip(x.shape[2:], pad, kernel, stride)]
        patches = torch.nn.functional.unfold(x.float(), kernel, padding=pad, stride=stride)
        program = compile_matrix(patches[0].T.numpy(), fused.weight.flatten(1).numpy(), fused.bias.numpy())
        y = self.run(name, 'MATRIX', program)
        return y.T.reshape(1, fused.out_channels, h, w).contiguous()

    def forward(self, x, model):
        x = model.maxpool(self.conv('conv1', x.half(), model.conv1, model.bn1).relu())
        for index, layer in enumerate((model.layer1, model.layer2, model.layer3, model.layer4), 1):
            for j, block in enumerate(layer):
                name = f'layer{index}.{j}'
                residual = x
                x = self.conv(name+'.conv1', x, block.conv1, block.bn1).relu()
                x = self.conv(name+'.conv2', x, block.conv2, block.bn2).relu()
                x = self.conv(name+'.conv3', x, block.conv3, block.bn3)
                if block.downsample is not None:
                    residual = self.conv(name+'.downsample.0', residual, *block.downsample)
                x = self.add(name+'.add', x, residual).relu()
        a = model.avgpool(x.float()).flatten(1).half()
        fc = compile_matrix(a.numpy(), model.fc.weight.numpy(), model.fc.bias.numpy())
        logits = self.run('fc', 'MATRIX', fc)
        require(len(self.layers) == 70 and logits.shape == (1, 1000), 'Incomplete ResNet-50')
        with (self.out/'layers.csv').open('w', newline='') as stream:
            rows = csv.DictWriter(stream, fieldnames=self.layers[0], lineterminator='\n')
            rows.writeheader()
            rows.writerows(self.layers)
        return logits[0].numpy()


def classifier_probabilities(out, logits, reference, export_sc):
    """Isolate VAE rounding from the upstream change in classifier logits."""
    meta, image, code = compile_vae({'x': ('fp16', logits.astype('<f2').tobytes())},
                                    [dict(op='softmax', inputs=['x'], output='probabilities')])
    result = run_serial(image, code, execute)
    require(result == run_serial(image, code), 'VAE Softmax reference mismatch')
    if export_sc is not None:
        export_program(export_sc/'softmax', meta, image, result)
    p = np.frombuffer(result, '<f2', logits.size, offset=meta['output']['address']).astype(np.float64)

    def stable(row):
        exp = np.exp(row.astype(np.float64) - float(row.max()))
        return exp / exp.sum()

    same, ref = stable(logits), stable(reference)
    require(np.isfinite(p).all() and (p >= 0).all() and abs(p.sum()-1) < 0.002,
            'Invalid probability vector')
    np.savetxt(out/'probabilities.csv',
               np.column_stack((np.arange(p.size), reference, logits, ref, same, p)),
               fmt=['%d']+['%.11g']*5, delimiter=',', comments='',
               header='class,logit_fp32,logit_fp16,prob_fp32_reference,prob_fp64_same_logits,prob_vae_fp16')
    return dict(instructions=meta['config_count'], probability_sum=float(p.sum()),
                max_abs_error_vs_fp64_same_logits=float(abs(p-same).max()),
                max_abs_error_vs_fp32_model=float(abs(p-ref).max()),
                top5_indices=[int(i) for i in np.argsort(-p)[:5]],
                top1_probability=float(p.max()))


@torch.inference_mode()
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('weights', type=Path)
    parser.add_argument('image', type=Path)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--export-sc', type=Path, metavar='DIR',
                        help='export each MATRIX, VAE residual and final Softmax program for SC')
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    torch.set_num_threads(1)
    weight_hash = sha256(args.weights.read_bytes()).hexdigest()
    require(weight_hash == '11ad3fa62ca79e40addfd354a8ec4b7c75143b3038b8d2a807fbc68deab379ca',
            'Expected torchvision ResNet50_Weights.IMAGENET1K_V2')
    weights = ResNet50_Weights.IMAGENET1K_V2
    model = resnet50(weights=None).eval()
    model.load_state_dict(torch.load(args.weights, map_location='cpu', weights_only=True))
    with Image.open(args.image) as image:
        x = weights.transforms()(image.convert('RGB')).unsqueeze(0)
    reference = model(x)[0].numpy()
    run = DescriptorRun(args.out, args.export_sc)
    logits = run.forward(x, model)
    logits.astype('<f2').tofile(args.out/'logits.fp16.bin')
    reference.astype('<f4').tofile(args.out/'reference.fp32.bin')

    def top5(y):
        return [dict(index=int(i), label=weights.meta['categories'][i], logit=float(y[i]))
                for i in np.argsort(-y)[:5]]

    diff = np.abs(logits.astype(np.float64)-reference)
    report = dict(model=str(weights), weights_sha256=weight_hash, input_shape=list(x.shape),
                  image_sha256=sha256(args.image.read_bytes()).hexdigest(),
                  torchvision=torchvision.__version__, torch=torch.__version__, numpy=np.__version__,
                  execution='Queue 5 FP16 DOT2 and VAE FADD descriptor interpreter, then VAE Softmax',
                  softmax=classifier_probabilities(args.out, logits, reference, args.export_sc),
                  host=['preprocessing', 'BN folding', 'im2col', 'FP32 to FP16',
                        'ReLU', 'max pool', 'global average pool with FP32 reduction'],
                  matrix_count=sum(r['kind'] == 'MATRIX' for r in run.layers),
                  fadd_checked=sum(r['kind'] == 'VAE_FADD' for r in run.layers),
                  logical_macs=sum(r['macs'] for r in run.layers),
                  logits_fp16_sha256=sha256(logits.tobytes()).hexdigest(),
                  max_abs_error=float(diff.max()), mean_abs_error=float(diff.mean()),
                  top5_fp16=top5(logits), top5_fp32=top5(reference))
    if args.export_sc is not None:
        names = [r['name'] for r in run.layers] + ['softmax']
        (args.export_sc/'order.json').write_text(json.dumps(names, indent=2)+'\n')
    payload = json.dumps(report, indent=2)
    (args.out/'summary.json').write_text(payload+'\n')
    print(payload)


if __name__ == '__main__':
    main()
