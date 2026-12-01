/* OS filesystem boundary only; storage/protocol decisions remain in Lean. */
#include <lean/lean.h>
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <unistd.h>

typedef struct { int fd; } egg_read_handle;
static lean_external_class *egg_read_class;
static pthread_once_t egg_read_once = PTHREAD_ONCE_INIT;

static void egg_read_finalize(void *pointer) {
    egg_read_handle *handle = pointer;
    if (handle->fd >= 0) close(handle->fd);
    free(handle);
}
static void egg_read_foreach(void *pointer, b_lean_obj_arg visitor) {
    (void)pointer; (void)visitor;
}
static void egg_read_register(void) {
    egg_read_class = lean_register_external_class(egg_read_finalize, egg_read_foreach);
}
static lean_obj_res egg_read_error(int error) {
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(strerror(error))));
}

/* Resolve every component relative to a held directory descriptor. A path
   check followed by ordinary open() would race with symlink replacement.
   NONBLOCK avoids hanging on a FIFO before its type can be rejected. */
static int egg_open_fd(b_lean_obj_arg path, int access, int directory, int *failure) {
    const char *text = lean_string_cstr(path);
    if (text[0] != '/' || strlen(text) + 1 != lean_string_size(path)) {
        *failure = EINVAL; return -1;
    }
    char *parts = strdup(text);
    if (!parts) { *failure = ENOMEM; return -1; }
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int error = fd < 0 ? errno : 0;
    char *cursor = NULL;
    char *part = strtok_r(parts, "/", &cursor);
    if (!part && !error) error = EISDIR;
    while (part && !error) {
        char *next = strtok_r(NULL, "/", &cursor);
        if (!strcmp(part, "..") || !strcmp(part, ".")) { error = EINVAL; break; }
        int flags = (next ? O_RDONLY : access) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK;
        if (next) flags |= O_DIRECTORY;
        int child = openat(fd, part, flags);
        if (child < 0) { error = errno; break; }
        close(fd);
        fd = child;
        part = next;
    }
    free(parts);
    struct stat info;
    if (!error && fstat(fd, &info) < 0) error = errno;
    if (!error && (!(directory ? S_ISDIR(info.st_mode) : S_ISREG(info.st_mode)) || info.st_size < 0)) error = EINVAL;
    if (error) { if (fd >= 0) close(fd); *failure = error; return -1; }
    return fd;
}

static lean_obj_res egg_open_regular(b_lean_obj_arg path, int access) {
    int error = 0;
    int fd = egg_open_fd(path, access, 0, &error);
    if (fd < 0) return egg_read_error(error);
    egg_read_handle *handle = malloc(sizeof(*handle));
    if (!handle) { close(fd); return egg_read_error(ENOMEM); }
    handle->fd = fd;
    pthread_once(&egg_read_once, egg_read_register);
    return lean_io_result_mk_ok(lean_alloc_external(egg_read_class, handle));
}

LEAN_EXPORT lean_obj_res eggshell_read_open(b_lean_obj_arg path, lean_obj_arg world) {
    (void)world;
    return egg_open_regular(path, O_RDONLY);
}

