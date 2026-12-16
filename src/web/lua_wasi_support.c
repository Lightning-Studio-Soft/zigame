/*
 * What Lua 5.4 needs from a wasm32-wasi libc that this Zig pin's wasi-libc
 * does not provide (docs/WEB.md -> "Lua on wasm32-wasi"). Compiled into the
 * web Lua only (build.zig -> `webLua`); each item is the link error it removes.
 */
#include <errno.h>
#include <stddef.h>
#include <stdio.h>

/*
 * The `__c_longjmp` exception tag.
 *
 * Lua raises every error with longjmp. Compiled with `-mllvm -wasm-enable-sjlj`,
 * LLVM lowers setjmp to a `try` and longjmp to a `throw` of the tag named
 * `__c_longjmp`, and the runtime half (`__wasm_longjmp` in wasi-libc's
 * `setjmp/wasm32/rt.c`, which Zig ships inside libc.a) throws the same tag.
 * Neither side defines it on this pin: "wasm-ld: libc.a(rt.o): undefined
 * symbol: __c_longjmp". Its payload is one i32, the address of the jmp_buf's
 * argument block.
 */
__asm__(
    ".globl __c_longjmp\n"
    ".tagtype __c_longjmp i32\n"
    "__c_longjmp:\n");

/*
 * Three C functions WASI has no meaning for. wasi-libc declares them
 * (deprecated) and defines none, so a Lua that opens `io` and `os` — the play
 * test runner does, `harness/test_runner.zig` — fails to link ("undefined
 * symbol: tmpfile", "system", "tmpnam"). Each answers the way C allows a
 * libc without the facility to answer, so the Lua call reports an ordinary,
 * catchable failure: `io.tmpfile()` and `os.tmpname()` a Lua error with a
 * message, `os.execute()` "no shell".
 */
FILE *tmpfile(void) {
    errno = ENOTSUP;
    return NULL;
}

char *tmpnam(char *buffer) {
    (void)buffer;
    errno = ENOTSUP;
    return NULL;
}

int system(const char *command) {
    /* system(NULL) asks whether a shell exists: 0 is "no". */
    if (command == NULL) return 0;
    errno = ENOTSUP;
    return -1;
}
