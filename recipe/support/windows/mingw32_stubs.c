/* MinGW32 UCRT Timezone Compatibility Stubs
 *
 * The bootstrap GHC's time library references __imp__timezone and __imp__tzname
 * which are MSVCRT symbols not available in UCRT.
 *
 * UCRT (modern Windows) doesn't export these - it uses _get_timezone()
 * and _get_tzname() functions instead. We provide stubs for compatibility.
 *
 * IMPORTANT: This library ONLY provides timezone symbols.
 * Do NOT add runtime initialization stubs (__main, TLS, etc.) here -
 * those must come from the normal MinGW CRT to avoid breaking pure C programs
 * like hsc2hs-generated test executables.
 */

/* The actual timezone data */
static char _tzname_std[] = "UTC";
static char _tzname_dst[] = "UTC";

/* These are the symbols that code links against directly */
long _timezone = 0;
char *_tzname[2] = { _tzname_std, _tzname_dst };

/* These are the __imp__ pointer symbols for dllimport semantics
 * The linker looks for these when resolving __declspec(dllimport) refs */
long *__imp__timezone = &_timezone;
char **__imp__tzname = _tzname;
