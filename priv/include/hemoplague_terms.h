/* The C side of `extern service Nif` in terms.blood, for bindings that pass more than scalars.
 *
 * The generated file that includes this defines the tables hp_atom_names, hp_shapes, hp_drops and
 * hp_resource_names. The arrays below are written when the library loads and only read later.
 *
 * Blood calls these functions while the NIF runs, on its thread and with its environment. They
 * never call into Blood, so a trap cannot unwind through them. */
#ifndef HEMOPLAGUE_TERMS_H
#define HEMOPLAGUE_TERMS_H

#include "hemoplague.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>

_Static_assert(sizeof(ERL_NIF_TERM) == sizeof(uint64_t), "Hemoplague needs a 64-bit VM");

static ERL_NIF_TERM hp_atoms[HP_ATOMS];
static ErlNifResourceType *hp_resource_types[HP_RESOURCES + 1];

#define HP_ENV ((ErlNifEnv *)(uintptr_t)env)
/* Positions among the atoms. */
#define HP_ATOM_TRUE 1
#define HP_ATOM_OK 3
#define HP_ATOM_ERROR 4
#define HP_ATOM_STRUCT 5
#define HP_ATOM_EXCEPTION 6

/* ---- Resources ----
 *
 * The values are in tables of the Blood runtime. A shard is one such table, with a lock for the
 * short time that it takes to look something up. `key` names the value in the table. It is 0 while
 * a call has taken the value out, and for good once the value is gone. The other fields say who
 * uses the value: any number of calls that read it, or one that has it for itself. The lock of the
 * shard protects them too.
 *
 * A call that traps while it reads never gives its share of the value back. Others can still read,
 * but nobody can have the value for themselves again, and it is never freed. */
typedef struct {
    ErlNifMutex *lock;
    ErlNifCond *changed;
    uint64_t table;
} hp_shard;

typedef struct {
    uint64_t key;
    hp_shard *shard;
    uint32_t kind;
    uint32_t readers;
    uint32_t waiting; /* Calls that want the value for themselves. */
    bool taken;
    bool only_read; /* A call trapped while it read the value. */
} hp_resource;

typedef struct {
    hp_resource *resource;
    bool alone;
} hp_held;

/* The resources of one call. */
typedef struct {
    size_t count;
    size_t capacity;
    hp_held *held;
    hp_held few[4];
} hp_call;

#define HP_SHARDS 32
static hp_shard hp_shards[HP_RESOURCES + 1][HP_SHARDS];
static atomic_uint hp_next_shard;

/* The shard that Blood code on this thread has locked. A trap can leave it so. */
static _Thread_local hp_shard *hp_inside;

HP_UNUSED static void hp_escape(void)
{
    if (hp_inside != NULL)
        enif_mutex_unlock(hp_inside->lock);
    hp_inside = NULL;
}

static void hp_destroy(ErlNifEnv *env, void *object)
{
    hp_resource *resource = object;
    (void)env;
    if (resource->key != 0) {
        hp_drops[resource->kind]((uint64_t)(uintptr_t)resource);
        hp_escape();
    }
}

HP_UNUSED static bool hp_get_resource(ErlNifEnv *env, ERL_NIF_TERM term, uint32_t kind,
                                      hp_resource **out)
{
    void *object;
    if (!enif_get_resource(env, term, hp_resource_types[kind], &object))
        return false;
    *out = object;
    return true;
}

HP_UNUSED static void hp_hold(hp_call *call, hp_resource *resource, bool alone)
{
    if (call->count == call->capacity) {
        hp_held *more = enif_alloc(2 * call->capacity * sizeof(hp_held));
        memcpy(more, call->held, call->count * sizeof(hp_held));
        if (call->held != call->few)
            enif_free(call->held);
        call->held = more;
        call->capacity *= 2;
    }
    call->held[call->count++] = (hp_held){resource, alone};
}

HP_UNUSED static void hp_forget(hp_call *call)
{
    if (call->held != call->few)
        enif_free(call->held);
}

static void hp_unlock_first(hp_call *call, size_t count)
{
    for (size_t i = 0; i < count; i++) {
        hp_resource *resource = call->held[i].resource;
        enif_mutex_lock(resource->shard->lock);
        if (call->held[i].alone)
            resource->taken = false;
        else
            resource->readers--;
        if (resource->readers == 0)
            enif_cond_broadcast(resource->shard->changed);
        enif_mutex_unlock(resource->shard->lock);
    }
    hp_forget(call);
}

