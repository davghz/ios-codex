#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <stddef.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <sys/event.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import <unistd.h>

// The session runner borrows the socket. This application owns shutdown and close.
#import "VoiceSession.h"

typedef NS_ENUM(NSInteger, VoiceState) {
    VoiceConnecting, VoiceRequested, VoicePermission, VoiceRunning, VoiceEnding, VoiceFinished
};

static NSString *RequestTag(NSURL *url) {
    NSString *value = url.absoluteString;
    NSString *format = @"\\A(?:t3rm-codex-voice|t3rm-agent-codex-voice)://session/[0-9a-f]{32}\\z";
    if (!value || [value rangeOfString:format options:NSRegularExpressionSearch].location == NSNotFound) return nil;
    return value.lastPathComponent;
}

// The terminal proxy creates one private Unix socket per request. Validate both
// filesystem objects and the connected peer before showing a microphone prompt.
static int ConnectToTerminal(NSString *tag) {
    NSString *directory = @"/var/jb/var/mobile/.codex-voice";
    NSString *path = [directory stringByAppendingPathComponent:[tag stringByAppendingString:@".sock"]];
    uid_t uid = geteuid();
    struct stat info;
    if (lstat(directory.fileSystemRepresentation, &info) < 0 || !S_ISDIR(info.st_mode) ||
        info.st_uid != uid || (info.st_mode & 07777) != 0700 ||
        lstat(path.fileSystemRepresentation, &info) < 0 || !S_ISSOCK(info.st_mode) ||
        info.st_uid != uid || (info.st_mode & 07777) != 0600) return -1;
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    size_t n = strlcpy(address.sun_path, path.fileSystemRepresentation, sizeof(address.sun_path));
    if (n >= sizeof(address.sun_path)) return -1;
    address.sun_len = (uint8_t)(offsetof(struct sockaddr_un, sun_path) + n + 1);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) < 0 ||
        fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0) goto failed;
    if (connect(fd, (struct sockaddr *)&address, address.sun_len) < 0) {
        if (errno != EINPROGRESS) goto failed;
        struct pollfd event = {.fd = fd, .events = POLLOUT};
        int error = 0;
        socklen_t len = sizeof(error);
        if (poll(&event, 1, 3000) <= 0 ||
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) < 0 || error) goto failed;
    }
    uid_t peer;
    gid_t group;
    if (getpeereid(fd, &peer, &group) == 0 && peer == uid && fcntl(fd, F_SETFL, 0) == 0) return fd;
failed:
    close(fd);
    return -1;
}

@interface CodexTerminalVoiceRequest : NSObject
- (instancetype)initWithPresenter:(UIViewController *)presenter;
- (void)connectToTag:(NSString *)tag;
- (void)endVoice;
@property(nonatomic, weak, readonly) UIWindow *window;
@property(nonatomic, readonly) int controlState;
@end

// All request state, UIKit presentation and socket disposal belong to the main queue.
static CodexTerminalVoiceRequest *CurrentVoiceRequest;

@implementation CodexTerminalVoiceRequest {
    __weak UIViewController *_presenter;
    __weak UIWindow *_window;
    UIAlertController *_consent;
    VoiceState _state;
    BOOL _devicesOpen;
    int _socket;
    int _events;
    NSTimer *_timer;
    NSTimeInterval _deadline;
}

- (UIWindow *)window { return _window; }

- (int)controlState {
    switch (_state) {
        case VoiceConnecting:
        case VoiceRequested:
        case VoicePermission: return 1;
        case VoiceRunning: return _devicesOpen ? 2 : 1;
        case VoiceEnding: return 3;
        case VoiceFinished: return 0;
    }
}

- (void)publishState {
    UIWindow *window = _window;
    if (window) {
        [NSNotificationCenter.defaultCenter postNotificationName:@"CodexVoiceStateDidChange" object:window
            userInfo:@{@"state": @(self.controlState)}];
    }
}

- (instancetype)initWithPresenter:(UIViewController *)presenter {
    if ((self = [super init])) {
        _presenter = presenter;
        _window = presenter.viewIfLoaded.window;
        _socket = _events = -1;
        _state = VoiceConnecting;
        UIScene *scene = _window.windowScene;
        if (scene) {
            for (NSNotificationName event in @[UISceneDidEnterBackgroundNotification, UISceneDidDisconnectNotification]) {
                [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didBackground:) name:event object:scene];
            }
        }
        for (NSNotificationName event in @[UIApplicationDidEnterBackgroundNotification, UIApplicationProtectedDataWillBecomeUnavailable]) {
            [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didBackground:) name:event object:nil];
        }
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(devicesOpened:)
                name:@"CodexVoiceDevicesDidOpen" object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(audioInterruption:)
                name:AVAudioSessionInterruptionNotification object:nil];
    }
    return self;
}

- (void)stopWatching {
    [_timer invalidate];
    _timer = nil;
    if (_events >= 0) close(_events);
    _events = -1;
}

- (void)finish {
    if (_state == VoiceFinished) return;
    [self stopWatching];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_consent.presentingViewController) [_consent dismissViewControllerAnimated:YES completion:nil];
    _consent = nil;
    if (_socket >= 0) close(_socket);
    _socket = -1;
    _state = VoiceFinished;
    if (CurrentVoiceRequest == self) CurrentVoiceRequest = nil;
    [self publishState];
}

