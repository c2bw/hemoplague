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
 * `handle` names a value in a table of the Blood runtime, or is 0 if the value is gone. The lock
 * protects both: Blood gives a value to one call at a time. */
typedef struct {
    uint64_t handle;
    ErlNifMutex *lock;
    uint32_t kind;
} hp_resource;

static void hp_destroy(ErlNifEnv *env, void *object)
{
    hp_resource *resource = object;
    (void)env;
    if (resource->handle != 0)
        hp_drops[resource->kind](resource->handle);
    enif_mutex_destroy(resource->lock);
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

HP_UNUSED static void hp_unlock(hp_resource **held, size_t count)
{
    for (size_t i = 0; i < count; i++)
        enif_mutex_unlock(held[i]->lock);
}

enum hp_locked { HP_LOCKED, HP_BUSY, HP_TWICE, HP_GONE };

/* Locks all resources of a call or none. A normal scheduler must not wait, so it gets HP_BUSY and
 * moves the call to a dirty scheduler. That one waits, and locks in the order of the addresses:
 * two calls can then never wait for each other. Sorts `held`. */
HP_UNUSED static enum hp_locked hp_lock(hp_resource **held, size_t count)
{
    bool wait = enif_thread_type() != ERL_NIF_THR_NORMAL_SCHEDULER;

    for (size_t i = 1; i < count; i++) {
        hp_resource *current = held[i];
        size_t j = i;
        for (; j > 0 && (uintptr_t)held[j - 1] > (uintptr_t)current; j--)
            held[j] = held[j - 1];
        held[j] = current;
    }
    for (size_t i = 1; i < count; i++)
        if (held[i] == held[i - 1])
            return HP_TWICE;
    for (size_t i = 0; i < count; i++) {
        if (wait) {
            enif_mutex_lock(held[i]->lock);
        } else if (enif_mutex_trylock(held[i]->lock) != 0) {
            hp_unlock(held, i);
            return HP_BUSY;
        }
    }
    for (size_t i = 0; i < count; i++) {
        if (held[i]->handle == 0) {
            hp_unlock(held, count);
            return HP_GONE;
        }
    }
    return HP_LOCKED;
}

/* After a trap, on the same thread. Unlocks too. */
HP_UNUSED static void hp_lose(hp_resource **held, size_t count)
{
    for (size_t i = 0; i < count; i++) {
        if (held[i]->handle != 0)
            hp_drops[held[i]->kind](held[i]->handle);
        held[i]->handle = 0;
    }
    hp_unlock(held, count);
}

/* 0 if there is no memory for the lock. */
uint64_t hp_term_make_resource(uint64_t env, uint32_t kind, uint64_t handle)
{
    ErlNifMutex *lock = enif_mutex_create((char *)"hemoplague.resource");
    if (lock == NULL)
        return 0;
    hp_resource *resource = enif_alloc_resource(hp_resource_types[kind], sizeof(hp_resource));
    resource->handle = handle;
    resource->lock = lock;
    resource->kind = kind;
    ERL_NIF_TERM term = enif_make_resource(HP_ENV, resource);
    enif_release_resource(resource);
    return term;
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
        if (hp_resource_types[i] == NULL)
            return -1;
    }
    char name[64];
    ErlNifResourceTypeInit callbacks = {NULL, NULL, hp_job_down, 3, NULL};
    enif_snprintf(name, sizeof(name), "%s job", HP_BUILD);
    hp_job_type = enif_open_resource_type_x(env, name, &callbacks,
                                            ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL);
    return hp_job_type == NULL ? -1 : 0;
}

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

uint64_t hp_term_make_binary(uint64_t env, const uint8_t *data, size_t size)
{
    ERL_NIF_TERM term;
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

uint64_t hp_term_make_list(uint64_t env, const uint64_t *items, size_t count)
{
    ERL_NIF_TERM list = enif_make_list(HP_ENV, 0);
    while (count-- > 0)
        list = enif_make_list_cell(HP_ENV, items[count], list);
    return list;
}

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

/* Blood's maps have no equal keys, and distinct keys give distinct terms. */
uint64_t hp_term_make_map(uint64_t env, const uint64_t *keys, size_t count, const uint64_t *values,
                          size_t value_count)
{
    ERL_NIF_TERM map = enif_make_new_map(HP_ENV);
    (void)value_count;
    if (count > 0)
        enif_make_map_from_arrays(HP_ENV, (ERL_NIF_TERM *)(uintptr_t)keys,
                                  (ERL_NIF_TERM *)(uintptr_t)values, count, &map);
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
