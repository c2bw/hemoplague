/* Runtime support for the NIF wrappers that Hemoplague generates.
 *
 * Everything here is stateless: no globals, no allocation outside the calling
 * environment, and no pointer kept after a call returns. */
#ifndef HEMOPLAGUE_H
#define HEMOPLAGUE_H

#include <erl_nif.h>

/* The version that a library asks for. The VM refuses one newer than its own, and nothing here
 * needs more than this, so a library built with a newer Erlang also runs on OTP 27. */
#if ERL_NIF_MAJOR_VERSION == 2 && ERL_NIF_MINOR_VERSION > 17
#undef ERL_NIF_MINOR_VERSION
#define ERL_NIF_MINOR_VERSION 17
#endif

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define HP_UNUSED __attribute__((unused))

/* The trap record of the Blood runtime linked into this library. It belongs to
 * the calling thread and describes the last call into Blood. */
extern int32_t hemoplague_last_trap_code(void);
extern const char *hemoplague_last_trap_msg(void);

/* Blood's runtime registers a destructor with every thread that allocates, so the library must never
 * be unloaded. On Linux the linker flag nodelete takes care of that. macOS has none, but an open
 * handle that is never closed does the same. */
#ifdef __APPLE__
#include <dlfcn.h>
HP_UNUSED static bool hp_pin(void)
{
    Dl_info info;
    return dladdr((const void *)&hp_pin, &info) != 0 && dlopen(info.dli_fname, RTLD_LAZY) != NULL;
}
#else
HP_UNUSED static bool hp_pin(void) { return true; }
#endif

/* ---- Exceptions ---- */

static ERL_NIF_TERM hp_binary(ErlNifEnv *env, const char *text)
{
    ERL_NIF_TERM term;
    size_t size = strlen(text);
    unsigned char *data = enif_make_new_binary(env, size, &term);
    memcpy(data, text, size);
    return term;
}

/* How a call ended. HP_RAISE: the term is the reason of an exception. HP_RETRY: a normal scheduler
 * would have had to wait. */
enum hp_outcome { HP_VALUE, HP_RAISE, HP_RETRY };

typedef ERL_NIF_TERM (*hp_function)(ErlNifEnv *env, const ERL_NIF_TERM argv[],
                                    enum hp_outcome *outcome);

/* Calls from a normal scheduler report their time, so that the VM switches processes in time. A
 * time slice is about a millisecond. */
HP_UNUSED static void hp_report_time(ErlNifEnv *env, ErlNifTime start)
{
    ErlNifTime percent = (enif_monotonic_time(ERL_NIF_USEC) - start) / 10;
    if (percent > 0)
        enif_consume_timeslice(env, percent > 100 ? 100 : (int)percent);
}

/* Only in development, see the setting :warn_slow. */
#ifdef HP_WARN_SLOW
#include <stdatomic.h>

/* Writes to the log when a native has held a normal scheduler for more than a millisecond for the
 * third time. One slow call may only mean that the machine was busy. The process `logger` takes
 * such messages from the VM itself. */
HP_UNUSED static void hp_warn_slow(ErlNifEnv *env, ErlNifTime start, atomic_uint *calls,
                                   const char *function)
{
    ErlNifTime time = enif_monotonic_time(ERL_NIF_USEC) - start;
    ErlNifPid logger;
    char text[512];

    if (time <= 1000 || enif_thread_type() != ERL_NIF_THR_NORMAL_SCHEDULER ||
        atomic_fetch_add(calls, 1) != 2 ||
        !enif_whereis_pid(env, enif_make_atom(env, "logger"), &logger))
        return;
    enif_snprintf(text, sizeof(text),
                  "%s has held a normal scheduler for more than 1 ms in three calls, the last time "
                  "for %lu.%lu ms. Other processes have to wait meanwhile. Consider the option "
                  "schedule: :dirty_cpu of `native`, or {:dirty_cpu, above: size} if only large "
                  "arguments take long. To turn this off: config :hemoplague, warn_slow: false",
                  function, (unsigned long)(time / 1000), (unsigned long)(time % 1000 / 100));
    ERL_NIF_TERM meta = enif_make_new_map(env);
    enif_make_map_put(env, meta, enif_make_atom(env, "time"),
                      enif_make_int64(env, enif_time_offset(ERL_NIF_USEC) +
                                               enif_monotonic_time(ERL_NIF_USEC)), &meta);
    enif_send(env, &logger, NULL,
              enif_make_tuple5(env, enif_make_atom(env, "log"), enif_make_atom(env, "warning"),
                               enif_make_string(env, "~ts", ERL_NIF_LATIN1),
                               enif_make_list1(env, hp_binary(env, text)), meta));
}
#endif

/* Whether the sizes of the arguments add up to more than `limit`: the bytes of binaries, also of
 * those directly in a list, and the number of elements in lists and maps. Stops counting there. */