HP_UNUSED static void hp_unlock(hp_call *call) { hp_unlock_first(call, call->count); }

static int hp_by_address(const void *a, const void *b)
{
    uintptr_t left = (uintptr_t)((const hp_held *)a)->resource;
    uintptr_t right = (uintptr_t)((const hp_held *)b)->resource;
    return (left > right) - (left < right);
}

enum hp_locked { HP_LOCKED, HP_BUSY, HP_TWICE, HP_GONE, HP_ONLY_READ };

/* Locks all resources of a call or none. A normal scheduler must not wait for another call, so it
 * gets HP_BUSY and moves the call to a dirty scheduler. That one waits, and locks in the order of
 * the addresses: two calls can then never wait for each other. A call that wants a value for itself
 * goes before later ones that only read. */
HP_UNUSED static enum hp_locked hp_lock(hp_call *call)
{
    bool wait = enif_thread_type() != ERL_NIF_THR_NORMAL_SCHEDULER;
    size_t count = 0;

    if (call->count > 1) {
        qsort(call->held, call->count, sizeof(hp_held), hp_by_address);
        for (size_t i = 1; i < call->count; i++) {
            if (call->held[i].resource != call->held[count].resource) {
                call->held[++count] = call->held[i];
            } else if (call->held[i].alone || call->held[count].alone) {
                hp_forget(call);
                return HP_TWICE;
            }
        }
        call->count = count + 1;
    }
    for (size_t i = 0; i < call->count; i++) {
        hp_resource *resource = call->held[i].resource;
        hp_shard *shard = resource->shard;
        bool alone = call->held[i].alone;
        enum hp_locked failure = HP_LOCKED;

        enif_mutex_lock(shard->lock);
        while (resource->taken || (alone ? resource->readers : resource->waiting) > 0) {
            if (!wait) {
                failure = HP_BUSY;
                break;
            }
            resource->waiting += alone;
            enif_cond_wait(shard->changed, shard->lock);
            resource->waiting -= alone;
        }
        if (failure == HP_LOCKED && (resource->key == 0 || (alone && resource->only_read))) {
            failure = resource->key == 0 ? HP_GONE : HP_ONLY_READ;
            /* This one may have been what others waited for. */
            enif_cond_broadcast(shard->changed);
        }
        if (failure == HP_LOCKED) {
            resource->taken = alone;
            resource->readers += !alone;
        }
        enif_mutex_unlock(shard->lock);
        if (failure != HP_LOCKED) {
            hp_unlock_first(call, i);
            return failure;
        }
    }
    return HP_LOCKED;
}

/* After a trap, on the same thread. Unlocks too. What the call may have changed is half done, so its
 * value goes. That includes values which readers can change, see `steady?` in library.ex. */
HP_UNUSED static void hp_lose(hp_call *call)
{
    for (size_t i = 0; i < call->count; i++) {
        hp_resource *resource = call->held[i].resource;
        if (!call->held[i].alone && hp_steady[resource->kind]) {
            enif_mutex_lock(resource->shard->lock);
            resource->only_read = true;
            enif_mutex_unlock(resource->shard->lock);
            continue;
        }
        hp_drops[resource->kind]((uint64_t)(uintptr_t)resource);
        hp_escape();
    }
    hp_unlock(call);
}

#define HP_RESOURCE(value) ((hp_resource *)(uintptr_t)(value))

uint64_t hp_term_new_resource(uint32_t kind)
{
    hp_resource *resource = enif_alloc_resource(hp_resource_types[kind], sizeof(hp_resource));
    unsigned shard = atomic_fetch_add_explicit(&hp_next_shard, 1, memory_order_relaxed);
    *resource = (hp_resource){.shard = &hp_shards[kind][shard % HP_SHARDS], .kind = kind};
    return (uint64_t)(uintptr_t)resource;
}

uint64_t hp_term_resource_term(uint64_t env, uint64_t resource)
{
    ERL_NIF_TERM term = enif_make_resource(HP_ENV, HP_RESOURCE(resource));
    enif_release_resource(HP_RESOURCE(resource));
    return term;
}

/* The resource of a term that `hp_term_collect` accepted. */
uint64_t hp_term_resource(uint64_t env, uint64_t term, uint32_t kind)
{
    hp_resource *resource = NULL;
    hp_get_resource(HP_ENV, term, kind, &resource);
    return (uint64_t)(uintptr_t)resource;
}

