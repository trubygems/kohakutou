/* Stands in for a library that has a static build, as libpact_ffi does. */
int koh_demo_add(int a, int b) { return a + b; }
int koh_demo_apply(int (*f)(int), int v) { return f(v); }
const char *koh_demo_name(void) { return "static demo"; }
