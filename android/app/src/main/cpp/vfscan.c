/*
 * Full privileged index traversal. Writes the existing framed index protocol:
 * B<count>\n, NUL-delimited paths, then type|size|mtime lines.
 */
#define _POSIX_C_SOURCE 200809L
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#define BATCH_SIZE 256

struct record {
    bool directory;
    int64_t size;
    int64_t mtime;
};

struct scanner {
    char path[PATH_MAX];
    char names[BATCH_SIZE * PATH_MAX];
    struct record records[BATCH_SIZE];
    size_t names_used;
    size_t count;
    long max_depth;
    char **options;
    int option_count;
};

static struct scanner scanner;
static char output_buffer[128 * 1024];

static int flush_records(struct scanner *scan) {
    if (scan->count == 0) return 0;
    if (printf("B%zu\n", scan->count) < 0 ||
        fwrite(scan->names, 1, scan->names_used, stdout) != scan->names_used) {
        return -1;
    }
    for (size_t i = 0; i < scan->count; ++i) {
        const struct record *item = &scan->records[i];
        if (printf("%s|%" PRId64 "|%" PRId64 "\n",
                   item->directory ? "directory" : "regular file",
                   item->size, item->mtime) < 0) {
            return -1;
        }
    }
    scan->count = 0;
    scan->names_used = 0;
    return 0;
}

static int append_record(struct scanner *scan, size_t length, const struct stat *info) {
    memcpy(scan->names + scan->names_used, scan->path, length + 1);
    scan->names_used += length + 1;
    scan->records[scan->count++] = (struct record){
        .directory = S_ISDIR(info->st_mode),
        .size = info->st_size,
        .mtime = info->st_mtim.tv_sec,
    };
    return scan->count == BATCH_SIZE ? flush_records(scan) : 0;
}

static int failed(const char *operation, const char *path) {
    const int code = errno;
    fprintf(stderr, "vfscan: %s %s: %s\n", operation, path, strerror(code));
    return -1;
}

static bool excluded_directory(const struct scanner *scan) {
    for (int i = 0; i < scan->option_count; i += 2) {
        if (strcmp(scan->options[i], "--exclude-dir") == 0 &&
            strcmp(scan->path, scan->options[i + 1]) == 0) return true;
    }
    return false;
}

static bool excluded_file(const struct scanner *scan, const char *name, size_t length) {
    for (int i = 0; i < scan->option_count; i += 2) {
        if (strcmp(scan->options[i], "--exclude-ext") != 0) continue;
        const char *extension = scan->options[i + 1];
        const size_t suffix = strlen(extension);
        if (length > suffix && name[length - suffix - 1] == '.' &&
            strcasecmp(name + length - suffix, extension) == 0) return true;
    }
    return false;
}

/* Owns fd, emits the directory before its children, and never follows a symlink. */
static int scan_directory(struct scanner *scan, int fd, size_t length, long depth) {
    struct stat info;
    if (fstat(fd, &info) == -1) {
        failed("fstat", scan->path);
        close(fd);
        return -1;
    }
    if (append_record(scan, length, &info) != 0) {
        close(fd);
        return -1;
    }
    DIR *directory = fdopendir(fd);
    if (!directory) {
        failed("fdopendir", scan->path);
        close(fd);
        return -1;
    }
    int result = 0;
    const size_t name_start = length == 1 ? length : length + 1;
    if (length != 1) scan->path[length] = '/';
    for (;;) {
        errno = 0;
        const struct dirent *child = readdir(directory);
        if (!child) {
            scan->path[length] = '\0';
            if (errno) result = failed("readdir", scan->path);
            break;
        }
        const char *name = child->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        const size_t name_length = strlen(name);
        if (name_length >= sizeof(scan->path) - name_start) {
            scan->path[length] = '\0';
            errno = ENAMETOOLONG;
            result = failed("child path under", scan->path);
            break;
        }
        memcpy(scan->path + name_start, name, name_length + 1);
        if (scan->option_count && excluded_directory(scan)) continue;
        const size_t child_length = name_start + name_length;
        const long child_depth = depth + 1;
        const bool descend = scan->max_depth == 0 || child_depth < scan->max_depth;

        /* Directory type from readdir avoids a redundant stat before openat. */
        if (descend && child->d_type == DT_DIR) {
            const int child_fd = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
            if (child_fd >= 0) {
                result = scan_directory(scan, child_fd, child_length, child_depth);
                if (result != 0) break;
                continue;
            }
            if (errno == ENOENT) continue;  /* Removed after readdir. */
            if (errno != ENOTDIR && errno != ELOOP) {
                result = failed("openat", scan->path);
                break;
            }
            /* Type changed during the scan. Use current attributes below. */
        } else if (child->d_type != DT_UNKNOWN && child->d_type != DT_DIR &&
                   child->d_type != DT_REG) {
            continue;
        }

        if (fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == -1) {
            if (errno == ENOENT) continue;
            result = failed("fstatat", scan->path);
            break;
        }
        if (S_ISDIR(info.st_mode) && descend) {
            const int child_fd = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
            if (child_fd < 0) {
                if (errno == ENOENT) continue;
                result = failed("openat", scan->path);
                break;
            }
            result = scan_directory(scan, child_fd, child_length, child_depth);
        } else if (S_ISDIR(info.st_mode) ||
                   (S_ISREG(info.st_mode) &&
                    (!scan->option_count || !excluded_file(scan, name, name_length)))) {
            result = append_record(scan, child_length, &info);
        }
        if (result != 0) break;
    }
    scan->path[length] = '\0';
    closedir(directory);
    return result;
}

int main(int argc, char **argv) {
    if (argc < 3 || (argc - 3) % 2 != 0 ||
        argv[1][0] != '/' || strlen(argv[1]) >= PATH_MAX) {
        fputs("usage: vfscan ABSOLUTE_ROOT MAX_DEPTH [--exclude-dir PATH | --exclude-ext EXT]...\n",
              stderr);
        return 2;
    }
    char *end;
    errno = 0;
    const long depth = strtol(argv[2], &end, 10);
    if (errno || end == argv[2] || *end != '\0' || depth < 0) return 2;

    for (int i = 3; i < argc; i += 2) {
        if (strcmp(argv[i], "--exclude-dir") == 0) {
            if (argv[i + 1][0] != '/') return 2;
        } else if (strcmp(argv[i], "--exclude-ext") == 0) {
            if (argv[i + 1][0] == '\0') return 2;
        } else {
            return 2;
        }
    }
    scanner.options = argv + 3;
    scanner.option_count = argc - 3;
    scanner.max_depth = depth;
    strcpy(scanner.path, argv[1]);
    size_t length = strlen(scanner.path);
    while (length > 1 && scanner.path[length - 1] == '/') scanner.path[--length] = '\0';
    setvbuf(stdout, output_buffer, _IOFBF, sizeof(output_buffer));

    const int root = open(scanner.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (root < 0) {
        failed("open", scanner.path);
        return 1;
    }
    if (scan_directory(&scanner, root, length, 0) != 0 ||
        flush_records(&scanner) != 0 || fflush(stdout) != 0) {
        return 1;
    }
    return 0;
}
