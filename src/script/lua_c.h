/* SPDX-License-Identifier: MPL-2.0 */
/*
 * Hand-written translate-c shim: build.zig translates this header into the Zig
 * module "lua_c" so the Lua host modules under src/script/ (host.zig,
 * image.zig and api/*.zig) can call the vendored Lua 5.4 C API. The vendored
 * headers themselves stay unmodified under vendor/lua.
 *
 * The includes are intentional re-exports for translate-c (luaL_newstate,
 * luaL_openlibs, luaL_checkinteger, ...), so keep them despite clangd's
 * unused-include diagnostics; `IWYU pragma: keep` marks that intent.
 */
#ifndef MIYU_LUA_C_H
#define MIYU_LUA_C_H
#include "../../vendor/lua/lauxlib.h" // IWYU pragma: keep
#include "../../vendor/lua/lua.h"     // IWYU pragma: keep
#include "../../vendor/lua/lualib.h"  // IWYU pragma: keep
#endif
