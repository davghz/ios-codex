// Some iOS posix_spawn callers reject script entry points. Keep the public
// command executable and run the package's shell setup through its interpreter.
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char *argv[]) {
    char **args = calloc((size_t)argc + 2, sizeof(*args));
    if (args == NULL) {
        perror("codex");
        return 1;
    }
    args[0] = "/var/jb/bin/sh";
    args[1] = "/var/jb/usr/libexec/codex-ios/launch.sh";
    for (int i = 1; i < argc; i++) args[i + 1] = argv[i];
    execv(args[0], args);
    perror("codex: launching rootless shell");
    return 1;
}
