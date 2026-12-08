# Python runtime

PocketPy implements a Python subset and exposes the supported Zengy bridge functions and IDE stubs. No external CPython installation is required. Select this optional provider explicitly in a managed project. Full CPython compatibility, pip modules and unrestricted SDK access are not guaranteed.

## Published release and installation

[v0.1.0](https://github.com/zengyengine/scripting-python/releases/tag/v0.1.0) is published for Zengy SDK v0.3.0. From a compatible managed game:

```sh
zengy add scripting-python
```

Set script_language and entry_script in game.toml and run zengy run. Installing this provider does not expose every Zig API.

Managed projects generate provider composition; custom unmanaged applications wire their own dependencies. Consult the [registry](https://github.com/zengyengine/registry), [official documentation](https://github.com/zengyengine/website/blob/main/content/docs/packages/official/scripting-python.md) and [package usage](https://github.com/zengyengine/website/blob/main/content/docs/packages/using-packages.md). Run the standalone tests against the SDK pin in build.zig.zon. Published tags remain immutable.