LEAN_EXPORT lean_obj_res eggshell_read_try_lock(b_lean_obj_arg object, uint8_t exclusive,
        lean_obj_arg world) {
    (void)world;
    egg_read_handle *handle = lean_get_external_data(object);
    if (flock(handle->fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0)
        return lean_io_result_mk_ok(lean_box(1));
    if (errno == EWOULDBLOCK || errno == EAGAIN) return lean_io_result_mk_ok(lean_box(0));
    return egg_read_error(errno);
}

LEAN_EXPORT lean_obj_res eggshell_read_unlock(b_lean_obj_arg object, lean_obj_arg world) {
    (void)world;
    egg_read_handle *handle = lean_get_external_data(object);
    if (flock(handle->fd, LOCK_UN) != 0) return egg_read_error(errno);
    return lean_io_result_mk_ok(lean_box(0));
}

typedef struct { DIR *stream; } egg_directory;
static lean_external_class *egg_directory_class;
static pthread_once_t egg_directory_once = PTHREAD_ONCE_INIT;
static void egg_directory_finalize(void *pointer) {
    egg_directory *directory = pointer;
    if (directory->stream) closedir(directory->stream);
    free(directory);
}
static void egg_directory_register(void) {
    egg_directory_class = lean_register_external_class(egg_directory_finalize, egg_read_foreach);
}
LEAN_EXPORT lean_obj_res eggshell_directory_open(b_lean_obj_arg path, lean_obj_arg world) {
    (void)world;
    int error = 0;
    int fd = egg_open_fd(path, O_RDONLY | O_DIRECTORY, 1, &error);
    if (fd < 0) return egg_read_error(error);
    DIR *stream = fdopendir(fd);
    if (!stream) { error = errno; close(fd); return egg_read_error(error); }
    egg_directory *directory = malloc(sizeof(*directory));
    if (!directory) { closedir(stream); return egg_read_error(ENOMEM); }
    directory->stream = stream;
    pthread_once(&egg_directory_once, egg_directory_register);
    return lean_io_result_mk_ok(lean_alloc_external(egg_directory_class, directory));
}
LEAN_EXPORT lean_obj_res eggshell_directory_next(b_lean_obj_arg object, lean_obj_arg world) {
    (void)world;
    egg_directory *directory = lean_get_external_data(object);
    if (!directory->stream) return egg_read_error(EBADF);
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(directory->stream);
        if (!entry) return errno ? egg_read_error(errno) : lean_io_result_mk_ok(lean_box(0));
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        lean_object *some = lean_alloc_ctor(1, 1, 0);
        lean_ctor_set(some, 0, lean_mk_string(entry->d_name));
        return lean_io_result_mk_ok(some);
    }
}
LEAN_EXPORT lean_obj_res eggshell_directory_close(b_lean_obj_arg object, lean_obj_arg world) {
    (void)world;
    egg_directory *directory = lean_get_external_data(object);
    DIR *stream = directory->stream;
    directory->stream = NULL;
    if (stream && closedir(stream) != 0) return egg_read_error(errno);
    return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_obj_res eggshell_remove_regular(b_lean_obj_arg path, lean_obj_arg world) {
    (void)world;
    const char *text = lean_string_cstr(path);
    if (text[0] != '/' || strlen(text) + 1 != lean_string_size(path)) return egg_read_error(EINVAL);
    char *parts = strdup(text);
    if (!parts) return egg_read_error(ENOMEM);
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int error = fd < 0 ? errno : 0;
    char *cursor = NULL;
    char *part = strtok_r(parts, "/", &cursor);
    if (!part && !error) error = EISDIR;
    while (part && !error) {
        char *next = strtok_r(NULL, "/", &cursor);
        if (!strcmp(part, "..") || !strcmp(part, ".")) { error = EINVAL; break; }
        if (!next) break;
        int child = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
        if (child < 0) { error = errno; break; }
        close(fd);
        fd = child;
        part = next;
    }
    int removed = 0;
    struct stat info;
    if (!error && fstatat(fd, part, &info, AT_SYMLINK_NOFOLLOW) < 0) {
        if (errno != ENOENT) error = errno;
    } else if (!error) {
        if (!S_ISREG(info.st_mode)) error = EINVAL;
        else if (unlinkat(fd, part, 0) < 0) error = errno;
        else removed = 1;
    }
    /* A repeated absent-file cleanup also fsyncs the parent after an interrupted unlink. */
    if (!error && fsync(fd) < 0) error = errno;
    if (fd >= 0) close(fd);
    free(parts);
    if (error) return egg_read_error(error);
    return lean_io_result_mk_ok(lean_box(removed));
}

/* Only OS naming and durability live here. Lean decides which sealed run is
   owned, when a pin is published, and when its names may be released. */
static int egg_link_parent(b_lean_obj_arg path, char **name, int *failure) {
    const char *text = lean_string_cstr(path);
    if (text[0] != '/' || strlen(text) + 1 != lean_string_size(path)) {
        *failure = EINVAL; return -1;
    }
    char *parent = strdup(text);
    if (!parent) { *failure = ENOMEM; return -1; }
    char *last = strrchr(parent, '/');
    if (!last || !last[1] || !strcmp(last + 1, ".") || !strcmp(last + 1, "..")) {
        free(parent); *failure = EINVAL; return -1;
    }
    *name = strdup(last + 1);
    if (!*name) { free(parent); *failure = ENOMEM; return -1; }
    int fd;
    if (last == parent) {
        fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) *failure = errno;
    } else {
        *last = 0;
        lean_object *value = lean_mk_string(parent);
        fd = egg_open_fd(value, O_RDONLY | O_DIRECTORY, 1, failure);
        lean_dec(value);
    }
    free(parent);
    return fd;
}