int32_t hp_term_collect(uint64_t env, uint64_t call, uint64_t term, uint32_t kind)
{
    hp_resource *resource;
    if (!hp_get_resource(HP_ENV, term, kind, &resource))
        return 0;
    hp_hold((hp_call *)(uintptr_t)call, resource, true);
    return 1;
}

uint64_t hp_term_enter(uint64_t resource)
{
    hp_shard *shard = HP_RESOURCE(resource)->shard;
    enif_mutex_lock(shard->lock);
    hp_inside = shard;
    return shard->table;
}

uint64_t hp_term_key(uint64_t resource) { return HP_RESOURCE(resource)->key; }

void hp_term_leave(uint64_t resource, uint64_t key)
{
    HP_RESOURCE(resource)->key = key;
    hp_escape();
}

/* Once for each library, also if its module is loaded again. */
static bool hp_make_shards(uint32_t kind)
{
    for (size_t i = 0; i < HP_SHARDS; i++) {
        hp_shard *shard = &hp_shards[kind][i];
        if (shard->table != 0)
            continue;
        shard->lock = enif_mutex_create((char *)"hemoplague.shard");
        shard->changed = enif_cond_create((char *)"hemoplague.shard");
        if (shard->lock == NULL || shard->changed == NULL)
            return false;
        shard->table = hp_tables[kind]();
        if (shard->table == 0 || hemoplague_last_trap_code() != 0)
            return false;
    }
    return true;
}

/* ---- Jobs: calls on a thread of their own ----
 *
 * A job is the resource behind the reference that Elixir gets. The VM tells it when the caller is
 * gone. Its task belongs to the thread. */
typedef struct {
    atomic_bool cancelled;
    ErlNifPid caller;
} hp_job;

typedef struct {
    hp_job *job;
    ErlNifEnv *env;
    ERL_NIF_TERM reference;
    hp_function function;
    ERL_NIF_TERM argv[];
} hp_task;

#define HP_MAX_JOBS 1024
#define HP_JOB_STACK (8 * 1024 * 1024)

static ErlNifResourceType *hp_job_type;
static atomic_int hp_jobs;

/* The job of this thread, or NULL on a thread of the VM. */
static _Thread_local hp_job *hp_current;

static void hp_job_down(ErlNifEnv *env, void *object, ErlNifPid *pid, ErlNifMonitor *monitor)
{
    (void)env; (void)pid; (void)monitor;
    atomic_store(&((hp_job *)object)->cancelled, true);
}

static void *hp_run(void *argument)
{
    hp_task *task = argument;
    hp_job *job = task->job;
    enum hp_outcome outcome = HP_VALUE;

    hp_current = job;
    ERL_NIF_TERM term = task->function(task->env, task->argv, &outcome);
    hp_current = NULL;
    term = enif_make_tuple2(task->env, hp_atoms[outcome == HP_VALUE ? HP_ATOM_OK : HP_ATOM_ERROR],
                            term);
    term = enif_make_tuple2(task->env, task->reference, term);
    /* Before the message, so that its receiver can start another. */
    atomic_fetch_sub(&hp_jobs, 1);
    enif_send(NULL, &job->caller, task->env, term);
    enif_free_env(task->env);
    enif_free(task);
    enif_release_resource(job);
    return NULL;
}

