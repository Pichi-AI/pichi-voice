"""A1 PyTorch architecture, adapted from Powpowpow23/ru-pii-ner-a1 (src/ru_pii_ner/torch_model.py,
revision 67a6270bf24661bf62ea0e93582d02edcc8ee517), Apache License 2.0, Copyright the A1 authors.
The original loads model.safetensors into this exact module; output is [B,T,25,3] plus a pooled gate
that the released runtime does not use. Modifications here: none to the math, plus A1ExportWrapper
which drops the unused gate branch so only ner_logits is traced.
"""
import json
from pathlib import Path

import torch
from safetensors.torch import load_file
from torch import nn
from transformers import AutoConfig, AutoModel


class A1Model(nn.Module):
    def __init__(self, metadata):
        super().__init__()
        if metadata["head"] != "source":
            raise ValueError("this loader supports the A1 source head only")
        config = dict(metadata["backbone_config"])
        model_type = config.pop("model_type")
        self.backbone = AutoModel.from_config(AutoConfig.for_model(model_type, **config), attn_implementation="eager")
        self.types = tuple(metadata["types"])
        hidden = self.backbone.config.hidden_size
        self.dropout = nn.Dropout(0.1)
        labels = {int(k): v for k, v in self.backbone.config.id2label.items()}
        rename = {"FIRST_NAME": "FULL_NAME", "LAST_NAME": "FULL_NAME", "MIDDLE_NAME": "FULL_NAME",
                  "CREDIT_CARD": "CARD_NUMBER"}
        self.source_groups = {}
        for label in self.types:
            begin = [i for i, v in labels.items() if v.startswith("B-") and rename.get(v[2:], v[2:]) == label]
            inside = [i for i, v in labels.items() if v.startswith("I-") and rename.get(v[2:], v[2:]) == label]
            if begin and inside:
                self.source_groups[label] = (begin, inside, [i for i in labels if i not in begin + inside])
        self.aux_types = [t for t in self.types if t not in self.source_groups]
        self.ner = nn.Linear(hidden, len(labels))
        self.aux_ner = nn.Linear(hidden, len(self.aux_types) * 3)
        self.gate = nn.Sequential(nn.Linear(hidden * 3, hidden), nn.GELU(), nn.Dropout(.1), nn.Linear(hidden, 1))

    def forward(self, input_ids, attention_mask, token_type_ids=None):
        kwargs = {"input_ids": input_ids, "attention_mask": attention_mask}
        if token_type_ids is not None:
            kwargs["token_type_ids"] = token_type_ids
        hidden = self.backbone(**kwargs).last_hidden_state
        mask = attention_mask.unsqueeze(-1).to(hidden.dtype)
        average = (hidden * mask).sum(1) / mask.sum(1).clamp_min(1)
        maximum = hidden.masked_fill(mask == 0, -1e4).max(1).values
        gate = self.gate(torch.cat([hidden[:, 0], average, maximum], -1)).squeeze(-1)
        hidden = self.dropout(hidden)
        source = self.ner(hidden)
        auxiliary = self.aux_ner(hidden).reshape(*hidden.shape[:2], len(self.aux_types), 3)
        heads = []
        for label in self.types:
            if label in self.source_groups:
                begin, inside, other = self.source_groups[label]
                heads.append(torch.stack([source[:, :, other].max(-1).values,
                                          source[:, :, begin].max(-1).values, source[:, :, inside].max(-1).values], -1))
            else:
                heads.append(auxiliary[:, :, self.aux_types.index(label)])
        return torch.stack(heads, 2), gate

    @classmethod
    def from_directory(cls, directory, device="cpu"):
        path = Path(directory)
        metadata = json.loads((path / "model.json").read_text())
        model = cls(metadata)
        model.load_state_dict(load_file(str(path / "model.safetensors"), device="cpu"), strict=True)
        return model.to(device).eval()


class A1ExportWrapper(nn.Module):
    """ner_logits only, with static head slicing so the trace has no data-dependent reshape."""

    def __init__(self, model: A1Model):
        super().__init__()
        self.backbone = model.backbone
        # transformers builds the additive mask as (1 - mask) * finfo(float32).min. In an fp16 Core ML program that
        # constant becomes -inf and 0 * -inf = NaN for every token. A finite -1e4 is numerically identical after the
        # softmax and survives fp16.
        self.backbone.get_extended_attention_mask = self._finite_extended_mask
        self.ner = model.ner
        self.aux_ner = model.aux_ner
        self.types = model.types
        self.aux_types = model.aux_types
        self.groups = {}
        for label, (begin, inside, other) in model.source_groups.items():
            self.groups[label] = tuple(torch.tensor(x, dtype=torch.long) for x in (other, begin, inside))
        # Register as buffers so they travel with the module and are traced as constants.
        for label, tensors in self.groups.items():
            for name, tensor in zip(("other", "begin", "inside"), tensors):
                self.register_buffer(f"idx_{label}_{name}", tensor, persistent=False)

    @staticmethod
    def _finite_extended_mask(attention_mask, input_shape=None, device=None, dtype=None):
        mask = attention_mask[:, None, None, :].to(torch.float32)
        return (1.0 - mask) * -1e4

    def forward(self, input_ids, attention_mask, token_type_ids):
        hidden = self.backbone(input_ids=input_ids, attention_mask=attention_mask,
                               token_type_ids=token_type_ids).last_hidden_state
        source = self.ner(hidden)
        aux = self.aux_ner(hidden)
        heads = []
        for label in self.types:
            if label in self.groups:
                other = getattr(self, f"idx_{label}_other")
                begin = getattr(self, f"idx_{label}_begin")
                inside = getattr(self, f"idx_{label}_inside")
                heads.append(torch.stack([source.index_select(-1, other).max(-1).values,
                                          source.index_select(-1, begin).max(-1).values,
                                          source.index_select(-1, inside).max(-1).values], -1))
            else:
                k = self.aux_types.index(label)
                heads.append(aux[:, :, 3 * k:3 * k + 3])
        return torch.stack(heads, 2)
