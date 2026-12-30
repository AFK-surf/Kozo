#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/file.h>
#include <unistd.h>

#include "erl_nif.h"

static ErlNifResourceType *directory_lock_type;

struct directory_lock {
    int fd;
};

static void close_lock(ErlNifEnv *env, void *data)
{
    (void)env;
    struct directory_lock *lock = data;
    if (lock->fd >= 0) {
        const int fd = lock->fd;
        lock->fd = -1;
        close(fd);
    }
}

static int load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info)
{
    (void)priv;
    (void)info;
    directory_lock_type = enif_open_resource_type(env, NULL, "directory_lock",
        close_lock, ERL_NIF_RT_CREATE, NULL);
    return directory_lock_type == NULL ? -1 : 0;
}

static ERL_NIF_TERM posix_error(ErlNifEnv *env, const char *operation, int reason)
{
    const char *name;
    switch (reason) {
    case ENOENT: name = "enoent"; break;
    case ENOTDIR: name = "enotdir"; break;
    case EACCES: name = "eacces"; break;
    case EPERM: name = "eperm"; break;
    case ELOOP: name = "eloop"; break;
    default:
        return enif_make_tuple2(env, enif_make_atom(env, "error"),
            enif_make_tuple2(env, enif_make_atom(env, operation), enif_make_int(env, reason)));
    }
    return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, name));
}

static ERL_NIF_TERM try_lock(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    ErlNifBinary path;
    if (argc != 2 || !enif_inspect_binary(env, argv[0], &path) ||
        path.size == 0 || memchr(path.data, '\0', path.size) != NULL)
        return enif_make_badarg(env);

    int mode;
    if (enif_is_identical(argv[1], enif_make_atom(env, "shared")))
        mode = LOCK_SH;
    else if (enif_is_identical(argv[1], enif_make_atom(env, "exclusive")))
        mode = LOCK_EX;
    else
        return enif_make_badarg(env);

    char *name = enif_alloc(path.size + 1);
    if (name == NULL)
        return posix_error(env, "open", ENOMEM);
    memcpy(name, path.data, path.size);
    name[path.size] = '\0';
    const int fd = open(name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    const int open_error = errno;
    enif_free(name);
    if (fd < 0)
        return posix_error(env, "open", open_error);

    int result;
    do {
        result = flock(fd, mode | LOCK_NB);
    } while (result < 0 && errno == EINTR);
    if (result < 0) {
        const int reason = errno;
        close(fd);
        if (reason == EWOULDBLOCK)
            return enif_make_atom(env, "busy");
        return posix_error(env, "flock", reason);
    }

    struct directory_lock *lock = enif_alloc_resource(directory_lock_type, sizeof(*lock));
    if (lock == NULL) {
        close(fd);
        return posix_error(env, "flock", ENOMEM);
    }
    lock->fd = fd;
    ERL_NIF_TERM term = enif_make_resource(env, lock);
    enif_release_resource(lock);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), term);
}

static ERL_NIF_TERM unlock(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    struct directory_lock *lock;
    if (argc != 1 || !enif_get_resource(env, argv[0], directory_lock_type, (void **)&lock))
        return enif_make_badarg(env);
    close_lock(env, lock);
    return enif_make_atom(env, "ok");
}

static ErlNifFunc functions[] = {
    {"try_lock", 2, try_lock, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"unlock", 1, unlock, 0},
};

ERL_NIF_INIT(kozo_localfs_nif, functions, load, NULL, NULL, NULL)