/* Starts a call and returns a %Hemoplague.Job{}. */
HP_UNUSED static ERL_NIF_TERM hp_start(ErlNifEnv *env, const char *module, hp_function function,
                                       int argc, const ERL_NIF_TERM argv[])
{
    pthread_t thread;
    pthread_attr_t attributes;
    ErlNifMonitor monitor;

    if (atomic_fetch_add(&hp_jobs, 1) >= HP_MAX_JOBS) {
        atomic_fetch_sub(&hp_jobs, 1);
        return enif_raise_exception(env, enif_make_atom(env, "system_limit"));
    }

    hp_job *job = enif_alloc_resource(hp_job_type, sizeof(hp_job));
    hp_task *task = enif_alloc(sizeof(hp_task) + (size_t)argc * sizeof(ERL_NIF_TERM));
    ERL_NIF_TERM reference = enif_make_resource(env, job);

    atomic_init(&job->cancelled, false);
    enif_self(env, &job->caller);
    if (enif_monitor_process(env, job, &job->caller, &monitor) != 0)
        atomic_store(&job->cancelled, true);

    task->job = job;
    task->env = enif_alloc_env();
    task->reference = enif_make_copy(task->env, reference);
    task->function = function;
    for (int i = 0; i < argc; i++)
        task->argv[i] = enif_make_copy(task->env, argv[i]);

    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attributes, HP_JOB_STACK);
    int failed = pthread_create(&thread, &attributes, hp_run, task);
    pthread_attr_destroy(&attributes);

    if (failed) {
        atomic_fetch_sub(&hp_jobs, 1);
        enif_free_env(task->env);
        enif_free(task);
        enif_release_resource(job);
        return enif_raise_exception(env, enif_make_atom(env, "system_limit"));
    }

    ERL_NIF_TERM result = enif_make_new_map(env);
    enif_make_map_put(env, result, hp_atoms[HP_ATOM_STRUCT],
                      enif_make_atom(env, "Elixir.Hemoplague.Job"), &result);
    enif_make_map_put(env, result, enif_make_atom(env, "module"), enif_make_atom(env, module),
                      &result);
    enif_make_map_put(env, result, enif_make_atom(env, "ref"), reference, &result);
    return result;
}

HP_UNUSED static ERL_NIF_TERM hp_cancel(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    void *job;
    (void)argc;
    if (!enif_get_resource(env, argv[0], hp_job_type, &job))
        return enif_make_badarg(env);
    atomic_store(&((hp_job *)job)->cancelled, true);
    return hp_atoms[HP_ATOM_OK];
}

/* A type is named after its library, so that code of another version refuses its values. */
static int hp_load(ErlNifEnv *env)
{
    for (size_t i = 0; i < HP_ATOMS; i++)
        hp_atoms[i] = enif_make_atom(env, hp_atom_names[i]);
    for (size_t i = 0; hp_resource_names[i] != NULL; i++) {
        char name[256];
        int size = enif_snprintf(name, sizeof(name), "%s %s", HP_BUILD, hp_resource_names[i]);
        if (size < 0 || (size_t)size >= sizeof(name))
            return -1;
        hp_resource_types[i] = enif_open_resource_type(
            env, NULL, name, hp_destroy, ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL);
        if (hp_resource_types[i] == NULL || !hp_make_shards((uint32_t)i))
            return -1;
    }
    char name[64];
    ErlNifResourceTypeInit callbacks = {NULL, NULL, hp_job_down, 3, NULL};
    enif_snprintf(name, sizeof(name), "%s job", HP_BUILD);
    hp_job_type = enif_open_resource_type_x(env, name, &callbacks,
                                            ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL);
    return hp_job_type == NULL ? -1 : 0;
}

/* ---- Where a wrong term is, see hp_place ---- */

/* A short key as in Elixir, or `...`. All of it is ASCII. */
static void hp_write_key(ErlNifEnv *env, ERL_NIF_TERM key, char *out, size_t size)
{
    ErlNifBinary binary;
    ErlNifSInt64 small;
    ErlNifUInt64 large;
    double real;
    unsigned length;
    bool plain;

    if (enif_is_atom(env, key))
        plain = enif_get_atom_length(env, key, &length, ERL_NIF_LATIN1) && length <= 40;
    else
        /* Printing an integer of any size could take seconds. */
        plain = enif_get_int64(env, key, &small) || enif_get_uint64(env, key, &large) ||
                enif_get_double(env, key, &real);

    enif_snprintf(out, size, "...");
    if (enif_is_binary(env, key) && enif_inspect_binary(env, key, &binary) && binary.size <= 40) {
        plain = true;
        for (size_t i = 0; i < binary.size; i++)
            plain = plain && binary.data[i] >= ' ' && binary.data[i] <= '~' &&
                    binary.data[i] != '"' && binary.data[i] != '\\';
        if (plain)
            enif_snprintf(out, size, "\"%.*s\"", (int)binary.size, (const char *)binary.data);
    } else if (plain) {
        enif_snprintf(out, size, "%T", key);
    }
    for (size_t i = 0; out[i] != '\0'; i++)
        if (out[i] < ' ' || out[i] > '~')
            out[i] = '?';
}

