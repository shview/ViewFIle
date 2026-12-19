/*
 * vfwatch — root 模式前台监听辅助进程
 * 用法：su -c libvfwatch.so
 *
 * 协议（第一版，逐目录 inotify）：
 *   stdin 逐行输入要监听的目录绝对路径，读到 "." 结束清单；
 *   清单读完后 stdout 输出 "R requested installed" 并 flush；只有全部目录安装
 *   成功才进入事件循环。之后输出 "D ordinal"，ordinal 是该目录在 stdin 清单中
 *   的 0-based 序号。不传递不可控的路径内容。
 *
 * 协议（第二版，加入了单点 fanotify）：
 *   stdin 第一行可以是 "MODE fan" 或 "MODE inotify"（缺省 inotify；旧版客户端不发
 *   这一行，照旧按目录清单工作）。fan 模式下清单是**挂载点**，ready 行是
 *   "R requested installed fan"，事件是 "F <绝对路径>"（路径里可能有空格，不含换行；
 *   名称带换行的路径会被跳过，交给周期性全量发现兜住）。
 *   两种模式装不上时都会先打印 ready 行再以退出码 3 退出，由 Kotlin 层退回另一条路。
 *
 * 以 root 运行，因此既能对 /data、/system 等挂载点挂 fanotify，也能逐目录挂 inotify。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/inotify.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/stat.h>

#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

#ifndef O_LARGEFILE
#define O_LARGEFILE 0
#endif

/*
 * fanotify 的 ABI 声明住在内核 uapi 里，NDK 的 bionic 没有提供 sys/fanotify.h
 * （它属于「只有 root/特权进程才会用」的那一类）。这里按内核 uapi 的定义照抄一份：
 * 常量与结构体的布局是稳定的 ABI，用 syscall() 直接进内核，不依赖 libc 包装。
 */
#ifndef FAN_CLASS_NOTIF
#define FAN_CLASS_NOTIF 0x00000000
#define FAN_CLOEXEC 0x00000001
#define FAN_NONBLOCK 0x00000002
#endif
#ifndef FAN_EVENT_ON_CHILD
#define FAN_EVENT_ON_CHILD 0x08000000
#endif
#ifndef FAN_Q_OVERFLOW
#define FAN_Q_OVERFLOW 0x00004000
#endif
#ifndef FAN_ONDIR
#define FAN_ONDIR 0x40000000
#endif
#ifndef FAN_ATTRIB
#define FAN_ATTRIB 0x00000004
#define FAN_MODIFY 0x00000002
#define FAN_CLOSE_WRITE 0x00000008
#define FAN_CREATE 0x00000100
#define FAN_DELETE 0x00000200
#define FAN_MOVE 0x00001000
#endif
#ifndef FAN_MARK_ADD
#define FAN_MARK_ADD 0x00000001
#define FAN_MARK_MOUNT 0x00000010
#endif
#ifndef FAN_NOFD
#define FAN_NOFD -1
#endif

struct vf_fanotify_event_metadata {
    uint32_t event_len;
    uint8_t vers;
    uint8_t reserved;
    uint16_t metadata_len;
    uint64_t mask;
    int32_t fd;
    int32_t pid;
};

#ifndef __NR_fanotify_init
#define __NR_fanotify_init 262
#endif
#ifndef __NR_fanotify_mark
#define __NR_fanotify_mark 263
#endif

static int vf_fanotify_init(unsigned int flags, unsigned int event_f_flags) {
    return (int)syscall(__NR_fanotify_init, flags, event_f_flags);
}

static int vf_fanotify_mark(int fd, unsigned int flags, uint64_t mask,
                            int dfd, const char *path) {
    return (int)syscall(__NR_fanotify_mark, fd, flags, mask, dfd, path);
}

#define MAX_WATCH 200000
#define MAX_MARKS 64
#define BUF_SZ (1 << 16)
#define LINE_SZ 4096
#define PATH_SZ 4096
#define WATCH_COMM "vf.viewfile.vfw"
#define FAN_MODE_TOKEN "MODE fan"
#define INOTIFY_MODE_TOKEN "MODE inotify"