- (void)showMessage:(NSString *)message {
    UIViewController *presenter = _presenter;
    if (!presenter.viewIfLoaded.window || UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
    while (presenter.presentedViewController) {
        UIViewController *next = presenter.presentedViewController;
        id<UIViewControllerTransitionCoordinator> transition = next.transitionCoordinator;
        if (next.isBeingDismissed && transition) {
            [transition animateAlongsideTransition:nil completion:^(id context) { [self showMessage:message]; }];
            return;
        }
        presenter = next;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Codex Voice"
                        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)endVoice {
    if (_state == VoiceRunning) {
        _state = VoiceEnding;
        CodexVoiceDisableAudio();
        shutdown(_socket, SHUT_RDWR);
        [self publishState];
    } else if (_state != VoiceEnding && _state != VoiceFinished) {
        [self finish];
    }
}

- (void)didBackground:(NSNotification *)notification {
    [self endVoice];
}

- (void)devicesOpened:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_state != VoiceRunning || self->_devicesOpen) return;
        self->_devicesOpen = YES;
        [self publishState];
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, @"Codex voice is in use.");
    });
}

- (void)audioInterruption:(NSNotification *)notification {
    NSNumber *kind = notification.userInfo[AVAudioSessionInterruptionTypeKey];
    if (kind && kind.unsignedIntegerValue == AVAudioSessionInterruptionTypeBegan) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_state == VoiceRunning) [self endVoice];
        });
    }
}

// EV_EOF also detects a vanished peer while its unread hello frame is queued.
- (void)checkRequest:(NSTimer *)timer {
    struct kevent change;
    struct timespec now = {0, 0};
    int count = kevent(_events, NULL, 0, &change, 1, &now);
    if ((count < 0 && errno != EINTR) ||
        (count == 1 && (change.flags & (EV_EOF | EV_ERROR))) ||
        NSProcessInfo.processInfo.systemUptime >= _deadline) {
        [self finish];
    }
}

- (void)startVoice {
    _consent = nil; // UIKit dismisses the selected action automatically.
    if (_state != VoiceRequested) return;
    if (!_window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        [self finish];
        return;
    }
    _state = VoicePermission;
    [self publishState];
    if (_state != VoicePermission) return;
    [AVAudioSession.sharedInstance requestRecordPermission:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_state != VoicePermission) return;
            [self checkRequest:nil];
            if (self->_state != VoicePermission) return;
            if (!granted) {
                [self finish];
                [self showMessage:@"Microphone access was denied. To use voice, enable microphone access for this terminal app in Settings."];
                return;
            }
            [self stopWatching];
            self->_state = VoiceRunning;
            int fd = self->_socket;
            CodexVoicePrepareAudio();
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                int status = CodexVoiceRun(fd, fd);
                dispatch_async(dispatch_get_main_queue(), ^{
                    BOOL failed = self->_state == VoiceRunning && status != 0;
                    [self finish];
                    if (failed) [self showMessage:@"Voice stopped. Check the Codex terminal for the session status."];
                });
            });
            [self publishState];
        });
    }];
}

- (void)requestConsent {
    UIViewController *presenter = _presenter;
    if (!presenter.viewIfLoaded.window || UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
        [self finish];
        return;
    }
    while (presenter.presentedViewController) presenter = presenter.presentedViewController;
    _state = VoiceRequested;
    [self publishState];
    if (_state != VoiceRequested) return;
    NSString *terminal = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"t3rm";
    NSString *message = [NSString stringWithFormat:@"Allow Codex in %@ to use the microphone and speaker for this voice session.", terminal];
    _consent = [UIAlertController alertControllerWithTitle:@"Start Codex voice?"
                message:message
                preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [_consent addAction:[UIAlertAction actionWithTitle:@"Decline" style:UIAlertActionStyleCancel
                                               handler:^(UIAlertAction *action) {
        CodexTerminalVoiceRequest *request = weakSelf;
        if (request) { request->_consent = nil; [request finish]; }
    }]];
    [_consent addAction:[UIAlertAction actionWithTitle:@"Start voice" style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *action) { [weakSelf startVoice]; }]];
    [presenter presentViewController:_consent animated:YES completion:nil];
}

- (void)connectToTag:(NSString *)tag {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int fd = ConnectToTerminal(tag);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_state != VoiceConnecting) {
                if (fd >= 0) close(fd);
                return;
            }
            if (fd < 0) { [self finish]; return; }
            self->_socket = fd;
            self->_events = kqueue();
            struct kevent watch;
            EV_SET(&watch, fd, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, NULL);
            if (self->_events < 0 || fcntl(self->_events, F_SETFD, FD_CLOEXEC) < 0 ||
                kevent(self->_events, &watch, 1, NULL, 0, NULL) < 0) {
                [self finish];
                return;
            }
            self->_deadline = NSProcessInfo.processInfo.systemUptime + 90;
            self->_timer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self
                          selector:@selector(checkRequest:) userInfo:nil repeats:YES];
            [self requestConsent];
        });
    });
}
@end

__attribute__((visibility("default")))
void CodexVoicePresent(NSURL *url, UIViewController *presenter) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ CodexVoicePresent(url, presenter); });
        return;
    }
    NSString *tag = RequestTag(url);
    if (CurrentVoiceRequest || !presenter.viewIfLoaded.window ||
        !tag) return;
    CurrentVoiceRequest = [[CodexTerminalVoiceRequest alloc] initWithPresenter:presenter];
    [CurrentVoiceRequest connectToTag:tag];
}

// Optional ABI used by the terminal's UIKit controls via dlsym on the main queue.
__attribute__((visibility("default")))
int CodexVoiceStateForWindow(UIWindow *window) {
    return window && CurrentVoiceRequest.window == window ? CurrentVoiceRequest.controlState : 0;
}