/* `value` is a position, for a field that of its name among the atoms, or the key of a map. */
void hp_term_wrong_at(uint64_t env, uint32_t kind, uint64_t value, uint32_t expected)
{
    char step[80], key[64];
    if (kind == 2) {
        /* A name can be longer than the rest. */
        char field[300];
        enif_snprintf(field, sizeof(field), ".%s", hp_atom_names[value]);
        hp_wrong_at(field, hp_descriptions[expected]);
        return;
    }
    switch (kind) {
    case 0:
        enif_snprintf(step, sizeof(step), "[%lu]", (unsigned long)value);
        break;
    case 1:
        enif_snprintf(step, sizeof(step), ".elem(%lu)", (unsigned long)value);
        break;
    default:
        hp_write_key(HP_ENV, value, key, sizeof(key));
        enif_snprintf(step, sizeof(step), kind == 3 ? "[%s]" : ".key(%s)", key);
    }
    hp_wrong_at(step, hp_descriptions[expected]);
}

/* After a variant without a tag was tried, and another may fit. */
void hp_term_right(void) { hp_place[0] = '\0'; }

/* After another did fit, so that the depth of the first is no error. `deep` is what `hp_term_deep`
 * gave before the first: the enum may itself be in a variant that was not the first. */
uint32_t hp_term_deep(void) { return hp_too_deep; }
void hp_term_fits(uint32_t deep) { hp_too_deep = deep != 0; }

/* ---- Levels of types that contain themselves ---- */

#define HP_MAX_LEVELS 64
/* A level can need any amount of the stack, and that of a dirty scheduler has only 320 KB. */
#define HP_MAX_STACK (128 * 1024)
/* What a term may need more when it is read again, from a function with a larger frame. */
#define HP_SPARE_STACK (16 * 1024)

static _Thread_local struct { uint32_t level; uintptr_t start; uintptr_t limit; } hp_nesting;

static void hp_nest(void)
{
    char here;
    hp_nesting.level = 0;
    hp_nesting.start = (uintptr_t)&here;
    /* The thread of a job has more, and the code of the user may have used some before a message. */
    hp_nesting.limit = hp_current != NULL ? HP_JOB_STACK / 2 : HP_MAX_STACK;
    hp_too_deep = false;
}

/* After all terms with resources were found to fit. They are then read again, which must not fail:
 * the resources would be gone. */
HP_UNUSED static void hp_scanned(void) { hp_nesting.limit += HP_SPARE_STACK; }

/* The new level, or 0 if it is too deep. */
uint32_t hp_term_level_down(void)
{
    char here;
    uintptr_t at = (uintptr_t)&here, start = hp_nesting.start;
    if (hp_nesting.level >= HP_MAX_LEVELS || (at < start ? start - at : at - start) > hp_nesting.limit) {
        hp_too_deep = true;
        return 0;
    }
    return ++hp_nesting.level;
}

void hp_term_level_up(uint32_t level) { hp_nesting.level = level - 1; }

/* ---- Terms. A function that returns int32_t gives 0 if the term does not fit. ---- */

uint64_t hp_term_atom(uint32_t index) { return hp_atoms[index]; }

#define HP_TERM_GET(name, type)                                                          \
    int32_t hp_term_get_##name(uint64_t env, uint64_t term, type *out)                   \
    {                                                                                    \
        return hp_get_##name(HP_ENV, term, out);                                         \
    }

HP_TERM_GET(i8, int8_t)
HP_TERM_GET(i16, int16_t)
HP_TERM_GET(i32, int32_t)
HP_TERM_GET(i64, int64_t)
HP_TERM_GET(u8, uint8_t)
HP_TERM_GET(u16, uint16_t)
HP_TERM_GET(u32, uint32_t)
HP_TERM_GET(u64, uint64_t)
HP_TERM_GET(f32, float)
HP_TERM_GET(f64, double)

uint64_t hp_term_make_i64(uint64_t env, int64_t x) { return enif_make_int64(HP_ENV, x); }
uint64_t hp_term_make_u64(uint64_t env, uint64_t x) { return enif_make_uint64(HP_ENV, x); }
uint64_t hp_term_make_f64(uint64_t env, double x) { return enif_make_double(HP_ENV, x); }

int64_t hp_term_binary_size(uint64_t env, uint64_t term)
{
    ErlNifBinary binary;
    return enif_inspect_binary(HP_ENV, term, &binary) ? (int64_t)binary.size : -1;
}

void hp_term_copy_binary(uint64_t env, uint64_t term, uint8_t *out, size_t size)
{
    ErlNifBinary binary;
    if (size > 0 && enif_inspect_binary(HP_ENV, term, &binary) && binary.size == size)
        memcpy(out, binary.data, size);
}

