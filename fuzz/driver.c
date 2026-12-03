/*
 * libFuzzer driver for InnTRACE's Ruby parsers.
 *
 * InnTRACE validates untrusted JSON in several places: the survey
 * configuration, provider responses, the IPC result envelope, and the
 * competitor URL map.  Those parsers are Ruby, so ordinary libFuzzer
 * instrumentation cannot see inside them.  This driver bridges Ruby line
 * coverage into libFuzzer's 8-bit counter map:
 *
 *   - Ruby's Coverage module records executed lines.
 *   - InnTraceFuzz.feed hashes each executed "file:line" into a counter.
 *   - The C entry point registers that counter array with libFuzzer.
 *
 * Compile one binary per target.  See fuzz/build.sh.
 */

#include <ruby.h>
#include <ruby/encoding.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef FUZZ_MODE
#define FUZZ_MODE "config"
#endif
#ifndef FUZZ_TARGETS
#define FUZZ_TARGETS "fuzz/targets.rb"
#endif

#define MAP_SIZE 65536

static uint8_t counters[MAP_SIZE];
static uintptr_t pcs[2 * MAP_SIZE];
static unsigned long iterations;

extern void __sanitizer_cov_8bit_counters_init(uint8_t *, uint8_t *);
extern void __sanitizer_cov_pcs_init(const uintptr_t *, const uintptr_t *);

/* Called from Ruby once per executed line. */
static VALUE rb_cover(VALUE self, VALUE index)
{
    long i = NUM2LONG(index) & (MAP_SIZE - 1);
    (void)self;
    if (counters[i] != 255)
        counters[i]++;
    return Qnil;
}

static VALUE require_target(VALUE path)
{
    return rb_require(StringValueCStr(path));
}

static VALUE call_run(VALUE args)
{
    VALUE mod = rb_const_get(rb_cObject, rb_intern("InnTraceFuzz"));
    VALUE mode = rb_str_new_cstr(FUZZ_MODE);
    return rb_funcall(mod, rb_intern("run"), 2, mode, RARRAY_AREF(args, 0));
}

static void print_exception(VALUE error)
{
    VALUE message = rb_funcall(error, rb_intern("inspect"), 0);
    VALUE trace = rb_funcall(error, rb_intern("backtrace"), 0);
    VALUE trace_string = rb_funcall(trace, rb_intern("inspect"), 0);
    fprintf(stderr, "UNCAUGHT %s\n", StringValueCStr(message));
    fprintf(stderr, "BACKTRACE %s\n", StringValueCStr(trace_string));
}

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
    int state = 0;

    __sanitizer_cov_8bit_counters_init(counters, counters + MAP_SIZE);
    __sanitizer_cov_pcs_init(pcs, pcs + 2 * MAP_SIZE);

    ruby_sysinit(argc, argv);
    RUBY_INIT_STACK;
    ruby_init();

    /* ruby_options initializes the encoding database, which json/ext needs.
     * The compiled "-e 0" program is deliberately never executed. */
    {
        char *options[] = {"ruby", "-e", "0", NULL};
        ruby_options(3, options);
    }

    rb_eval_string("require 'coverage'; Coverage.start(lines: true)");
    rb_protect(require_target, rb_str_new_cstr(FUZZ_TARGETS), &state);
    if (state) {
        print_exception(rb_errinfo());
        exit(1);
    }

    {
        VALUE mod = rb_const_get(rb_cObject, rb_intern("InnTraceFuzz"));
        rb_define_singleton_method(mod, "cover", rb_cover, 1);
    }
    return 0;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    VALUE args = rb_ary_new();
    int state = 0;

    rb_ary_push(args, rb_str_new((const char *)data, (long)size));
    rb_protect(call_run, args, &state);
    if (state) {
        print_exception(rb_errinfo());
        rb_set_errinfo(Qnil);
        abort();
    }
    if ((++iterations & 1023) == 0)
        rb_gc_start();
    return 0;
}