HP_UNUSED static bool hp_larger(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[], uint64_t limit)
{
    uint64_t total = 0;
    for (int i = 0; i < argc && total <= limit; i++) {
        ErlNifBinary binary;
        ERL_NIF_TERM head, tail = argv[i];
        size_t size;
        if (enif_is_binary(env, argv[i])) {
            if (enif_inspect_binary(env, argv[i], &binary))
                total += binary.size;
        } else if (enif_get_map_size(env, argv[i], &size)) {
            total += size;
        } else {
            while (total <= limit && enif_get_list_cell(env, tail, &head, &tail)) {
                total++;
                if (enif_is_binary(env, head) && enif_inspect_binary(env, head, &binary))
                    total += binary.size;
            }
        }
    }
    return total > limit;
}

static ERL_NIF_TERM hp_exception(ErlNifEnv *env, const char *module, ERL_NIF_TERM *keys,
                                 ERL_NIF_TERM *values, size_t count)
{
    ERL_NIF_TERM exception;
    keys[0] = enif_make_atom(env, "__struct__");
    values[0] = enif_make_atom(env, module);
    keys[1] = enif_make_atom(env, "__exception__");
    values[1] = enif_make_atom(env, "true");
    enif_make_map_from_arrays(env, keys, values, count, &exception);
    return exception;
}

/* An Elixir exception whose only field is `message`. */
HP_UNUSED static ERL_NIF_TERM hp_error(ErlNifEnv *env, const char *module, const char *message)
{
    ERL_NIF_TERM keys[3], values[3];
    keys[2] = enif_make_atom(env, "message");
    values[2] = hp_binary(env, message);
    return hp_exception(env, module, keys, values, 3);
}

/* Where in an argument a wrong term is, such as `.points[3].x`, and what it must be instead. Empty if
 * it is the argument itself. Written from the inside to the outside, only after a term was refused. */
static _Thread_local char hp_place[160];
static _Thread_local const char *hp_expected;
/* Whether an argument was refused because of its depth. */
static _Thread_local bool hp_too_deep;

/* `step` is how to get from a term to the one inside that `hp_place` starts from. */
HP_UNUSED static void hp_wrong_at(const char *step, const char *expected)
{
    char rest[sizeof(hp_place)];
    if (hp_place[0] == '\0')
        hp_expected = expected;
    memcpy(rest, hp_place, sizeof(rest));
    enif_snprintf(hp_place, sizeof(hp_place), "%s%s", step, rest);
    if (strlen(step) + strlen(rest) >= sizeof(hp_place))
        memcpy(hp_place + sizeof(hp_place) - 4, "...", 4);
}

/* The ArgumentError for an argument. `message` describes the whole of it. */
HP_UNUSED static ERL_NIF_TERM hp_argument_error(ErlNifEnv *env, int position, const char *function,
                                                const char *message)
{
    if (hp_too_deep) {
        char deep[400];
        hp_too_deep = false;
        hp_place[0] = '\0';
        enif_snprintf(deep, sizeof(deep), "argument %d of %s has too many levels: at most 64, and fewer if the type is large", position,
                      function);
        return hp_error(env, "Elixir.ArgumentError", deep);
    }
    if (hp_place[0] == '\0')
        return hp_error(env, "Elixir.ArgumentError", message);

    size_t size = sizeof(hp_place) + strlen(function) + strlen(hp_expected) + 64;
    char *text = enif_alloc(size);
    enif_snprintf(text, size, "argument %d of %s at %s must be %s", position, function, hp_place,
                  hp_expected);
    hp_place[0] = '\0';
    ERL_NIF_TERM error = hp_error(env, "Elixir.ArgumentError", text);
    enif_free(text);
    return error;
}

/* The names behind Blood's trap codes, from std/rt/mem.blood. */
static const char *hp_trap_kind(int32_t code)
{
    static const char *const kinds[] = {
        "unknown", "integer_overflow", "division_by_zero", "shift_out_of_bounds",
        "bounds_check", "requires_violation", "ensures_violation", "arena_out_of_memory",
        "step_budget_exceeded", "assertion_failed", "utf8_boundary", "heap_budget_exceeded",
        "callback_off_thread", "host_memory_limit", "host_depth_limit",
        "buffer_copy_budget_exceeded", "host_step_limit", "empty_read", "use_after_free",
        "double_free", "change_under_view", "deadlock"};
    size_t count = sizeof(kinds) / sizeof(kinds[0]);
    return code > 0 && (size_t)code < count ? kinds[code] : kinds[0];
}

/* A Hemoplague.TrapError from this thread's trap record. */
HP_UNUSED static ERL_NIF_TERM hp_trap_error(ErlNifEnv *env, const char *function, int32_t code)
{
    ERL_NIF_TERM keys[6], values[6];
    hp_place[0] = '\0';
    hp_too_deep = false;
    keys[2] = enif_make_atom(env, "function");
    values[2] = hp_binary(env, function);
    keys[3] = enif_make_atom(env, "kind");
    values[3] = enif_make_atom(env, hp_trap_kind(code));
    keys[4] = enif_make_atom(env, "code");
    values[4] = enif_make_int(env, code);
    keys[5] = enif_make_atom(env, "detail");
    values[5] = hp_binary(env, hemoplague_last_trap_msg());
    return hp_exception(env, "Elixir.Hemoplague.TrapError", keys, values, 6);
}