/*
 * fanotify 的订阅掩码：只用「通知类」事件，绝不用 permission 类
 * （FAN_OPEN_PERM / FAN_ACCESS_PERM 之类）——那会让本进程决定别人的 I/O 能不能过，
 * 我们一慢就会卡住整个系统。FAN_ONDIR 让目录自身的创建/删除/移动也能收到，
 * FAN_EVENT_ON_CHILD 让挂载点下的子项事件一并上报，所以只 mark 挂载根就够。
 */
#define FAN_EVENTS (FAN_CREATE | FAN_DELETE | FAN_MOVE | FAN_MODIFY | \
                    FAN_CLOSE_WRITE | FAN_ATTRIB | FAN_ONDIR | FAN_EVENT_ON_CHILD)

/* Linux task comm is 16 bytes including NUL. Keep this identity exact and stable. */
_Static_assert(sizeof(WATCH_COMM) <= 16, "vfwatch comm exceeds Linux TASK_COMM_LEN");

struct watch_mapping {
    int wd;
    int ordinal;
};

static void trim_line(char *line) {
    int len = (int)strlen(line);
    while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r'))
        line[--len] = 0;
}

static int compare_mapping(const void *a, const void *b) {
    const struct watch_mapping *ma = (const struct watch_mapping *)a;
    const struct watch_mapping *mb = (const struct watch_mapping *)b;
    return (ma->wd > mb->wd) - (ma->wd < mb->wd);
}

static int find_first_mapping(const struct watch_mapping *map, int count, int wd) {
    int lo = 0, hi = count - 1;
    int found = -1;
    while (lo <= hi) {
        int mid = lo + (hi - lo) / 2;
        if (map[mid].wd < wd) {
            lo = mid + 1;
        } else {
            if (map[mid].wd == wd) found = mid;
            hi = mid - 1;
        }
    }
    return found;
}

/*
 * 原子无覆盖重命名。arm64-v8a 与 armeabi-v7a 的 NDK syscall headers 都提供
 * __NR_renameat2；若目标内核缺失则稳定返回 ENOSYS(38)。errno 直接作为退出码，
 * EEXIST=17、EXDEV=18，供 Kotlin 做明确映射。
 */
static int rename_noreplace(const char *old_path, const char *new_path) {
#ifdef __NR_renameat2
    if (syscall(__NR_renameat2, AT_FDCWD, old_path,
                AT_FDCWD, new_path, RENAME_NOREPLACE) == 0)
        return 0;
    return errno > 0 && errno < 256 ? errno : 1;
#else
    (void)old_path;
    (void)new_path;
    return ENOSYS;
#endif
}

static int run_inotify(const char *first_path);
static int run_fanotify(void);

int main(int argc, char **argv) {
    if (argc > 1) {
        if (argc == 4 && strcmp(argv[1], "--rename-noreplace") == 0)
            return rename_noreplace(argv[2], argv[3]);
        fprintf(stderr, "usage: %s --rename-noreplace OLD NEW\n", argv[0]);
        return 64;
    }

    /* Watch mode only: rename helper mode must retain its ordinary short-lived identity. */
    if (prctl(PR_SET_NAME, WATCH_COMM, 0, 0, 0) != 0) {
        fprintf(stderr, "prctl(PR_SET_NAME): %s\n", strerror(errno));
        return 1;
    }

    /*
     * 第一行可能是模式声明，也可能是旧协议的第一条目录。读掉了就要把它交下去，
     * 不能让清单少一条。
     */
    int fan_mode = 0;
    char first[LINE_SZ];
    first[0] = 0;
    char line[LINE_SZ];
    if (fgets(line, sizeof(line), stdin)) {
        trim_line(line);
        if (strcmp(line, FAN_MODE_TOKEN) == 0) {
            fan_mode = 1;
        } else if (strcmp(line, INOTIFY_MODE_TOKEN) == 0) {
            fan_mode = 0;
        } else if (line[0] != 0 && strcmp(line, ".") != 0) {
            snprintf(first, sizeof(first), "%s", line);
        }
    }
    if (fan_mode) return run_fanotify();
    return run_inotify(first[0] != 0 ? first : NULL);
}

