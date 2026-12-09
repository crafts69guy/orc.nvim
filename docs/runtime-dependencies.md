# Standalone runtime dependencies

Put LuaJIT 2.1 on the PATH inherited by Claude Code and Codex. The CLI and agent
generator load `luv` and lunajson **1.2.3-1** from the LuaJIT system module paths
or the Lua 5.1 tree at `$HOME/.local/share/orc/rocks`. The same locations apply
to plugin cache copies, regardless of the project directory.

On macOS with Homebrew LuaJIT, LuaRocks and OpenSSL installed, install the rocks
into that user tree. A system-installed `luv` can also serve the user tree.

```fish
set orc_luajit_prefix (brew --prefix luajit)
set orc_rocks "$HOME/.local/share/orc/rocks"
luarocks --lua-version=5.1 --lua-dir="$orc_luajit_prefix" --tree="$orc_rocks" install luv
luarocks --lua-version=5.1 --lua-dir="$orc_luajit_prefix" --tree="$orc_rocks" install lunajson 1.2.3-1
```

On Linux, use the LuaJIT prefix for your installation with the same LuaRocks
commands. Orc accepts the user tree only under an absolute `HOME` and can use
system-installed dependencies with no `HOME` set. LuaJIT startup ignores
`LUA_INIT`, `LUA_PATH` and `LUA_CPATH`. Orc resolves symlinks before loading its
own modules and gives those modules precedence.

`orc.codec` loads OpenSSL `libcrypto` using the operating system's dynamic
library search, with a `libcrypto.so.3` fallback on Linux. The library must
export `SHA256` and `EVP_EncodeBlock`. Run `orc doctor` to check the launcher
and harness prerequisites.

## JSON compatibility

The fixtures compare exact generator string escapes and hook context fingerprint
bytes with Neovim. JSON values preserve explicit null, empty objects, arrays and
missing keys. Lua arrays must have consecutive integer keys starting at 1. Lua
objects use string keys, with `codec.empty_object()` selecting `{}` for an empty
table. Object key order and floating-point spelling may differ from Neovim.
Encoding and decoding preserve raw non-UTF-8 bytes in strings and object keys
for compatibility with Neovim and Unix filenames. Duplicate keys use the last
value. The finite-number check applies to values retained after that resolution.

Decoding accepts one complete document up to 16 MiB and 1,000 nested containers.
Before building the Lua tables, it applies a budget of 65,536 structural units.
Each container, comma and colon outside strings costs one unit. Each array also
reserves one unit for its first element. This bounds both tables and entries,
including shallow documents with many small values.