/* ---- Lists of numbers, in one block that lives as long as the call ---- */

typedef struct {
    void *data;
    size_t size;
} hp_numbers;

/* Runs when the variable goes out of scope, so also after a trap. */
HP_UNUSED static void hp_free_numbers(hp_numbers *numbers)
{
    if (numbers->data != NULL)
        enif_free(numbers->data);
}
#define HP_NUMBERS __attribute__((cleanup(hp_free_numbers))) hp_numbers

enum hp_read { HP_READ, HP_REFUSED, HP_NO_MEMORY };

/* Blood never gets NULL, also not for an empty list. */
#define HP_GET_NUMBERS(name, type)                                                       \
    HP_UNUSED static enum hp_read hp_get_list_##name(ErlNifEnv *env, ERL_NIF_TERM list,  \
                                                     hp_numbers *out, const char *expected) \
    {                                                                                    \
        unsigned length;                                                                 \
        ERL_NIF_TERM head, tail = list;                                                  \
        if (!enif_get_list_length(env, list, &length))                                   \
            return HP_REFUSED;                                                           \
        type *data = enif_alloc(((size_t)length + 1) * sizeof(type));                    \
        if (data == NULL)                                                                \
            return HP_NO_MEMORY;                                                         \
        out->data = data;                                                                \
        out->size = length;                                                              \
        for (unsigned i = 0; enif_get_list_cell(env, tail, &head, &tail); i++) {         \
            if (!hp_get_##name(env, head, &data[i])) {                                   \
                char step[16];                                                           \
                enif_snprintf(step, sizeof(step), "[%u]", i);                            \
                hp_wrong_at(step, expected);                                             \
                return HP_REFUSED;                                                       \
            }                                                                            \
        }                                                                                \
        return HP_READ;                                                                  \
    }

/* ---- Arguments: false means the term does not fit the type exactly ---- */

#define HP_GET_SIGNED(name, type, min, max)                                              \
    HP_UNUSED static bool hp_get_##name(ErlNifEnv *env, ERL_NIF_TERM term, type *out)    \
    {                                                                                    \
        ErlNifSInt64 value;                                                              \
        if (!enif_get_int64(env, term, &value) || value < (min) || value > (max))        \
            return false;                                                                \
        *out = (type)value;                                                              \
        return true;                                                                     \
    }

#define HP_GET_UNSIGNED(name, type, max)                                                 \
    HP_UNUSED static bool hp_get_##name(ErlNifEnv *env, ERL_NIF_TERM term, type *out)    \
    {                                                                                    \
        ErlNifUInt64 value;                                                              \
        if (!enif_get_uint64(env, term, &value) || value > (max))                        \
            return false;                                                                \
        *out = (type)value;                                                              \
        return true;                                                                     \
    }

HP_GET_SIGNED(i8, int8_t, INT8_MIN, INT8_MAX)
HP_GET_SIGNED(i16, int16_t, INT16_MIN, INT16_MAX)
HP_GET_SIGNED(i32, int32_t, INT32_MIN, INT32_MAX)
HP_GET_SIGNED(i64, int64_t, INT64_MIN, INT64_MAX)
HP_GET_UNSIGNED(u8, uint8_t, UINT8_MAX)
HP_GET_UNSIGNED(u16, uint16_t, UINT16_MAX)
HP_GET_UNSIGNED(u32, uint32_t, UINT32_MAX)
HP_GET_UNSIGNED(u64, uint64_t, UINT64_MAX)

HP_UNUSED static bool hp_get_f64(ErlNifEnv *env, ERL_NIF_TERM term, double *out)
{
    return enif_get_double(env, term, out);
}

/* Rounds to the nearest f32, but refuses a value beyond its range. */
HP_UNUSED static bool hp_get_f32(ErlNifEnv *env, ERL_NIF_TERM term, float *out)
{
    double value;
    if (!enif_get_double(env, term, &value))
        return false;
    *out = (float)value;
    return isfinite(*out);
}

HP_GET_NUMBERS(i8, int8_t)
HP_GET_NUMBERS(i16, int16_t)
HP_GET_NUMBERS(i32, int32_t)
HP_GET_NUMBERS(i64, int64_t)
HP_GET_NUMBERS(u16, uint16_t)
HP_GET_NUMBERS(u32, uint32_t)
HP_GET_NUMBERS(u64, uint64_t)
HP_GET_NUMBERS(f32, float)
HP_GET_NUMBERS(f64, double)

/* Set when the library loads. */
static ERL_NIF_TERM hp_true, hp_false;

HP_UNUSED static bool hp_get_bool(ErlNifEnv *env, ERL_NIF_TERM term, bool *out)
{
    (void)env;
    *out = term == hp_true;
    return *out || term == hp_false;
}

/* Borrows the bytes: they stay valid and unchanged until the NIF returns. */
HP_UNUSED static bool hp_get_binary(ErlNifEnv *env, ERL_NIF_TERM term, ErlNifBinary *out)
{
    return enif_inspect_binary(env, term, out);
}

#endif /* HEMOPLAGUE_H */