/*
 * 单点 fanotify：只 mark 挂载根，事件用 /proc/self/fd 还原受影响路径。
 * 不用 FAN_REPORT_DFID_NAME：那需要内核 5.1+ 且只能拿到名字与 FID 句柄，反解路径要
 * open_by_handle_at（CAP_DAC_READ_SEARCH、逐层映射），在 Android 上很脆；
 * 不用 permission 类事件，见 FAN_EVENTS 的注释。
 */
static int run_fanotify(void) {
    int fd = vf_fanotify_init(FAN_CLASS_NOTIF | FAN_CLOEXEC | FAN_NONBLOCK,
                          O_RDONLY | O_LARGEFILE);
    if (fd < 0) {
        fprintf(stderr, "fanotify_init: %s\n", strerror(errno));
        fputs("R 0 0 fan\n", stdout);
        fflush(stdout);
        return 3;
    }

    int requested = 0;
    int installed = 0;
    char line[LINE_SZ];

    while (fgets(line, sizeof(line), stdin)) {
        trim_line(line);
        if (line[0] == 0) continue;
        if (strcmp(line, ".") == 0) break;
        requested++;
        if (requested > MAX_MARKS) continue;
        /* 同一个挂载点重复 mark 会返回 EEXIST，按已装上看待。 */
        if (vf_fanotify_mark(fd, FAN_MARK_ADD | FAN_MARK_MOUNT, FAN_EVENTS,
                             AT_FDCWD, line) == 0) {
            installed++;
            fprintf(stderr, "fanotify mark ok: %s\n", line);

        } else if (errno == EEXIST) {
            installed++;
            fprintf(stderr, "fanotify mark already present: %s\n", line);

        } else {
            /* 挂载点不存在（例如没有 /odm 的设备）不算失败，只记一条。 */
            fprintf(stderr, "fanotify mark failed: %s (%s)\n", line, strerror(errno));
        }
    }
    printf("R %d %d fan\n", requested, installed);
    fflush(stdout);
    if (requested == 0 || installed == 0) {
        fprintf(stderr, "fanotify unusable: requested %d installed %d\n", requested, installed);
        close(fd);
        return 3;
    }

    char buf[BUF_SZ] __attribute__((aligned(8)));
    char path[PATH_SZ];
    for (;;) {
        ssize_t r = read(fd, buf, sizeof(buf));
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            if (r < 0) fprintf(stderr, "fanotify read: %s\n", strerror(errno));
            break;
        }
        size_t off = 0;
        int protocol_failed = 0;
        while (off + sizeof(struct vf_fanotify_event_metadata) <= (size_t)r) {
            struct vf_fanotify_event_metadata *meta =
                (struct vf_fanotify_event_metadata *)(buf + off);
            if (meta->event_len == 0) {
                protocol_failed = 1;
                break;
            }
            if (meta->mask & FAN_Q_OVERFLOW) {
                protocol_failed = 1;
                break;
            }
            int event_fd = meta->fd;
            if (event_fd >= 0) {
                char link[64];
                snprintf(link, sizeof(link), "/proc/self/fd/%d", event_fd);
                ssize_t n = readlink(link, path, sizeof(path) - 1);
                if (n > 0) {
                    path[n] = 0;
                    /* 名称里带换行会破坏行协议：跳过这一条，交给周期性全量发现。 */
                    if (path[0] == '/' && strpbrk(path, "\n\r") == NULL) {
                        printf("F %s\n", path);
                    } else {
                        fprintf(stderr, "fanotify event path not reportable\n");
                    }
                }
                close(event_fd);
            }
            off += meta->event_len;
        }
        if (off != (size_t)r) protocol_failed = 1;
        if (protocol_failed) {
            fputs("X\n", stdout); /* Kotlin 将未知协议行按 fail-closed 回退。 */
            fflush(stdout);
            break;
        }
        fflush(stdout);
    }
    close(fd);
    return 0;
}

