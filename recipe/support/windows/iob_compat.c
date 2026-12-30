/* UCRT has no __iob_func; GHC 9.2 RtsSymbols still references it.
 * Kept out of libmingw32_stubs: ghc-bootstrap's libcrt_compat defines it too,
 * so this is linked only into links that do not pull crt_compat (the ghc link). */
#include <stdio.h>
FILE *__cdecl __acrt_iob_func(unsigned index);
FILE *__cdecl __iob_func(void) { return __acrt_iob_func(0); }