/* The `[u8]` arguments of the call on this thread, which its result may have parts of. They are
 * terms of `env`, so a message, which has an environment of its own, cannot refer to them. */
typedef struct {
    ErlNifBinary binary;
    ERL_NIF_TERM term;
} hp_source;

static _Thread_local struct {
    ErlNifEnv *env;
    const hp_source *sources;
    size_t count;
} hp_borrowed;

/* A part up to this size is copied. That takes no more memory than a reference to it, and does not
 * keep the whole argument alive. */
#define HP_SMALL_PART 64

/* Bytes that lie inside of an argument become a part of it, as with binary_part/3. */
static bool hp_find_part(ErlNifEnv *env, const uint8_t *data, size_t size, ERL_NIF_TERM *out)
{
    if (size <= HP_SMALL_PART || env != hp_borrowed.env)
        return false;
    for (size_t i = 0; i < hp_borrowed.count; i++) {
        const hp_source *source = &hp_borrowed.sources[i];
        uintptr_t start = (uintptr_t)source->binary.data;
        uintptr_t at = (uintptr_t)data;
        if (at < start || at - start > source->binary.size ||
            size > source->binary.size - (at - start))
            continue;
        *out = enif_make_sub_binary(env, source->term, at - start, size);
        return true;
    }
    return false;
}

uint64_t hp_term_make_binary(uint64_t env, const uint8_t *data, size_t size)
{
    ERL_NIF_TERM term;
    if (hp_find_part(HP_ENV, data, size, &term))
        return term;
    unsigned char *out = enif_make_new_binary(HP_ENV, size, &term);
    if (size > 0)
        memcpy(out, data, size);
    return term;
}

int64_t hp_term_list_length(uint64_t env, uint64_t term)
{
    unsigned length;
    return enif_get_list_length(HP_ENV, term, &length) ? (int64_t)length : -1;
}

void hp_term_list_items(uint64_t env, uint64_t term, uint64_t *out, size_t count)
{
    ERL_NIF_TERM head, tail = term;
    for (size_t i = 0; i < count && enif_get_list_cell(HP_ENV, tail, &head, &tail); i++)
        out[i] = head;
}

/* The address of a {pointer, length} pair, valid until the next call on this thread, or 0. */
uint64_t hp_term_binary_view(uint64_t env, uint64_t term)
{
    static _Thread_local struct { const uint8_t *data; size_t size; } view;
    ErlNifBinary binary;
    if (!enif_inspect_binary(HP_ENV, term, &binary))
        return 0;
    view.data = binary.size > 0 ? binary.data : (const uint8_t *)&view;
    view.size = binary.size;
    return (uint64_t)(uintptr_t)&view;
}

/* The same for bytes that are known to be UTF-8, which Blood then reads as a `view str`. */
uint64_t hp_term_str_slot(const uint8_t *data, size_t size)
{
    static _Thread_local struct { const uint8_t *data; size_t size; } view;
    view.data = data;
    view.size = size;
    return (uint64_t)(uintptr_t)&view;
}

uint64_t hp_term_make_list(uint64_t env, const uint64_t *items, size_t count)
{
    ERL_NIF_TERM list = enif_make_list(HP_ENV, 0);
    while (count-- > 0)
        list = enif_make_list_cell(HP_ENV, items[count], list);
    return list;
}