/* 逐目录 inotify：与第一版协议完全一致。first_path 用于兼容「没有 MODE 行」的旧清单。 */
static int run_inotify(const char *first_path) {
    int fd = inotify_init1(IN_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "inotify_init: %s\n", strerror(errno));
        return 1;
    }

    int requested = 0;
    int installed = 0;
    int mapping_count = 0;
    struct watch_mapping *mapping = calloc(MAX_WATCH, sizeof(*mapping));
    if (mapping == NULL) {
        fprintf(stderr, "watch mapping allocation failed\n");
        close(fd);
        return 1;
    }
    /*
     * 兼容旧协议：没有 MODE 行时调用方已经把第一条路径读在手里，先处理它。
     */
    char line[LINE_SZ];
    int pending_first = first_path != NULL && first_path[0] != 0;
    for (;;) {
        if (pending_first) {
            snprintf(line, sizeof(line), "%s", first_path);
            pending_first = 0;
        } else {
            if (!fgets(line, sizeof(line), stdin)) break;
            trim_line(line);
        }
        if (line[0] == 0) continue;
        if (strcmp(line, ".") == 0) break;
        requested++;
        /* 超过内部容量后仍必须继续读完 stdin，避免写端永久阻塞。 */
        if (requested > MAX_WATCH) continue;
        int wd = inotify_add_watch(fd, line,
            IN_CREATE | IN_DELETE | IN_MOVED_TO | IN_MOVED_FROM |
            IN_CLOSE_WRITE | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
        if (wd >= 0) {
            installed++;
            /* 同一 inode 可能由多个输入路径命中；保留所有 ordinal。 */
            mapping[mapping_count].wd = wd;
            mapping[mapping_count].ordinal = requested - 1;
            mapping_count++;
        }
    }
    printf("R %d %d\n", requested, installed);
    fflush(stdout);
    fprintf(stderr, "requested %d dirs, watching %d\n", requested, installed);

    if (requested > MAX_WATCH || requested != installed) {
        free(mapping);
        close(fd);
        return 2;
    }

    qsort(mapping, mapping_count, sizeof(*mapping), compare_mapping);

    /* stdin 清单读完后不再需要，关掉避免对端写阻塞 */
    char buf[BUF_SZ] __attribute__((aligned(8)));
    unsigned char *dirty = calloc((size_t)(requested > 0 ? requested : 1), 1);
    if (dirty == NULL) {
        fprintf(stderr, "dirty set allocation failed\n");
        free(mapping);
        close(fd);
        return 1;
    }
    for (;;) {
        ssize_t r = read(fd, buf, sizeof(buf));
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            break;
        }
        memset(dirty, 0, (size_t)requested);
        size_t off = 0;
        int protocol_failed = 0;
        while (off + sizeof(struct inotify_event) <= (size_t)r) {
            struct inotify_event *ev = (struct inotify_event *)(buf + off);
            if (ev->mask & IN_Q_OVERFLOW) {
                protocol_failed = 1;
                break;
            }
            int first = find_first_mapping(mapping, mapping_count, ev->wd);
            if (first >= 0) {
                for (int i = first; i < mapping_count && mapping[i].wd == ev->wd; i++) {
                    int ordinal = mapping[i].ordinal;
                    if (ordinal >= 0 && ordinal < requested) dirty[ordinal] = 1;
                }
            }
            off += sizeof(struct inotify_event) + ev->len;
        }
        if (off != (size_t)r) protocol_failed = 1;
        if (protocol_failed) {
            fputs("X\n", stdout); /* Kotlin 将未知协议行按 fail-closed 回退。 */
            fflush(stdout);
            break;
        }
        for (int i = 0; i < requested; i++) {
            if (dirty[i]) printf("D %d\n", i);
        }
        fflush(stdout);
    }
    free(dirty);
    free(mapping);
    return 0;
}
