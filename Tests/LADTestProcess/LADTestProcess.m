#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <objc/runtime.h>
#import <spawn.h>
#import <sys/stat.h>
#import <sys/wait.h>

// Every test process has a temporary folder of its own, removed when the
// process ends, however it ends. Neither a test nor LAD can do that itself:
// work that outlives a test, such as a late save, can write its folder again,
// and LAD still holds the folders of its last builds when the process exits.

static NSURL *folder;

@implementation NSFileManager (LADTestProcess)
- (NSURL *)ladTestProcess_temporaryDirectory { return folder; }
@end

/// Waits for the end of this process, which closes the pipe, and deletes the
/// folder: more than once, as processes started by the tests can end later.
/// It runs apart from this process, whose children some tests count.
static const char *const cleanup =
    "exec 3<&0\n"
    "(\n"
    "    read -r closed <&3\n"
    "    for pause in 0 1 4; do\n"
    "        sleep $pause\n"
    "        [ -e \"$1\" ] || continue\n"
    "        chflags -R nouchg \"$1\"; chmod -R u+rwx \"$1\"; rm -rfx \"$1\"\n"
    "    done\n"
    ") &\n";

__attribute__((constructor)) static void prepareTestProcess(void) {
    @autoreleasepool {
        char path[PATH_MAX];
        NSURL *shared = NSFileManager.defaultManager.temporaryDirectory;
        strlcpy(path, [shared URLByAppendingPathComponent:@"LADTests-XXXXXX"].fileSystemRepresentation, sizeof path);
        int ends[2];
        if (!mkdtemp(path) || pipe(ends) != 0) { perror("The tests' temporary folder"); abort(); }
        fcntl(ends[1], F_SETFD, FD_CLOEXEC);

        posix_spawn_file_actions_t files;
        posix_spawn_file_actions_init(&files);
        posix_spawn_file_actions_adddup2(&files, ends[0], STDIN_FILENO);
        posix_spawn_file_actions_addopen(&files, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
        posix_spawn_file_actions_addopen(&files, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
        posix_spawnattr_t attributes;
        posix_spawnattr_init(&attributes);
        // In a session of its own, it outlives an interrupted test run.
        posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID);
        char *const arguments[] = { "sh", "-c", (char *)cleanup, "sh", path, NULL };
        char *const environment[] = { "PATH=/usr/bin:/bin", NULL };
        pid_t child;
        int failure = posix_spawn(&child, "/bin/sh", &files, &attributes, arguments, environment);
        if (failure != 0) { rmdir(path); errno = failure; perror("The tests' temporary folder"); abort(); }
        posix_spawnattr_destroy(&attributes);
        posix_spawn_file_actions_destroy(&files);
        close(ends[0]);
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}

        folder = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:YES relativeToURL:nil];
        // Metal keeps compiled shaders on disk for all processes of one name.
        // One that starts to use them can empty a file that another is reading,
        // which ends the reader with a bus error.
        NSURL *shaders = [folder URLByAppendingPathComponent:@"Shaders" isDirectory:YES];
        void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY);
        void (*setShaderCachePath)(NSString *) = metal ? dlsym(metal, "MTLSetShaderCachePath") : NULL;
        if (setShaderCachePath && mkdir(shaders.fileSystemRepresentation, 0700) == 0) { setShaderCachePath(shaders.path); }

        method_exchangeImplementations(class_getInstanceMethod(NSFileManager.class, @selector(temporaryDirectory)),
                                       class_getInstanceMethod(NSFileManager.class, @selector(ladTestProcess_temporaryDirectory)));
    }
}
