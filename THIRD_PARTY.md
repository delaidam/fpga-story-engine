# Third-party material

## Story model and tokenizer

`model/stories260K.bin` and `model/tok512.bin` were made by Andrej Karpathy for the
[llama2.c](https://github.com/karpathy/llama2.c) project and come from
[karpathy/tinyllamas](https://huggingface.co/karpathy/tinyllamas/tree/main/stories260K) (MIT licence). The integer packages
`model_int.npz`, `model_int_kv8.npz` and `golden.npz` are derived from them. The model was trained on the
[TinyStories](https://huggingface.co/datasets/roneneldan/TinyStories) dataset (CDLA-Sharing-1.0), which is not included here.

    MIT License

    Copyright (c) 2023 Andrej

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.

## Digit images

`digits/digit_vectors.txt` holds 1,000 images from the Optical Recognition of Handwritten Digits data set by E. Alpaydin and
C. Kaynak (UCI Machine Learning Repository), taken from the copy in scikit-learn (`load_digits`).
