// The TUI owns this process. Only signaling and controls cross the authenticated
// private Unix socket; the foreground iOS app owns the system microphone permission.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

// The Rust client serializes a Unix OsString as an array of bytes. The proxy
// owns the media lock until it exits. Never send a filesystem path to the UI.
static int claimVoice(NSDictionary *request) {
    NSDictionary *path = request[@"lockPath"];
    if (request.count != 2 || ![path isKindOfClass:NSDictionary.class] || path.count != 1) return -1;
    NSArray *bytes = path[@"Unix"];
    if (![bytes isKindOfClass:NSArray.class] || !bytes.count || bytes.count >= PATH_MAX) return -1;
    char name[PATH_MAX];
    for (NSUInteger i = 0; i < bytes.count; ++i) {
        NSNumber *byte = bytes[i];
        if (![byte isKindOfClass:NSNumber.class] || !byte.unsignedCharValue ||
            byte.doubleValue != byte.unsignedCharValue) return -1;
        name[i] = (char)byte.unsignedCharValue;
    }
    name[bytes.count] = 0;
    const char suffix[] = "/com.openai.codex/voice.lock";
    if (name[0] != '/' || bytes.count < strlen(suffix) ||
        strcmp(name + bytes.count - strlen(suffix), suffix)) return -1;
    int fd = open(name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0600);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || flock(fd, LOCK_EX)) {
        close(fd);
        return -1;
    }
    return fd;
}

static BOOL transfer(int fd, void *bytes, size_t length, BOOL writing) {
    uint8_t *p = bytes;
    while (length) {
        ssize_t n = writing ? write(fd, p, length) : read(fd, p, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        p += n;
        length -= n;
    }
    return YES;
}

static NSDictionary *receiveMessage(int fd) {
    uint32_t size;
    if (!transfer(fd, &size, sizeof(size), NO)) return nil;
    size = ntohl(size);
    if (!size || size > 128 * 1024) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (!transfer(fd, data.mutableBytes, size, NO)) return nil;
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static BOOL sendMessage(int fd, NSDictionary *message) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:nil];
    if (!data || data.length > 128 * 1024) return NO;
    uint32_t size = htonl((uint32_t)data.length);
    return transfer(fd, &size, sizeof(size), YES) && transfer(fd, (void *)data.bytes, data.length, YES);
}

static BOOL supportsVoice(NSString *bundle, NSString *scheme) {
    NSDictionary *info = [NSBundle bundleWithPath:bundle].infoDictionary;
    for (NSDictionary *type in info[@"CFBundleURLTypes"]) {
        if ([type[@"CFBundleURLSchemes"] containsObject:scheme]) return YES;
    }
    return NO;
}

static const char *terminalScheme(void) {
    const char *origin = getenv("T3RM_CODEX_VOICE_SCHEME");
    for (NSString *name in @[@"t3rm", @"t3rm-agent"]) {
        NSString *scheme = [name stringByAppendingString:@"-codex-voice"];
        if (origin && strcmp(scheme.UTF8String, origin)) continue;
        NSString *bundle = [NSString stringWithFormat:@"/var/jb/Applications/%@.app", name];
        if (supportsVoice(bundle, scheme)) return [name isEqual:@"t3rm"] ? "t3rm-codex-voice" : "t3rm-agent-codex-voice";
    }
    return NULL;
}

