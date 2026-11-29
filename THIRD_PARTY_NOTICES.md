# Third-party notices

## Racket CS runtime

Fulcrum's release pipeline builds with [Racket CS](https://github.com/racket/racket)
9.3 using Rivet's native packaging toolchain. Racket is available under
MIT OR Apache-2.0; its CS implementation incorporates Chez Scheme,
licensed under Apache-2.0. See the upstream [Racket license](https://github.com/racket/racket/blob/v9.3/LICENSE.txt)
and [Chez Scheme license](https://github.com/cisco/ChezScheme/blob/main/LICENSE).

This entry records the source-level runtime dependency. The exact bundled
shared libraries, versions, license texts and distribution obligations must
also be verified against each platform's actual release artifact; this
notice does not establish that the artifact inventory is complete.

## pinyin-data

Fulcrum includes a generated, tone-free lookup table derived from
[mozillazg/pinyin-data](https://github.com/mozillazg/pinyin-data) commit
9d05c9e29cb6a7e5c79f2f5279f5c1014246a19a (pinyin.txt version 0.15.0,
source SHA-256
90C11BD680CCFE7F2617A6E25ABDB1FB87B5540DF3E6F011CA50AAF3C7263A89).
The generated table removes tone marks, retains at most four readings per
Unicode code point, and is distributed under the following MIT license:

> Copyright (c) 2016 mozillazg
>
> Permission is hereby granted, free of charge, to any person obtaining a copy
> of this software and associated documentation files (the "Software"), to deal
> in the Software without restriction, including without limitation the rights
> to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
> copies of the Software, and to permit persons to whom the Software is
> furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in
> all copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
> IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
> FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
> AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
> LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
> OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.