LEAN_EXPORT lean_obj_res eggshell_link_regular(b_lean_obj_arg source,
        b_lean_obj_arg destination, lean_obj_arg world) {
    (void)world;
    int error = 0, made = 0, from = -1, to = -1, opened = -1;
    char *from_name = NULL, *to_name = NULL;
    from = egg_link_parent(source, &from_name, &error);
    if (!error) to = egg_link_parent(destination, &to_name, &error);
    struct stat original, linked;
    if (!error) {
        opened = openat(from, from_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
        if (opened < 0) error = errno;
    }
    if (!error && fstat(opened, &original) < 0) error = errno;
    if (!error && !S_ISREG(original.st_mode)) error = EINVAL;
    if (!error) {
        if (linkat(from, from_name, to, to_name, 0) == 0) made = 1;
        else if (errno != EEXIST) error = errno;
    }
    if (!error && fstatat(to, to_name, &linked, AT_SYMLINK_NOFOLLOW) < 0) error = errno;
    if (!error && (!S_ISREG(linked.st_mode) || linked.st_dev != original.st_dev ||
            linked.st_ino != original.st_ino)) error = EINVAL;
    /* Do not unlink an unexpected destination on failure: it could have
       been replaced concurrently. The owning Lean protocol fails closed. */
    if (!error && fsync(to) < 0) error = errno;
    if (opened >= 0) close(opened);
    if (from >= 0) close(from);
    if (to >= 0) close(to);
    free(from_name); free(to_name);
    if (error) return egg_read_error(error);
    return lean_io_result_mk_ok(lean_box(made));
}

/* No stdio write buffer can survive a failed append or outlive the writer
   guard. Lean owns page layout, offsets, rollovers and publication order. */
LEAN_EXPORT lean_obj_res eggshell_append_open(b_lean_obj_arg path, lean_obj_arg world) {
    (void)world;
    return egg_open_regular(path, O_WRONLY);
}

LEAN_EXPORT lean_obj_res eggshell_append_write(b_lean_obj_arg object, uint64_t offset,
        b_lean_obj_arg bytes, lean_obj_arg world) {
    (void)world;
    size_t size = lean_sarray_size(bytes);
    if (offset > INT64_MAX || size > 65536 || size > (uint64_t)INT64_MAX - offset)
        return egg_read_error(EINVAL);
    egg_read_handle *handle = lean_get_external_data(object);
    struct stat info;
    if (handle->fd < 0) return egg_read_error(EBADF);
    if (fstat(handle->fd, &info) < 0) return egg_read_error(errno);
    if (!S_ISREG(info.st_mode) || info.st_size < 0 || (uint64_t)info.st_size != offset)
        return egg_read_error(EINVAL);
    size_t written = 0;
    while (written < size) {
        ssize_t result = pwrite(handle->fd, lean_sarray_cptr(bytes) + written,
            size - written, (off_t)(offset + written));
        /* Report EINTR, partial IO failure and ENOSPC without a retry loop.
           A positive partial write strictly decreases the remaining bytes. */
        if (result < 0) return egg_read_error(errno);
        if (result == 0) return egg_read_error(EIO);
        written += (size_t)result;
    }
    return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_obj_res eggshell_append_sync(b_lean_obj_arg object, lean_obj_arg world) {
    (void)world;
    egg_read_handle *handle = lean_get_external_data(object);
    if (handle->fd < 0) return egg_read_error(EBADF);
    if (fsync(handle->fd) < 0) return egg_read_error(errno);
    return lean_io_result_mk_ok(lean_box(0));
}

/* Only the chat's exclusive writer invokes this, after reading its durable
   manifest. Lean supplies the committed boundary; C checks the observed EOF
   and forbids extending a file. A failure is not acknowledged as recovery. */
LEAN_EXPORT lean_obj_res eggshell_append_truncate(b_lean_obj_arg object,
        uint64_t expected_end, uint64_t retained_end, lean_obj_arg world) {
    (void)world;
    if (expected_end > INT64_MAX || retained_end > expected_end)
        return egg_read_error(EINVAL);
    egg_read_handle *handle = lean_get_external_data(object);
    struct stat info;
    if (handle->fd < 0) return egg_read_error(EBADF);
    if (fstat(handle->fd, &info) < 0) return egg_read_error(errno);
    if (!S_ISREG(info.st_mode) || info.st_size < 0 || (uint64_t)info.st_size != expected_end)
        return egg_read_error(EINVAL);
    if (ftruncate(handle->fd, (off_t)retained_end) < 0) return egg_read_error(errno);
    if (fsync(handle->fd) < 0) return egg_read_error(errno);
    return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_obj_res eggshell_append_close(b_lean_obj_arg object, lean_obj_arg world) {
    (void)world;
    egg_read_handle *handle = lean_get_external_data(object);
    int fd = handle->fd;
    handle->fd = -1;
    if (fd >= 0 && close(fd) < 0) return egg_read_error(errno);
    return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_obj_res eggshell_read_version(b_lean_obj_arg object, lean_obj_arg world) {
    (void)world;
    egg_read_handle *handle = lean_get_external_data(object);
    struct stat info;
    if (fstat(handle->fd, &info) < 0) return egg_read_error(errno);
    if (!S_ISREG(info.st_mode) || info.st_size < 0) return egg_read_error(EINVAL);
#ifdef __APPLE__
    struct timespec modified = info.st_mtimespec, changed = info.st_ctimespec;
#else
    struct timespec modified = info.st_mtim, changed = info.st_ctim;
#endif
    char stamp[256];
    int count = snprintf(stamp, sizeof(stamp), "%ju:%ju:%jd:%jd:%ld:%jd:%ld",
        (uintmax_t)info.st_dev, (uintmax_t)info.st_ino, (intmax_t)info.st_size,
        (intmax_t)modified.tv_sec, modified.tv_nsec, (intmax_t)changed.tv_sec, changed.tv_nsec);
    if (count < 0 || (size_t)count >= sizeof(stamp)) return egg_read_error(EOVERFLOW);
    lean_object *version = lean_alloc_ctor(0, 2, 0);
    lean_ctor_set(version, 0, lean_mk_string(stamp));
    lean_ctor_set(version, 1, lean_uint64_to_nat((uint64_t)info.st_size));
    return lean_io_result_mk_ok(version);
}

LEAN_EXPORT lean_obj_res eggshell_read_page(b_lean_obj_arg object, uint64_t offset,
        size_t count, lean_obj_arg world) {
    (void)world;
    if (offset > INT64_MAX || count > 4096) return egg_read_error(EINVAL);
    egg_read_handle *handle = lean_get_external_data(object);
    lean_object *bytes = lean_alloc_sarray(1, count, count);
    ssize_t length = pread(handle->fd, lean_sarray_cptr(bytes), count, (off_t)offset);
    /* EINTR is reported; Lean may decline validation rather than retry beyond
       its budget. No unbounded retry loop lives at this boundary. */
    if (length < 0) { int error = errno; lean_dec(bytes); return egg_read_error(error); }
    lean_sarray_set_size(bytes, (size_t)length);
    return lean_io_result_mk_ok(bytes);
}

LEAN_EXPORT lean_obj_res eggshell_sync_path(b_lean_obj_arg path, uint8_t directory,
                                           lean_obj_arg world) {
    (void)world;
    int flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC;
    if (directory) flags |= O_DIRECTORY;
    int fd = open(lean_string_cstr(path), flags);
    int error = fd < 0 ? errno : 0;
    if (fd >= 0) {
        int result;
        do { result = fsync(fd); } while (result < 0 && errno == EINTR);
        if (result < 0) error = errno;
        if (close(fd) < 0 && !error) error = errno;
    }
    if (error) return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(strerror(error))));
    return lean_io_result_mk_ok(lean_box(0));
}