/* 0 if an element has no term, which only NaN and infinity have not. */
#define HP_TERM_NUMBERS(name, type, make, valid)                                         \
    uint64_t hp_term_make_list_##name(uint64_t env, const type *items, size_t count)     \
    {                                                                                    \
        ERL_NIF_TERM list = enif_make_list(HP_ENV, 0);                                   \
        while (count-- > 0) {                                                            \
            if (!(valid))                                                                \
                return 0;                                                                \
            list = enif_make_list_cell(HP_ENV, make(HP_ENV, items[count]), list);        \
        }                                                                                \
        return list;                                                                     \
    }                                                                                    \
    /* The position of the first element that does not fit, or -1. */                     \
    int64_t hp_term_get_list_##name(uint64_t env, uint64_t term, type *out, size_t count) \
    {                                                                                    \
        ERL_NIF_TERM head, tail = term;                                                  \
        for (size_t i = 0; i < count && enif_get_list_cell(HP_ENV, tail, &head, &tail); i++) \
            if (!hp_get_##name(HP_ENV, head, &out[i]))                                   \
                return (int64_t)i;                                                       \
        return -1;                                                                       \
    }

HP_TERM_NUMBERS(i8, int8_t, enif_make_int64, true)
HP_TERM_NUMBERS(i16, int16_t, enif_make_int64, true)
HP_TERM_NUMBERS(i32, int32_t, enif_make_int64, true)
HP_TERM_NUMBERS(i64, int64_t, enif_make_int64, true)
HP_TERM_NUMBERS(u16, uint16_t, enif_make_uint64, true)
HP_TERM_NUMBERS(u32, uint32_t, enif_make_uint64, true)
HP_TERM_NUMBERS(u64, uint64_t, enif_make_uint64, true)
HP_TERM_NUMBERS(f32, float, enif_make_double, isfinite(items[count]))
HP_TERM_NUMBERS(f64, double, enif_make_double, isfinite(items[count]))

int32_t hp_term_get_tuple(uint64_t env, uint64_t term, uint64_t *out, size_t count)
{
    int arity;
    const ERL_NIF_TERM *items;
    if (!enif_get_tuple(HP_ENV, term, &arity, &items) || (size_t)arity != count)
        return 0;
    for (size_t i = 0; i < count; i++)
        out[i] = items[i];
    return 1;
}

uint64_t hp_term_make_tuple(uint64_t env, const uint64_t *items, size_t count)
{
    return enif_make_tuple_from_array(HP_ENV, (const ERL_NIF_TERM *)items, (unsigned)count);
}

int64_t hp_term_map_size(uint64_t env, uint64_t term)
{
    size_t size;
    return enif_get_map_size(HP_ENV, term, &size) ? (int64_t)size : -1;
}

int32_t hp_term_map_entries(uint64_t env, uint64_t term, uint64_t *keys, size_t count,
                            uint64_t *values, size_t value_count)
{
    ErlNifMapIterator iterator;
    ERL_NIF_TERM key, value;
    size_t i = 0;
    if (!enif_map_iterator_create(HP_ENV, term, &iterator, ERL_NIF_MAP_ITERATOR_FIRST))
        return 0;
    while (i < count && i < value_count &&
           enif_map_iterator_get_pair(HP_ENV, &iterator, &key, &value)) {
        keys[i] = key;
        values[i++] = value;
        enif_map_iterator_next(HP_ENV, &iterator);
    }
    enif_map_iterator_destroy(HP_ENV, &iterator);
    return i == count;
}

/* Of equal keys, the last one counts. Only a `beam.Value` can have them. */
uint64_t hp_term_make_map(uint64_t env, const uint64_t *keys, size_t count, const uint64_t *values,
                          size_t value_count)
{
    ERL_NIF_TERM map = enif_make_new_map(HP_ENV);
    (void)value_count;
    if (count > 0 && !enif_make_map_from_arrays(HP_ENV, (ERL_NIF_TERM *)(uintptr_t)keys,
                                                (ERL_NIF_TERM *)(uintptr_t)values, count, &map)) {
        map = enif_make_new_map(HP_ENV);
        for (size_t i = 0; i < count; i++)
            enif_make_map_put(HP_ENV, map, keys[i], values[i], &map);
    }
    return map;
}

/* A shape is a map with a fixed set of keys. `module` is that of an Elixir struct, or the atom 0,
 * which is nil. */
int32_t hp_term_get_shape(uint64_t env, uint64_t term, uint32_t shape, uint64_t *out, size_t count)
{
    size_t size;
    ERL_NIF_TERM value;
    uint32_t module = hp_shapes[shape].module;
    if (!enif_get_map_size(HP_ENV, term, &size) || 
        size != count + (module != 0) + hp_shapes[shape].exception)
        return 0;
    if (module != 0 && (!enif_get_map_value(HP_ENV, term, hp_atoms[HP_ATOM_STRUCT], &value) ||
                        value != hp_atoms[module]))
        return 0;
    if (hp_shapes[shape].exception &&
        (!enif_get_map_value(HP_ENV, term, hp_atoms[HP_ATOM_EXCEPTION], &value) ||
         value != hp_atoms[HP_ATOM_TRUE]))
        return 0;
    for (size_t i = 0; i < count; i++) {
        if (!enif_get_map_value(HP_ENV, term, hp_atoms[hp_shapes[shape].keys[i]], &value))
            return 0;
        out[i] = value;
    }
    return 1;
}

uint64_t hp_term_make_shape(uint64_t env, uint32_t shape, const uint64_t *values, size_t count)
{
    ERL_NIF_TERM map = enif_make_new_map(HP_ENV);
    if (hp_shapes[shape].module != 0)
        enif_make_map_put(HP_ENV, map, hp_atoms[HP_ATOM_STRUCT],
                          hp_atoms[hp_shapes[shape].module], &map);
    if (hp_shapes[shape].exception)
        enif_make_map_put(HP_ENV, map, hp_atoms[HP_ATOM_EXCEPTION], hp_atoms[HP_ATOM_TRUE], &map);
    for (size_t i = 0; i < count; i++)
        enif_make_map_put(HP_ENV, map, hp_atoms[hp_shapes[shape].keys[i]], values[i], &map);
    return map;
}

/* The numbers of ErlNifTermType. */
int32_t hp_term_type(uint64_t env, uint64_t term) { return (int32_t)enif_term_type(HP_ENV, term); }

uint64_t hp_term_tuple_size(uint64_t env, uint64_t term)
{
    int arity = 0;
    const ERL_NIF_TERM *items;
    enif_get_tuple(HP_ENV, term, &arity, &items);
    return (uint64_t)arity;
}

/* The name of an atom as a binary. An atom has up to 255 characters of up to 4 bytes. */
uint64_t hp_term_atom_name(uint64_t env, uint64_t term)
{
    char name[4 * 255 + 1];
    int size = enif_get_atom(HP_ENV, term, name, sizeof(name), ERL_NIF_UTF8);
    return hp_term_make_binary(env, (const uint8_t *)name, size > 0 ? (size_t)size - 1 : 0);
}

/* 0 if there is no such atom. */
uint64_t hp_term_find_atom(uint64_t env, const uint8_t *name, size_t size)
{
    ERL_NIF_TERM atom;
    return enif_make_existing_atom_len(HP_ENV, (const char *)name, size, &atom, ERL_NIF_UTF8) ? atom
                                                                                             : 0;
}

int32_t hp_term_is_integer(uint64_t env, uint64_t term)
{
    return enif_term_type(HP_ENV, term) == ERL_NIF_TERM_TYPE_INTEGER;
}

/* Erlang's external format. It works for every term, and references and functions stay the same. */
uint64_t hp_term_pack(uint64_t env, uint64_t term)
{
    ErlNifBinary data;
    return enif_term_to_binary(HP_ENV, term, &data) ? enif_make_binary(HP_ENV, &data) : 0;
}

/* Only for data from this VM. */
uint64_t hp_term_unpack(uint64_t env, const uint8_t *data, size_t size)
{
    ERL_NIF_TERM term;
    return enif_binary_to_term(HP_ENV, data, size, &term, 0) == size ? term : hp_atoms[0];
}

/* The bytes of iodata as a binary, or 0. */
uint64_t hp_term_flatten(uint64_t env, uint64_t term)
{
    ErlNifBinary data;
    if (enif_is_binary(HP_ENV, term))
        return term;
    return enif_inspect_iolist_as_binary(HP_ENV, term, &data) ? enif_make_binary(HP_ENV, &data) : 0;
}

/* ---- Processes ---- */

/* The term of a local pid is a plain number that is valid in every environment. */
int32_t hp_term_get_pid(uint64_t env, uint64_t term, uint64_t *out)
{
    ErlNifPid pid;
    if (!enif_get_local_pid(HP_ENV, term, &pid))
        return 0;
    *out = pid.pid;
    return 1;
}

int32_t hp_term_cancelled(uint64_t env)
{
    if (hp_current != NULL)
        return atomic_load(&hp_current->cancelled);
    return !enif_is_current_process_alive(HP_ENV);
}

/* A message is built in an environment of its own. Sending or dropping it frees that. */
uint64_t hp_term_message_new(void) { return (uint64_t)(uintptr_t)enif_alloc_env(); }

/* `term` is 0 to drop the message. */
int32_t hp_term_message_send(uint64_t env, uint64_t message, uint64_t to, uint64_t term)
{
    ErlNifEnv *own = (ErlNifEnv *)(uintptr_t)message;
    ErlNifPid pid = {to};
    int sent = term != 0 && enif_send(hp_current == NULL ? HP_ENV : NULL, &pid, own, term);
    enif_free_env(own);
    return sent;
}

#endif /* HEMOPLAGUE_TERMS_H */