static int openTerminal(void) {
    const char *scheme = terminalScheme();
    if (!scheme) return -1;
    const char *directory = "/var/jb/var/mobile/.codex-voice";
    struct stat st;
    if (mkdir(directory, 0700) && errno != EEXIST) return -1;
    if (lstat(directory, &st) || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() ||
        (st.st_mode & 0777) != 0700) return -1;
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0) return -1;
    fcntl(listener, F_SETFD, FD_CLOEXEC);
    uint8_t random[16];
    char tag[33];
    arc4random_buf(random, sizeof(random));
    for (unsigned i = 0; i < sizeof(random); i++) snprintf(tag + 2*i, 3, "%02x", random[i]);
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s/%s.sock", directory, tag);
    addr.sun_len = SUN_LEN(&addr);
    int peer = -1;
    if (bind(listener, (struct sockaddr *)&addr, addr.sun_len)) { close(listener); return -1; }
    if (chmod(addr.sun_path, 0600) || listen(listener, 1)) goto finish;
    char link[130];
    snprintf(link, sizeof(link), "%s://session/%s", scheme, tag);
    char *args[] = {"/var/jb/usr/bin/uiopen", "--url", link, NULL};
    pid_t pid;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    int launched = posix_spawn(&pid, args[0], &actions, NULL, args, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (launched) goto finish;
    int status;
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) goto finish;
    if (!WIFEXITED(status) || WEXITSTATUS(status)) goto finish;

    double deadline = NSProcessInfo.processInfo.systemUptime + 30;
    while (NSProcessInfo.processInfo.systemUptime < deadline) {
        struct pollfd fds[] = {{listener, POLLIN, 0}, {STDIN_FILENO, POLLIN, 0}};
        int ready = poll(fds, 2, 500);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || fds[1].revents) break;
        if (!(fds[0].revents & POLLIN)) continue;
        peer = accept(listener, NULL, NULL);
        if (peer < 0) continue;
        uid_t uid;
        gid_t gid;
        if (!getpeereid(peer, &uid, &gid) && uid == geteuid()) break;
        close(peer);
        peer = -1;
    }
finish:
    unlink(addr.sun_path);
    close(listener);
    return peer;
}

static int run(int (*connectTerminal)(void)) {
    NSDictionary *hello = receiveMessage(STDIN_FILENO);
    NSDictionary *expected = @{@"type":@"hello", @"protocol":@1, @"buildCommit":@STABLE_GIT_COMMIT};
    if (![hello isEqual:expected] || !sendMessage(STDOUT_FILENO, @{@"type":@"ready"})) return 1;
    int peer = -1;
    int mediaLock = -1;
    for (;;) @autoreleasepool {
        NSDictionary *request = receiveMessage(STDIN_FILENO);
        if (!request) return 1;
        NSString *type = request[@"type"];
        NSDictionary *reply;
        if (peer < 0 && [type isEqual:@"close"]) {
            return sendMessage(STDOUT_FILENO, @{@"type":@"closed"}) ? 0 : 1;
        } else if (peer < 0 && [type isEqual:@"listDevices"]) {
            // Follow the iOS system route (including headsets). Listing never starts capture.
            BOOL input = [request[@"kind"] isEqual:@"input"];
            if (!input && ![request[@"kind"] isEqual:@"output"]) return 1;
            NSString *name = input ? @"iPhone microphone" : @"iPhone speaker";
            reply = @{@"type":@"deviceList", @"devices":@[@{@"name":name, @"channels":@1, @"isDefault":@YES}]};
        } else if ([type isEqual:@"claimVoice"]) {
            if (peer < 0 || mediaLock >= 0) return 1;
            mediaLock = claimVoice(request);
            if (mediaLock < 0) return 1;
            reply = @{@"type":@"voiceClaimed"};
        } else {
            if (REQUIRE_VOICE_CLAIM && [type isEqual:@"startTransport"] && mediaLock < 0) return 1;
            if (peer < 0) {
                if (![type isEqual:@"initializeRuntime"]) return 1;
                peer = connectTerminal();
                if (peer < 0 || !sendMessage(peer, hello) ||
                    ![receiveMessage(peer) isEqual:@{@"type":@"ready"}]) return 1;
            }
            if (!sendMessage(peer, request)) return 1;
            reply = receiveMessage(peer);
        }
        if (!reply || !sendMessage(STDOUT_FILENO, reply)) return 1;
        if ([type isEqual:@"close"]) return 0;
    }
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool { return run(openTerminal); }
}
