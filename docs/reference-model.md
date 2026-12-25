# Integer reference model

A bit-exact integer reference of the 260K-parameter llama2 story model, meant to be matched later by hardware. `model_int.py` uses only
integer arrays and small lookup tables. The number rules are in `number-rules.md` (this folder).

## Files

- `export.py` float weights, calibration (texts sampled from the float model, seeds 100 to 119) and tables -> `model_int.npz` (INT16 KV cache) and `model_int_kv8.npz` (INT8 KV cache)
- `model_int.py` the integer model
- `evaluate.py` loss, agreement and greedy story on the evaluation texts (seeds 0 to 19), writes `result.json`
- `test_model.py` tests, `golden.npz` saved intermediate arrays for 4 tokens
- `model/` weights and tokenizer

## Run

    python -X utf8 export.py
    python -X utf8 evaluate.py
    python -X utf8 test_model.py

## Result (4,990 evaluation positions, float loss 1.3041)

| Package | KV cache | Loss | Top choice agrees with float | Greedy story matches float for |
|---|---|---|---|---|
| `model_int.npz` | INT16, 327,680 bytes | 1.3127 | 95.4 % | 68 tokens |
| `model_int_kv8.npz` | INT8, 163,840 bytes | 1.3225 | 93.3 % | 21 tokens |

Goal (loss at most 1.35) is met by both. Tables take 14,370 bytes. Settings were chosen on the calibration texts only (calibration loss with float 1.2669):
KV bits 8 or 16, headroom 1.0, 1.25, 1.5, 2.0 (and 0.6 to 0.9 for INT8), exp fraction 8 or 10 bits. With INT16 KV all settings
gave 1.2737 to 1.2739, so headroom does not matter; INT8 KV was best at headroom 1.0 (1.2875).
