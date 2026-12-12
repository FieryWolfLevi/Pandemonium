# Third-party software

This package contains original Pandemonium code (LGPL-3.0-or-later; the API types are MIT, see LICENSE). It does not bundle another
script loader.

The native runtime statically links the Lua 5.4 interpreter (built from the
`lua-src` crate through `mlua`). Project: Lua, https://www.lua.org/

```text
Copyright (C) 1994-2024 Lua.org, PUC-Rio.

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

The runtime DLLs and the installer also contain third-party Rust crates. Their
names, versions, licences, sources and licence texts are listed in
THIRD-PARTY-LICENSES.md, which ships next to this file and with each release.

The PandemoniumLoader is not affiliated with the developer or publisher of
PUKEY GODDESS SHOT TRICK.
