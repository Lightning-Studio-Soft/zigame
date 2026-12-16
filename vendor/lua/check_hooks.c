/*
** The hooks zigame's scripts never use, held to stock Lua on a Lua bump
** (PORTING.md -> "On a Lua bump"): a C count hook that yields, alone, with a
** line hook, and with call and return hooks. Built against stock Lua and
** against the patched files, the two outputs must be identical. Not part of
** the build: `lua_patch_tests.zig` covers what the engine relies on.
*/
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include <stdio.h>
static int fires = 0;
static void hook (lua_State *L, lua_Debug *ar) {
  int ev = ar->event;
  lua_getinfo(L, "l", ar);
  fires++;
  printf("%s %d:%d\n", ev == LUA_HOOKCOUNT ? "count" : "line", fires, ar->currentline);
  if (fires % 3 == 0) lua_yield(L, 0);
}
int main (void) {
  for (int mode = 0; mode < 3; mode++) {
    for (int n = 1; n <= 7; n += 3) {
      lua_State *L = luaL_newstate(); luaL_openlibs(L);
      lua_State *co = lua_newthread(L);
      luaL_loadstring(co, "local s = 0\nlocal function f(...) return select('#', ...) end\nfor i = 1, 12 do\n  s = s + f(i, i)\nend\nreturn s");
      fires = 0;
      int mask = mode == 0 ? LUA_MASKCOUNT : mode == 1 ? (LUA_MASKCOUNT | LUA_MASKLINE) : (LUA_MASKCOUNT | LUA_MASKCALL | LUA_MASKRET);
      lua_sethook(co, hook, mask, n);
      int nres, st;
      printf("mode %d n %d\n", mode, n);
      while ((st = lua_resume(co, L, 0, &nres)) == LUA_YIELD) { printf("yield\n"); lua_pop(co, nres); }
      printf("status %d result %lld\n", st, (long long)lua_tointeger(co, -1));
      lua_close(L);
    }
  }
  return 0;
}
