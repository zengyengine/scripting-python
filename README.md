# Python runtime

PocketPy implements a Python subset and exposes the supported Zengy bridge functions and IDE stubs. No external CPython installation is required. Select this optional provider explicitly in your project build. Full CPython compatibility, pip modules and unrestricted SDK access are not guaranteed.

## Zig Build integration

PocketPy is an optional scripting provider. Add it as a Zig dependency only when the game uses scripting, then compose its public module in your project's `build.zig` with the SDK dependency selected by the project. Register the provider explicitly through the scripting host contract. Games that do not select a scripting provider do not need a VM.

Scripting Python 0.2.0 targets SDK 0.4.x; 0.1.0 targets SDK 0.3.x. Its `build.zig.zon` pins the SDK used for standalone work. Run `zig build test` with Zig 0.17.1. The generated API bridge remains language-neutral at the SDK boundary; Python-specific runtime and editor support live in this provider.
